#!/bin/bash
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
UI="$(cd "$HERE/.." && pwd)"
ROOT="$(cd "$UI/../.." && pwd)"
OUT="${OUTPUT_DIR:-$ROOT/dist}"
APP="$OUT/Speech Runtime.app"
APP_ENTITLEMENTS="$UI/Resources/SpeechRuntimeApp.entitlements"
IDENTITY="${SIGNING_IDENTITY:--}"

[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || {
  echo 'Build requires an Apple Silicon Mac, Xcode 26+ and the repository Rust toolchain.' >&2; exit 2;
}
command -v cargo >/dev/null || { echo 'cargo is required to build the existing worker.' >&2; exit 2; }
SDK="$(xcrun --sdk macosx --show-sdk-version)"
[[ "${SDK%%.*}" -ge 26 ]] || { echo 'Liquid Glass requires the macOS 26 SDK or newer for this build.' >&2; exit 2; }

# No models, audio datasets or long-running benchmarks are downloaded/run during packaging.
bash "$ROOT/scripts/check-wavo-fork.sh"
swift build --package-path "$ROOT/runtime/daemon" -c release
cargo build --manifest-path "$ROOT/runtime/worker/Cargo.toml" --target-dir "$ROOT/runtime/worker/target" --locked --release --bin sr-worker --example sr-model-prepare --example sr-model-inspect
swift build --package-path "$UI" -c release
swift test --package-path "$UI" -q
UIBIN="$(swift build --package-path "$UI" -c release --show-bin-path)"
COREBIN="$(swift build --package-path "$ROOT/runtime/daemon" -c release --show-bin-path)"

mkdir -p "$OUT"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$UIBIN/SpeechRuntimeApp" "$APP/Contents/MacOS/"
cp "$COREBIN/speech-runtime" "$COREBIN/sr" "$APP/Contents/MacOS/"
cp "$ROOT/runtime/worker/target/release/sr-worker" "$ROOT/runtime/worker/target/release/examples/sr-model-prepare" "$ROOT/runtime/worker/target/release/examples/sr-model-inspect" "$APP/Contents/MacOS/"
cp "$UI/Resources/Info.plist" "$APP/Contents/Info.plist"
# This is a public GitHub App Client ID, never a secret. Unconfigured builds
# continue to run locally and can download a published dictionary without auth.
if [[ -n "${COMMUNITY_GITHUB_CLIENT_ID:-}" ]]; then
  /usr/libexec/PlistBuddy -c "Add :CommunityGitHubClientID string $COMMUNITY_GITHUB_CLIENT_ID" "$APP/Contents/Info.plist"
fi
RESOURCE="$UIBIN/SpeechRuntimeMenu_SpeechRuntimeApp.bundle"
[[ -d "$RESOURCE" ]] || { echo "Missing SwiftPM resource bundle: $RESOURCE" >&2; exit 1; }
ditto "$RESOURCE" "$APP/Contents/Resources/SpeechRuntimeMenu_SpeechRuntimeApp.bundle"
# KeyboardShortcuts uses Bundle.module for Recorder UI strings; link the SPM
# resource bundle into the app or opening Settings → Shortcuts traps at init.
KEYBOARD_SHORTCUTS_BUNDLE="$UIBIN/KeyboardShortcuts_KeyboardShortcuts.bundle"
[[ -d "$KEYBOARD_SHORTCUTS_BUNDLE" ]] || {
  echo "Missing KeyboardShortcuts resource bundle: $KEYBOARD_SHORTCUTS_BUNDLE" >&2; exit 1;
}
ditto "$KEYBOARD_SHORTCUTS_BUNDLE" "$APP/Contents/Resources/KeyboardShortcuts_KeyboardShortcuts.bundle"
for LOCALE in en ru; do
  mkdir -p "$APP/Contents/Resources/$LOCALE.lproj"
  cp "$UI/Resources/$LOCALE.lproj/ServicesMenu.strings" "$APP/Contents/Resources/$LOCALE.lproj/"
done
cp "$UI/SOURCES.md" "$APP/Contents/Resources/"
if [[ -f "$ROOT/LICENSE" ]]; then cp "$ROOT/LICENSE" "$APP/Contents/Resources/PROJECT_LICENSE"; fi
bash "$HERE/build-finder-decoder.sh" "$APP"
xcrun swift "$HERE/make-icon.swift" "$APP/Contents/Resources/AppIcon.icns"
plutil -lint "$APP/Contents/Info.plist"

sign_one() {
  local target="$1"
  local -a args=(--force)
  if [[ "$IDENTITY" == - ]]; then
    args+=(--sign -)
  else
    args+=(--options runtime --timestamp --sign "$IDENTITY")
  fi
  if [[ $# -ge 2 ]]; then args+=(--entitlements "$2"); fi
  codesign "${args[@]}" "$target"
}
for NAME in sr-worker sr-model-prepare sr-model-inspect speech-runtime sr SpeechRuntimeApp; do
  if [[ "$NAME" == SpeechRuntimeApp ]]; then
    sign_one "$APP/Contents/MacOS/$NAME" "$APP_ENTITLEMENTS"
  else
    sign_one "$APP/Contents/MacOS/$NAME"
  fi
done
for LIBRARY in "$APP/Contents/Frameworks"/lib*.dylib; do
  [[ ! -L "$LIBRARY" ]] || continue
  sign_one "$LIBRARY"
done
# The self-signed release identity has no Apple Team ID. Limit the library
# validation exception to the decoder that loads our bundled FFmpeg dylibs.
sign_one "$APP/Contents/MacOS/sr-media-decode" "$UI/Resources/MediaDecoder.entitlements"
sign_one "$APP" "$APP_ENTITLEMENTS"
codesign --verify --deep --strict "$APP"
"$APP/Contents/MacOS/sr-media-decode" -version >/dev/null

# Check the signed app's resource lookup before packaging it.
"$APP/Contents/MacOS/SpeechRuntimeApp" --check-packaged-resources

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/speech-runtime-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Speech Runtime.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname 'Speech Runtime' -srcfolder "$STAGE" -format UDZO -ov "$OUT/SpeechRuntime-macos-arm64.dmg"
shasum -a 256 "$OUT/SpeechRuntime-macos-arm64.dmg" > "$OUT/SpeechRuntime-macos-arm64.dmg.sha256"
printf '\nBuilt: %s\nDMG: %s\n' "$APP" "$OUT/SpeechRuntime-macos-arm64.dmg"
if [[ "$IDENTITY" == - ]]; then
  echo 'Local ad-hoc build. Developer ID signing/notarization is still required for public distribution.'
fi
