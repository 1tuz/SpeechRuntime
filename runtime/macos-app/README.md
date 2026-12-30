# Speech Runtime: native macOS menu application

Patch basis: `1tuz/Speech-Runtime` at `7c689817cdb79ea48821bf32f9acbd3a55031f8b`.
This is an **additive UI/packaging layer**, not another ASR research iteration.
The existing Swift daemon, Rust worker, endpoints and inference implementation remain in use.

## Included

- Native SwiftUI panel hosted by AppKit's status item/popover. No Dock icon, WebView or JavaScript.
- A large **Turn on / Turn off** button, explicit progress and error states.
- Native Liquid Glass for the main control on **macOS 26+**, with system material on macOS 15.
- System light/dark appearance, Reduce Transparency/Reduce Motion, English and Russian strings.
- Settings → Shortcuts: configurable global hotkeys (menu, dictation, dictionary, settings, service on/off) via KeyboardShortcuts.
- CPU and summed physical footprint for UI + daemon + worker and reported TTS sidecar; RSS and the ANE ledger live in Settings → Diagnostics. Model size on disk is read from the installed artifact, not from pinned metadata.
- Active **sessions**, not an invented count of unique applications; interactive queue and model state.
- Two-second resource updates while visible; ten-second state checks while hidden. No continuous animation.
- User-session `launchd` service independent from UI lifetime; no root or privileged helper.
- Explicit login opt-in through `SMAppService.mainApp`, reflecting the OS's real approval status.
- GigaAM v4 E2E RNN-T Q8 as the primary model; Parakeet Ultra Q8_0 remains available.
- Pinned model download, streaming progress, publisher LFS SHA-256 verification, cached receipt,
  reuse of an existing matching Hugging Face cache, and a bundled wavo preparation helper.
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
  sr                   # CLI; dictionary subcommands are not in the currently released build

~/Library/Application Support/SpeechRuntime/
  app-config.json      # own config, existing config.json is not overwritten
  token                # existing local API credential, never shown/copied by UI
  Models/parakeet-ultra-Q8_0.gguf
  Models/gigaam-v4-rnnt-e2e-q8.gguf
  parakeet-receipt.json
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

When Nemotron diarization is enabled in the live transcription settings, Finder uses the
installed diarization component to label speaker turns. This mode sends 16-bit PCM to one
Wavo process (about two hours at 16 kHz); unassigned intervals are transcribed as an unknown speaker. The result is
an estimate, and turn boundaries may affect recognition. If the component is unavailable,
the request fails explicitly. Finder batch transcription does not supply word timestamps,
so paragraph breaks based on word or utterance pauses are not guaranteed.

In Settings → Advanced, Model Comparison runs selected installed models sequentially on
the same file. It reports end-to-end processing time, real-time factor, speed and the
original and normalized transcripts. The original remains available if normalization fails.
An optional reference enables separate WER scores, ignoring case and punctuation.
The app skips WER above 25 million word pairs. Comma-separated control terms are
matched exactly, including case and punctuation. Model residency is sampled before each
run. A warning indicates a changed dictionary between successful normalizations.
Times include decoding, queueing, possible model loading and normalization; they do not
measure first-word latency. No comparison transcript files are saved.

The installed app declares **Transcribe with Speech Runtime** («Распознать в Speech Runtime» in Russian) as an
`NSService`. macOS registers it when the app is first launched from its installed location, and LaunchServices with
the Services daemon (`pbs`) pick it up again after every update that relaunches the app. The service is matched by
the UTIs of the selected files (`NSSendFileTypes`: `public.audio`, `public.movie`) and restricted to Finder
(`NSRequiredContext`), so it is offered for audio and video files in Finder's Services menu and listed in
System Settings → Keyboard → Keyboard Shortcuts → Services. Builds 0.4.14–0.4.15 declared
`NSSendTypes = public.file-url` instead: that service was registered but never applicable to any selection and was
therefore never shown. Formats that macOS does not type as audio or video (for example Matroska when no installed
app declares the type) do not offer the service.
Select up to 16 audio or video files in one request; the app processes one file at a time using
the ASR model currently selected in the menu app. Invoking the service starts processing right
away; there is no separate start step. Progress is shown in a separate resizable macOS window,
with the current file featured (name, own progress, phase) and the
remaining files in a compact list (status, cancel per file; "and N more" beyond six). A file goes
through queued, checking the service, loading the model (only when the model is not in memory yet;
first-time Neural Engine compilation can add a separate delay), reading audio,
transcribing, applying the dictionary, then complete, failed or cancelled. The close button in the
window only hides it while jobs keep running; **Cancel all jobs** stops the queue. The window
stays open after completion so failures can be read. One summary macOS
notification reports the drained queue whether the window is visible or hidden. Finder sends
files to the app directly; no Automator workflow or separate script installation is needed.

