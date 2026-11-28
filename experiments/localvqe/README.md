# LocalVQE v1.3 local inference spike

This isolated experiment checks whether the pinned LocalVQE v1.3 Core ML model can run locally on macOS through FluidAudio, and whether it returns a denoised signal of the same length as the input.

`MODEL_LOCK.json` is the canonical pin. The production sidecar `runtime/enhance` (`sr-enhance`, same FluidAudio 0.18.4 and the same four pinned files) serves the daemon's `POST /v1/audio/enhance` and `/v1/enhance/streams`; the macOS app installs the bundle as the optional `local-vqe` component. This directory stays the minimal verification harness and is not on that path.

## Verified model

The model is the `localvqe-v1.3-4.8M-16ms.mlmodelc` bundle from [FluidInference/localvqe-coreml](https://huggingface.co/FluidInference/localvqe-coreml) at revision `4205430781c240397073d6f7bf676fb4c732fc12`. `MODEL_LOCK.json` pins every file by size and SHA-256; `Scripts/fetch-model.py` downloads exactly those files and refuses anything else. The spike does not read the app's model storage.

```sh
cd experiments/localvqe
python3 Scripts/fetch-model.py --destination /tmp/localvqe-model
swift run -c release localvqe-spike /path/to/mic-16k-mono.wav /tmp/localvqe-model/localvqe-v1.3-4.8M-16ms.mlmodelc
```

Input must be 16 kHz mono WAV. The spike prints sample rate, frame count, output peak and RMS, and processing time; it does not write audio.

## Scope and limits

- Only the silent-reference path is exercised: noise suppression and dereverberation. Echo cancellation needs a far-end recording and is **not tested**.
- There is no quality measurement (DNSMOS, PESQ, or listening test) and no comparison against the unprocessed recording.
- One model artifact, CPU only; Core ML / ANE placement, streaming chunking, concurrency, and memory behaviour are unmeasured.
- Output length equality and a finite, non-silent, bounded signal are checked, nothing more.

See [third-party notices](THIRD_PARTY_NOTICES.md) for code and model licensing notes.
