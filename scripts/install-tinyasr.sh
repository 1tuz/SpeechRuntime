#!/bin/bash
# Explicit local install only. The regular DMG build does not ship GPL assets.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REV=bcf0eb100590d737f07952736d9391fa18d88c49
ASR_BLOB=b3c9fc7d8f0270eaeae847dfb85d43e81450308f
VAD_BLOB=a7c248644718ed29544de783889463a292995045
BASE="$HOME/Library/Application Support/SpeechRuntime/Models"
DEST="$BASE/tinyasr-en-ru-uk"
[[ "$(uname -s)" == Darwin && "$(uname -m)" == arm64 ]] || { echo 'Apple Silicon macOS required' >&2; exit 1; }
command -v cargo >/dev/null || { echo 'Install the Rust toolchain first.' >&2; exit 1; }
if launchctl print "gui/$(id -u)/com.speechruntime.agent" >/dev/null 2>&1; then
  echo 'Stop Speech Runtime before installing tinyasr.' >&2; exit 1
fi
mkdir -p "$BASE"
[[ ! -e "$DEST" ]] || { echo 'Remove the existing tinyasr installation in Settings first.' >&2; exit 1; }
TMP="$(mktemp -d "${TMPDIR:-/tmp}/sr-tinyasr.XXXXXXXX")"
STAGE="$(mktemp -d "$BASE/.tinyasr-stage.XXXXXXXX")"
trap 'rm -rf "$TMP" "$STAGE"' EXIT
# A shallow pinned checkout; only the recognizer, VAD and Rust sources are needed.
git init -q "$TMP/upstream"
git -C "$TMP/upstream" remote add origin https://github.com/dkaraush/tinyasr.git
git -C "$TMP/upstream" config remote.origin.promisor true
git -C "$TMP/upstream" config remote.origin.partialclonefilter blob:none
git -C "$TMP/upstream" fetch --depth=1 --filter=blob:none origin "$REV"
git -C "$TMP/upstream" sparse-checkout init --no-cone
git -C "$TMP/upstream" sparse-checkout set --no-cone /Cargo.toml /src/ /LICENSE /models/en-ru-uk.tzf.gz /models/silero_vad.onnx.gz
git -C "$TMP/upstream" checkout -q --detach "$REV"
[[ "$(git -C "$TMP/upstream" rev-parse HEAD)" == "$REV" ]]
[[ "$(git hash-object "$TMP/upstream/models/en-ru-uk.tzf.gz")" == "$ASR_BLOB" ]]
[[ "$(git hash-object "$TMP/upstream/models/silero_vad.onnx.gz")" == "$VAD_BLOB" ]]
cp -R "$ROOT/runtime/tinyasr-helper" "$TMP/helper"
# tinyasr has zero third-party dependencies. No registry access is necessary.
cargo build --offline --release --manifest-path "$TMP/helper/Cargo.toml"
install -m 700 "$TMP/helper/target/release/sr-tinyasr" "$STAGE/sr-tinyasr"
gzip -dc "$TMP/upstream/models/en-ru-uk.tzf.gz" > "$STAGE/model.tzf"
gzip -dc "$TMP/upstream/models/silero_vad.onnx.gz" > "$STAGE/silero_vad.onnx"
cp "$TMP/upstream/LICENSE" "$STAGE/LICENSE"
printf '%s\n' "$REV" > "$STAGE/revision"
# Rust is already locally signed by the Apple toolchain. Do not change the app's
# certificate or its TCC identity, and do not disable Gatekeeper or SIP.
"$STAGE/sr-tinyasr" --check "$STAGE/model.tzf" "$STAGE/silero_vad.onnx"
# Recheck after the build to avoid replacing an active model.
if launchctl print "gui/$(id -u)/com.speechruntime.agent" >/dev/null 2>&1; then
  echo 'Speech Runtime was started during installation; stop it and retry.' >&2; exit 1
fi
[[ ! -e "$DEST" ]]
mv "$STAGE" "$DEST"
printf 'Installed %s\nSelect tinyasr EN/RU/UK in Speech Runtime settings.\n' "$DEST"