The service never starts the runtime by itself. Before the first transcription it probes the
local API once (each attempt bounded to 1.5 s, at most two attempts, well below the 8 s request
timeout of the API client). When the service is off or unreachable, every file is reported as
failed with the message *The Speech Runtime service is off*, a macOS notification carries the
same text, and the window offers **Open Speech Runtime**, which opens the menu panel to
turn the service on. After closing that menu, **Try Again** retries the affected files without
reselecting them. The current file's progress row includes a cancel button. Connection failures that happen later in a queue are reported with the same
message instead of the system text "Could not connect to the server".

Normalization with the shared dictionary is enabled by default for a new installation; a saved
choice is preserved. Finder snapshots the current normalization, cleanup, paragraph threshold,
diarization, audio-track and timestamp settings for each new service batch. When enabled, a
completed transcript is sent to the authenticated local `POST /v1/text/format` endpoint with
the global dictionary. Finder does not request similar-spelling or speech-repair proposals.
Endpoint warnings are shown with a warning completion state.

Audio is decoded with AVFoundation first (`AVAssetReader`, then `AVAudioFile`). Inputs that the
native readers cannot open use the app's bundled FFmpeg 8.1.3 decoder. Its LGPL-only build has
network, GPL, nonfree, FFplay, FFprobe, and unrelated codec support disabled. The pinned upstream
source archive, its SHA-256, a small local patch, the build script, LGPL text, and configure
arguments are shipped under
`Contents/Resources/ThirdParty/FFmpeg/`. The decoder streams float PCM through bounded buffers;
the shared `AudioNormalizer` performs resampling and mono conversion. ASR requests use batch
priority and consecutive 30-second windows so they do not claim interactive priority.
The final partial window is submitted too. Responses are appended without guessing which repeated
words are duplicates. Earlier builds overlapped Finder windows by two seconds, then removed matching
text prefixes of up to 24 words; a repeated chorus could lose every occurrence after the first.
Finder no longer overlaps its requests or removes repeated phrases. The worker still splits each
batch request internally with a short overlap; duplicate words at those boundaries and word accuracy
at Finder window boundaries need further evaluation. Internal response line breaks are preserved;
the app does not infer semantic paragraphs. The original song is still needed for a direct retest.
Each ASR HTTP request has a 600-second ceiling, above the worker's 565-second load/transcription budget.
HTTP 429/503 responses are retried at most twice using `Retry-After` capped at 5 seconds; retrying reuses
the same in-memory PCM, model, and request body. Cancellation interrupts either the wait or active request;
other HTTP errors fail the current job without decoding or replaying that window.

The tested fixture matrix is WAV/PCM, MP3, raw AAC, M4A/AAC, M4A/ALAC, FLAC, OGG/Vorbis, Opus,
CAF, MP4, MOV, MKV, AVI, and WebM. The video fixtures carry MPEG-4 video with AAC audio in
MP4/MOV/MKV, MPEG-4 video with MP3 audio in AVI, and VP8 video with Opus audio in WebM. These
results establish only those generated fixtures on macOS 27.2; they do not guarantee every codec
variant, profile, or malformed file in those containers. DRM, files with no audio track, and
unsupported audio codecs fail explicitly. The expanded Finder progress window lets you select the
1-based audio track for subsequent batches; track 1 is the default. AVFoundation and the bundled
FFmpeg decoder receive that selection. Track ordering can differ between decoders, and no tracks
are mixed. A missing selected track fails rather than silently selecting the first.

