"""The local-check proof: what check.sh records and posts, merge-pr.sh's refusal, the pre-push hook and setup-hooks.sh.

gh is a fake on PATH that logs its arguments, so nothing here reaches GitHub."""

import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from test_check_env import ROOT, clean_env, stub

SCRIPTS = ("check.sh", "lint-python.sh", "lint-swift.sh", "sync-bridge.sh", "test-bridge.sh", "lint-scripts.sh", "scan-public-source.py", "setup-hooks.sh")


def git(repo, *arguments, env):
    return subprocess.run(["git", *arguments], cwd=repo, env=env, check=True, capture_output=True, text=True).stdout.strip()


class Fixture(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        base = Path(folder.name)
        self.repo, self.tools = base / "repo", base / "tools"
        self.gh_log, self.calls = base / "gh.log", base / "calls.log"
        self.tools.mkdir()
        self.gh_log.touch()
        self.calls.touch()
        (self.repo / "scripts/tests").mkdir(parents=True)
        (self.repo / "scripts/tests/test_x.py").write_text("import unittest\nclass T(unittest.TestCase):\n    def test(self): pass\n")
        (self.repo / "bridge/tests").mkdir(parents=True)
        (self.repo / "bridge/a.py").write_text("")
        (self.repo / "bridge/tests/test_a.py").write_text("import unittest\nclass T(unittest.TestCase):\n    def test(self): pass\n")
        (self.repo / "Sources/SideA/Resources").mkdir(parents=True)
        for name in SCRIPTS:
            (self.repo / "scripts" / name).write_text((ROOT / "scripts" / name).read_text())
            (self.repo / "scripts" / name).chmod(0o755)
        (self.repo / ".githooks").mkdir()
        self.env = clean_env(PATH=f"{self.tools}:{os.environ['PATH']}", SIDEA_POST_INTERVAL="1", SIDEA_POST_WAIT="2")
        self.env.pop("SIDEA_IOS_TESTS", None)
        self.env.pop("SIDEA_IOS_SIMULATOR", None)
        for arguments in (["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-qm", "base"]):
            git(self.repo, *arguments, env=self.env)
        # origin/main is the base a pass is recorded against; commits made here stay ahead of it.
        self.origin = base / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.origin)], env=self.env, check=True)
        git(self.repo, "remote", "add", "origin", str(self.origin), env=self.env)
        git(self.repo, "push", "-q", "origin", "main", env=self.env)
        for name in ("swift", "xcodegen", "xcodebuild", "swiftlint", "ruff", "shellcheck", "actionlint", "npm"):
            stub(self.tools, name, f'echo "{name} $*" >> "{self.calls}"')
        stub(self.tools, "xcrun", 'echo "{}"')
        self.gh("exit 0")

    def gh(self, body):
        stub(self.tools, "gh", f'echo "gh $*" >> "{self.gh_log}"\n{body}')

    def commit(self, path, text="changed\n"):
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
        git(self.repo, "add", "-A", env=self.env)
        git(self.repo, "commit", "-qm", f"change {path}", env=self.env)
        return git(self.repo, "rev-parse", "HEAD", env=self.env)

    def check(self, *arguments):
        return subprocess.run(["bash", "scripts/check.sh", *arguments], cwd=self.repo, env=self.env, capture_output=True, text=True, check=False)

    def posts(self):
        return [line for line in self.gh_log.read_text().splitlines() if "/statuses/" in line]

    def marker(self, sha):
        return Path(git(self.repo, "rev-parse", "--path-format=absolute", "--git-common-dir", env=self.env)) / "sidea-local-check" / sha


