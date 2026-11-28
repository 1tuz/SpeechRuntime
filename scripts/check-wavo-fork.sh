#!/bin/bash
set -euo pipefail
sr_repo="$(cd "$(dirname "$0")/.." && pwd)"
sr_wavo="$(cd "$sr_repo/.." && pwd)/wavo"
[[ -f "$sr_wavo/src/gigaam4/mod.rs" ]] || {
  echo 'Missing patched sibling wavo checkout; apply the companion Wavo patch first.' >&2
  exit 2
}
# Build-time validation only. Python is not bundled or launched at inference.
cargo metadata --manifest-path "$sr_repo/runtime/worker/Cargo.toml" --locked --no-deps --format-version 1 |
  python3 -c 'import json,pathlib,sys
metadata=json.load(sys.stdin)
worker=next(p for p in metadata["packages"] if p["name"]=="sr-worker")
dependency=next(d for d in worker["dependencies"] if d["name"]=="wavo")
expected=pathlib.Path(sys.argv[1]).resolve()
assert dependency.get("source") is None, "wavo must not resolve from crates.io or an unreviewed remote"
assert pathlib.Path(dependency["path"]).resolve()==expected, "unexpected wavo checkout"
assert dependency["req"]=="^0.6.0", "unexpected Wavo API version"
print("Wavo fork binding verified:", expected)
' "$sr_wavo"