Dictionary normalization is enabled by default on a new installation; a previously saved
choice to turn it off is preserved, and the settings toggle remains available. The ASR transcript is
saved beside its source as UTF-8 `<source-name>.txt` (for example, `meeting.mkv` produces
`meeting.txt`; collisions get numbered names such as `meeting 1.txt`). With normalization enabled,
the app verifies that the endpoint returns the matching `raw_text`, then saves only normalized `text`
to that same output name. The output uses owner-only permissions and atomic no-overwrite creation.
The media source is never changed. If normalization or output writing fails after ASR has completed,
the raw transcript stays in memory for 15 minutes after the error, or until saved or the app quits.
The failed row offers to retry processing without rerunning ASR or explicitly save the raw transcript
to another location. A failed or cancelled retry retains the text for another 15 minutes. Existing
outputs are not replaced, including when saving recovery text to a selected destination. This in-memory
recovery does not survive quitting the app. An optional timestamp setting adds ranges for processing
windows or diarization intervals; these are not word timestamps.
File access scopes are released when a queued job ends or is cancelled.
The Finder progress window opens as a rounded compact pill with a progress bar;
clicking the pill expands per-file status and any error details. Its close button hides
the window while jobs continue in the background and still report completion by notification.
For MKV and other containers that AVAudioFile cannot inspect, the bundled decoder probes the
container duration before processing. Progress follows decoded audio against that duration;
when duration is unavailable, the app does not show a fabricated percentage.
With diarization, decoding occupies up to 10% and Nemotron holds at 10% until its
turns arrive; subsequent ASR progress follows processed audio ranges rather than
jumping to 97% before transcription. Exact standalone vocal fillers such as
`Mm-hmm.` are omitted from the output TXT, while short answers remain.
When Nemotron is enabled, Finder sends 16-bit PCM to one Wavo process so speaker numbers
stay consistent for the whole file. Files over the PCM body limit (about two hours at
16 kHz) fail explicitly instead of dropping speaker labels. Progress during decode uses
the container duration; Nemotron itself has no mid-run percentage.
Batch ASR windows without diarization are separated by blank lines for readability;
these are processing boundaries, not detected pauses.
On the local 3,609-second Kubernetes MP4, the opt-in Finder check completed in 44.49 s
with the updated debug daemon (Metal GPU) while still using five-minute parts. That
timing is not a measurement of the later single-process raw-PCM path. The installed app was not
replaced for this check; transcript accuracy still requires human review.
If macOS denies access, the pill shows an **Open Files & Folders Settings** action; grant
access, return to Finder, and invoke the service again. The app also reports completion or failure
through macOS notifications when notification permission is available.

### TinyASR helper upgrades

On service start the app checks the helper policy of each managed TinyASR installation,
including when another model is selected. If an upgrade fails, the selected TinyASR
blocks startup with an error. For a secondary TinyASR, the app keeps its files, omits
it from the API, shows the pending update in Settings and retries next time the service
starts. Custom secondary model paths remain untouched.

### Model warm-up

Turning the service on loads the selected recognition model right away instead of waiting for the
first request, so the first Finder transcription (or dictation) no longer pays the cold load. The
load runs in the background and does not block the service from reporting ready; if it fails, the
model simply loads on the first request as before. The panel shows *Loading the model…* while it
runs.

**Settings → Always keep the model ready** keeps the model resident: the daemon is started with
an idle-unload timeout of ten years instead of the configured minutes, and when the periodic
refresh finds the model unloaded it is warmed again. This costs memory (hundreds of MiB) and some
power for as long as the service is on; the setting text says so. Changing the setting on the fly
never restarts the service or unloads a model — the shorter timeout returns at the next service
start, matching how the idle-time picker already behaves.

### GigaAM v4 E2E RNN-T Q8

The app uses model ID `gigaam-v4-rnnt` and architecture `gigaam_v4`. Its pinned artifact is
`gigaam-v4-rnnt-e2e-q8.gguf`; download URL, size and digest are defined in
[`GigaamModelSpec`](Sources/RuntimeUIModel/RuntimeSnapshot.swift). Model provenance is recorded in
[`SOURCES.md`](SOURCES.md).

The native inspector validates the architecture and reports the corresponding model ID.
Download verification checks the pinned size and
SHA-256 before publishing the file. The runtime must be stopped before changing installed models.

### Restoration checks: 0.4.17, 2026-12-01

The repeated-lyrics regression failed on the previous stitcher: four identical responses became
one. It now preserves all four responses and their internal line breaks. The resampled 95-second
fixture also exposed a truncated converter tail: the final request sometimes contained 79,355
frames instead of 80,000. `AudioNormalizer` now drains buffered conversion output before returning;
three fresh Finder test processes and a separate acceptance run each emitted exactly
`480000 + 480000 + 480000 + 80000` canonical frames. No padding or relaxed duration assertion was used.