class PostingTests(Fixture):
    def test_a_clean_full_pass_posts_success_naming_what_ran(self):
        sha = self.commit("docs/a.md")
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        (post,) = self.posts()
        self.assertIn(f"api repos/{{owner}}/{{repo}}/statuses/{sha} -f state=success -f context=local-check", post)
        self.assertIn("description=check.sh vs origin/main: public-scan", post)
        self.assertTrue(self.marker(sha).exists())

    def test_a_dirty_tree_posts_and_records_nothing(self):
        sha = self.commit("docs/a.md")
        (self.repo / "scratch.txt").write_text("uncommitted")
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.posts(), [])
        self.assertFalse(self.marker(sha).exists())
        self.assertIn("uncommitted changes", result.stderr)

    def test_a_skipped_gate_posts_nothing(self):
        sha = self.commit("Packages/P/A.swift")
        self.env["SIDEA_IOS_TESTS"] = "skip"
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("iOS tests were skipped", result.stdout)
        self.assertEqual(self.posts(), [])
        self.assertFalse(self.marker(sha).exists())
        self.assertIn("gates were skipped", result.stderr)

    def test_a_failing_gate_posts_nothing(self):
        stub(self.tools, "ruff", "exit 1")
        sha = self.commit("bridge/b.py", "")
        result = self.check()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.posts(), [])
        self.assertFalse(self.marker(sha).exists())

    def test_without_gh_the_pass_is_recorded_and_the_gap_is_said_plainly(self):
        (self.tools / "gh").unlink()
        self.env["PATH"] = f"{self.tools}:/usr/bin:/bin"
        sha = self.commit("docs/a.md")
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("gh is not installed, so the local-check status was NOT posted", result.stderr)
        self.assertIn(f"scripts/check.sh --post {sha}", result.stderr)
        self.assertTrue(self.marker(sha).exists())

    def test_a_commit_github_does_not_have_yet_says_so_and_still_passes(self):
        self.gh("echo 'No commit found for SHA' >&2; exit 1")
        sha = self.commit("docs/a.md")
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("was NOT posted", result.stderr)
        self.assertIn("No commit found", result.stderr)
        self.assertTrue(self.marker(sha).exists())

    def test_a_failing_site_step_fails_the_gate_and_posts_nothing(self):
        """Under set -e only the last command of an && list stops the script: a failing `npm ci`, lint or test used to
        skip the rest and still record a pass."""
        for step in ("ci", "run lint", "test", "run build"):
            with self.subTest(step=step):
                self.gh_log.write_text("")
                stub(self.tools, "npm", f'echo "npm $*" >> "{self.calls}"\n[[ "$*" != "--prefix site {step}" ]]')
                sha = self.commit(f"site/src/{step.replace(' ', '-')}.ts")
                result = self.check()
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertNotIn("Checks passed", result.stdout)
                self.assertEqual(self.posts(), [])
                self.assertFalse(self.marker(sha).exists())

    def test_only_a_run_against_origin_main_records_a_pass(self):
        """`check.sh HEAD` finds nothing to check, and a pass recorded from it let the pre-push hook and merge-pr.sh
        take a commit no gate had run on."""
        self.commit("bridge/b.py", "")
        sha = self.commit("docs/c.md")
        for base in ("HEAD", "HEAD~1"):
            with self.subTest(base=base):
                result = self.check(base)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"not recording a pass for {sha}: it ran against {base}, not origin/main", result.stderr)
                self.assertEqual(self.posts(), [])
                self.assertFalse(self.marker(sha).exists())
        result = self.check("main~2")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("description=check.sh vs main~2: ruff", self.posts()[0])

    def test_a_base_that_could_not_be_brought_up_to_date_records_nothing(self):
        sha = self.commit("docs/a.md")
        git(self.repo, "remote", "set-url", "origin", str(self.repo.parent / "gone.git"), env=self.env)
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("origin main could not be fetched", result.stderr)
        self.assertEqual(self.posts(), [])
        self.assertFalse(self.marker(sha).exists())

    def test_a_missing_shellcheck_or_actionlint_fails_a_scripts_change(self):
        for tool in ("shellcheck", "actionlint"):
            with self.subTest(tool=tool):
                (self.tools / tool).unlink()
                self.env["PATH"] = f"{self.tools}:/usr/bin:/bin"
                self.commit(f"scripts/{tool}.sh", "#!/bin/sh\n")
                result = self.check("HEAD~1")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"brew install {tool}", result.stderr)
                self.assertEqual(self.posts(), [])
                stub(self.tools, tool, "exit 0")


