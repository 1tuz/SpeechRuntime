# UI implementation sources and component choice

Reviewed 2026-11-06. User runtime basis:
https://github.com/1tuz/Speech-Runtime/tree/7c689817cdb79ea48821bf32f9acbd3a55031f8b/runtime

## Used: system APIs, no extra UI framework

- SwiftUI Liquid Glass: https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views
- Platform adoption and accessibility: https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass
- `glassEffect`: https://developer.apple.com/documentation/swiftui/view/glasseffect(_:in:)
- AppKit NSPopover: https://developer.apple.com/documentation/appkit/nspopover
- AppKit NSStatusItem: https://developer.apple.com/documentation/appkit/nsstatusitem
- Hosting sizing: https://developer.apple.com/documentation/swiftui/nshostingcontroller/sizingoptions
- Login status/registration: https://developer.apple.com/documentation/servicemanagement/smappservice
- Main-app login registration explanation: https://developer.apple.com/forums/thread/777520
- Agent registration semantics: https://developer.apple.com/documentation/servicemanagement/smappservice/register()
- XNU memory/CPU structures: https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/resource.h
- wavo preparation API: https://github.com/vladkens/wavo/blob/main/src/lib.rs

The standard AppKit popover supplies anchoring, keyboard/window behavior and outside-click dismissal.
SwiftUI supplies controls, appearance and the primary button's actual system glass material. AppKit's
popover delegate gives an explicit visibility lifecycle, so a retained SwiftUI view cannot accidentally
keep a high-frequency resource timer running while hidden.

## Examined, not introduced as dependencies

**MenuBarKit**
https://github.com/gabriarceus/MenuBarKit
MIT; reusable borderless panel, Liquid Glass chrome and meter components. It fits this task, but its
own README distinguishes tested runtime from older-system fallback. This patch uses system popovers
instead of adding a dependency just for window placement and design tokens. No package code is copied.

**MenuBarExtraAccess**
https://github.com/orchetect/MenuBarExtraAccess
Useful when staying entirely within MenuBarExtra and needing presentation bindings. Not needed with
the small AppKit delegate used here; no private SwiftUI introspection is needed.

**LaunchAtLogin-Modern / SMAppService**
https://github.com/sindresorhus/LaunchAtLogin-Modern
The convenience wrapper is unnecessary at the macOS 15 deployment floor: the patch directly uses
`SMAppService.mainApp` and exposes approval/error states rather than persisting an independent bool.

**Keepresso**
https://github.com/gyorgysh/keepresso
Visual reference only: compact native menu panel, one dominant action, quiet status/controls.
The repository states GPLv3; this patch does not copy its implementation or assets. The UI and
symbol-based icon generator here are new code and use the project's existing license policy.

## Model provenance

The downloaded GGUF is pinned, not selected by an unversioned latest-model search:
https://huggingface.co/handy-computer/parakeet-ultra-gguf/tree/a1539be1b849ea7463b88343e5277b373d0c4ea9

Source model:
https://huggingface.co/moondream/parakeet-ultra

Model weights are not embedded in the patch or application bundle. Preserve model attribution and
review the original model/conversion terms before redistributing weight files. UI/library licensing
does not determine the weight license.

## GigaAM model provenance

The ASR worker links to the patched Wavo v0.6.0 checkout next to this repository.
`scripts/check-wavo-fork.sh` checks the local Cargo binding. The optional diarization
CLI keeps its existing separate pinned distribution.

The primary model is the original GigaAM v3 e2e RNNT Q8_0, from
[`handy-computer/gigaam-v3-e2e-rnnt-gguf`](https://huggingface.co/handy-computer/gigaam-v3-e2e-rnnt-gguf)
(MIT). The artifact has 273,724,832 bytes and SHA-256
`78d63b47723b7f8d78c6113a6ef983b5a86e2a86f6c273e1f5cb6967b1c4467a`, matching the original
runtime evaluation artifact in `experiments/runtime_eval/results/environment.json`.
The immutable download revision is defined in `GigaamModelSpec`.
The verified GGUF contains F32, F16 and Q8_0 tensors; its Q8_0 name does not mean every
tensor is quantized. The app accepts this published tensor profile together with the pinned
artifact size and SHA-256, rather than requiring an all-Q8 tensor layout.

The worker also retains GigaAM v4 support for explicitly configured clients. The earlier app
downloaded its Q8 artifact from the `model-gigaam-v4-q8` GitHub release. That artifact was converted
from `ai-sage/GigaAM-v4` revision
`9fe3ebf50c9e0cce5eed60d546938632238b6a96` (MIT) using the Wavo fork
converter at `4f98318b2d6ea0b8dc2ffda07e3c4e8a5ad8ff19`. The download is
checked against the pinned size and digest and validated by `sr-model-inspect`.
Local imports must satisfy the app's selected model identity and artifact verification policy.

## Optional component provenance

Every optional asset is pinned by immutable revision, exact size and SHA-256, and is
installed only on an explicit user action; none is bundled with the application.

- Forced alignment: `vladkens/gigaam-multilingual-large-ctc-gguf` at revision
  `39b8d193ff3109455867211425fc8db89914fb84`, `gigaam-multilingual-large-ctc-Q8_0.gguf`
  (711,746,112 bytes). MIT; a Q8_0 GGUF conversion of `ai-sage/GigaAM-Multilingual` (MIT).
  Served through the Wavo fork commit `4f98318b2d6ea0b8dc2ffda07e3c4e8a5ad8ff19`.
- LocalVQE: `FluidInference/localvqe-coreml` at revision
  `4205430781c240397073d6f7bf676fb4c732fc12`, bundle `localvqe-v1.3-4.8M-16ms.mlmodelc`
  (four files, 19,597,477 bytes). Apache-2.0. Run by the bundled `sr-enhance` sidecar
  built on FluidAudio 0.18.4 (Apache-2.0); see `runtime/enhance/THIRD_PARTY_NOTICES.md`.
  The canonical pin is `experiments/localvqe/MODEL_LOCK.json`; a test cross-checks the
  application's copy against it.

## Finder Services decoder

The Finder Services decoder bundles unmodified FFmpeg 8.1.3 from the official
`https://ffmpeg.org/releases/ffmpeg-8.1.3.tar.xz` source archive (SHA-256
`7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3`). It is
built as an LGPL 2.1-or-later dynamically linked executable with GPL, nonfree,
version-3, network, FFplay, and FFprobe support disabled. It targets arm64 macOS 15.0,
matching the app deployment floor. The exact source archive,
LGPL text, and configure arguments ship under
`Contents/Resources/ThirdParty/FFmpeg/`. See `scripts/build-finder-decoder.sh`.
