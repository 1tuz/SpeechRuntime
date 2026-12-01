# Speech Runtime

[Русская версия](README.ru.md)

Speech Runtime is a local speech inference service for macOS. It lets independent
applications use the same speech runtime and installed model through a private
loopback API. Clients choose the model and operation; the runtime handles model
loading, worker supervision, and separate streaming sessions.

## What it does

- Runs a Swift daemon and a supervised Rust inference worker.
- Provides batch transcription and independent audio streaming sessions over a
  bearer-token-protected API bound to `127.0.0.1:8477`.
- Reuses loaded ASR models across requests and clients. An idle model is unloaded
  after the configured idle period.
- Includes a native macOS menu app for service control, model setup, and status,
  plus the `sr` command-line client.
- Performs inference locally. Internet access is used by the installer and when
  downloading model files; model downloads are not part of audio requests.

## Current support

The app's primary model is GigaAM v3 e2e RNNT Q8_0 (`gigaam`), restored from
the original model catalog. NVIDIA Parakeet Ultra Q8_0 remains available.
Downloads are pinned by revision, size and SHA-256. The daemon can also be
configured with additional models supported by its worker. Model support depends
on the model artifact and selected compute backend.

Streaming sessions accept audio incrementally and return finalized utterances.
Interim hypotheses are not currently available. Some models return token start
times; these are not guaranteed word boundaries. GigaAM-v4 RNN-T does not expose
word timestamps through this runtime.

Optional TTS and Nemotron diarization integrations require separately installed
components and configuration. Three further optional operations are explicit
endpoints backed by separately installed, pinned assets: Smart Turn end-of-turn
detection (`POST /v1/audio/turn`), forced word alignment of a transcript the
client already has (`POST /v1/audio/align`, GigaAM Multilingual CTC) and speech
enhancement with LocalVQE (`POST /v1/audio/enhance` and `/v1/enhance/streams`).
None of them runs on the transcription or streaming path; a client calls them by
name and `GET /v1/audio/features` reports what is installed. WeSpeaker and LS-EEND
inference are not implemented; downloading related optional assets does not
enable those features. Boundary accuracy of the aligner and the audio quality of
the enhancer have not been measured on our own recordings yet.

## Install

Requirements: an Apple Silicon Mac running macOS 15 or later. The installer
downloads the latest release DMG, verifies its SHA-256 checksum, and
copies the app to `~/Applications` without administrator access.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/1tuz/Speech-Runtime/main/install.sh)
open "$HOME/Applications/Speech Runtime.app"
```

On first setup, turn on the service to install and prepare the default GigaAM
model. Model preparation and the first Neural Engine compilation can take time.
The app reports progress and errors. See the [macOS app guide](runtime/macos-app/README.md)
for updates, optional models, and build requirements.

## Use

The `sr` client is inside the app bundle. Add it to `PATH` if desired:

```bash
export PATH="$HOME/Applications/Speech Runtime.app/Contents/MacOS:$PATH"
sr health
sr models
sr transcribe recording.wav --model gigaam --priority batch
sr features
sr align recording.wav --text "the transcript you already have"
sr enhance recording.wav --out recording.enhanced.wav
```

Other applications can use the local HTTP API at `http://127.0.0.1:8477`.
`GET /health` is unauthenticated; other routes require the bearer token stored at
`~/Library/Application Support/SpeechRuntime/token`. The API supports model
listing and loading, batch transcription, and stream creation, audio submission,
event polling, ending, and cancellation. See the [runtime guide](runtime/README.md)
for request details and examples.

Clients own their session IDs and audio capture. The runtime does not capture a
microphone, select a model based on audio content, or manage an application's
transcript workflow. Unknown model names return an error; the runtime does not
silently switch models.

## Documentation

- [Runtime API, configuration, and implemented integrations](runtime/README.md)
- [macOS app installation, operation, and packaging](runtime/macos-app/README.md)
- [Diarization API](runtime/docs/diarization-api.md)
- [Product requirements and roadmap](docs/vision.md) (planning context)
- [Model evaluation notes](experiments/pilot/README.md) (experimental results and limitations)