class PostAndShaTests(Fixture):
    def test_post_needs_a_recorded_pass(self):
        sha = self.commit("docs/a.md")
        result = self.check("--post", sha)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no passing run is recorded", result.stderr)
        self.assertEqual(self.posts(), [])

    def test_post_after_the_push_posts_for_the_recorded_commit(self):
        self.gh("exit 1")
        sha = self.commit("docs/a.md")
        self.check()
        self.gh("exit 0")
        self.gh_log.write_text("")
        result = self.check("--post", sha)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"statuses/{sha} -f state=success -f context=local-check", self.posts()[0])

    def test_wait_retries_until_the_commit_is_on_github(self):
        sha = self.commit("docs/a.md")
        self.check()
        self.gh_log.write_text("")
        counter = self.repo.parent / "attempts"
        self.gh(f'echo x >> "{counter}"; [[ $(wc -l < "{counter}") -ge 3 ]] || exit 1')
        result = self.check("--post", sha, "--wait")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.posts()), 3)

    def test_sha_checks_that_commit_in_a_clean_worktree_and_posts_for_it(self):
        first = self.commit("docs/a.md")
        second = self.commit("docs/b.md")
        self.assertNotEqual(first, second)
        result = self.check("--sha", first)
        self.assertEqual(result.returncode, 0, result.stderr)
        (post,) = self.posts()
        self.assertIn(f"statuses/{first} ", post)
        self.assertTrue(self.marker(first).exists())
        self.assertFalse(self.marker(second).exists())
        self.assertEqual(git(self.repo, "worktree", "list", env=self.env).count("\n"), 0, "the temporary worktree is removed")

    def test_sha_lints_in_a_tree_outside_private(self):
        """swiftlint cannot match its baseline under /private/{var,tmp,etc}, where $TMPDIR is: the tree goes in the git dir."""
        where = self.repo.parent / "lint-dir.log"
        stub(self.tools, "swiftlint", f'pwd -P >> "{where}"')
        self.env["SIDEA_IOS_TESTS"] = "skip"
        first = self.commit(".swiftlint.yml")
        self.commit("docs/b.md")
        self.assertEqual(self.check("--sha", first).returncode, 0)
        (tree,) = where.read_text().splitlines()
        self.assertNotEqual(tree, str(self.repo), "it linted in a temporary tree, not this checkout")
        self.assertTrue(tree.startswith(str((self.repo / ".git").resolve())), f"{tree} is not inside the checkout's git dir")
        self.assertFalse(tree.startswith(str(Path(tempfile.gettempdir()).resolve()) + "/sidea-check"), tree)

    def test_sha_records_a_pass_with_the_relays_node_modules_linked_in(self):
        """The temporary tree links this checkout's relay/node_modules, and `node_modules/` doesn't ignore a symlink:
        the tree counted as dirty and no pass was recorded."""
        (self.repo / ".gitignore").write_text((ROOT / ".gitignore").read_text())
        self.commit("relay/package.json", "{}\n")
        (self.repo / "relay/node_modules").mkdir()
        first = self.commit("docs/a.md")
        self.commit("docs/b.md")
        result = self.check("--sha", first)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("uncommitted changes", result.stderr)
        self.assertTrue(self.marker(first).exists())

    def test_sha_ignores_uncommitted_files_in_this_checkout(self):
        first = self.commit("docs/a.md")
        self.commit("docs/b.md")
        (self.repo / "scratch.txt").write_text("uncommitted")
        self.assertEqual(self.check("--sha", first).returncode, 0)
        self.assertTrue(self.marker(first).exists())