Focused checks (the full suite runs in GitHub Actions):

```bash
rtk swift test --package-path runtime/daemon --filter AudioNormalizerTests
rtk swift test --package-path runtime/macos-app --filter 'RuntimeUIModelTests|GigaamReceiptTests|GGUFHeaderTests'
rtk swift test --package-path runtime/macos-app --filter FinderTranscriptionTests
```

Native v3 validation used the pinned original GGUF, the release worker, the installed daemon
binary and an isolated configuration on port 18777. A synthesized Russian recording of 108.595
seconds retained its spoken final marker in batch and interactive requests. ANE preparation took
9.3 seconds; the first request with the model not resident took 8.823 seconds; subsequent batch
and interactive requests took 0.492 and 0.460 seconds. These are measurements of one synthetic
recording, not quality scores or a guarantee for songs. Batch output can still repeat words at
the worker's internal overlap boundaries.

The opt-in Finder integration test accepts `SR_FINDER_AUDIO_PATH`, `SR_FINDER_MODEL` and
`SR_FINDER_EXPECTED_TAIL`. For the measured recording, the spoken final sentence was
«Фиолетовый корабль завершает длинную проверку». The live v4 Finder pipeline also retained that
marker (1.91 seconds in the debug test build).

The installed **0.4.17, build 22** app was then checked through the real Finder context menu
on the same 108.595-second recording. With GigaAM v3 selected and resident on the Neural Engine,
the then-current service produced both `Raw.txt` and `Transcribed.txt` beside the source. Both contained the
final spoken marker and all twelve occurrences of the repeated phrase «скорость обработки звука»;
both had mode `0600`, and the source file's SHA-256 stayed unchanged. The panel showed GigaAM v3
as the default, with no row trash button or v4 upgrade promotional text. Bundle signature verification
and the packaged-resource self-check passed. The original song and human-scored song accuracy were
not part of this check.

To regenerate that fixture on the test Mac with its already installed Milena voice and FFmpeg:

```bash
rtk python3 - <<'PY'
from pathlib import Path
p = Path('/tmp/sr-asr-restore')
p.mkdir(exist_ok=True)
text = 'Начало проверки. Сегодня мы проверяем локальное распознавание русской речи. '
text += ('Сервис должен обработать всю запись и сохранить слова после каждой паузы. '
         'Мы проверяем работу приложения и скорость обработки звука. ') * 12
text += 'Последняя фраза. Фиолетовый корабль завершает длинную проверку.'
(p / 'speech.txt').write_text(text)
PY
rtk say -v 'Milena (Русский (Россия))' -r 180 -f /tmp/sr-asr-restore/speech.txt -o /tmp/sr-asr-restore/speech.aiff
rtk ffmpeg -nostdin -hide_banner -loglevel error -i /tmp/sr-asr-restore/speech.aiff -ar 16000 -ac 1 -c:a pcm_f32le /tmp/sr-asr-restore/speech.wav -y
SR_FINDER_AUDIO_PATH=/tmp/sr-asr-restore/speech.wav SR_FINDER_MODEL=gigaam \
  rtk swift test --package-path runtime/macos-app --filter FinderTranscriptionTests.testLiveLongAudioFinderPipelineWhenOptedIn
```

The following checks describe the earlier **0.4.16/v4** build, not the restored v3 model.

Validation on the installed app (2026-12-01, macOS 27.2, Apple Silicon):

- The service is offered in Finder's Services menu for an MP3 selection and the Russian title
  **Распознать в Speech Runtime** is used. LaunchServices and `pbs` picked up the corrected
  declaration after the app was launched from `~/Applications`, and kept it across an in-place
  update. No `pbs -flush` or `lsregister` was run.
- Invoking the service with the runtime off: no daemon was started, no transcript was
  written, the pill stayed open with the *service is off* message, and the per-file status
  was *failed*.
- The pill window on screen: 360×50 pt, horizontally centered on the main display, with its
  top edge in the upper third, floating level. An earlier build sized it 0×0 because the
  hosting view was asked for its ideal size before SwiftUI had laid out; the pill now fixes
  its width and takes only the height from SwiftUI, retrying on the next run-loop turn.
