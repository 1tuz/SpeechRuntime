# Smart Turn v3.2 local inference spike

This isolated experiment checks whether the pinned Smart Turn v3.2 CPU ONNX model can be run locally from Rust on macOS, and whether Rust preprocessing matches the pinned Pipecat Whisper-style feature extractor. It is not part of the endpointing path: since release 0.4.11 the daemon serves the same pinned model as the explicit endpoint `POST /v1/audio/turn` (worker module `runtime/worker/src/turn.rs`, a port of this extractor), and this directory keeps the reference extractor and its golden fixture.

## Verified model

The model is the official `pipecat-ai/smart-turn-v3.2-cpu.onnx` artifact from [Hugging Face](https://huggingface.co/pipecat-ai/smart-turn-v3/blob/main/smart-turn-v3.2-cpu.onnx). The experiment uses the existing local copy and refuses a different file by SHA-256:

```text
2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f
```

Expected default path on macOS:

```text
~/Library/Application Support/SpeechRuntime/OptionalModels/smart-turn-smart-turn-v3.2-cpu.onnx
```

The spike does not download or copy the model. Override the path with `--model` or `SMART_TURN_MODEL` (the latter is used by the integration test).

## Run

Requirements: macOS, Rust/Cargo, and network access the first time Cargo resolves the locked crates and the `ort` crate's default prebuilt ONNX Runtime binaries. Python is not needed to build or run inference. Cargo dependencies are version-locked in `Cargo.lock`.

```sh
cd experiments/smart_turn
cargo test --locked
SMART_TURN_MODEL="$HOME/Library/Application Support/SpeechRuntime/OptionalModels/smart-turn-smart-turn-v3.2-cpu.onnx" cargo test --locked --test inference
cargo run --locked -- --input silence
cargo run --locked -- --input tone
```

The first test command checks preprocessing and skips model-dependent tests if the model is not at the default path or `SMART_TURN_MODEL` is not set. The second command requires the model. CLI inputs are deterministic synthetic silence and a two-tone signal; they are smoke inputs, not speech-quality tests. JSON output includes probability, the fixed 0.5 threshold, SHA, and per-call inference duration. Measured on Apple Silicon with the debug build: silence 96.3 ms / probability 0.9868; two-tone 137.6 ms / probability 0.9463. These are single-run observations, not latency benchmarks or endpointing results.

The inference path uses ONNX Runtime's default execution provider (CPU in this run); Core ML / ANE is not configured or measured. The binary runs without Python. Python is only used to regenerate the upstream golden fixture.

## Preprocessing reference

The vendored reference implementation and fixture source are pinned to Pipecat commit `fed424ba855a51047036366603219edb461937e8`. The copied source is `reference/pipecat_whisper_features.py`; its SHA-256 is `139b047d10dee42ad5b4894489012e515a882d8f5e2bffe8ad27b30728fc9968`. Rust output is checked against upstream output for a deterministic 8-second 16 kHz two-tone signal at four feature positions with an absolute tolerance of `2e-4`. Additional tests cover silence normalization and short/long audio padding and truncation.

Optional regeneration, using Python only as a reference tool:

```sh
cd experiments/smart_turn
python3 -m venv .venv
.venv/bin/pip install -r reference/requirements.txt
.venv/bin/python reference/generate_golden.py
cargo test --locked --test preprocess
```

Inputs to the Rust preprocessor must already be mono, 16 kHz `f32` samples. This spike does not decode audio or resample it. It left-pads clips shorter than 8 seconds, retains the most recent 8 seconds of longer clips, and emits `[1, 80, 800]` features.

## Scope and limits

- This proves local model loading and inference on one Mac with one model artifact; it does not validate Smart Turn accuracy on speech.
- The only end-to-end probes are synthetic silence and a synthetic tone. Their probabilities are not quality evidence.
- The experiment does not modify the production service, VAD, endpointing thresholds, API, or model lifecycle.
- There is no streaming inference, Core ML provider, concurrency test, load/unload test, crash recovery test, or power/thermal measurement.
- Production endpointing integration would need to preserve the existing client-selected operation/model contracts and be evaluated separately against labeled turn-completion examples, with p50/p95 latency and interaction with existing VAD silence handling.

See [third-party notices](THIRD_PARTY_NOTICES.md) for code and model licensing notes.
