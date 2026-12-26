#!/bin/bash
# Finish a release whose app was signed and notarized but whose run stopped before the update feed. Uses the dist/ that
# run left on the release runner: checks it again, then makes the patches and signs the feed. Builds and notarizes nothing.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${BUILT_COMMIT:?The commit dist/ was built from}"
: "${APPLE_TEAM_ID:?Personal Apple Developer team required}"
: "${SPARKLE_PRIVATE_KEY:?Missing credential: SPARKLE_PRIVATE_KEY}"
sparkle_key="$SPARKLE_PRIVATE_KEY"
unset SPARKLE_PRIVATE_KEY
umask 077
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/sidea-feed.XXXXXX")"
trap 'rm -rf "$work"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
umask 022
found="$(cat dist/built-commit 2>/dev/null || true)"
[[ "$found" == "$BUILT_COMMIT" ]] || { echo "dist/ was built from ${found:-an unknown commit}, not $BUILT_COMMIT. Run the whole release instead." >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' scripts/Info.plist)
name="dist/SideA-$version-macOS-universal"
python3 scripts/verify-downloads.py
# What goes public is what's inside the archives, so each is opened and checked, not only the app beside them.
mkdir "$work/zip" "$work/txz"
ditto -x -k "$name.zip" "$work/zip"
tar -xJf "$name.tar.xz" -C "$work/txz"
team="=anchor apple generic and certificate leaf[subject.OU] = \"$APPLE_TEAM_ID\""
for app in "$work/zip/Side A.app" "$work/txz/Side A.app"; do
  python3 scripts/verify-bundle.py "$app" --architectures arm64 x86_64
  codesign --verify --deep --strict -R "$team" "$app"
  xcrun stapler validate "$app"
done
codesign --verify --strict -R "$team" "$name.dmg"
xcrun stapler validate "$name.dmg"
swift package resolve
export SPARKLE_PRIVATE_KEY_FILE="$work/sparkle.key"
(umask 077 && printf '%s' "$sparkle_key" > "$SPARKLE_PRIVATE_KEY_FILE")
unset sparkle_key
./scripts/build-appcast.sh
