#!/usr/bin/env bash
# Runs the bridge tests the way every gate needs them: on python3, and again on macOS's own /usr/bin/python3 when that is
# Python 3.9, which is what the app runs the bridge with and the oldest it supports. Arguments go to unittest (e.g. -v).
# check.sh, local-ci.sh and the hosted workflow all call this, so the version rule lives here only.
# Each test file is a process of its own, SIDEA_TEST_JOBS (6) at a time: they mostly wait for programs they start. A
# file that fails gets one more go with nothing beside it and must pass there, like a Swift test in test-swift.sh.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" == --one ]]; then # --one <folder for logs> <python> <file>: what xargs runs below
  log="$(mktemp "$2/log.XXXXXX")"
  if "$3" -m unittest discover -s bridge/tests -p "$4" >"$log" 2>&1; then echo "$3 $4: $(grep '^Ran ' "$log")"
  else cat "$log"; printf '%s\t%s\n' "$3" "$4" >>"$2/failed"; fi
  exit 0
fi
pythons=(python3)
if [[ "$(/usr/bin/python3 -c 'import sys; print(sys.version_info[:2] == (3, 9))' 2>/dev/null)" == True ]]; then pythons+=(/usr/bin/python3); fi
logs="$(mktemp -d)"
trap 'rm -rf "$logs"' EXIT
# Longest file first, so it doesn't run alone at the end.
for python in "${pythons[@]}"; do
  wc -l bridge/tests/test_*.py | sort -rn | awk -v python="$python" '$2 ~ /\.py$/ { sub(".*/", "", $2); print python; print $2 }'
done | xargs -n 2 -P "${SIDEA_TEST_JOBS:-6}" ./scripts/test-bridge.sh --one "$logs"
if [[ -s "$logs/failed" ]]; then
  echo "test-bridge.sh: failed beside the others, now run alone: $(cut -f2 "$logs/failed" | sort -u | tr '\n' ' ')" >&2
  while IFS=$'\t' read -r python file; do
    "$python" -m unittest discover -s bridge/tests -p "$file" "$@" </dev/null
  done <"$logs/failed"
fi
