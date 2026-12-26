"""What a release must run, which nothing but a release would show missing: local-ci.sh is only run for one."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


class SharedStepTests(unittest.TestCase):
    def test_the_swift_tests_and_their_second_try_are_one_script(self):
        for name in ("check.sh", "local-ci.sh"):
            lines = [line.strip() for line in (ROOT / "scripts" / name).read_text().splitlines()]
            self.assertIn("./scripts/test-swift.sh", lines, name)
            self.assertNotIn("swift test", lines, name)

    def test_a_release_runs_every_check_of_what_the_app_ships(self):
        lines = [line.strip() for line in (ROOT / "scripts/local-ci.sh").read_text().splitlines()]
        for step in ("./scripts/lint-scripts.sh", "./scripts/lint-python.sh", "./scripts/lint-swift.sh", "./scripts/test-bridge.sh -v",
                     "./scripts/sync-bridge.sh", "swift test --package-path Packages/SideAProtocol"):
            self.assertIn(step, lines)


if __name__ == "__main__":
    unittest.main()
