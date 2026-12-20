"""Exercise release safety boundaries without credentials or network access."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


class ReleaseSafetyTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        shutil.copytree(ROOT / "scripts", self.root / "scripts")
        (self.root / "releases").mkdir()
        self.version = plistlib.loads((self.root / "scripts/Info.plist").read_bytes())["CFBundleShortVersionString"]
        self.tag = f"v{self.version}"
        (self.root / "releases" / f"{self.tag}.md").write_text("Fixture release notes")
        (self.root / "CHANGELOG.md").write_text(f"# Changelog\n\n## {self.version} — 2026-10-25\n\nFixture change.\n\n## 0.0.1 — 2026-01-01\n\nOld.\n")

    def check(self, tag):
        return subprocess.run(["python3", "scripts/check-release.py", tag], cwd=self.root, capture_output=True, text=True, check=False)

    def test_matching_release_passes(self):
        self.assertEqual(self.check(self.tag).returncode, 0)

    def test_wrong_version_is_rejected(self):
        self.assertNotEqual(self.check("v99.0.0").returncode, 0)

    def test_branch_or_malformed_tag_is_rejected(self):
        for tag in ("main", "v1.2", "../../secret", self.tag + ";exit 0"):
            with self.subTest(tag=tag):
                self.assertNotEqual(self.check(tag).returncode, 0)

    def test_a_release_without_its_changelog_section_is_rejected(self):
        changelog = self.root / "CHANGELOG.md"
        for text in ("# Changelog\n\n## 0.0.1 — 2026-01-01\n\nOld.\n",
                     f"# Changelog\n\n## {self.version} — 2026-10-25\n\n## 0.0.1 — 2026-01-01\n\nOld.\n",
                     f"# Changelog\n\n## Unreleased\n\nNot moved.\n\n## {self.version} — 2026-10-25\n\nFixture change.\n"):
            with self.subTest(text=text):
                changelog.write_text(text)
                self.assertNotEqual(self.check(self.tag).returncode, 0)
        changelog.write_text(f"# Changelog\n\n## Unreleased\n\n## {self.version} — 2026-10-25\n\nFixture change.\n")
        self.assertEqual(self.check(self.tag).returncode, 0)

    def test_missing_notes_are_rejected(self):
        (self.root / "releases" / f"{self.tag}.md").unlink()
        self.assertNotEqual(self.check(self.tag).returncode, 0)

    def set_build(self, build):
        path = self.root / "scripts/Info.plist"
        metadata = plistlib.loads(path.read_bytes())
        metadata["CFBundleVersion"] = build
        path.write_bytes(plistlib.dumps(metadata))

    def git(self, *arguments):
        env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        env.update(GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.com", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.com")
        subprocess.run(["git", "-C", str(self.root), *arguments], env=env, check=True, capture_output=True)

    def released(self, *builds):
        """Commits and tags a release per (tag, build), then leaves the tree at the version being cut."""
        self.git("init", "-q")
        for tag, build in builds:
            self.set_build(build)
            self.git("add", "-A")
            self.git("commit", "-qm", tag)
            self.git("tag", tag)

    def test_build_must_be_a_whole_number(self):
        for build in ("57.1", "", "abc"):
            with self.subTest(build=build):
                self.set_build(build)
                self.assertNotEqual(self.check(self.tag).returncode, 0)

    def test_build_must_be_newer_than_the_previous_release(self):
        self.released(("v0.0.1", "40"), ("v0.0.2", "50"), ("v99.0.0", "999"))
        for build, passes in (("49", False), ("50", False), ("51", True)):
            with self.subTest(build=build):
                self.set_build(build)
                result = self.check(self.tag)
                self.assertEqual(result.returncode == 0, passes, result.stdout + result.stderr)
                if not passes:
                    self.assertIn("v0.0.2's 50", result.stderr)

    def test_the_tag_being_cut_is_not_its_own_previous_release(self):
        self.released(("v0.0.1", "40"), (self.tag, "41"))
        self.assertEqual(self.check(self.tag).returncode, 0)

    def test_without_an_earlier_tag_the_build_check_is_skipped_with_a_note(self):
        self.set_build("1")
        result = self.check(self.tag)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("isn't compared", result.stdout)

    def publish(self, state, corrupt=False):
        dist = self.root / "dist"
        dist.mkdir()
        archive = dist / f"SideA-{self.version}-macOS-universal.zip"
        archive.write_bytes(b"fixture archive")
        installer = dist / f"SideA-{self.version}-macOS-universal.dmg"
        installer.write_bytes(b"fixture installer")
        txz = dist / f"SideA-{self.version}-macOS-universal.tar.xz"
        txz.write_bytes(b"fixture tar.xz archive")
        delta = dist / "SideA83-82.delta"
        delta.write_bytes(b"fixture delta")
        import hashlib
        lines = [f"{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}" for p in (archive, installer, txz, delta)]
        (dist / "SHA256SUMS.txt").write_text("\n".join(lines) + "\n")
        if corrupt:
            archive.write_bytes(b"changed after validation")
        binaries = self.root / "bin"
        binaries.mkdir()
        gh = binaries / "gh"
        gh.write_text('''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
with Path(os.environ["CALL_LOG"]).open("a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\\n")
if sys.argv[1:3] == ["release", "list"]:
    state = os.environ["RELEASE_STATE"]
    print(json.dumps([] if state == "missing" else [{"tagName": os.environ["RELEASE_TAG"], "isDraft": state == "draft"}]))
''')
        gh.chmod(0o700)
        log = self.root / "calls.jsonl"
        env = dict(os.environ, PATH=f"{binaries}:{os.environ['PATH']}", CALL_LOG=str(log), RELEASE_STATE=state, RELEASE_TAG=self.tag)
        result = subprocess.run(["bash", "scripts/publish-release.sh", self.tag], cwd=self.root, env=env, capture_output=True, text=True, check=False)
        import json
        calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        return result, calls

    def test_published_version_cannot_be_replaced(self):
        result, calls = self.publish("published")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][:2], ["release", "list"])

    def test_corrupt_archive_never_reaches_github(self):
        result, calls = self.publish("missing", corrupt=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, [])

    def test_new_release_publishes_only_after_draft_and_upload(self):
        result, calls = self.publish("missing")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[1] for call in calls], ["list", "create", "upload", "edit"])
        self.assertIn("--draft", calls[1])
        self.assertIn("--draft=false", calls[-1])

    def test_failed_draft_can_be_retried(self):
        result, calls = self.publish("draft")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[1] for call in calls], ["list", "upload", "edit"])


if __name__ == "__main__":
    unittest.main()
