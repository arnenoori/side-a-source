import os
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

SECURITY = """#!/bin/bash
if [[ "$1" == find-identity ]]; then echo "1) ABC \\"$SIGNING_IDENTITY\\""; fi
if [[ "$1" == list-keychains && "$*" != *" -s "* ]]; then echo '    "/fixture/login.keychain-db"'; fi
exit 0
"""
STEP = """#!/bin/bash
{
  echo "step $(basename "$0")"
  for key in "$(dirname "$SIGNING_KEYCHAIN")"/*; do [[ -f "$key" ]] && echo "disk $(basename "$key")"; done
  env | grep -qE '^(SIGNING_CERTIFICATE_BASE64|SIGNING_CERTIFICATE_PASSWORD|NOTARY_PRIVATE_KEY|SPARKLE_PRIVATE_KEY)=' && echo "leaked env"
  echo "folder $(dirname "$SIGNING_KEYCHAIN")"
} >> "$REPORT"
exit ${STEP_EXIT:-0}
"""


class SignReleaseTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.tools = self.root / "tools"
        self.report = self.root / "report"
        (self.root / "repo/scripts").mkdir(parents=True)
        self.tools.mkdir()
        shutil.copy(ROOT / "scripts/sign-release.sh", self.root / "repo/scripts/sign-release.sh")
        self.script(self.tools / "security", SECURITY)
        self.script(self.tools / "swift", "#!/bin/bash\nexit 0\n")
        self.script(self.root / "repo/scripts/notarize-app.sh", STEP)
        self.script(self.root / "repo/scripts/build-appcast.sh", STEP)
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        self.env.update(
            PATH=f"{self.tools}:{os.environ['PATH']}", REPORT=str(self.report), RUNNER_TEMP=str(self.root),
            SIGNING_IDENTITY="Developer ID Application: Test", SIGNING_CERTIFICATE_BASE64="dGVzdA==", SIGNING_CERTIFICATE_PASSWORD="fixture",
            NOTARY_PRIVATE_KEY="fixture-notary", SPARKLE_PRIVATE_KEY="fixture-sparkle",
        )

    def script(self, path, body):
        path.write_text(body)
        path.chmod(path.stat().st_mode | stat.S_IEXEC)

    def run_it(self):
        return subprocess.run(["bash", "scripts/sign-release.sh"], cwd=self.root / "repo", env=self.env, capture_output=True, text=True, check=False)

    def steps(self):
        steps = {}
        current = None
        for line in self.report.read_text().splitlines():
            kind, _, value = line.partition(" ")
            if kind == "step":
                current = steps.setdefault(value, [])
            elif kind != "folder":
                current.append(line)
        return steps

    def test_each_key_is_on_disk_only_for_its_step(self):
        result = self.run_it()
        self.assertEqual(result.returncode, 0, result.stderr)
        steps = self.steps()
        self.assertEqual(steps["notarize-app.sh"], ["disk AuthKey.p8"])
        self.assertEqual(steps["build-appcast.sh"], ["disk sparkle.key"])

    def test_everything_goes_when_it_ends(self):
        self.assertEqual(self.run_it().returncode, 0)
        self.assertEqual(list(self.root.glob("sidea-signing.*")), [])

    def test_a_failed_step_still_removes_the_keys(self):
        self.env["STEP_EXIT"] = "3"
        self.assertEqual(self.run_it().returncode, 3)
        self.assertEqual(list(self.root.glob("sidea-signing.*")), [])

    def test_the_keys_reach_their_files_intact(self):
        self.script(self.root / "repo/scripts/notarize-app.sh", "#!/bin/bash\ncat \"$NOTARY_KEY_PATH\" > \"$REPORT.notary\"\numask > \"$REPORT.umask\"\n")
        self.script(self.root / "repo/scripts/build-appcast.sh", "#!/bin/bash\ncat \"$SPARKLE_PRIVATE_KEY_FILE\" > \"$REPORT.sparkle\"\n")
        self.assertEqual(self.run_it().returncode, 0)
        self.assertEqual(Path(f"{self.report}.notary").read_text(), "fixture-notary")
        self.assertEqual(Path(f"{self.report}.sparkle").read_text(), "fixture-sparkle")
        self.assertEqual(Path(f"{self.report}.umask").read_text().strip(), "0022")


