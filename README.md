<div align="center">

<img src="Attach/hero.svg" alt="Speech Runtime — local speech models shared by your apps" width="100%">

**One local speech service. One model installation. Every app can use it.**

[Русская версия](README.ru.md) · [Install](#install) · [Runtime API](runtime/README.md) · [macOS guide](runtime/macos-app/README.md)

</div>

Speech Runtime runs speech models locally on macOS and makes them available to independent apps through a private API. Choose the model and operation in the client; the runtime manages model loading and isolated streaming sessions.

## What you can do

- Share one locally loaded speech model across independent client applications.
- Transcribe audio in batches or send audio incrementally to independent streaming sessions.
- Use the native macOS app or the bundled `sr` command-line client.
- Keep audio processing on the Mac. The installer and model manager use the network to download app and model files; audio requests are handled locally.
- Normalize transcripts with a personal dictionary.
- Transcribe audio files from Finder and compare installed models in Settings.

Clients choose the model and operation explicitly. Unknown model names return an error instead of silently switching models. The runtime does not capture audio, choose a model based on speech content, or manage an application's transcript workflow.

## App tour

### Menu bar

Start the service and choose a model from the menu bar.

<p align="center"><img src="Attach/menu-status.png" alt="Speech Runtime menu bar controls" width="340"></p>

### Model settings

Manage installed recognition models and model retention.

<p align="center"><img src="Attach/model-settings.png" alt="Recognition model settings" width="760"></p>

### Live dictation and setup

Choose the audio source in the dictation window. The setup wizard explains microphone and system-audio permissions.

<p align="center"><img src="Attach/live-dictation.png" alt="Live dictation window" width="700"></p>
<p align="center"><img src="Attach/setup-permissions.png" alt="Audio permissions in setup" width="570"></p>

Screenshots show earlier application versions; available models and labels may differ.

## Models and limits

The app's primary model is GigaAM v4 E2E RNN-T Q8 (`gigaam-v4-rnnt`); NVIDIA Parakeet Ultra Q8_0 and tinyasr EN/RU/UK INT4 are also available. Downloads are pinned by revision, size, and SHA-256. The daemon can also be configured with additional models supported by its worker, depending on the model files and compute backend.

For tinyasr, automatic language detection is limited to Russian and English; explicit requests for other languages are rejected. The model weights still contain Ukrainian, but it is excluded from decoding. Existing tinyasr installations update their helper from the matching app release without downloading the model again.

Version 5.9 adds per-replacement undo, JSON segment export and an optional
microphone preview using additional local batch requests. Finder supports
track selection, interval labels and recovery after output failures.
Model comparison shows both original and normalized results.
Run `sr doctor --model gigaam-v4-rnnt --require streaming_sessions` to check a client setup.

Streaming sessions return finalized utterances; interim hypotheses are not currently available. Some models provide token timestamps, which are not guaranteed to be word boundaries. GigaAM-v4 RNN-T does not expose word timestamps through this runtime.

Optional TTS and Nemotron diarization integrations need separately installed components and configuration. Smart Turn end-of-turn detection is available as an explicit `POST /v1/audio/turn` operation. WeSpeaker and LS-EEND inference are not implemented. Microphone voice processing uses an optional native macOS facility. Existing LocalVQE assets are not removed automatically.

## Install

Requires an Apple Silicon Mac running macOS 15 or later. The installer downloads the latest release DMG, verifies its SHA-256 checksum, and copies the app to `~/Applications` without administrator access.

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/1tuz/Speech-Runtime/main/install.sh)
open "$HOME/Applications/Speech Runtime.app"
```

On first setup, turn on the service to install and prepare the default GigaAM model. Model preparation and the first Neural Engine compilation can take time; the app reports progress and errors.

## Use

The `sr` client is inside the app bundle. Add it to `PATH` if you want to use it from a terminal:

```bash
export PATH="$HOME/Applications/Speech Runtime.app/Contents/MacOS:$PATH"
sr health
sr models
sr transcribe recording.m4a --model gigaam-v4-rnnt --priority batch
sr features
```

`sr transcribe` uses the decoder bundled with the app for audio and video files, including MKV with supported audio codecs. Standalone development builds use macOS audio decoding. It reads WAV, MP3 and M4A,
and processes long recordings in consecutive 30-second segments. It prints the
transcript and timing to the terminal; the runtime must already be running.

Other applications can use the local API at `http://127.0.0.1:8477`. `GET /health` is unauthenticated; other routes require the bearer token stored at `~/Library/Application Support/SpeechRuntime/token`. The API supports model listing and loading, batch transcription, and stream creation, audio submission, event polling, ending, and cancellation.

```bash
curl http://127.0.0.1:8477/health
```

See the [runtime guide](runtime/README.md) for authenticated request examples and configuration.

## More

- [Runtime API, configuration, and implemented integrations](runtime/README.md)
- [macOS app installation, operation, and packaging](runtime/macos-app/README.md)
- [Diarization API](runtime/docs/diarization-api.md)
- [Product requirements and roadmap](docs/vision.md) — planning context
- [Model evaluation notes](experiments/pilot/README.md) — experimental results and limitations