class MergePrTests(Fixture):
    def setUp(self):
        super().setUp()
        (self.repo / "scripts/merge-pr.sh").write_text((ROOT / "scripts/merge-pr.sh").read_text())
        (self.repo / "scripts/merge-pr.sh").chmod(0o755)
        self.state = self.repo.parent / "state"
        self.sha = "abc123"
        self.verdict = "pass"
        self.env.update(SIDEA_MERGE_ATTEMPTS="3", SIDEA_MERGE_INTERVAL="0")
        self.reads = self.repo.parent / "reads"

    def install(self, status="", pr="OPEN\tfalse\tabc123"):
        self.state.write_text(status)
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"\n[[ "{self.verdict}" == pass ]] || exit 1\necho success > "{self.state}"')
        self.gh(
            f'''case "$*" in
  "pr view"*) printf '{pr}\\n' ;;
  *"/status "*) [[ -s "{self.state}" ]] && cat "{self.state}" || echo "" ;;
  "pr merge"*) echo "merge $*" >> "{self.calls}" ;;
esac'''
        )
        stub(self.tools, "git", 'if [[ "$1" == fetch ]]; then exit 0; fi\nexec /usr/bin/git "$@"')

    def lag(self, script):
        """A gh stub whose script sees `kind` (view or status) and `n`, how many times that kind was called."""
        self.reads.write_text("0")
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"\necho success > "{self.state}"')
        self.gh(f'''kind=other
case "$*" in "pr view"*) kind=view ;; *"/status "*) kind=status ;; "pr merge"*) echo "merge $*" >> "{self.calls}"; exit 0 ;; esac
n=$(( $(cat "{self.reads}.$kind" 2>/dev/null || echo 0) + 1 )); echo $n > "{self.reads}.$kind"
{script}''')
        stub(self.tools, "git", 'if [[ "$1" == fetch ]]; then exit 0; fi\nexec /usr/bin/git "$@"')
        self.state.write_text("")

    def merge(self):
        return subprocess.run(["bash", "scripts/merge-pr.sh", "7"], cwd=self.repo, env=self.env, capture_output=True, text=True, check=False)

    def test_a_pr_with_a_passing_local_check_merges_without_rerunning(self):
        self.install(status="success")
        result = self.merge()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().strip(), "merge pr merge 7 --squash --match-head-commit abc123")

    def test_a_pr_without_the_status_is_checked_then_merged(self):
        self.install()
        result = self.merge()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["check --sha abc123", "merge pr merge 7 --squash --match-head-commit abc123"])

    def test_a_failing_check_never_merges(self):
        self.verdict = "fail"
        self.install()
        result = self.merge()
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("merge", self.calls.read_text())

    def test_a_pass_that_could_not_be_posted_never_merges(self):
        self.install()
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"')
        result = self.merge()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no local-check success", result.stderr)
        self.assertNotIn("merge", self.calls.read_text())

    def test_a_missing_status_is_explained_by_what_actually_happened(self):
        """It said "is gh signed in?" when check.sh had passed without recording a pass (a dirty tree, another base)."""
        self.install()
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"')
        result = self.merge()
        self.assertIn("check.sh recorded no pass for abc123", result.stderr)
        self.assertNotIn("gh signed in", result.stderr)
        proof = self.marker("abc123")
        proof.parent.mkdir(parents=True, exist_ok=True)
        proof.write_text("check.sh vs origin/main: public-scan")
        result = self.merge()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("didn't reach GitHub", result.stderr)
        self.assertIn("scripts/check.sh --post abc123", result.stderr)

    def test_a_status_that_shows_up_late_is_waited_for_and_check_is_not_rerun(self):
        self.lag('''case $kind in view) printf 'OPEN\\tfalse\\tabc123\\n' ;; status) [[ $n -ge 3 ]] && echo success || echo "" ;; esac''')
        result = self.merge()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().strip(), "merge pr merge 7 --squash --match-head-commit abc123")

    def test_a_head_that_changes_while_waiting_is_refused(self):
        self.lag('''case $kind in view) [[ $n -ge 2 ]] && printf 'OPEN\\tfalse\\tdef456\\n' || printf 'OPEN\\tfalse\\tabc123\\n' ;; status) echo "" ;; esac''')
        result = self.merge()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("changed from abc123 to def456", result.stderr)
        self.assertEqual(self.calls.read_text(), "")

    def test_a_head_that_changes_during_the_check_is_refused(self):
        self.lag('''case $kind in view) [[ $n -ge 2 ]] && printf 'OPEN\\tfalse\\tdef456\\n' || printf 'OPEN\\tfalse\\tabc123\\n' ;; status) [[ -s "{self.state}" ]] && echo success || echo "" ;; esac'''.replace("{self.state}", str(self.state)))
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"\necho success > "{self.state}"')
        self.env["SIDEA_MERGE_ATTEMPTS"] = "1"
        result = self.merge()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("changed from abc123 to def456", result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["check --sha abc123"])

    def test_drafts_and_closed_prs_are_refused(self):
        for pr in ("OPEN\ttrue\tabc123", "MERGED\tfalse\tabc123"):
            with self.subTest(pr=pr):
                self.install(status="success", pr=pr)
                self.assertNotEqual(self.merge().returncode, 0)
                self.assertEqual(self.calls.read_text(), "")


