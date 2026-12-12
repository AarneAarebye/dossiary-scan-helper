#!/bin/bash
# Runs the unit tests. Newer Command Line Tools keep the Swift Testing macro plugin in
# usr/lib/swift/host/plugins/testing/, where SwiftPM doesn't look; pass that folder when it exists.
# Ends with one plain sentence about the result (Swift Testing's own last line counts "suites", which this project
# doesn't use).
set -uo pipefail
cd "$(dirname "$0")/.."
PLUGINS="$(xcode-select -p)/usr/lib/swift/host/plugins/testing"
ARGS=()
[ -d "$PLUGINS" ] && ARGS=(-Xswiftc -plugin-path -Xswiftc "$PLUGINS")
OUT=$(mktemp)
ESC=$(printf '\033')
trap 'rm -f "$OUT"' EXIT
swift test ${ARGS[@]+"${ARGS[@]}"} "$@" 2>&1 | tee "$OUT"
status=${PIPESTATUS[0]}

# "Test run with 312 tests in 0 suites passed after 27.332 seconds."
# "Test run with 312 tests in 0 suites failed after 20.292 seconds with 1 issue."
line=$(sed "s/${ESC}\[[0-9;]*m//g" "$OUT" | grep -E 'Test run with [0-9]+ tests? ' | tail -1)
count=$(sed -nE 's/.*Test run with ([0-9]+) tests?.*/\1/p' <<<"$line")
seconds=$(sed -nE 's/.* after ([0-9.]+) seconds.*/\1/p' <<<"$line")
failed=$(sed "s/${ESC}\[[0-9;]*m//g" "$OUT" | grep -cE '✘ Test [^ ]+\(.*\) failed after')
echo
if [ -z "$line" ]; then
  echo "The tests didn't run: see the build output above."
elif [ "$status" -eq 0 ]; then
  echo "All $count tests passed in $seconds seconds."
else
  echo "$failed of $count tests failed (after $seconds seconds): see the ✘ lines above."
fi
exit "$status"