# Fails on the call that contains $FAIL_ON.
CHECK = """#!/bin/bash
echo "$(basename "$0") $*" >> "$REPORT"
[[ -z "${FAIL_ON:-}" || "$(basename "$0") $*" != *"$FAIL_ON"* ]]
"""
FEED = """#!/bin/bash
echo "feed key=$(cat "$SPARKLE_PRIVATE_KEY_FILE") env=${SPARKLE_PRIVATE_KEY:-none}" >> "$REPORT"
exit ${STEP_EXIT:-0}
"""


class SignFeedTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.repo, tools, self.report = self.root / "repo", self.root / "tools", self.root / "report"
        (self.repo / "scripts").mkdir(parents=True)
        (self.repo / "dist").mkdir()
        tools.mkdir()
        for name in ("sign-feed.sh", "Info.plist"):
            shutil.copy(ROOT / "scripts" / name, self.repo / "scripts" / name)
        for path in [tools / name for name in ("codesign", "xcrun", "ditto", "tar", "swift", "python3")]:
            path.write_text(CHECK)
            path.chmod(0o755)
        (self.repo / "scripts/build-appcast.sh").write_text(FEED)
        (self.repo / "scripts/build-appcast.sh").chmod(0o755)
        (self.repo / "dist/built-commit").write_text("abc123\n")
        self.env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        self.env.update(PATH=f"{tools}:{os.environ['PATH']}", REPORT=str(self.report), RUNNER_TEMP=str(self.root),
                        BUILT_COMMIT="abc123", APPLE_TEAM_ID="TEAM", SPARKLE_PRIVATE_KEY="fixture-sparkle")

    def run_it(self):
        result = subprocess.run(["bash", "scripts/sign-feed.sh"], cwd=self.repo, env=self.env, capture_output=True, text=True, check=False)
        return result, self.report.read_text() if self.report.exists() else ""

    def test_it_checks_both_archives_and_then_signs_the_feed(self):
        result, report = self.run_it()
        self.assertEqual(result.returncode, 0, result.stderr)
        for archive in ("zip", "txz"):
            for check in ("verify-bundle.py", "codesign --verify --deep --strict", "xcrun stapler validate"):
                self.assertTrue(any(check in line and f"/{archive}/Side A.app" in line for line in report.splitlines()), (archive, check))
        self.assertEqual(report.splitlines()[-1], "feed key=fixture-sparkle env=none")
        self.assertEqual(list(self.root.glob("sidea-feed.*")), [])

    def test_a_dist_from_another_or_unknown_commit_is_refused(self):
        for found in ("def456\n", None):
            with self.subTest(found=found):
                path = self.repo / "dist/built-commit"
                path.write_text(found) if found else path.unlink()
                result, report = self.run_it()
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("not abc123", result.stderr)
                self.assertEqual(report, "")

    def test_any_failed_check_stops_it_before_the_key_is_used(self):
        for failing in ("verify-downloads", "zip/Side A.app --arch", "txz/Side A.app --arch", "codesign --verify --deep", "codesign --verify --strict",
                        "stapler validate dist"):
            with self.subTest(failing=failing):
                self.report.unlink(missing_ok=True)
                self.env["FAIL_ON"] = failing
                result, report = self.run_it()
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("feed key", report)
                self.assertEqual(list(self.root.glob("sidea-feed.*")), [])

    def test_a_failed_feed_still_removes_the_key(self):
        self.env["STEP_EXIT"] = "3"
        self.assertEqual(self.run_it()[0].returncode, 3)
        self.assertEqual(list(self.root.glob("sidea-feed.*")), [])


class WorkflowTests(unittest.TestCase):
    def test_the_old_hosted_release_is_gone(self):
        self.assertFalse((ROOT / ".github/workflows/release.yml").exists())


if __name__ == "__main__":
    unittest.main()
