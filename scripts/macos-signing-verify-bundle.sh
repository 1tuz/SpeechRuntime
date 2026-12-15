#!/usr/bin/env bash
# Verify a built .app against ~/.agents/macos-signing-policy.json (release gate).
set -euo pipefail

POLICY="${MACOS_SIGNING_POLICY:-$HOME/.agents/macos-signing-policy.json}"
GUARD="$HOME/.agents/bin/macos-signing-guard"

usage() {
  echo "usage: macos-signing-verify-bundle.sh APP.app [--bundle-id ID] [--require-dr]" >&2
  exit 1
}

[[ $# -ge 1 ]] || usage
APP="$1"
shift
BUNDLE_ID=""
REQUIRE_DR=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
    --require-dr) REQUIRE_DR=1; shift ;;
    *) usage ;;
  esac
done

[[ -d "$APP" ]] || { echo "not an app bundle: $APP" >&2; exit 1; }
command -v jq >/dev/null || { echo "jq required" >&2; exit 1; }

if [[ -z "$BUNDLE_ID" ]]; then
  BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)"
fi
[[ -n "$BUNDLE_ID" ]] || { echo "missing bundle id" >&2; exit 1; }

IDENTITY="$(jq -r --arg id "$BUNDLE_ID" '.bundle_registry[$id].identity_override // .signing_identity' "$POLICY")"
SHA1="$(jq -r --arg id "$BUNDLE_ID" '.bundle_registry[$id].certificate_sha1_override // .certificate_sha1' "$POLICY")"
SHA256="$(jq -r --arg id "$BUNDLE_ID" '.bundle_registry[$id].certificate_sha256_override // .certificate_sha256' "$POLICY")"

AUTH="$(codesign -dv --verbose=4 "$APP" 2>&1)"
if [[ "$AUTH" == *"Signature=adhoc"* ]]; then
  echo "::error::adhoc signature on $APP — release forbidden" >&2
  exit 1
fi

echo "$AUTH"
if ! echo "$AUTH" | grep -qi "Authority=${IDENTITY}"; then
  if ! echo "$AUTH" | grep -qi "${SHA1}"; then
    echo "::error::signing identity must be ${IDENTITY} (SHA-1 ${SHA1})" >&2
    exit 1
  fi
fi

if ! codesign --verify --deep --strict "$APP" 2>/dev/null; then
  echo "::error::codesign --verify --deep --strict failed" >&2
  exit 1
fi

while IFS= read -r -d '' MACHO; do
  file -b "$MACHO" | grep -q 'Mach-O' || continue
  NESTED_AUTH="$(codesign -dv --verbose=4 "$MACHO" 2>&1)"
  if [[ "$NESTED_AUTH" == *"Signature=adhoc"* ]]; then
    echo "::error::nested adhoc: ${MACHO#"$APP"/}" >&2
    exit 1
  fi
  codesign --verify --strict "$MACHO" 2>/dev/null || {
    echo "::error::nested verify failed: ${MACHO#"$APP"/}" >&2
    exit 1
  }
done < <(find "$APP/Contents" -type f -print0)

INFO_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
[[ "$INFO_ID" == "$BUNDLE_ID" ]] || {
  echo "::error::CFBundleIdentifier '$INFO_ID' != expected '$BUNDLE_ID'" >&2
  exit 1
}

DR_FILE="$(jq -r --arg id "$BUNDLE_ID" '.bundle_registry[$id].designated_requirement_file // empty' "$POLICY")"
if [[ -n "$DR_FILE" ]]; then
  DR_FILE="${DR_FILE/#\~/$HOME}"
  if [[ "$REQUIRE_DR" -eq 1 || -s "$DR_FILE" ]]; then
  CURRENT="$(codesign -dr - "$APP" 2>/dev/null || true)"
    if [[ -s "$DR_FILE" ]]; then
      GOLDEN="$(<"$DR_FILE")"
      if [[ "$CURRENT" != "$GOLDEN" ]]; then
        echo "::error::Designated Requirement changed for $BUNDLE_ID" >&2
        echo "expected:" >&2
        echo "$GOLDEN" >&2
        echo "got:" >&2
        echo "$CURRENT" >&2
        exit 1
      fi
    elif [[ "$REQUIRE_DR" -eq 1 ]]; then
      echo "::error::golden DR missing at $DR_FILE (run macos-signing-guard capture-dr)" >&2
      exit 1
    fi
  fi
fi

# Pin the leaf of the actual signature, including on machines without its private key.
CERT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sr-cert.XXXXXX")"
trap 'rm -rf "$CERT_DIR"' EXIT
codesign -d --extract-certificates="$CERT_DIR/leaf" "$APP"
ACTUAL_SHA256="$(shasum -a 256 "$CERT_DIR/leaf0" | awk '{print toupper($1)}')"
if [[ "$ACTUAL_SHA256" != "$(printf '%s' "$SHA256" | tr '[:lower:]' '[:upper:]')" ]]; then
  echo "::error::unexpected signing certificate SHA-256 for $BUNDLE_ID" >&2
  exit 1
fi

echo "macos-signing-verify-bundle: OK ($BUNDLE_ID)"