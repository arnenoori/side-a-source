#!/usr/bin/env python3
"""Require the checksum manifest to cover the public downloads (ZIP, DMG, TAR.XZ) and any generated deltas."""
import hashlib
from pathlib import Path
import plistlib
import re

root = Path(__file__).resolve().parent.parent
version = plistlib.loads((root / "scripts/Info.plist").read_bytes())["CFBundleShortVersionString"]
dist = root / "dist"
required = {f"SideA-{version}-macOS-universal.{extension}" for extension in ("zip", "dmg", "tar.xz")}
deltas = {path.name for path in dist.glob("*.delta")}
expected = required | deltas

entries = {}
for line in (dist / "SHA256SUMS.txt").read_text().splitlines():
    match = re.fullmatch(r"([0-9a-f]{64})  (.+)", line)
    if not match or match[2] not in expected or match[2] in entries:
        raise SystemExit("Invalid or unexpected checksum entry")
    entries[match[2]] = match[1]
if set(entries) != expected:
    raise SystemExit("Checksums must cover the ZIP, DMG, TAR.XZ, and every delta artifact")
for name, checksum in entries.items():
    if hashlib.sha256((dist / name).read_bytes()).hexdigest() != checksum:
        raise SystemExit(f"Download checksum mismatch: {name}")
print(f"Verified {len(entries)} public download checksums")
