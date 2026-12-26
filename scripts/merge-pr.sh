#!/usr/bin/env bash
# Squash-merges a pull request, but only when scripts/check.sh passed on this Mac.
# Use it instead of `gh pr merge`:  scripts/merge-pr.sh <number>...
#
# One whose head commit has a successful `local-check` status (posted by check.sh or the pre-push hook) merges at once.
# Without one, or with several numbers, it puts them on top of main in that order, runs check.sh once on the result, and
# then squash-merges each one by itself. One that is a draft, closed or in conflict is left out and named. Merging never
# happens on a failure.
#
# That check runs in a tree that stays between runs, so it builds only what changed. One run uses it at a time.
set -euo pipefail
cd "$(dirname "$0")/.."
number="${1:-}"
for argument in "${@:-}"; do
  if [[ ! "$argument" =~ ^[0-9]+$ ]]; then echo "usage: scripts/merge-pr.sh <pull request number>..." >&2; exit 2; fi
done

# GitHub's API lags right after a push or a status post, so the PR head and the status are read a few times, with a
# short bounded wait, before "no status" is believed. SIDEA_MERGE_ATTEMPTS and SIDEA_MERGE_INTERVAL tune the wait.
attempts="${SIDEA_MERGE_ATTEMPTS:-4}"
interval="${SIDEA_MERGE_INTERVAL:-3}"

read_pr() { read -r state draft head mergeable < <(gh pr view "$number" --json state,isDraft,headRefOid,mergeable --jq '[.state, .isDraft, .headRefOid, .mergeable] | @tsv'); }

# The repository's own squash message copies every commit message, co-author and session lines included, onto main.
squash() {
  local title
  title="$(gh pr view "$number" --json title --jq .title)"
  gh pr merge "$number" --squash --match-head-commit "$1" --subject "$title (#$number)" --body ""
}

# A run that is still going is waited for: two builds at once are slower than one after the other. A run that was killed
# leaves its lock, and a person removes it, because two waiting runs could each think they had taken it over.
take_lock() {
  local lock="$1" holder told=""
  until mkdir "$lock" 2>/dev/null; do
    holder="$(cat "$lock/pid" 2>/dev/null || true)"
    if [[ -z "$holder" ]]; then sleep 1; holder="$(cat "$lock/pid" 2>/dev/null || true)"; fi # it is written just after the folder is made
    if [[ ! -d "$lock" ]]; then continue; fi
    if [[ -z "$holder" ]] || ! kill -0 "$holder" 2>/dev/null; then
      # It may have ended just now, and another waiting run taken the lock: only one that stays as it is was left behind.
      sleep 1
      if [[ ! -d "$lock" || "$(cat "$lock/pid" 2>/dev/null || true)" != "$holder" ]]; then continue; fi
      echo "merge-pr.sh: the run that locked the merge tree was killed. Make sure none of its builds still runs in ${lock%.lock}, remove $lock and run this again." >&2
      return 1
    fi
    if [[ -z "$told" ]]; then echo "merge-pr.sh: waiting for the merge that is running now (process $holder)."; told=1; fi
    sleep "$interval"
  done
  # shellcheck disable=SC2064
  trap "rm -rf $(printf %q "$lock")" EXIT
  # Bash runs this once the command it waits for has ended, so stopping this script alone keeps the lock until then.
  trap 'exit 143' TERM HUP INT
  echo $$ >"$lock/pid"
}

