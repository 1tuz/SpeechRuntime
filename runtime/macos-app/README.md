# Speech Runtime: native macOS menu application

Patch basis: `1tuz/Speech-Runtime` at `7c689817cdb79ea48821bf32f9acbd3a55031f8b`.
This is an **additive UI/packaging layer**, not another ASR research iteration.
The existing Swift daemon, Rust worker, endpoints and inference implementation remain in use.

## Included

- Native SwiftUI panel hosted by AppKit's status item/popover. No Dock icon, WebView or JavaScript.
- A large **Turn on / Turn off** button, explicit progress and error states.
- Native Liquid Glass for the main control on **macOS 26+**, with system material on macOS 15.
- System light/dark appearance, Reduce Transparency/Reduce Motion, English and Russian strings.
- CPU and summed RSS for UI + daemon + worker; separate process-reported current ANE memory.
- Active **sessions**, not an invented count of unique applications; interactive queue and model state.
- Two-second resource updates while visible; ten-second state checks while hidden. No continuous animation.
- User-session `launchd` service independent from UI lifetime; no root or privileged helper.
- Explicit login opt-in through `SMAppService.mainApp`, reflecting the OS's real approval status.
- Parakeet Ultra Q8_0 as the only model in the application's generated configuration.
- Pinned model download, streaming progress, publisher LFS SHA-256 verification, cached receipt,
  reuse of an existing matching Hugging Face cache, and a bundled wavo preparation helper.
- Bundled **sr-enhance** sidecar: the LocalVQE enhancement backend (noise, reverb
  and echo reduction) served by the daemon at `POST /v1/audio/enhance`.
- `.app` and `.dmg` build, optional Developer ID signing, local installation script.

## Build and install

Use an Apple Silicon Mac with Xcode 26+ / macOS 26+ SDK and the Rust toolchain required by
`runtime/worker/Cargo.lock`. Runtime deployment floor is macOS 15; native Liquid Glass needs 26+.

From the repository root after applying the patch:

```bash
bash runtime/macos-app/scripts/build-app.sh
bash runtime/macos-app/scripts/install-app.sh
```

Outputs: `dist/Speech Runtime.app`, `dist/SpeechRuntime-macos-arm64.dmg` and its SHA-256.
The installer uses `~/Applications`, so it does not ask for administrator privileges.
Alternatively copy the app from the DMG to `/Applications` before first launch.
Do not run it permanently from the mounted DMG or the build directory.

Packaging runs only the new fast UI-model tests. It does **not** run any 60/150-minute experiments,
WER sweeps or model inference. Models are downloaded only after the user explicitly turns on the service.

For distribution:

```bash
SIGNING_IDENTITY='Developer ID Application: YOUR NAME (TEAMID)' \
  bash runtime/macos-app/scripts/build-app.sh
```

Without that variable the result is ad-hoc signed for local use. No certificate or notarization
credential is included. A publicly distributed DMG still needs your Developer ID/notarization workflow.
The login-item path must be checked on the final installed, signed bundle; local ad-hoc builds
can be rejected by system approval policy. The UI displays errors instead of pretending it enabled login.

## Power, login and UI lifetime

| Action | Effect |
|---|---|
| Turn on | Verify/download model, prepare ANE, bootstrap the user LaunchAgent; the model stays unloaded until an ASR operation requests it |
| Turn off | Confirm when sessions/work are active, boot out this app's agent, wait for owned processes to exit |
| Close panel | No change to service; fast resource sampling stops |
| Quit interface | Leave service and other clients running |
| Open at login ON | macOS opens the interface at the next login; it restores the last explicit service On/Off state |
| Open at login OFF | No automatic startup next login; the current service is left alone |
| Worker crash | Existing daemon supervision handles it; clients must reopen sessions and request their model again |

The agent plist is **not** installed in `~/Library/LaunchAgents`; it lives in Application Support
and is bootstrapped into `gui/<uid>` for this login session. This is deliberate: a permanently
registered `SMAppService.agent` would also run on subsequent logins even with a separate UI login
switch turned off. `SMAppService.mainApp` owns login persistence, `launchctl` owns the current
service session. Closing UI does not unload that job.