class RerunTests(Fixture):
    """A test that fails in the full `swift test` run gets one more go on its own, only when every failure was read."""

    PLAIN = "✘ Test flaky() failed after 0.001 seconds with 1 issue.\n"
    PARAMETERIZED = "✘ Test paramFails(value:) with 3 test cases failed after 0.001 seconds with 2 issues.\n"
    NAMED = '✘ Test "Has a display name" failed after 0.001 seconds with 1 issue.\n'
    SUITE = "✘ Suite Things failed after 0.001 seconds with 1 issue.\n"

    def run_swift(self, failures, issues, known=0):
        """`swift test` prints these failures and the run's summary and fails; the rerun fails only for paramFails."""
        including = f" (including {known} known issue{'s' if known != 1 else ''})" if known else ""
        summary = f"✘ Test run with 9 tests in 2 suites failed after 0.1 seconds with {issues} issue{'s' if issues != 1 else ''}{including}.\n"
        (self.repo.parent / "full.log").write_text(failures + summary)
        stub(self.tools, "swift", f'''echo "swift $*" >> "{self.calls}"
if [[ "$*" == test ]]; then cat "{self.repo.parent / "full.log"}"; exit 1; fi
[[ "$*" != *paramFails* ]]''')
        self.commit("bridge/b.py", "")
        result = self.check()
        reruns = [line for line in self.calls.read_text().splitlines() if "--filter" in line]
        return result, reruns

    def test_a_parameterized_failure_is_rerun_with_the_flaky_one_and_still_fails(self):
        result, reruns = self.run_swift(self.PLAIN + self.PARAMETERIZED, issues=3)
        self.assertEqual(reruns, ["swift test --skip-build --filter (flaky|paramFails)"])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.posts(), [])

    def test_only_flaky_failures_are_rerun_and_pass(self):
        result, reruns = self.run_swift(self.PLAIN + self.SUITE, issues=2, known=1)
        self.assertEqual(reruns, ["swift test --skip-build --filter (flaky)"])
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_failure_without_a_function_name_fails_without_a_rerun(self):
        result, reruns = self.run_swift(self.PLAIN + self.NAMED, issues=2)
        self.assertEqual(reruns, [])
        self.assertNotEqual(result.returncode, 0)

    def test_issues_the_failures_read_dont_account_for_fail_without_a_rerun(self):
        result, reruns = self.run_swift(self.PLAIN, issues=2)
        self.assertEqual(reruns, [])
        self.assertNotEqual(result.returncode, 0)

    def test_a_run_without_its_summary_fails_without_a_rerun(self):
        """A run that crashed prints no summary, so what failed can't be counted."""
        (self.repo.parent / "full.log").write_text(self.PLAIN)
        stub(self.tools, "swift", f'''echo "swift $*" >> "{self.calls}"
if [[ "$*" == test ]]; then cat "{self.repo.parent / "full.log"}"; exit 1; fi''')
        self.commit("bridge/b.py", "")
        result = self.check()
        self.assertEqual([line for line in self.calls.read_text().splitlines() if "--filter" in line], [])
        self.assertNotEqual(result.returncode, 0)