- Not verified on the installed app: the pill's tap-to-expand and drag interaction (synthetic
  clicks are dropped by macOS without Accessibility access for the posting process), its
  visual rendering, the visible delivery of the summary notification, the **Open Speech
  Runtime** action opening the menu panel, the model warm-up against a live service, a real
  F16 → Q8 update, and Desktop/Documents access prompts. The published Q8 asset was
  downloaded separately and verified: 277,161,120 bytes, the pinned SHA-256, and
  `sr-model-inspect` reporting `validated: true`; the download took 429 s over this
  network. `FinderServiceDeclarationTests`, `FinderHUDStateTests`, `GGUFHeaderTests`,
  `GigaamReceiptTests`, `WarmModelPolicyTests` and the queue tests cover the declaration,
  the summary math, the header classification (including a nested-array bomb rejected in
  about a millisecond), the receipt boundary and the service-off path, not those
  operating-system interactions.
- Invoking the service with the runtime on (GigaAM F16, the model not yet loaded): both an MP3
  and an MP4 were transcribed and `<stem> Transcribed.txt` appeared beside each source with
  owner-only permissions; the daemon log shows one model load (28 s) followed by two instant
  transcriptions, so the first run took about 31 s and a second run with the model in memory
  3 s. In that earlier build, the dictionary setting also wrote `<stem> Raw.txt` beside the normalized file.
  The dictionary replaced nothing on this synthetic speech: the model produced spellings that are
  not among the configured aliases, and replacement matches whole aliases only.

Earlier recorded checks (2026-11-30) predate the optional dictionary-normalization integration in
the draft PR; the decoder fixture results do not verify the Finder normalization flow.

The GUI does not capture the microphone or screen audio and therefore does not request recording
permissions. Audio capture remains in client applications. Reading a shared token file assumes
same-user, non-sandboxed clients; sandboxed client credential handoff is not newly solved here.

## Resource accounting

CPU is the delta of `ri_user_time + ri_system_time`, divided by monotonic elapsed time:
100% means one core, so values can exceed 100%. A new PID/start time resets the baseline.
The panel memory number is the sum of `ri_phys_footprint` over sampled processes — kernel
accounting, not unique system memory; shared pages may overlap. RSS stays in Diagnostics and
is a separate sum, never merged with footprint or with the on-disk model size. ANE current
accounting comes from the existing worker's health reply and is displayed separately, never
added to the footprint. Short-lived or unreported helpers (Nemotron, Finder decoder) are
outside the scope, which the diagnostics note states. Unknown values are dashes, not zero.
No root, `task_for_pid`, `powermetrics` or periodic `ps` is used.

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
- On 2026-11-30, `scripts/build-finder-decoder.sh` built FFmpeg 8.1.3 from the hash-pinned upstream
  archive as LGPL 2.1+ with GPL/nonfree/version 3 disabled, before the local patch was added.
  `vtool` confirmed the helper and every bundled library target arm64
  macOS 15.0; the helper launched from a temporary `.app` with its bundled `@rpath` dylibs, and `otool -L`
  showed only bundled libraries and macOS system libraries. Execution was on macOS 27.2, not macOS 15.
- `Info.plist`, the en/ru `ServicesMenu.strings`, and all three build/test shell scripts passed plist/shell syntax checks.
- **Not performed:** the full `scripts/build-app.sh` DMG packaging/signing flow, Finder's real Services menu
  invocation, installation/relaunch, macOS TCC denial/regrant, notification prompt/delivery, external-volume
  output behavior, minimum macOS 15 behavior, actual ANE preparation, or long-duration memory measurement.
  The helper and Swift package builds do not establish those installed-app interactions.

## Validation performed 2026-12-03

- The local FFmpeg patch applied cleanly to the hash-verified 8.1.3 source archive.
- Configured with the decoder's current options and compiled the changed `mov.o`, `rawdec.o`, and
  `aac_ac3_parser.o`; all three compiled without warnings. The generated Darwin linker flags no longer
  contain obsolete `-single_module`.
- The complete patched FFmpeg decoder and DMG packaging were not rebuilt.

Reproduce the decoder matrix after building the app helper with `scripts/build-finder-decoder.sh` (the build
script expects an app-shaped destination with `Contents/MacOS` and `Contents/Resources`). The matrix script uses
the host's FFmpeg only to generate disposable fixtures; it never bundles or invokes that host binary.
See `SOURCES.md` for the ready-made APIs/components evaluated. No Keepresso source is copied.

