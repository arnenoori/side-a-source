#!/bin/bash
# Run after notarization. Publish all release artifacts (including .tar.xz and .delta) before deploying the generated feed.
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' scripts/Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' scripts/Info.plist)
python3 scripts/check-release.py "v$version"
rm -f dist/*.delta
python3 scripts/verify-downloads.py
: "${SPARKLE_TOOLS:=.build/artifacts/sparkle/Sparkle/bin}"
: "${SPARKLE_ACCOUNT:=com.arnenoori.sidea}"
: "${SIDEA_APPCAST_HISTORY:=.build/appcast-history}"
: "${SIDEA_MAX_DELTAS:=10}"
: "${SIDEA_MAX_VERSIONS:=5}"
: "${SIDEA_RELEASE_REPO:=arnenoori/side-a-releases}"

archive="dist/SideA-$version-macOS-universal.tar.xz"
test -f "$archive"

folder=".build/appcast-$version"
rm -rf "$folder"
mkdir -p "$folder" "$SIDEA_APPCAST_HISTORY"

# Hydrate up to SIDEA_MAX_DELTAS prior signed archives and the current live appcast so generate_appcast
# builds BinaryDelta v4 (lzma) chains and preserves multi-version metadata.
if [[ "${SIDEA_SKIP_HISTORY_FETCH:-0}" != "1" ]] && command -v gh >/dev/null 2>&1; then
  python3 - "$SIDEA_RELEASE_REPO" "$SIDEA_APPCAST_HISTORY" "$SIDEA_MAX_DELTAS" "v$version" <<'PY'
import base64
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from urllib.request import urlopen

repo, history_dir, max_deltas, current_tag = sys.argv[1], Path(sys.argv[2]), int(sys.argv[3]), sys.argv[4]

def gh_json(path):
    result = subprocess.run(["gh", "api", path], capture_output=True, text=True, check=False)
    if result.returncode != 0:
        return None
    return json.loads(result.stdout)

feed_obj = gh_json(f"repos/{repo}/contents/appcast.xml?ref=main")
if feed_obj and feed_obj.get("content"):
    (history_dir / "appcast.xml").write_bytes(base64.b64decode(feed_obj["content"]))

releases = gh_json(f"repos/{repo}/releases?per_page=30") or []
fetched = 0
for release in releases:
    if fetched >= max_deltas:
        break
    if release.get("draft") or release.get("prerelease") or release.get("tag_name") == current_tag:
        continue
    assets = {a["name"]: a["browser_download_url"] for a in release.get("assets", [])}
    sums_url = assets.get("SHA256SUMS.txt")
    if not sums_url:
        continue
    candidate = next((n for n in assets if n.endswith("-macOS-universal.tar.xz")), None)
    if not candidate:
        candidate = next((n for n in assets if n.endswith("-macOS-universal.zip")), None)
    if not candidate:
        continue
    target = history_dir / candidate
    with urlopen(sums_url, timeout=30) as resp:
        sums_text = resp.read().decode("utf-8", errors="replace")
    expected_sha = None
    for line in sums_text.splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
        if match and match.group(2) == candidate:
            expected_sha = match.group(1)
            break
    if not expected_sha:
        continue
    if target.is_file() and hashlib.sha256(target.read_bytes()).hexdigest() == expected_sha:
        fetched += 1
        continue
    tmp = target.with_suffix(target.suffix + ".tmp")
    with urlopen(assets[candidate], timeout=120) as resp:
        data = resp.read()
    if hashlib.sha256(data).hexdigest() != expected_sha:
        continue
    tmp.write_bytes(data)
    tmp.replace(target)
    fetched += 1
PY
fi

# Record each historical archive's original release download URL before generate_appcast rewrites --download-url-prefix.
history_urls_json="$folder/.history-urls.json"
python3 - "$SIDEA_APPCAST_HISTORY" "$history_urls_json" "$SIDEA_RELEASE_REPO" <<'PY'
import json
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

history_dir, out_path, repo = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
urls = {}
prior_feed = history_dir / "appcast.xml"
if prior_feed.is_file():
    try:
        for item in ET.parse(prior_feed).findall("./channel/item"):  # noqa: S314 -- local appcast history
            enc = item.find("enclosure")
            if enc is None:
                continue
            url = enc.get("url", "")
            if url:
                urls[url.rsplit("/", 1)[-1]] = url
    except ET.ParseError:
        pass

for archive in list(history_dir.glob("SideA-*-macOS-universal.tar.xz")) + list(history_dir.glob("SideA-*-macOS-universal.zip")):
    if archive.name in urls:
        continue
    match = re.fullmatch(r"SideA-(.+)-macOS-universal\.(?:tar\.xz|zip)", archive.name)
    if match:
        urls[archive.name] = f"https://github.com/{repo}/releases/download/v{match.group(1)}/{archive.name}"

Path(out_path).write_text(json.dumps(urls, sort_keys=True), encoding="utf-8")
PY

if [[ -f "$SIDEA_APPCAST_HISTORY/appcast.xml" ]]; then
  cp "$SIDEA_APPCAST_HISTORY/appcast.xml" "$folder/appcast.xml"
fi
shopt -s nullglob
for prior in "$SIDEA_APPCAST_HISTORY"/SideA-*-macOS-universal.tar.xz "$SIDEA_APPCAST_HISTORY"/SideA-*-macOS-universal.zip; do
  base="$(basename "$prior")"
  if [[ "$base" != "$(basename "$archive")" ]]; then
    cp "$prior" "$folder/$base"
  fi
done
shopt -u nullglob

cp "$archive" "$folder/"
cp "releases/v$version.md" "$folder/SideA-$version-macOS-universal.md"

key_args=(--account "$SPARKLE_ACCOUNT")
if [[ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then key_args=(--ed-key-file "$SPARKLE_PRIVATE_KEY_FILE"); fi
"$SPARKLE_TOOLS/generate_appcast" "${key_args[@]}" \
  --versions "$build" \
  --maximum-deltas "$SIDEA_MAX_DELTAS" \
  --maximum-versions "$SIDEA_MAX_VERSIONS" \
  --delta-compression lzma \
  --embed-release-notes \
  --link "https://getsidea.com" \
  --download-url-prefix "https://github.com/$SIDEA_RELEASE_REPO/releases/download/v$version/" \
  "$folder"

# 1) Normalize delta filenames to GitHub-safe names (Sparkle derives "Side A84-83.delta" with a space).
# 2) Restore each retained historical item's release-specific download URL (generate_appcast applies --download-url-prefix
#    uniformly to every archive in the folder, which would otherwise point older builds at the newest release tag).
rewrote_feed=$(python3 - "$folder" "$history_urls_json" "$build" "$SIDEA_RELEASE_REPO" <<'PY'
import json
from pathlib import Path
import re
import sys
from urllib.parse import quote
import xml.etree.ElementTree as ET

folder = Path(sys.argv[1])
history_urls = json.loads(Path(sys.argv[2]).read_text(encoding="utf-8"))
current_build = sys.argv[3]
repo = sys.argv[4]
feed_path = folder / "appcast.xml"
feed_text = feed_path.read_text(encoding="utf-8")
changed = False

for delta in sorted(folder.glob("*.delta")):
    safe_name = re.sub(r"\s+", "", delta.name)
    if safe_name == delta.name:
        continue
    target = folder / safe_name
    if target.exists():
        raise SystemExit(f"Delta filename collision after normalization: {safe_name}")
    delta.rename(target)
    feed_text = feed_text.replace(quote(delta.name), safe_name).replace(delta.name, safe_name)
    changed = True

ns = {"sparkle": "http://www.andymatuschak.org/xml-namespaces/sparkle"}
root = ET.fromstring(feed_text)
for item in root.findall("./channel/item"):
    item_build = item.findtext("sparkle:version", namespaces=ns)
    short_ver = item.findtext("sparkle:shortVersionString", namespaces=ns)
    if not item_build or item_build == current_build:
        continue
    enc = item.find("enclosure")
    if enc is None:
        continue
    current_url = enc.get("url", "")
    filename = current_url.rsplit("/", 1)[-1]
    expected_url = history_urls.get(filename)
    if not expected_url and short_ver:
        expected_url = f"https://github.com/{repo}/releases/download/v{short_ver}/{filename}"
    if expected_url and current_url != expected_url:
        feed_text = feed_text.replace(f'url="{current_url}"', f'url="{expected_url}"', 1)
        changed = True

if changed:
    feed_path.write_text(feed_text, encoding="utf-8")
print("1" if changed else "0")
PY
)
rm -f "$history_urls_json"
if [[ "$rewrote_feed" == "1" ]]; then
  "$SPARKLE_TOOLS/sign_update" "${key_args[@]}" "$folder/appcast.xml"
fi

"$SPARKLE_TOOLS/sign_update" "${key_args[@]}" --verify "$folder/appcast.xml"

# Copy generated signed binary deltas into dist/ and refresh SHA256SUMS.txt to cover them.
rm -f dist/*.delta
shopt -s nullglob
deltas=("$folder"/*.delta)
if [[ ${#deltas[@]} -gt 0 ]]; then
  cp "${deltas[@]}" dist/
fi
shopt -u nullglob

(
  cd dist
  files=("SideA-$version-macOS-universal.zip" "SideA-$version-macOS-universal.dmg" "SideA-$version-macOS-universal.tar.xz")
  shopt -s nullglob
  for delta in *.delta; do files+=("$delta"); done
  shopt -u nullglob
  shasum -a 256 "${files[@]}" > SHA256SUMS.txt
)

python3 scripts/verify-downloads.py
python3 scripts/verify-appcast.py "$folder/appcast.xml" "$archive"
cp "$folder/appcast.xml" dist/appcast.xml
cp "$archive" "$SIDEA_APPCAST_HISTORY/$(basename "$archive")"
cp "$folder/appcast.xml" "$SIDEA_APPCAST_HISTORY/appcast.xml"
