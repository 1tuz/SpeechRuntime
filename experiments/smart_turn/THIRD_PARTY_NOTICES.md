# Third-party notices

This experiment combines the following separately licensed components. Verify the referenced repository metadata before redistributing binaries or model files.

| Component | Pinned artifact/version | License / source |
|---|---|---|
| Smart Turn model | `pipecat-ai/smart-turn-v3.2-cpu.onnx`, SHA-256 `2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f` | BSD-2-Clause, [model repository](https://huggingface.co/pipecat-ai/smart-turn-v3) |
| Pipecat Whisper-style feature reference | Commit `fed424ba855a51047036366603219edb461937e8`, file SHA-256 `139b047d10dee42ad5b4894489012e515a882d8f5e2bffe8ad27b30728fc9968` | Daily BSD-2-Clause; the file identifies portions derived from Hugging Face Transformers `audio_utils` under Apache-2.0. [Pinned source](https://github.com/pipecat-ai/pipecat/blob/fed424ba855a51047036366603219edb461937e8/src/pipecat/audio/turn/smart_turn/_whisper_features.py) |
| `ort` | `2.0.0-rc.15` | MIT OR Apache-2.0, [crate](https://crates.io/crates/ort/2.0.0-rc.15) |
| `rustfft` | `6.4.1` | MIT OR Apache-2.0, [crate](https://crates.io/crates/rustfft/6.4.1) |
| `serde_json` | `1.0.145` | MIT OR Apache-2.0, [crate](https://crates.io/crates/serde_json/1.0.145) |
| `sha2` | `0.10.9` | MIT OR Apache-2.0, [crate](https://crates.io/crates/sha2/0.10.9) |
| Golden-fixture generator | NumPy `2.3.5` | BSD-3-Clause, [NumPy license](https://github.com/numpy/numpy/blob/v2.3.5/LICENSE.txt) |

The Rust dependency graph is pinned in `Cargo.lock`. The Python environment is only needed to regenerate the reference fixture and is pinned separately in `reference/requirements.txt`. The ONNX Runtime binaries supplied by the `ort` crate's build/download feature have their own upstream license and notices; review the exact resolved package and binary distribution before redistributing them. This experiment does not bundle the model or runtime binaries into the repository.