# Not under $TMPDIR, for the reason in check.sh.
merge_together() {
  local proof tree base tested i try numbers=() shas=()
  proof="$(git rev-parse --path-format=absolute --git-common-dir)/sidea-local-check"
  tree="$proof/trees/together"
  mkdir -p "$proof/trees"
  take_lock "$tree.lock"
  git fetch -q origin main
  base="$(git rev-parse origin/main)" # another worktree's fetch can move origin/main while this runs
  if [[ -e "$tree/.git" ]]; then git -C "$tree" reset -q --hard && git -C "$tree" clean -qfd && git -C "$tree" checkout -q --detach "$base"
  else git worktree prune && git worktree add -q --detach "$tree" "$base"; fi
  for number in "$@"; do
    read_pr
    if [[ "$state" != OPEN ]]; then echo "merge-pr.sh: left out #$number: it is $state." >&2; continue; fi
    if [[ "$draft" == true ]]; then echo "merge-pr.sh: left out #$number: it is a draft." >&2; continue; fi
    # GitHub does not merge CHANGELOG.md line by line as this clone does, so it can refuse what merges here.
    if [[ "$mergeable" == CONFLICTING ]]; then echo "merge-pr.sh: left out #$number: GitHub says it conflicts with main. Merge origin/main into it." >&2; continue; fi
    git fetch -q origin "pull/$number/head"
    if [[ "$(git rev-parse FETCH_HEAD)" != "$head" ]]; then echo "merge-pr.sh: left out #$number: it was just pushed to." >&2; continue; fi
    if git -C "$tree" merge -q --squash "$head" >/dev/null 2>&1 && git -C "$tree" commit -qm "#$number"; then numbers+=("$number"); shas+=("$head")
    else
      echo "merge-pr.sh: left out #$number: it conflicts with main or one before it, or changes nothing." >&2
      git -C "$tree" reset -q --hard
    fi
  done
  if [[ ${#numbers[@]} == 0 ]]; then echo "merge-pr.sh: nothing left to merge." >&2; return 1; fi
  git -C "$tree" clean -qfd # a build product that one of them no longer ignores would count as an uncommitted change
  tested="$(git -C "$tree" rev-parse HEAD)"
  echo "merge-pr.sh: checking main with ${numbers[*]/#/#} together."
  if ! git -C "$tree" diff --quiet "$base" HEAD -- relay; then npm --prefix "$tree/relay" ci --no-audit --no-fund >/dev/null; fi
  (cd "$tree" && ./scripts/check.sh)
  if [[ ! -f "$proof/$tested" ]]; then echo "merge-pr.sh: check.sh recorded no pass; the line above says why. Not merging." >&2; return 1; fi
  for i in "${!numbers[@]}"; do
    number="${numbers[$i]}"
    # GitHub works out again whether a pull request can merge each time main moves, and refuses until it has.
    try=1
    until squash "${shas[$i]}"; do
      if read_pr && [[ "$head" != "${shas[$i]}" ]]; then echo "merge-pr.sh: #$number was pushed to during the check, so neither it nor those after it were merged: ${numbers[*]:$i}" >&2; return 1; fi
      # GitHub can report an error for a merge that went through.
      if [[ "$state" == MERGED ]]; then break; fi
      if [[ "$state" == CLOSED || "$draft" == true ]]; then echo "merge-pr.sh: #$number was closed or made a draft during the check, so neither it nor those after it were merged: ${numbers[*]:$i}" >&2; return 1; fi
      if [[ "$mergeable" == CONFLICTING ]]; then echo "merge-pr.sh: GitHub says #$number conflicts with what landed before it, so neither it nor those after it were merged: ${numbers[*]:$i}. Merge origin/main into it." >&2; return 1; fi
      if [[ "$try" -ge $((attempts * 5)) ]]; then echo "merge-pr.sh: #$number did not merge, so those after it were not tried: ${numbers[*]:$i}" >&2; return 1; fi
      try=$((try + 1))
      sleep "$interval"
    done
    echo "merge-pr.sh: merged #$number."
  done
  git fetch -q origin main
  if ! git diff --quiet "$tested" origin/main; then echo "merge-pr.sh: main is not exactly what was checked: something else landed meanwhile." >&2; fi
}

if [[ $# -gt 1 ]]; then merge_together "$@"; exit; fi
read_pr
sha="$head"
if [[ "$state" != OPEN ]]; then echo "merge-pr.sh: #$number is $state, not open." >&2; exit 1; fi
if [[ "$draft" == true ]]; then echo "merge-pr.sh: #$number is a draft." >&2; exit 1; fi
if [[ "$mergeable" == CONFLICTING ]]; then echo "merge-pr.sh: GitHub says #$number conflicts with main. Merge origin/main into it." >&2; exit 1; fi

require_same_head() {
  read_pr
  if [[ "$head" != "$sha" ]]; then
    echo "merge-pr.sh: the head of #$number changed from $sha to $head while this ran (a new push, or GitHub was still catching up). Nothing was merged; run it again." >&2
    exit 1
  fi
}

# The combined status keeps only the newest state per context.
local_check_passed() {
  [[ "$(gh api "repos/{owner}/{repo}/commits/$sha/status" --jq '[.statuses[] | select(.context == "local-check") | .state] | first // ""')" == success ]]
}

local_check_settled() {
  local try=1
  while :; do
    if local_check_passed; then return 0; fi
    if [[ "$try" -ge "$attempts" ]]; then return 1; fi
    try=$((try + 1))
    sleep "$interval"
    require_same_head
  done
}

if local_check_settled; then
  echo "merge-pr.sh: $sha already has a successful local-check status."
else
  echo "merge-pr.sh: $sha has no successful local-check status, so checking it here first."
  merge_together "$number"
  exit
fi

squash "$sha"
