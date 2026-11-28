#!/bin/bash
# `swift test` under a watchdog, for CI.
#
# A pseudo-terminal makes XCTest's output line-buffered, so a partial log names the
# test that was running instead of stopping at an arbitrary buffer boundary. If the
# run has not finished within the limit, every xctest process is sampled (all thread
# stacks land in the log) and killed: a hung test then fails the step with evidence
# instead of waiting for the job timeout.
#
# Usage: ci-swift-test.sh [swift test arguments]
# Environment: SWIFT_TEST_LIMIT_SECONDS (default 480).
set -u

limit="${SWIFT_TEST_LIMIT_SECONDS:-480}"
out="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-test.XXXXXX")"
diag="$out.diag"
script -q /dev/null swift test "$@" < /dev/null > "$out" 2>&1 &
runner=$!
# The watchdog polls instead of sleeping the whole limit, so it leaves on its own
# when the run ends, and keeps its evidence in a file: inheriting the caller's
# stdout would let it hold the caller's pipeline open after the run has ended.
(
  deadline=$((SECONDS + limit))
  while [ "$SECONDS" -lt "$deadline" ]; do
    kill -0 "$runner" 2>/dev/null || exit 0
    sleep 1
  done
  {
    echo "::warning::swift test did not finish within ${limit}s; sampling the hung test process"
    for pid in $(pgrep -x xctest); do
      echo "--- sample of xctest $pid ---"
      sample "$pid" 3 2>/dev/null | sed -n '1,260p'
    done
  } > "$diag" 2>&1
  pkill -x xctest 2>/dev/null
  pkill -P "$runner" 2>/dev/null
  kill "$runner" 2>/dev/null
) >/dev/null 2>&1 &
wait "$runner"; code=$?
# The pty adds carriage returns and control sequences; neither belongs in a log.
tr -d '\r' < "$out" | sed -E $'s/\x1b\\[[0-9;?]*[a-zA-Z]//g'
[ -f "$diag" ] && cat "$diag"
rm -f "$out" "$diag"
exit "$code"
