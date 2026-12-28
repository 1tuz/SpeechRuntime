# GigaAM-v4 companion integration

The worker pins [1tuz/wavo](https://github.com/1tuz/wavo/commit/f667c16b018447b7611055920b8d2c5771a69f25)
at `f667c16b018447b7611055920b8d2c5771a69f25`. It incorporates upstream Wavo 0.9.0 through
`e162760ed29417e9aa09c65479a3fe8c1941e94b` and preserves the fork's
`Model::align_words` in the library. Speech Runtime 5.9 does not expose `POST /v1/audio/align`.

The app's v4 weights use the fork's `gigaam_v4` format. Upstream Zapformer
weights share their GGUF architecture with older GigaAM files. The fork
identifies those imports as `gigaam_zapformer` so they cannot silently replace
either managed model. The packaged v4 converter and artifact remain unchanged.

GitHub Actions fetches the pinned commit into the sibling `../wavo` before
building. The build does not depend on an uncommitted local patch or a moving
branch name.

For a clean local checkout, prepare the sibling Wavo directory:

```sh
git init ../wavo
git -C ../wavo remote add origin https://github.com/1tuz/wavo.git
git -C ../wavo fetch --depth=1 origin f667c16b018447b7611055920b8d2c5771a69f25
git -C ../wavo checkout --detach FETCH_HEAD
test "$(git -C ../wavo rev-parse HEAD)" = f667c16b018447b7611055920b8d2c5771a69f25
```

`runtime/worker/Cargo.toml` uses that exact relative path with version `0.9.0`;
there is no unpublished Git revision or silent crates.io fallback.
The repository's `install.sh` and in-app updater still point at upstream released
DMGs. They do not install this unpublished local patch. Build this fork locally;
an upstream app replacement would remove its additional model support.

## Build and checks

Run these commands from `SpeechRuntime` on an Apple Silicon Mac with the project's
Xcode/macOS SDK requirements:

```sh
bash scripts/check-wavo-fork.sh
cargo test --manifest-path runtime/worker/Cargo.toml --locked
cargo check --manifest-path runtime/worker/Cargo.toml --locked --examples
swift test --package-path runtime/daemon
swift test --package-path runtime/macos-app
bash runtime/macos-app/scripts/build-app.sh
```

The application bundles `sr-worker`, `sr-model-prepare` and `sr-model-inspect`
from one Cargo dependency graph. No Python, PyTorch or model conversion runs in
the installed application. The fork-binding check uses Python only on the build
machine to inspect Cargo metadata.

## Import and model selection

1. Stop Speech Runtime and use the download control beside GigaAM-v4 RNN-T.
   The Q8 artifact comes from the pinned GitHub model release, with size and
   SHA-256 checked before native CPU validation and installation. Alternatively,
   import an RNN-T e2e GGUF created with the companion Wavo converter.
2. The app validates the model with `sr-model-inspect` and publishes it only
   after validation succeeds. An existing managed weight is not overwritten.
3. Choose CPU, Metal GPU or Apple Neural Engine for that model while the daemon
   is stopped. GigaAM's initial explicit choice is `gpu`; Parakeet retains its
   existing backend and defaults to `ane`. ANE preparation uses the same native
   helper. An unsupported backend fails; it does not become CPU or another model.
4. Select the model with its circle control. Only a successfully installed model
   can be selected. Deleting the selected model clears the preference; it never
   chooses another model automatically.

The receipt lives at `~/Library/Application Support/SpeechRuntime/gigaam-v4-receipt.json`.
It records the digest, size, mtime, architecture and source. Downloads are
checked against the pinned asset digest; local imports record their observed
hash. Validation does not establish inference accuracy or performance.

The importer and remover require a stopped daemon in this patch. They do not
change files under an active session. Removal deletes only the managed GGUF and
receipt, not the shared Hugging Face cache or other model caches.

## Request semantics

The config has an optional `defaultModel`. Existing configs that declare
`parakeet-ultra` but omit the field keep Parakeet as the default. Explicit `null`
means no selected model. Additional models, per-model settings, TTS and
diarization sections survive app configuration updates.

`POST /v1/models/select` with `{"model":"gigaam-v4-rnnt"}` loads that exact
configured artifact/backend first, then atomically saves the preference.
`GET /health` and `GET /v1/models` expose `default_model`.

Clients that want to follow the runtime preference send `model=runtime-default`
for one-shot transcription, or `{"model":"runtime-default"}` when opening a
stream. The alias resolves once at request/session creation. An already open
session retains its resolved model. Clients sending an exact ID, including
`parakeet-ultra`, keep that exact model. A missing default produces an error.

GigaAM-v4's native inference is full-context. Existing runtime streams still use
VAD and endpointing to submit finished utterances; they do not produce interim
RNN-T hypotheses. Inputs over the model/backend's supported window use Wavo's
bounded long-audio path. The capability listing reports `interim_results=false`,
`native_streaming=false` and `word_timestamps=false` for GigaAM-v4. Token emission
offsets, if present, must not be advertised as forced word alignment.

Backend strings are checked before cached-load reuse. Supported values are
`cpu`, `gpu` (`metal` alias), `ane`, and an explicitly requested `auto` for legacy
API/config clients. A changed path or backend requires a completed unload.
Unknown values fail rather than selecting Auto. The reserved model ID
`gigaam-v4-rnnt` rejects a loaded architecture other than `gigaam_v4`.

The existing optional Nemotron diarization CLI, its pins and its post-transcription
API are unchanged. Parakeet Ultra keeps its existing model revision and downloader.
Verify the Parakeet transcription suite on the target Mac before release.

## December 2026 sync checks

On Apple Silicon, 60 worker and example tests passed with `cargo test --locked
--all-targets --manifest-path runtime/worker/Cargo.toml`. In the sibling checkout,
`cargo test --locked --no-default-features --features hub --lib` passed 129 tests.
With the original reference WAVs in `3rd/samples`, run the legacy regression suite
from that checkout using the installed Q8 file.

```sh
export WAVO_GIGAAM_V4_GGUF="$HOME/Library/Application Support/SpeechRuntime/Models/gigaam-v4-rnnt-e2e-q8.gguf"
cargo test --locked --no-default-features --test gigaam4 -- --ignored --test-threads=1
```

CPU and Metal passed the original text, token and timing checks. Applying the upstream
mid-phrase blank penalty to the legacy model moved a punctuation token by 120 ms
on the Russian sample, beyond the 40 ms tolerance. The legacy path keeps that penalty
at zero. This check does not measure recognition quality on IT speech.

## Validation boundary

This patch contains automated checks for explicit backend parsing, v4/v3 identity,
cached backend mismatch, default resolution, selected-model status, and preservation
of optional config. The main Wavo patch owns numerical validation and CPU/Metal/ANE
tests. Native Swift compilation, app packaging, a real converted model import,
ASR parity, ANE execution and latency/memory measurements require the target Mac
and actual converted weights. A successful configuration or import is not such a
measurement.

## Exploratory quality check (2026-11-29)

On 150 Veche-bench `data_simple` utterances from five meetings (660.23 s),
Q8 and F16 produced 95 and 98 word errors respectively over 1,554 reference
words (WER 6.11% and 6.31%). The source texts are unverified scenarios and
the sample was not random; this does not establish a quality ranking. Both
were loaded and transcribed using the installed v0.4.12 CPU worker. Metal and
ANE remain unverified.

## WGPU compatibility

Keep WGPU 30.0.2 with this fork. With 31.0.1 and the optional submission
index handled, the GigaAM v4 Q8 regression above passed on CPU but failed
on Metal at `CommandEncoder::finish` with `missing byte ranges: 24..28`
for immediate data. Both tests passed again with 30.0.2 on the same Mac.