## Optional components

The optional-models step and Settings section manage Smart Turn and Nemotron 3 Diarization; both install pinned assets
and have a working backend. Experimental WeSpeaker weights remain on disk but
are not managed through these screens, and LS-EEND stays unavailable.

- Smart Turn v3.2 is served by `POST /v1/audio/turn` from its pinned CPU ONNX
  weights (8,679,182 bytes, SHA-256 `2bb026316b14a660486a75b1733cd3fbab8c2fd0314dc9af7be49f8cca967e4f`).

WeSpeaker and LS-EEND remain without an inference backend; downloading their
weights still does not enable them. Removing a component with a resident model
(Smart Turn) first asks the daemon to unload that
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

### Live transcript review and export

The recording window keeps finalized recognizer text in memory alongside the displayed
text. A selected passage can be corrected only in the current transcript, or saved as
an exact alias in the shared dictionary. The selection menu can also request proposals;
applying one changes the selected occurrence, not the dictionary. Dictionary replacements
can be inspected and undone individually while their segment has not changed. The raw
text can still be copied separately. Starting another recording asks whether to save,
discard, or keep the current transcript; cancelling or failing to save leaves it intact.

The window can export finalized segments as JSON with source, stream-relative VAD
boundaries and speaker labels when available. Original recognizer text is included only
when explicitly selected in the export dialog. No recording audio is exported. A missed
event warning means that the transcript can be incomplete. Final latency is measured
from the last detected voice to the final result reaching the client; the menu reports the count, median,
p95, maximum, stage averages and number of finals without usable timing.

Experimental microphone preview is off by default. When enabled for microphone-only
capture, it submits a separate batch request at most every two seconds over a rolling
window of up to eight seconds. Preview text is provisional, can change or fail, and is
not part of the finalized transcript or exports. It can add compute load and compete
with other requests; responsiveness and accuracy on real speech still require measurement.

### Speaker separation in recordings

The recording window can optionally run Nemotron on periodic system-audio snapshots
while capture is active, then confirm labels on the complete recording after Stop.
The first snapshot needs at least five seconds of system audio and a final ASR phrase;
later snapshots need fifteen more seconds of audio. Only the system track is
sent to Nemotron; microphone segments remain separate. System audio is collected
even when the session starts with the microphone and later switches to system audio,
provided Nemotron was enabled at session start. Timed transcript segments use each
track's VAD offsets mapped to capture time; segments without usable timestamps fall
back to arrival order after timed segments. Live snapshots use the same raw speaker-turn
API as Finder. A busy Nemotron process is retried briefly during capture and for up to
75.5 seconds after Stop; other failures keep the transcript and any prior labels.
The transcript follows new phrases while scrolled to the bottom; scrolling up pauses
that behavior until the user returns to the bottom. Resizing the window or showing a
message does not turn off following. Errors and warnings have individual dismiss
buttons. A dictionary correction may include surrounding punctuation in its selection;
only the words become an alias, and the punctuation stays in the visible transcript.
If Nemotron finds no speaker turns,
the window reports that result separately from invalid audio timestamps and preserves the text.

The system track is held
in memory for at most 35 minutes and released after processing. If the limit is
exceeded, the component is unavailable, or processing fails, the transcript is
preserved and a warning is shown. Speaker labels apply to whole VAD utterances;
a single utterance containing multiple speakers cannot be split without word
timings. Provisional speaker IDs can change as the recording grows. Real meeting accuracy,
ID stability and long-recording resource use remain unmeasured.

### Live microphone enhancement

The transcription window offers optional native macOS Voice Processing for the
microphone. Previously downloaded LocalVQE files are left untouched.
Voice Processing may expose a multichannel input: live capture selects channel 0
before resampling, while ordinary microphone and system-audio inputs retain the
normal downmix. On the tested Mac, automatic downmix of the nine-channel Voice
Processing input produced silence; channel 0 preserved speech. The processing
engine requests minimum system-audio ducking, which does not guarantee no ducking.

### Automatic end of dictation

Smart Turn can optionally finish microphone-only live dictation after an energy-detected pause. It is off by default. A failed prediction leaves recording active and shows a warning. The pause threshold and end-of-turn quality have not been validated on real recordings.
