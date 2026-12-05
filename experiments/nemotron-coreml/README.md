# Nemotron 3 CoreML experiment

This experiment compares a community-published `c128_split_w8a8` CoreML subgraph with our own 8-bit palettization of NVIDIA's Nemotron 3 checkpoint. It does not import FluidAudio or change the Speech Runtime daemon. The community graph comes from [FluidInference/nemotron-3-diarization-coreml](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml/tree/25a90f97f254428d4b30374b76af9c74fdee8327) at revision `25a90f97f254428d4b30374b76af9c74fdee8327`, whose model card attributes the weights to NVIDIA's [nvidia/Nemotron-3-Diarization](https://huggingface.co/nvidia/Nemotron-3-Diarization) checkpoint (OpenMDW-1.1). The community graph is a third-party conversion, not an NVIDIA-published CoreML model.

## Artifact and quantization

The selected split graph is `c128_split_w8a8.mlmodelc`, a fixed-shape CoreML program with inputs `packed [1,436,512]`, `attn_bias [1,1,1,436]`, and `output_mask [1,436,1]`; outputs are `speaker_preds [1,436,8]` and `speaker_preds_10ms [1,3488,8]`. Host code must perform 8-frame feature stacking, the 1024→512 projection, state packing/masks, and Sortformer cache/FIFO updates. There is no independent clustering model to run after this encoder.

The upstream `W8A8` naming means affine INT8 weight/activation quantization. Inspection of `model.mil` found `constexpr_affine_dequantize` operations and no `constexpr_lut_to_dense`, so this is not 8-bit palettization. A 100M-parameter model also cannot fit in 30 MB with ordinary INT8 weights; this bundle's exact apparent CoreML subgraph size is 100,009,774 bytes (95.38 MiB; 99,249,792-byte weight blob). On this Mac `du -sh` reports 98 MiB allocated. Host tensors add another 2,099,200 bytes.

## Reproduce the direct CoreML probe

```sh
python3 experiments/nemotron-coreml/fetch_artifact.py --dest /tmp/sr-nemotron-coreml
swift experiments/nemotron-coreml/probe.swift /tmp/sr-nemotron-coreml/c128_split_w8a8.mlmodelc
```

The fetcher pins the HF revision, checks SHA-256 and exact byte size for all nine files, skips already verified files, and atomically renames downloads after validation. The downloaded bundle is a runtime `.mlmodelc` directory, not an interchange `.mlpackage`. `coremltools 9.0`'s Python loader rejected it because the published directory has no `Manifest.json`; Apple's native Swift `MLModel(contentsOf:)` loaded and predicted successfully on Mac mini M4, macOS 27.2.

Observed on this M4, `CPU_AND_NE` configuration, synthetic all-zero inputs:

- A first model initialization took 29.92 s; a separate warmed run took 0.083 s. The first call may include CoreML specialization/cache work; timings do not separate that work from initialization.
- A compiled Swift binary (`swiftc -O`) ran ten predictions in 19.5–28.0 ms each (median 19.6 ms). Whole process wall time was 64.77 s because model initialization took 31.28 s and the compute plan was also evaluated. Peak RSS was 217,874,432 bytes for this probe process (synthetic all-zero input plus plan; not a full audio diarization run).
- Output shape was `[1,3488,8]` and its first value was 0, as expected from all-zero inputs.
- `MLComputePlan` preferred the Neural Engine for 1,649 operations, with estimated cost weight 0.936; it returned no device usage for 2,233 operations. This is a placement prediction, not a runtime trace; this experiment does not claim measured ANE residency.

Weight SHA-256: `9a4c5de6ba011560713206b76c357d99ee596d1f1a58c66368b82834f9e12f95`. Downloading all selected files took about 161 seconds here; 99,249,792-byte weight transfer took 140 seconds.

## Official checkpoint projection palette probe

This separate probe converts one real module tensor from the official `.nemo` checkpoint. It does **not** quantize the full model: `encoder.pre_encode.proj.weight` is 524,288 of 99,263,843 parameters (about 0.53%). Its input is the 8-frame stacked mel feature tensor `[1,132,1024]` for the published c128 split preset; its output is `[1,132,512]`. The probe does not run the Transformer or produce diarization predictions.

The checkpoint used was pinned `nvidia/Nemotron-3-Diarization` revision `52a432672732425e4c19765b9fec9b5810e6f4ba`, local `.nemo` SHA-256 `867c53f552998f772e5b5e5c082962ae85ee7ca5669c2bc17d7f615133d4e96d`. The script reads `model_weights.ckpt` directly from the archive and verifies the whole checkpoint hash. The selected BF16 tensor raw-byte SHA-256 is `cbea70dd3ed4eae13ad5bd02e2f454f2de1c3813461e733c9cca4afe0eb9127f`.

```sh
/tmp/nemo-speech-export-venv/bin/python experiments/nemotron-coreml/palettize_projection.py \
  --nemo /tmp/Nemotron-3-Diarization-52a4326.nemo \
  --out-dir /tmp/sr-nemotron-coreml/official-projection
swiftc -O experiments/nemotron-coreml/probe_projection.swift \
  -o /tmp/sr-nemotron-coreml/probe_projection
/tmp/sr-nemotron-coreml/probe_projection \
  /tmp/sr-nemotron-coreml/official-projection/projection-kmeans8.mlmodelc \
  /tmp/sr-nemotron-coreml/official-projection cpu
```

The script uses a TorchScript fixed-shape module and CoreMLTools 9.0. It converts the BF16 checkpoint tensor to FP32 for Torch, produces the baseline FP16 ML Program, then runs the documented `palettize_weights` API with `OpPalettizerConfig(mode="kmeans", nbits=8)`. Fixed input values use `torch.manual_seed(20261204)`.

On this Mac the FP16 package/compiled model measured 1,051,545 / 1,051,486 bytes. The 8-bit k-means palette package/compiled model measured 527,751 / 527,880 bytes. The palettized spec contains one `constexpr_lut_to_dense` op with a 256-entry LUT and UINT8 indices. CoreML CPU runtime parity against Torch on the deterministic synthetic tensor:

| Variant | MAE | Max absolute error |
|---|---:|---:|
| FP16 | 0.0055566 | 0.0604751 |
| k-means 8-bit palette | 0.0159841 | 0.1249232 |

These errors and sizes apply only to the projection module and that synthetic input. They do not establish end-to-end speaker parity, DER, full-model compression, or ANE placement. The probe environment emitted a warning that CoreMLTools 9.0 has not tested Torch 2.15; conversion, palette inspection, compiled model loading, and prediction nevertheless completed on this Mac.

## Official ONNX export and full palettized split model

`export_onnx.py` downloads the pinned NVIDIA `.nemo` checkpoint and checks its SHA-256. It loads NeMo Speech revision `7cf9190a1a6471c4dd1696e80b9755eb2c17a303`. The export directs the encoder through NeMo's existing `for_export=True` path because the ordinary FlexAttention forward cannot be exported. `verify_onnx.py` checks the resulting fixed c128 streaming step against the source in ONNX Runtime. The ONNX file is FP32, 412,162,479 bytes, opset 17; maximum output difference on the deterministic test input was `5.21e-8`. Sortformer predicts speaker activity directly, so there is no separate clustering model.

For full CoreML conversion, `trace_full_split.py` traces the neural split graph from the same checkpoint in the pinned NeMo environment. Its fixed inputs are `packed [1,436,512]` and `lengths [1]`; outputs are `speaker_preds [1,436,8]` and `speaker_preds_10ms [1,3488,8]`. The Swift `host.swift` performs feature preparation and streaming state updates for both the community W8A8 graph and this graph. `convert_traced_full.py` converts TorchScript with CoreMLTools 9.0, then applies `OpPalettizerConfig(mode="kmeans", nbits=8)` with `palettize_weights`. `linear_symmetric` is a linear quantizer mode and is not accepted by the palettizer API.

The conversion environment is Python 3.12 with NumPy 1.26.4, SciPy 1.13.1, PyTorch 2.7.1, CoreMLTools 9.0 and scikit-learn 1.5.1. The source export environment is pinned NeMo Speech with Python 3.13 and PyTorch 2.15. Model packages, compiled bundles, checkpoints and benchmarks remain under `/tmp`; none belong in Git.

Reproduce the full-model variants and measurements:

```sh
/tmp/nemo-speech-export-venv/bin/python experiments/nemotron-coreml/trace_full_split.py --nemo /tmp/Nemotron-3-Diarization-52a4326.nemo --out-dir /tmp/sr-nemotron-coreml/full-trace
/tmp/nemotron-coreml-312/bin/python experiments/nemotron-coreml/convert_traced_full.py fp16 --trace /tmp/sr-nemotron-coreml/full-trace/nemotron-c128-split.pt --out-dir /tmp/sr-nemotron-coreml/full-convert
/tmp/nemotron-coreml-312/bin/python experiments/nemotron-coreml/convert_traced_full.py palette --trace /tmp/sr-nemotron-coreml/full-trace/nemotron-c128-split.pt --out-dir /tmp/sr-nemotron-coreml/full-convert
/tmp/nemotron-coreml-312/bin/python experiments/nemotron-coreml/convert_traced_full.py encoder-palette --trace /tmp/sr-nemotron-coreml/full-trace/nemotron-c128-split.pt --out-dir /tmp/sr-nemotron-coreml/full-convert
/tmp/nemotron-coreml-312/bin/python experiments/nemotron-coreml/convert_traced_full.py fp32 --trace /tmp/sr-nemotron-coreml/full-trace/nemotron-c128-split.pt --out-dir /tmp/sr-nemotron-coreml/full-convert
/tmp/nemotron-coreml-312/bin/python experiments/nemotron-coreml/convert_traced_full.py encoder-palette-fp32 --trace /tmp/sr-nemotron-coreml/full-trace/nemotron-c128-split.pt --out-dir /tmp/sr-nemotron-coreml/full-convert
/tmp/nemotron-coreml-312/bin/python experiments/nemotron-coreml/convert_traced_full.py compile --trace /tmp/sr-nemotron-coreml/full-trace/nemotron-c128-split.pt --out-dir /tmp/sr-nemotron-coreml/full-convert
/tmp/nemotron-coreml-312/bin/python experiments/nemotron-coreml/convert_traced_full.py verify --trace /tmp/sr-nemotron-coreml/full-trace/nemotron-c128-split.pt --out-dir /tmp/sr-nemotron-coreml/full-convert
swiftc -O -parse-as-library experiments/nemotron-coreml/host.swift -framework Accelerate -framework AVFoundation -framework CoreML -o /tmp/sr-nemotron-coreml/host-palettized
python3 experiments/nemotron-coreml/benchmark.py --host /tmp/sr-nemotron-coreml/host-palettized --model /tmp/sr-nemotron-coreml/full-convert/nemotron-c128-kmeans8.mlmodelc --assets /tmp/sr-nemotron-coreml --out /tmp/sr-nemotron-coreml/palette-recheck
```

`benchmark.py` uses exactly the three local annotated meetings and `experiments/runners/der.py` with 10 ms frames, a 0.25 s collar and overlap included. It warms CoreML once, then times each file in a separate process with `/usr/bin/time -lp`. Its `summary.json`, RTTMs and logs make the DER, process RTF and peak RSS reproducible. It does not score the full attached recording because that file has no reference RTTM.

| Variant | Compiled `.mlmodelc` | Weighted DER | 3-file process RTF | Max process RSS |
|---|---:|---:|---:|---:|
| Installed Wavo 0.6.0 GGUF Q8_0/F32 | 108,674,112 B GGUF | 9.66% | 0.00319 | 203.8 MB |
| Own FP32 control | 396,415,571 B | 10.67% | 0.01005 | 659.7 MB |
| Own FP16 control | 198,501,858 B | 14.11% | 0.00288 | 253.0 MB |
| Own full k-means 8-bit palette | 99,790,652 B | 13.82% | 0.00277 | 254.3 MB |
| Encoder palette, projection/head FP16 | 100,808,872 B | 12.75% | 0.00274 | 253.5 MB |
| Encoder palette, projection/head FP32 | 103,193,416 B | 10.03% | 0.01009 | 660.2 MB |

The partial variants leave four output projection, upsampling and head operations unpalettized; the Sortformer has no independent clustering module. Keeping the head in FP32 restores quality close to the installed baseline, but the CoreML compute plan changes from predominantly Neural Engine to CPU and process RTF becomes 3.2 times worse. FP16 head palette variants are about 13–14% faster on the measured three-file workload, but have worse DER and higher peak RSS than the installed baseline. The FP16 control also loses quality, so the gap cannot be attributed to 8-bit palette weights alone. The baseline uses mixed Q8_0/F32 weights, so it must not be called an FP32 model. The palette variants' synthetic one-step CoreML CPU output errors against source PyTorch were at most `4.63e-4` for FP16 head and `1.67e-4` for FP32 head; this input parity does not predict corpus DER.

On the attached 3,609.542 s decoded WAV, after warming: own full palette 9.52 s process real (RTF 0.00264), 1,123.8 MB peak RSS; encoder palette/head FP32 35.45 s (RTF 0.00982), 1,531.0 MB peak RSS. The installed Wavo baseline took 10.474 s (RTF 0.00290) with approximately 399.6 MB RSS from periodic `ps` sampling. The full recording has no RTTM, so these runs establish performance only. Large host RSS includes full-file audio and mel arrays, and the Wavo RSS method differs; compare the three-file `/usr/bin/time -lp` figures for like-for-like peak RSS.

`MLComputePlan` with `.cpuAndNeuralEngine` preferred Neural Engine for 1,171 operations, cost weight 0.922, in the full palette graph. For encoder palette/head FP32 it preferred CPU for all 1,183 classified operations, cost weight 0.977. These are placement estimates, not actual Neural Engine hardware traces. On this Mac the quality/speed/memory tradeoff does not justify switching the runtime diarizer. This is a standalone experiment; it does not change tinyASR or the production diarizer.
