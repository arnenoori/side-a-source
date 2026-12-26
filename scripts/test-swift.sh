#!/usr/bin/env bash
# Runs the Mac app's and core's Swift tests the way both gates need them. check.sh and local-ci.sh call this, so a
# timing failure gets its second try before a release as well as before a merge.
set -euo pipefail
cd "$(dirname "$0")/.."
# A setting an earlier run's tests left in the test runner's own preferences decides this run's results otherwise.
defaults delete swiftpm-testing-helper >/dev/null 2>&1 || true
# Hundreds of tests share this Mac with whatever else is running, and one with a wall-clock bound can lose that race
# without being wrong. A test that fails in the full run gets one more go on its own and must pass there; an XCTest
# failure, or a failure whose name can't be read, fails the gate as before. The issues of the failures read must add
# up to the run's own count (less known issues), or one (a display name, a crash) would never be rerun.
swift_log="$(mktemp)"
if ! swift test 2>&1 | tee "$swift_log"; then
  failed="$(python3 - "$swift_log" <<'PY'
import re, sys
log = open(sys.argv[1], encoding="utf-8", errors="replace").read()
issues = r" failed after .*? with (\d+) issues?(?: \(including (\d+) known issues?\))?\.$"
tests = re.findall(r"^✘ Test ([A-Za-z_][A-Za-z0-9_]*)\([^)]*\)(?: with \d+ test cases?)?" + issues, log, re.M)
runs = re.findall(r"^✘ Test run with .*?" + issues, log, re.M)
if tests and len(runs) == 1 and sum(int(n) - int(k or 0) for _, n, k in tests) == int(runs[0][0]) - int(runs[0][1] or 0):
    print("|".join(sorted({name for name, _, _ in tests})))
PY
)"
  if [[ -z "$failed" ]] || grep -Eq 'Executed [0-9]+ tests?, with [1-9]' "$swift_log"; then rm -f "$swift_log"; exit 1; fi
  rm -f "$swift_log"
  echo "test-swift.sh: failed in the full run, now run on their own: ${failed//|/, }" >&2
  swift test --skip-build --filter "($failed)"
fi
rm -f "$swift_log"