The global Power Off action interrupts ongoing work after confirmation; it does not claim to flush
all clients' unsent audio. A client needing a final result must send its own `streams/end` first.

## Installed files

```
Speech Runtime.app/Contents/MacOS/
  SpeechRuntimeApp      # UI
  speech-runtime       # existing daemon
  sr-worker            # existing worker
  sr-model-prepare     # one-shot setup helper, same wavo/Cargo.lock
  sr-enhance           # enhancement sidecar (LocalVQE backend)
  sr                   # existing CLI

~/Library/Application Support/SpeechRuntime/
  app-config.json      # own config, existing config.json is not overwritten
  token                # existing local API credential, never shown/copied by UI
  Models/parakeet-ultra-Q8_0.gguf
  parakeet-receipt.json
  OptionalModels/forced-alignment-gigaam-multilingual-large-ctc-Q8_0.gguf
  OptionalModels/local-vqe/localvqe-v1.3-4.8M-16ms.mlmodelc/
  com.speechruntime.agent.plist
  daemon.log
```

ANE's compiled cache remains owned by wavo in `~/Library/Caches/wavo/`.
The first ASR operation after startup or idle unload can load the model on demand;
the panel reports that loading state separately from idle and ready. A client may
explicitly call `/v1/models/load` before sending audio, but no automatic GPU or
GigaAM fallback is performed.

### Updating

From v0.4.3 the built-in **Update** control downloads the new build, installs it, and
relaunches only the GUI process; the LaunchAgent and daemon keep running, so ongoing
ASR sessions are not interrupted. Model files, preferences, the API token and the
agent's Application Support files stay outside the app bundle and are preserved.