class HookTests(Fixture):
    def test_setup_hooks_sets_the_path_only_when_unset(self):
        subprocess.run(["bash", "scripts/setup-hooks.sh"], cwd=self.repo, env=self.env, check=True, capture_output=True)
        self.assertEqual(git(self.repo, "config", "core.hooksPath", env=self.env), ".githooks")
        git(self.repo, "config", "core.hooksPath", "elsewhere", env=self.env)
        subprocess.run(["bash", "scripts/setup-hooks.sh"], cwd=self.repo, env=self.env, check=True, capture_output=True)
        self.assertEqual(git(self.repo, "config", "core.hooksPath", env=self.env), "elsewhere")

    def test_check_sets_the_hook_path_in_a_fresh_clone(self):
        self.commit("docs/a.md")
        self.check("HEAD~1")
        self.assertEqual(git(self.repo, "config", "core.hooksPath", env=self.env), ".githooks")

    def test_the_hook_is_shared_by_a_worktree(self):
        subprocess.run(["bash", "scripts/setup-hooks.sh"], cwd=self.repo, env=self.env, check=True, capture_output=True)
        tree = self.repo.parent / "tree"
        git(self.repo, "worktree", "add", "-q", "--detach", str(tree), env=self.env)
        self.assertEqual(git(tree, "config", "core.hooksPath", env=self.env), ".githooks")

    def test_the_hook_checks_each_pushed_branch_commit_and_posts_after_the_push(self):
        (self.repo / ".githooks/pre-push").write_text((ROOT / ".githooks/pre-push").read_text())
        (self.repo / ".githooks/pre-push").chmod(0o755)
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"')
        git(self.repo, "add", "-A", env=self.env)
        git(self.repo, "commit", "-qm", "hook", env=self.env)
        sha = git(self.repo, "rev-parse", "HEAD", env=self.env)
        refs = f"refs/heads/topic {sha} refs/heads/topic {'0' * 40}\n(delete) {'0' * 40} refs/heads/gone {sha}\nrefs/tags/v1 {sha} refs/tags/v1 {'0' * 40}\n"
        result = subprocess.run([".githooks/pre-push", "origin", "url"], cwd=self.repo, env=self.env, input=refs, capture_output=True, text=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        expected = [f"check --sha {sha}", f"check --post {sha} --wait"]
        for _ in range(50):
            if sorted(self.calls.read_text().splitlines()) == sorted(expected):
                break
            time.sleep(0.1)
        self.assertEqual(sorted(self.calls.read_text().splitlines()), sorted(expected))


class RoutingTests(Fixture):
    def calls_for(self, path, text="changed\n"):
        self.commit(path, text)
        result = self.check("HEAD~1")
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.calls.read_text()

    def test_ios_only_swift_runs_swiftlint(self):
        self.env["SIDEA_IOS_SIMULATOR"] = "NAMED"
        self.assertIn("swiftlint lint", self.calls_for("apps/ios/View.swift"))

    def test_package_only_swift_runs_swiftlint(self):
        self.env["SIDEA_IOS_TESTS"] = "skip"
        self.assertIn("swiftlint lint", self.calls_for("Packages/SideAProtocol/Sources/A.swift"))

    def test_python_outside_the_bridge_runs_ruff_on_scripts(self):
        self.assertIn("ruff check", self.calls_for("scripts/tool.py", ""))

    def test_shell_and_workflow_changes_run_shellcheck_and_actionlint(self):
        calls = self.calls_for("scripts/tool.sh", "#!/bin/sh\n")
        self.assertIn("shellcheck scripts/", calls)
        self.assertIn("actionlint", calls)
        self.calls.write_text("")
        self.assertIn("actionlint", self.calls_for(".github/workflows/x.yml", "name: x\n"))

    def test_a_relay_only_change_runs_the_relays_typecheck_lint_and_tests(self):
        calls = self.calls_for("relay/src/a.ts").splitlines()
        self.assertEqual([line for line in calls if line.startswith("npm")], ["npm run typecheck", "npm run lint", "npm test"])
        self.assertNotIn("swift", " ".join(calls))

    def test_a_site_only_change_runs_the_sites_ci_lint_tests_and_build(self):
        calls = self.calls_for("site/src/a.ts").splitlines()
        self.assertEqual(
            [line for line in calls if line.startswith("npm")],
            ["npm --prefix site ci", "npm --prefix site run lint", "npm --prefix site test", "npm --prefix site run build"],
        )

    def test_the_daemon_is_tested_when_it_or_what_it_builds_from_changes(self):
        self.env["SIDEA_IOS_TESTS"] = "skip"
        daemon = "swift test --package-path Daemon"
        for path, runs in (("Daemon/Sources/A.swift", True), ("Sources/SideACore/A.swift", True), ("Packages/P/A.swift", True),
                           ("bridge/b.py", True), ("Package.swift", True), ("Sources/SideA/View.swift", False), ("docs/a.md", False)):
            with self.subTest(path=path):
                self.calls.write_text("")
                calls = self.calls_for(path, f"// {path}\n").splitlines()
                self.assertEqual(daemon in calls, runs, calls)

    def test_all_runs_the_daemon_tests_and_names_them(self):
        self.env["SIDEA_IOS_SIMULATOR"] = "NAMED"
        for folder in ("relay", "apps/ios"):
            (self.repo / folder).mkdir(parents=True)
        result = self.check("--all")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("swift test --package-path Daemon", self.calls.read_text().splitlines())
        self.assertIn("daemon-tests", self.posts()[0])

    def test_a_docs_only_change_runs_no_linter(self):
        self.assertEqual(self.calls_for("docs/a.md"), "")


if __name__ == "__main__":
    unittest.main()
