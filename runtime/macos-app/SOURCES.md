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

The primary model is GigaAM v4 E2E RNN-T Q8, downloaded from the
`model-gigaam-v4-q8` GitHub release. The artifact was converted
from `ai-sage/GigaAM-v4` revision
`9fe3ebf50c9e0cce5eed60d546938632238b6a96` (MIT) using the Wavo fork
converter at `4f98318b2d6ea0b8dc2ffda07e3c4e8a5ad8ff19`. The download is
checked against the pinned size and digest and validated by `sr-model-inspect`.
Local imports must satisfy the app's selected model identity and artifact verification policy.

## Optional component provenance

Every optional asset is pinned by immutable revision, exact size and SHA-256, and is
installed only on an explicit user action; none is bundled with the application.

## Finder Services decoder

The Finder Services decoder bundles FFmpeg 8.1.3 from the official
`https://ffmpeg.org/releases/ffmpeg-8.1.3.tar.xz` source archive (SHA-256
`7138d28c96d9d3e3af4ee3d8cad72741f8ffb40da90c1112235dea3ecd3178a3`). It is
modified by `runtime/macos-app/patches/ffmpeg-8.1.3-local.patch` to fix an uninitialized MOV
`chnl` return, compile the raw data-demuxer helper only when enabled, initialize a configuration-
dependent parser value, and remove an obsolete Darwin linker option. It is built as an LGPL
2.1-or-later dynamically linked executable with GPL, nonfree,
version-3, network, FFplay, and FFprobe support disabled. It targets arm64 macOS 15.0,
matching the app deployment floor. The exact upstream archive, patch, LGPL text, build script, and
configure arguments ship under `Contents/Resources/ThirdParty/FFmpeg/` as corresponding source
materials. To reproduce the bundled build, pass an app-shaped destination to the shipped build
script; it uses the adjacent archive and patch without fetching different source. See
`scripts/build-finder-decoder.sh`.
