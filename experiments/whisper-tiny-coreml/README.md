# Whisper Tiny multilingual on Core ML

Read-only model evaluation on the Apple M4 Mac mini. This experiment uses the
multilingual `openai_whisper-tiny` artifact; it does not fetch or run `tiny.en`.
It uses upstream WhisperKit as a temporary runner and does not change the
Speech Runtime implementation.

## Pins

- WhisperKit / Argmax OSS Swift: `9f99b5cb6a907730543823ad271b82532782a899`
- Core ML model: `argmaxinc/whisperkit-coreml`, revision
  `0f63a7800b00dd0226abd051b906c246e1907482`, directory `openai_whisper-tiny`
- Multilingual tokenizer: `openai/whisper-tiny`, revision
  `169d4a4341b33bc18d8881c4b69c2e104e1cc0af`
- Core ML Tools used for the partial compute plan: `9.0`

The model and tokenizer revisions are immutable Hugging Face commits. The
official WhisperKit source maps `tiny` to multilingual `openai/whisper-tiny`,
and the upstream model repository contains separate `openai_whisper-tiny` and
`openai_whisper-tiny.en` directories.

## Reproduce

The commands keep source checkout, weights, raw JSON reports, and transcripts
under `/private/tmp`. The runner creates temporary hypotheses and per-utterance
JSON there; do not copy those raw files into the repository.

```sh
git clone https://github.com/argmaxinc/argmax-oss-swift.git /private/tmp/whisperkit-oss
git -C /private/tmp/whisperkit-oss checkout 9f99b5cb6a907730543823ad271b82532782a899
cd /private/tmp/whisperkit-oss
swift build -c release --product argmax-cli
cd /Users/antony/Documents/projects/Speech-Runtime
python3 experiments/whisper-tiny-coreml/fetch.py /private/tmp/whisper-tiny-coreml
python3 experiments/whisper-tiny-coreml/run.py --split dev
python3 experiments/asr_eval/cli.py score \
  --dataset experiments/corpus/local/veche-prepared/simple --split dev \
  --hypotheses /private/tmp/whisper-tiny-coreml/output/hypotheses.tsv \
  --terms experiments/asr_eval/terms.json \
  --json /private/tmp/whisper-tiny-coreml/dev-score.json
```

Omitting the language option runs Whisper's automatic language identification:

```sh
python3 experiments/whisper-tiny-coreml/run.py --split dev --language '' \
  --out /private/tmp/whisper-tiny-coreml/output-auto
```

The recorded dev test used repeated `--audio-path` arguments in one CLI
process, forced `--language ru`, `--without-timestamps`, one worker, and the
CLI's default CPU+Neural Engine compute-unit request. It scored hypotheses with
the existing `asr_eval` CLI (`norm-v2`, `terms-v1`). RTF is the sum of
WhisperKit JSON `timings.fullPipeline` divided by `inputAudioSeconds`.
Process wall time and maximum RSS come from macOS `/usr/bin/time -l`.

The full MKV run used the local 60-minute file at
`~/Downloads/Метрики Kubernetes — Deckhouse Observability — Владимир Гурьянов [gneXsBpJGFQ].mkv`.
WhisperKit CLI does not list MKV as a supported input, so it was converted to
mono 16 kHz PCM WAV with:

```sh
ffmpeg -y -v error -i "$HOME/Downloads/Метрики Kubernetes — Deckhouse Observability — Владимир Гурьянов [gneXsBpJGFQ].mkv" \
  -map 0:a:0 -vn -ac 1 -ar 16000 -c:a pcm_s16le \
  /private/tmp/whisper-tiny-coreml/mkv-16k-mono.wav
/usr/bin/time -l -o /private/tmp/whisper-tiny-coreml/mkv-resource.txt \
  /private/tmp/whisperkit-oss/.build/release/argmax-cli transcribe \
  --model-path /private/tmp/whisper-tiny-coreml/model \
  --download-tokenizer-path /private/tmp/whisper-tiny-coreml/tokenizer \
  --language ru --report --report-path /private/tmp/whisper-tiny-coreml/mkv-report \
  --without-timestamps --concurrent-worker-count 1 \
  --audio-path /private/tmp/whisper-tiny-coreml/mkv-16k-mono.wav
```

## Results

See [results.json](results.json) for the aggregate measurements. On Veche dev,
Whisper Tiny was run as one long-lived process over 321 separate utterances:

| Decode language | WER | CER | Pipeline RTF | Process wall | Peak RSS |
|---|---:|---:|---:|---:|---:|
| Forced `ru` | 53.60% | 22.10% | 0.0223 | 25.84 s | 189.9 MiB |
| Automatic | 95.16% | 66.72% | 0.0467 | 53.28 s | 194.3 MiB |

Automatic language identification selected ten language codes across the
Russian clips and often decoded Russian as English. Forced `ru` is therefore
the relevant run for this Russian-only test. Even then, Tiny was far behind
existing systems scored on the same 321 utterances / 2,851 reference words:

| Existing system | WER | CER |
|---|---:|---:|
| Parakeet Ultra | 11.36% | 4.33% |
| GigaAM v3 | 11.47% | 4.52% |
| wavo Parakeet Ultra ANE | 10.87% | 3.80% |
| Parakeet Ultra without language hint | 10.42% | 3.64% |

On the full 60-minute MKV, forced `ru` took 51.42 s wall time, with pipeline
RTF 0.0141 and peak RSS 849.1 MiB. No verified reference is available for
that recording, so its WER is unknown.

The local prepared Veche corpus contains only the three dev meetings (321
utterances); the six test meetings are absent, so no Veche test score was
produced. Its scenario-derived references have not been checked by listening,
and are suitable only for development comparison. The one-hour MKV has no
verified reference here, so its WER is unknown.

## Compute placement limit

The CLI requested CPU+Neural Engine. A Core ML Tools 9.0 compute-plan query
found preferred Neural Engine placement for some encoder and decoder
operations, but many operations were unspecified. The Hugging Face
MelSpectrogram directory has `model.mil` but no `model.mlmodel`; the downloaded
`.mlmodelc` directories also lack `Manifest.json`, so the plan query could not
cover that component. No Instruments trace was collected. These measurements
do not establish that the full transcription executed on ANE.

To repeat the partial plan query, create a Python 3.12 environment, install
`coremltools==9.0` and `numpy==2.5.5`, then run:

```sh
python experiments/whisper-tiny-coreml/compute_plan.py \
  /private/tmp/whisper-tiny-coreml/model
```

The input video audio, converted WAV, raw transcription logs/JSON, downloaded
models, and temporary runner checkout were removed after aggregating results.
