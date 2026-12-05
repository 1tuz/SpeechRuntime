# New FluidAudio diarizers on Mac mini M4

This experiment tests two **previously unmeasured** diarization pipelines on the same three Russian Veche-bench meetings as the installed Nemotron baseline. It does not change Speech Runtime, tinyASR, or the previously rejected legacy Pyannote+WeSpeaker pipeline. The audio and segment-level hypotheses stay local; `results/` contains only scores and timing/resource summaries.

## Fixed inputs and versions

- Mac mini M4, 16 GB, macOS 27.2; FluidAudio tag `v0.18.5`, commit `84f3724aa6fd7b53cb90360270acdf0276665fb4`.
- LS-EEND `.dihard3`, 500 ms step, default thresholds. The downloaded CoreML bundle was 44,705,957 bytes. Its `weight.bin` SHA-256 was `76ce7934e2cd91a0effb70dfa90fb24edb66bc9a764b290ee2065b896721b3cb`. The upstream model repository was at `28ce1b1f8ef186729df63b3886fbaae7bc10c4a1` when checked.
- Community-1 offline segmentation + embedding + PLDA/VBx, default clustering and overlap output. The downloaded model directory was 21,787,007 bytes. The upstream CoreML repository was at `7eab74f3463c736418d0eb10296261ae581146c9` when checked. See the [conversion notice](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/main/NOTICE.md) for attribution and weight-license details.
- `2-one-to-one`, `5-it-product`, `7-bi-platform` from `experiments/corpus/local/veche-bench/data_simple/`; reference `experiments/corpus/local/veche-prepared/simple/rttm/data_simple.rttm`. The reference comes from meeting scripts/CSV, not an independently audited listening transcription. The same project scorer, `experiments/runners/der.py`, uses 10 ms frames and a 0.25 s collar; it does not suppress overlapping predictions. It is an approximate scorer: greedy speaker mapping and its per-frame bookkeeping can undercount false alarms for extra simultaneously predicted speakers. These numbers must not be presented as standard pyannote/dscore DER without an independent rescore.
- Installed Wavo 0.6.0 Nemotron 3 GGUF Q8_0/F32 reference: weighted DER 9.66%, process RTF 0.00319, peak RSS 203.8 MB on this same machine and corpus. It is not an FP32-only baseline.

## Measured results

All three files were run as separate warmed processes. RTF uses the sum of `/usr/bin/time -lp` `real` divided by 1,297.938 s of audio. RSS is that tool's maximum resident set size, not the total system/ANE memory footprint. DER is weighted by reference speech, not the arithmetic mean of meeting DER.

| Pipeline and compute units | DER overall | DER 2 / 5 / 7 speakers | Process RTF | Peak RSS |
|---|---:|---:|---:|---:|
| Wavo Nemotron, installed baseline | 9.66% | 5.61 / 18.05 / 5.88% | 0.00319 | 203.8 MB |
| LS-EEND, CPU only | 16.32% | 6.46 / 4.86 / 24.82% | 0.00449 | 150.3 MB |
| LS-EEND, CPU and ANE allowed | 16.32% | 6.46 / 4.86 / 24.82% | 0.00445 | 159.2 MB |
| Community-1 offline, CPU only | 25.39% | 3.68 / 36.00 / 24.23% | 0.01791 | 566.5 MB |
| Community-1 offline, CPU and ANE allowed | 25.39% | 3.68 / 36.00 / 24.23% | 0.00522 | 605.5 MB |

LS-EEND found 2 / 5 / 8 speakers on the respective meetings (reference: 2 / 5 / 7). It beat Nemotron on the five-speaker meeting under the shared scorer but regressed badly on the seven-speaker meeting. Community-1 found 2 / 3 / 5 speakers, merging speakers on both larger meetings. Neither gives a reason to replace the installed Nemotron on this corpus. Community-1's ANE-allowed configuration is 3.43 times faster than CPU-only but still slower and less accurate under the shared scorer than Nemotron, with about three times its peak RSS.

With `.cpuAndNeuralEngine`, `MLComputePlan` preferred CPU for all 548 costed LS-EEND operations. For Community-1 it preferred Neural Engine for 115 embedding operations with 0.999 of that submodel's estimated cost; segmentation (58 costed operations) and PLDA (18) preferred CPU. This is a placement estimate, **not an Instruments hardware trace**. The unchanged LS-EEND timing is consistent with CPU placement; the Community-1 speedup does not prove the full pipeline ran on ANE.

The first LS-EEND CPU run took 13.52 s including model download. The first Community-1 run took 30.13 s including model download. These are not cold-load benchmarks and are excluded from warm RTF.

## Reproduce

Use the pinned FluidAudio source, not a moving `main` branch. Its `fluidaudiocli` requires the default package traits; building with `--traits Diarizer` alone fails because unrelated CLI TTS commands still reference TTS types in this tag. The small patch below only exposes compute-unit choice for the LS-EEND CLI; Community-1 already exposes `--compute-units`.

```sh
git clone --depth 1 --branch v0.18.5 https://github.com/FluidInference/FluidAudio.git /tmp/sr-fluid-full
python3 experiments/diarization-lseend/enable_compute_choice.py /tmp/sr-fluid-full
swift build --package-path /tmp/sr-fluid-full -c release --product fluidaudiocli

for pipeline in lseend community1; do
  for compute in cpu ane; do
    python3 experiments/diarization-lseend/run_three.py \
      --binary /tmp/sr-fluid-full/.build/release/fluidaudiocli \
      --corpus experiments/corpus/local/veche-bench/data_simple \
      --pipeline "$pipeline" --compute "$compute" \
      --out-dir "/tmp/sr-${pipeline}-${compute}"
  done
done

python3 experiments/diarization-lseend/json_to_rttm.py \
  --meeting 2-one-to-one=/tmp/sr-lseend-ane/2-one-to-one.json \
  --meeting 5-it-product=/tmp/sr-lseend-ane/5-it-product.json \
  --meeting 7-bi-platform=/tmp/sr-lseend-ane/7-bi-platform.json \
  --out /tmp/sr-lseend-ane/all.rttm
python3 experiments/runners/der.py \
  --ref experiments/corpus/local/veche-prepared/simple/rttm/data_simple.rttm \
  --hyp /tmp/sr-lseend-ane/all.rttm --json /tmp/sr-lseend-ane/der.json
```

Repeat the last two commands with the three other output directories. FluidAudio's model loader uses Hugging Face's current branch; verify the downloaded model hashes/revisions before treating future runs as exact replication. The `results/` JSON files preserve the four measured scorer outputs and per-file inference time, process wall time, RSS, and discovered speaker count without retaining speech or embedding vectors.

After the run, the temporary Swift build, model downloads, audio-derived JSON/RTTM, and Python environments were removed at the user's request. An independent overlap-correct DER rescore therefore requires regenerating the segment hypotheses with the commands above; the aggregate JSON alone is insufficient.

**Decision:** keep installed Nemotron for diarization. Further work on LS-EEND is justified only for a scenario dominated by meetings with about five participants or a lower process-RSS target; it would need more manually checked Russian meetings, an independent overlap-correct scorer, and streaming latency/identity testing. The five-speaker reference meeting here has no overlap. Community-1 does not merit integration under the current quality/speed/memory tradeoff.
