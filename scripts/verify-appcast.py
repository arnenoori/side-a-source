#!/usr/bin/env python3
"""Verify the generated multi-version feed, primary enclosure, and signed binary delta enclosures."""
import base64
from pathlib import Path
import plistlib
import sys
import xml.etree.ElementTree as ET

root = Path(__file__).resolve().parent.parent
metadata = plistlib.loads((root / 'scripts/Info.plist').read_bytes())
feed, installer = Path(sys.argv[1]), Path(sys.argv[2])
NS_URI = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
namespace = {'sparkle': NS_URI}

items = ET.parse(feed).findall('./channel/item')  # noqa: S314 -- the feed this release just built
assert len(items) >= 1, 'Expected at least one update item in feed'


def item_build(node):
    raw = node.findtext('sparkle:version', namespaces=namespace)
    assert raw and raw.isdigit(), f'Invalid build number: {raw!r}'
    return int(raw)


# Identify the newest item in a multi-version feed.
latest = max(items, key=item_build)
expected_build = int(metadata['CFBundleVersion'])
version = metadata['CFBundleShortVersionString']

assert item_build(latest) == expected_build, 'Wrong build'
assert latest.findtext('sparkle:shortVersionString', namespaces=namespace) == version, 'Wrong version'
assert latest.findtext('sparkle:minimumSystemVersion', namespaces=namespace) == '14.0', 'Wrong deployment target'

enclosure = latest.find('enclosure')
assert enclosure is not None, 'Missing installer enclosure'
prefix = f'https://github.com/arnenoori/side-a-releases/releases/download/v{version}/'
assert enclosure.get('url') == f'{prefix}{installer.name}', 'Unexpected download URL'
assert int(enclosure.get('length')) == installer.stat().st_size, 'Wrong installer size'
sig_key = f'{{{NS_URI}}}edSignature'
assert len(base64.b64decode(enclosure.get(sig_key, ''), validate=True)) == 64, 'Invalid archive signature'

# Verify every binary delta attached to the latest item.
seen_delta_from = set()
deltas = latest.findall('./sparkle:deltas/enclosure', namespaces=namespace)
for delta in deltas:
    delta_from = delta.get(f'{{{NS_URI}}}deltaFrom')
    assert delta_from and delta_from.isdigit(), f'Invalid deltaFrom: {delta_from!r}'
    assert int(delta_from) < expected_build, f'Delta source build {delta_from} must precede {expected_build}'
    assert delta_from not in seen_delta_from, f'Duplicate deltaFrom: {delta_from}'
    seen_delta_from.add(delta_from)
    url = delta.get('url', '')
    assert url.startswith(prefix) and url.endswith('.delta'), f'Unexpected delta URL: {url}'
    assert '%20' not in url and ' ' not in url, f'Delta URL must not contain spaces (GitHub Releases rewrites spaces): {url}'
    length = int(delta.get('length', '0'))
    assert length > 0, f'Invalid delta length for {url}'
    assert len(base64.b64decode(delta.get(sig_key, ''), validate=True)) == 64, f'Invalid delta signature for {url}'
    local_delta = installer.parent / url.removeprefix(prefix)
    assert local_delta.is_file(), f'Missing local delta referenced by feed: {local_delta.name}'
    assert length == local_delta.stat().st_size, f'Delta size mismatch for {local_delta.name}'

# Verify retained older items preserve valid signatures and strictly lower builds.
seen_builds = {expected_build}
for item in items:
    if item is latest:
        continue
    older_build = item_build(item)
    assert older_build < expected_build, 'Older item build must be strictly lower than latest'
    assert older_build not in seen_builds, f'Duplicate build in feed: {older_build}'
    seen_builds.add(older_build)
    older_enc = item.find('enclosure')
    assert older_enc is not None, 'Older item missing enclosure'
    older_version = item.findtext('sparkle:shortVersionString', namespaces=namespace)
    assert older_version, f'Older item {older_build} missing shortVersionString'
    older_url = older_enc.get('url', '')
    expected_older_prefix = f'https://github.com/arnenoori/side-a-releases/releases/download/v{older_version}/'
    assert older_url.startswith(expected_older_prefix), f'Older enclosure URL must match its own tag ({expected_older_prefix}): {older_url}'
    assert int(older_enc.get('length', '0')) > 0, 'Older enclosure length must be positive'
    assert len(base64.b64decode(older_enc.get(sig_key, ''), validate=True)) == 64, 'Invalid older archive signature'

print(f'Verified signed multi-version feed ({len(items)} items, {len(deltas)} deltas)')
