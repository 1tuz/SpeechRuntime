#!/usr/bin/env bash
# Verify the exact disk image that will be uploaded to GitHub Releases.
set -euo pipefail
image="${1:?expected a DMG path}"
version="${2:?expected an app version}"
mount_dir="$(mktemp -d "${TMPDIR:-/tmp}/sr-release.XXXXXX")"
trap 'rmdir "$mount_dir"' EXIT
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$mount_dir" "$image"
trap 'hdiutil detach -quiet "$mount_dir" && rmdir "$mount_dir"' EXIT
app="$mount_dir/Speech Runtime.app"
actual="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
if [[ "$actual" != "$version" ]]; then
  echo "::error::DMG contains version $actual, expected $version" >&2
  exit 1
fi
bash scripts/macos-signing-verify-bundle.sh "$app" --bundle-id com.speechruntime.app --require-dr
