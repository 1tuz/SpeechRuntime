# FluidAudio diarization experiment

Standalone benchmark for FluidAudio's **legacy Pyannote 3.1 segmentation + WeSpeaker v2** pipeline. It remains outside Speech Runtime production code because the paired DER result is substantially worse than Nemotron on the labelled Russian meeting set. It runs offline on one complete WAV per process and emits `{ "turns": [...] }` JSON.

## Build and run

The package pins FluidAudio `0.17.7`, the version in the existing local checkout used to compile and run this experiment. This pin exposes the legacy `DiarizerManager` API. It is not a dependency of the daemon or macOS app.

```sh
cd experiments/diarization-fluid
swift package resolve
swift build --product diarization-fluid -c release

MODEL_DIR="$HOME/Library/Application Support/FluidAudio/Models/speaker-diarization-coreml"
python3 fetch_models.py --directory "$MODEL_DIR"
SPEECH_RUNTIME_PYANNOTE_MODEL_DIRECTORY="$MODEL_DIR" \
  .build/release/diarization-fluid input.wav > /tmp/diarization-turns.json
```

The fetcher uses the immutable Hugging Face revision in [`models.lock.json`](models.lock.json), skips files that already match their locked size and SHA-256, and atomically replaces invalid files. It writes models only to the explicitly supplied directory. The runtime itself only loads local bundles.

The sidecar requests Core ML `.cpuAndNeuralEngine` compute units. That setting permits CPU and ANE and rules out the GPU; neither it nor FluidAudio's “ANE memory optimizer” log proves that a prediction executed on ANE. No Core AI execution trace was collected for this run.

## Model files and licenses

The two locked bundles total **13,720,676 bytes** (13.72 MB decimal). On this Mac their allocated directory size was 6,224 KiB + 7,940 KiB. The release executable was **18,649,824 bytes**; executable plus model file bytes total **32,370,500 bytes** (32.37 MB), below 35 MB before system frameworks and app overhead. This size is the standalone release executable and the two model bundles only; it is not the measured delta of a packaged `.app`.

The converted `pyannote_segmentation` artifact derives from `pyannote/segmentation-3.0` under MIT. `wespeaker_v2` derives from `pyannote/wespeaker-voxceleb-resnet34-LM` and is CC-BY-4.0. Preserve upstream attribution to pyannote, WeSpeaker, and Fluid Inference and identify these as modified Core ML conversions; see the upstream [NOTICE](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/main/NOTICE.md). This is the legacy online model pair; it is distinct from the larger Community-1 segmentation/embedding/PLDA/VBx artifacts.

## Reproduction of the 2026-12-04 run

The MKV supplied by the user was decoded to mono PCM16, 16 kHz. The 600–900 second excerpt was 300 seconds with SHA-256 `f6a2037731c8e5da662bdf6c61884aa6eb0b3efe6ee37a6f7e2300892693aa2e`; the full WAV was 3609.541938 seconds with SHA-256 `8cc98b4ad6aa8e07e228fadd89d1ddfbdace7dcfa7a32636c174ec33906efa10`. Both temporary WAVs and generated turn JSON are under `/tmp/sr-baseline-20261204/` and `/tmp/` on the measured host; source MKV and audio are not in Git.

| Input | FluidAudio debug wall | Turns / speakers | Peak RSS |
|---|---:|---:|---:|
| 300 s excerpt | 8.62 s | 58 / 3 | 360,693,760 B |
| Full 3609.54 s | 23.60 s | 714 / 3 | 1,325,629,440 B |

The reference Nemotron GPU runs on the same WAVs took 0.967 and 1.017 seconds with 104 turns on the excerpt, and 10.474 seconds with 1232 turns on the full WAV. These are timing/output comparisons only; the recordings have no ground-truth speaker annotation.

### Paired DER on labelled meetings

Both engines processed the same three full meeting WAVs from `experiments/corpus/local/veche-bench/data_simple/`, scored against `experiments/corpus/local/veche-prepared/simple/rttm/data_simple.rttm` with the repository scorer (`10 ms` step, `0.25 s` collar, overlap included):

| Meeting | Reference speakers | FluidAudio speakers | FluidAudio DER | Nemotron speakers | Nemotron DER |
|---|---:|---:|---:|---:|---:|
| `2-one-to-one` | 2 | 2 | 36.0% | 2 | 5.6% |
| `5-it-product` | 5 | 4 | 37.3% | 5 | 18.1% |
| `7-bi-platform` | 7 | 2 | 59.0% | 7 | 5.9% |
| Weighted by reference speech (965.36 s) | — | — | **49.38%** | — | **9.66%** |

FluidAudio's aggregate miss / false alarm / confusion was 56.32 / 0.29 / 420.11 seconds. Nemotron's was 34.30 / 0.01 / 58.92 seconds. This is a strong quality regression, especially on the seven-speaker meeting; keep Nemotron as the production choice.

The temporary per-meeting outputs were `/tmp/pyannote-simple-{2one,5it,7bi}.json` and `/tmp/nemotron-simple-{2one,5it,7bi}.json`. Convert them and score again with:

```sh
python3 experiments/diarization-fluid/rttm_from_json.py --out /tmp/pyannote-simple.rttm \
  --meeting 2-one-to-one=/tmp/pyannote-simple-2one.json \
  --meeting 5-it-product=/tmp/pyannote-simple-5it.json \
  --meeting 7-bi-platform=/tmp/pyannote-simple-7bi.json
python3 experiments/runners/der.py \
  --ref experiments/corpus/local/veche-prepared/simple/rttm/data_simple.rttm \
  --hyp /tmp/pyannote-simple.rttm --json /tmp/pyannote-simple-der.json
```

Use the analogous `nemotron-simple-*.json` paths to score the baseline.
