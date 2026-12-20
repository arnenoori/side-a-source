"""Reject mismatched releases, invalid deltas, and rollback feeds before publication."""
import base64
import importlib.util
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
import unittest.mock
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPEC = importlib.util.spec_from_file_location("publisher", ROOT / "scripts/publish-appcast.py")
publisher = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(publisher)


class AppcastTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        folder = Path(self.temporary.name)
        metadata = plistlib.loads((ROOT / "scripts/Info.plist").read_bytes())
        self.version = metadata["CFBundleShortVersionString"]
        self.build = int(metadata["CFBundleVersion"])
        self.installer = folder / f"SideA-{self.version}-macOS-universal.tar.xz"
        self.installer.write_bytes(b"fixture tar.xz archive")
        self.delta = folder / f"SideA{self.build}-{self.build - 1}.delta"
        self.delta.write_bytes(b"fixture binary delta")
        self.feed = folder / "appcast.xml"
        sig = base64.b64encode(bytes(64)).decode()
        self.xml = ET.fromstring(f'''<rss xmlns:sparkle="{NS}"><channel>
          <item>
            <sparkle:version>{self.build}</sparkle:version>
            <sparkle:shortVersionString>{self.version}</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
            <enclosure url="https://github.com/arnenoori/side-a-releases/releases/download/v{self.version}/{self.installer.name}"
              length="{self.installer.stat().st_size}" sparkle:edSignature="{sig}"/>
            <sparkle:deltas>
              <enclosure url="https://github.com/arnenoori/side-a-releases/releases/download/v{self.version}/{self.delta.name}"
                length="{self.delta.stat().st_size}" sparkle:deltaFrom="{self.build - 1}" sparkle:edSignature="{sig}"/>
            </sparkle:deltas>
          </item>
          <item>
            <sparkle:version>{self.build - 1}</sparkle:version>
            <sparkle:shortVersionString>0.5.74</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
            <enclosure url="https://github.com/arnenoori/side-a-releases/releases/download/v0.5.74/SideA-0.5.74-macOS-universal.tar.xz"
              length="100" sparkle:edSignature="{sig}"/>
          </item>
        </channel></rss>''')

    def verify(self):
        self.feed.write_bytes(ET.tostring(self.xml))
        return subprocess.run(["python3", str(ROOT / "scripts/verify-appcast.py"), str(self.feed), str(self.installer)],
                              capture_output=True, check=False).returncode

    def test_matching_multi_version_and_delta_metadata_passes(self):
        self.assertEqual(self.verify(), 0)
        enclosures = publisher.latest_enclosures(ET.tostring(self.xml))
        self.assertEqual([name for name, _ in enclosures], [self.installer.name, self.delta.name])

    def test_wrong_download_or_length_or_delta_rejected(self):
        enclosure = self.xml.find("./channel/item/enclosure")
        for key, value in (("url", "https://example.com/installer.tar.xz"), ("length", "0"), (f"{{{NS}}}edSignature", "invalid")):
            previous = enclosure.get(key)
            enclosure.set(key, value)
            self.assertNotEqual(self.verify(), 0)
            enclosure.set(key, previous)

        delta = self.xml.find(f"./channel/item/{{{NS}}}deltas/enclosure")
        for key, value in (
            (f"{{{NS}}}deltaFrom", str(self.build)),
            ("length", "99999"),
            (f"{{{NS}}}edSignature", "bad"),
            ("url", "https://example.com/bad.delta"),
            ("url", f"https://github.com/arnenoori/side-a-releases/releases/download/v{self.version}/missing.delta"),
            ("url", f"https://github.com/arnenoori/side-a-releases/releases/download/v{self.version}/Side%20A{self.build}-{self.build - 1}.delta"),
        ):
            previous = delta.get(key)
            delta.set(key, value)
            self.assertNotEqual(self.verify(), 0)
            delta.set(key, previous)

    def test_wrong_build_rejected(self):
        self.xml.find(f"./channel/item/{{{NS}}}version").text = "99999"
        self.assertNotEqual(self.verify(), 0)

    def test_rollback_and_replacement_rejected_but_identical_retry_allowed(self):
        current = ET.tostring(self.xml)
        publisher.require_newer_feed(current, current)
        build = self.xml.find(f"./channel/item/{{{NS}}}version")
        build.text = str(int(build.text) - 1)
        older = ET.tostring(self.xml)
        with self.assertRaises(ValueError):
            publisher.require_newer_feed(current, older)
        publisher.require_newer_feed(older, current)
        with self.assertRaises(ValueError):
            publisher.require_newer_feed(current, current + b"\n")

    def test_release_state_needs_the_release_and_this_build_in_the_feed(self):
        feed = {"content": base64.b64encode(ET.tostring(self.xml)).decode()}
        build = self.xml.findtext(f"./channel/item/{{{NS}}}version")
        stable = {"draft": False, "prerelease": False}
        cases = [
            ({}, "unpublished"),
            ({"releases/tags/v1.2.3": {"draft": True, "prerelease": False}, "contents/appcast.xml?ref=main": feed}, "unpublished"),
            ({"releases/tags/v1.2.3": stable}, "release-only"),
            ({"releases/tags/v1.2.3": stable, "contents/appcast.xml?ref=main": feed}, "published"),
        ]
        for answers, expected in cases:
            with self.subTest(expected=expected, answers=list(answers)):
                with unittest.mock.patch.object(publisher, "find", side_effect=answers.get):
                    self.assertEqual(publisher.release_state("1.2.3", build), expected)
        with unittest.mock.patch.object(publisher, "find", side_effect={"releases/tags/v1.2.3": stable, "contents/appcast.xml?ref=main": feed}.get):
            self.assertEqual(publisher.release_state("1.2.3", int(build) + 1), "release-only")


if __name__ == "__main__":
    unittest.main()