If your installed version cannot update itself, download the latest DMG from
[GitHub Releases](https://github.com/1tuz/SpeechRuntime/releases/latest). Turn the
service off, quit the interface, and replace the existing `Speech Runtime.app`
with the copy from the DMG. Open it from its installed location, not the disk image.

To uninstall, turn off login startup, turn off the service, quit the interface and
remove the app. Model/data removal is manual so uninstalling the UI never silently
deletes recordings or unrelated developer data.

## Other applications

The existing loopback API remains at `http://127.0.0.1:8477`. The app refuses to adopt or kill a
manually started development daemon on that port. Stop that daemon before enabling the packaged one.

Each independent client uses the **same** token and daemon, but owns its own session.

1. Request or rely on on-demand loading: `POST /v1/models/load` with
   `{"model":"parakeet-ultra","backend":"ane"}` is optional for one-shot clients.
2. `POST /v1/streams` with `{"model":"parakeet-ultra"}`.
3. Send WAV or raw PCM to `/v1/streams/audio`. Raw audio keeps the 16 kHz mono default;
   other rates and interleaved channel counts use `X-Sample-Rate` and `X-Channel-Count`.
4. Poll `/v1/streams/events` with the returned cursor.
5. End or cancel only the client's own session.

Loading is cached by the existing worker; it does not start one ASR process per application.
One-shot clients may retry once after an observed worker restart with the same in-memory PCM.
Stream clients must retain unsent audio; a rejected audio push retires that session, and a worker
restart requires reopening it. They must not assume the service retains the original recording.
Clients must preserve audio they could not submit and must not substitute another model.
The existing Swift `RuntimeClient` can be used; the included `examples/two_clients.py` is a bounded
transport smoke with two half-second silent streams, not a transcription benchmark.

## Finder Services transcription

The installed app registers **Transcribe with Speech Runtime** in Finder's Services menu.
Select up to 16 audio or video files in one request; the app processes one file at a time using
the ASR model currently selected in the menu app. Files enter the queue; press **Start queued
jobs** to begin processing. Each job has progress and a cancel control. The selected model is
captured when files are queued; normalization settings are captured when queued jobs are started.
Finder sends files to the app directly; no Automator workflow or separate script installation is
needed.

Normalization with the shared dictionary is an explicit Finder option. When enabled, enter one
or more exact dictionary profile names, separated by commas. The app trims and de-duplicates the
names, checks that there are 1–32 names of 1–64 characters each, and sends the completed batch
transcript to the authenticated local `POST /v1/text/normalize` endpoint. Finder does not request
similar-spelling or speech-repair proposals. Non-empty endpoint warnings are shown with a warning
completion state.

Audio is decoded with AVFoundation first (`AVAssetReader`, then `AVAudioFile`). Inputs that the
native readers cannot open use the app's bundled FFmpeg 8.1.3 decoder. Its LGPL-only build has
network, GPL, nonfree, FFplay, FFprobe, and unrelated codec support disabled. The exact source
archive, SHA-256, LGPL text, and configure arguments are shipped under
`Contents/Resources/ThirdParty/FFmpeg/`. The decoder streams float PCM through bounded buffers;
the shared `AudioNormalizer` performs resampling and mono conversion. ASR requests use batch
priority and 30-second windows with a 2-second overlap so they do not claim interactive priority.
Each ASR HTTP request has a 600-second ceiling, above the worker's 565-second load/transcription budget.
HTTP 429/503 responses are retried at most twice using `Retry-After` capped at 5 seconds; retrying reuses
the same in-memory PCM, model, and request body. Cancellation interrupts either the wait or active request;
other HTTP errors fail the current job without decoding or replaying that window.

The tested fixture matrix is WAV/PCM, MP3, raw AAC, M4A/AAC, M4A/ALAC, FLAC, OGG/Vorbis, Opus,
CAF, MP4, MOV, MKV, AVI, and WebM. The video fixtures carry MPEG-4 video with AAC audio in
MP4/MOV/MKV, MPEG-4 video with MP3 audio in AVI, and VP8 video with Opus audio in WebM. These
results establish only those generated fixtures on macOS 27.2; they do not guarantee every codec
variant, profile, or malformed file in those containers. DRM, files with no audio track, and
unsupported audio codecs fail explicitly. The service transcribes only the first audio track in
each file; it does not mix or separately process additional tracks.

With normalization disabled, the ASR transcript is saved beside its source as UTF-8
`<source stem> Transcribed.txt`. With normalization enabled, the unmodified ASR transcript is
first saved as `<source stem> Raw.txt`; only after the endpoint returns the matching `raw_text`
does the app save normalized `text` as `<source stem> Transcribed.txt`. Both outputs use
owner-only permissions and atomic no-overwrite creation. The media source is never changed. If
normalization fails or the normalized output path already exists, the raw transcript remains and
the job reports the failure and raw filename. An existing output, including a symlink at that
path, is never replaced. File access scopes are released when a queued job ends or is cancelled.
If macOS denies access, the queue opens with an **Open Files & Folders Settings** action; grant
access, return to Finder, and invoke the service again. The app also reports completion or failure
through macOS notifications when notification permission is available.

The native Finder menu, actual TCC denial/regrant, notification prompt, and long-duration memory
behavior still require checks on the installed app. The fixture matrix and bounded-buffer unit
checks exercise decoder contracts but do not replace those operating-system interactions.
The recorded 2026-11-30 checks predate the optional dictionary-normalization integration in the
draft PR. Check the CI result for the latest PR revision; the decoder fixture results do not
verify the new Finder normalization flow. On the installed app, verify both the disabled path and
the enabled path, including raw-file retention after an API failure and warning completion.

The GUI does not capture the microphone or screen audio and therefore does not request recording
permissions. Audio capture remains in client applications. Reading a shared token file assumes
same-user, non-sandboxed clients; sandboxed client credential handoff is not newly solved here.

## Resource accounting

CPU is the delta of `ri_user_time + ri_system_time`, divided by monotonic elapsed time:
100% means one core, so values can exceed 100%. A new PID/start time resets the baseline.
RSS is explicitly a sum of process RSS, not unique system memory; shared pages may be counted twice.
ANE current accounting comes from the existing worker's health reply and is displayed separately.
Unknown values are dashes, not zero. No root, `task_for_pid`, `powermetrics` or periodic `ps` is used.

## Minimal acceptance, not another research loop

1. Build the bundle and run the existing short unit tests that the build invokes.
2. Install, click On once, observe model ready, then open/close the panel and check CPU/RAM updates.
3. Run `python3 runtime/macos-app/examples/two_clients.py` once.
4. Quit only the interface; confirm the CLI still reaches the daemon; reopen the app and click Off.
5. Check login ON/OFF on the installed bundle and system light/dark/reduced-transparency settings.

No rerun of existing audio benchmarks is a prerequisite for this UI patch.

## Validation performed 2026-11-30

- On Apple Silicon macOS 27.2 with Swift 6.4, `swift build --package-path runtime/macos-app -c release` passed.
- After integration with current `main`, `swift test --package-path runtime/macos-app` executed 45 tests
  (16 app tests and 29 model tests), with zero failures and three skips. The three
  fixture-dependent decoder tests skip in this command because their fixtures/helper are supplied separately.
- `scripts/test-finder-decoder.sh <path-to-sr-media-decode>` passed all 5 Finder decoder tests. Its 14 generated
  fixtures each passed both direct bundled-decoder decoding and the native-reader-then-fallback path. The
  cancellation test killed and reaped a child that ignored SIGTERM within 2.4 seconds.
- `scripts/build-finder-decoder.sh` built FFmpeg 8.1.3 from the hash-pinned upstream archive as LGPL 2.1+
  (GPL/nonfree/version 3 disabled). `vtool` confirmed the helper and every bundled library target arm64
  macOS 15.0; the helper launched from a temporary `.app` with its bundled `@rpath` dylibs, and `otool -L`
  showed only bundled libraries and macOS system libraries. Execution was on macOS 27.2, not macOS 15.
- `Info.plist`, the en/ru `ServicesMenu.strings`, and all three build/test shell scripts passed plist/shell syntax checks.
- **Not performed:** the full `scripts/build-app.sh` DMG packaging/signing flow, Finder's real Services menu
  invocation, installation/relaunch, macOS TCC denial/regrant, notification prompt/delivery, external-volume
  output behavior, minimum macOS 15 behavior, actual ANE preparation, or long-duration memory measurement.
  The helper and Swift package builds do not establish those installed-app interactions.

Reproduce the decoder matrix after building the app helper with `scripts/build-finder-decoder.sh` (the build
script expects an app-shaped destination with `Contents/MacOS` and `Contents/Resources`). The matrix script uses
the host's FFmpeg only to generate disposable fixtures; it never bundles or invokes that host binary.
See `SOURCES.md` for the ready-made APIs/components evaluated. No Keepresso source is copied.

## Optional components

The optional-models step and Settings section manage Smart Turn, LocalVQE,
forced alignment and Nemotron 3 Diarization; all four install pinned weights
and have a working backend. Experimental WeSpeaker weights remain on disk but
are not managed through these screens, and LS-EEND stays unavailable.

- Smart Turn v3.2 is served by `POST /v1/audio/turn` from its pinned CPU ONNX
  weights (8,679,182 bytes, SHA-256 `2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f`).
- Forced alignment is served by `POST /v1/audio/align` from the pinned
  GigaAM Multilingual CTC GGUF, installed as
  `OptionalModels/forced-alignment-gigaam-multilingual-large-ctc-Q8_0.gguf`
  (711,746,112 bytes, SHA-256 `db9dc408b9afaafbecc062d2b00a33038db86e212098ce1b3732c6e453e2d4c9`).
- LocalVQE is served by `POST /v1/audio/enhance` through the bundled `sr-enhance`
  sidecar, reading the managed four-file Core ML bundle installed under
  `OptionalModels/local-vqe/` with its sibling `local-vqe.lock`.

WeSpeaker and LS-EEND remain without an inference backend; downloading their
weights still does not enable them. Removing a component with a resident model
(Smart Turn, forced alignment, LocalVQE) first asks the daemon to unload that
model, best effort: a stopped daemon or an unknown model name never blocks removal.
After an app update the running daemon is still the previous version until the
service is turned off and on again; until then the new endpoints answer 404 and
the cards only manage files.

Existing assets remain in `~/Library/Application Support/SpeechRuntime/OptionalModels/`,
distinct from the Parakeet model and its receipt. Hiding their cards does not delete them.

Nemotron 3 Diarization is a separate optional component. Its install action downloads
Wavo 0.6.0 and the Nemotron GGUF, verifies both, and keeps them outside the app bundle.
Remove deletes both files and refuses while the daemon is using them. Neither setup
nor service startup installs or loads this component. Inference runs only for explicit
system-audio requests to the [diarization API](../docs/diarization-api.md). It does not
modify the ASR worker or its idle-unload policy.
