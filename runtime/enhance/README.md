# sr-enhance — speech-enhancement sidecar

`sr-enhance` is a line-protocol sidecar executable that runs the pinned
**LocalVQE v1.3 (4.8M params, 16 ms chunk) Core ML** model through
[FluidAudio 0.18.4](https://github.com/FluidInference/FluidAudio): acoustic
echo cancellation, noise suppression and dereverberation for 16 kHz mono
speech on CPU (`cpuOnly`). It is an experimental sidecar for the Speech
Runtime project, not the runtime itself.

## Package layout

- `SREnhanceCore` (library) — pure protocol and pinning logic, no model
  dependencies: the pinned bundle manifest + SHA-256 verifier
  (`LocalVqeBundle`), the JSON line protocol (`Wire`), and base64 float32
  PCM conversion (`PcmCodec`).
- `SREnhance` (executable `sr-enhance`) — stdin/stdout service wiring
  FluidAudio's `LocalVqeManager`/`LocalVqeStream` to the protocol.
- `SREnhanceCoreTests` — fast unit tests; no model download needed.

## Pinned model

`LocalVqeBundle` pins repository `FluidInference/localvqe-coreml` at revision
`4205430781c240397073d6f7bf676fb4c732fc12`, bundle directory
`localvqe-v1.3-4.8M-16ms.mlmodelc` (4 files, 19 597 477 bytes, Apache-2.0).
`load` refuses any bundle whose size or SHA-256 does not match the pin, that
contains extra entries, or that contains symlinks. The same pin is checked in
`experiments/localvqe/MODEL_LOCK.json` and guarded by a unit test.

Fetch the verified bundle with the spike's fetcher (it validates every pin
against Hub metadata before downloading):

```
python3 -I experiments/localvqe/Scripts/fetch-model.py --destination <model-root>
```

## Protocol

One JSON object per line on stdin; one JSON object per line on the protocol
channel (stdout). The process redirects fd 1 to stderr after `dup()`-ing the
original stdout, so library output can never corrupt the protocol; anything
non-protocol goes to stderr. Replies: `{"id":N,"ok":{…}}` or
`{"id":N,"error":"…"}`, `id` is `null` when the request carried none.

Operations:

| Op | Fields | Reply payload |
|---|---|---|
| `ping` | — | `pong`, `loaded`, `streams`, `engine` |
| `load` | `path` (absolute, `.mlmodelc`) | `loaded`, `reused`, `engine`, `load_ms` |
| `enhance` | `pcm`, `reference?` (base64 f32le) | `samples`, `inference_ms`, `audio_ms` |
| `stream_open` | `stream` (1–128 chars `[A-Za-z0-9_-]`) | `stream` |
| `stream_audio` | `stream`, `pcm`, `reference?` | `stream`, `samples` (may be empty), `inference_ms` |
| `stream_flush` | `stream` | `stream`, `samples` (tail) |
| `stream_close` | `stream` | `stream`, `closed` |
| `unload` | — | `loaded` |
| `stats` | — | `loaded`, `streams`, `engine` |

Limits: one-shot `enhance` accepts up to 600 000 ms (9 600 000 samples) of
audio per request; a `stream_audio` push accepts up to 60 000 ms; at most 64
streams may be open. An absent `reference` is treated as silence
(noise suppression + dereverberation only). A stream whose inference fails
or is cancelled is removed and cannot be reused.

## Build and run

```
cd runtime/enhance
swift build -c debug
$(swift build -c debug --show-bin-path)/sr-enhance
```

No command-line arguments: any argument exits with status 64.

Third-party attributions: see `THIRD_PARTY_NOTICES.md`.
