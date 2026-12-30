"""The local-check proof: what check.sh records and posts, merge-pr.sh's refusal, the pre-push hook and setup-hooks.sh.

gh is a fake on PATH that logs its arguments, so nothing here reaches GitHub."""

import os
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from test_check_env import ROOT, clean_env, copy_of, stub

# The app runs the bridge with macOS's own Python, still 3.9, so the bridge tests have to run on that as well.
APPLES_IS_39 = subprocess.run(["/usr/bin/python3", "-c", "import sys; sys.exit(sys.version_info[:2] != (3, 9))"], check=False, capture_output=True).returncode == 0
BRIDGE_PYTHONS = ["/usr/bin/python3", "python3"] if APPLES_IS_39 else ["python3"]
SCRIPTS = ("check.sh", "lint-python.sh", "lint-swift.sh", "sync-bridge.sh", "test-bridge.sh", "test-swift.sh", "lint-scripts.sh", "scan-public-source.py", "setup-hooks.sh")


def git(repo, *arguments, env):
    return subprocess.run(["git", *arguments], cwd=repo, env=env, check=True, capture_output=True, text=True).stdout.strip()


def commit(repo, path, text, env):
    target = repo / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(text)
    git(repo, "add", "-A", env=env)
    git(repo, "commit", "-qm", f"change {path}", env=env)
    return git(repo, "rev-parse", "HEAD", env=env)


def checkout_with_an_origin(base):
    repo, env = base / "repo", clean_env()
    (repo / "scripts/tests").mkdir(parents=True)
    (repo / "scripts/tests/test_x.py").write_text("import unittest\nclass T(unittest.TestCase):\n    def test(self): pass\n")
    (repo / "bridge/tests").mkdir(parents=True)
    (repo / "bridge/a.py").write_text("")
    (repo / "bridge/tests/test_a.py").write_text("import unittest\nclass T(unittest.TestCase):\n    def test(self): pass\n")
    (repo / "Sources/SideA/Resources").mkdir(parents=True)
    for name in SCRIPTS:
        (repo / "scripts" / name).write_text((ROOT / "scripts" / name).read_text())
        (repo / "scripts" / name).chmod(0o755)
    (repo / ".githooks").mkdir()
    for arguments in (["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-qm", "base"]):
        git(repo, *arguments, env=env)
    # origin/main is the base a pass is recorded against; commits made here stay ahead of it.
    subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(base / "origin.git")], env=env, check=True)
    git(repo, "remote", "add", "origin", str(base / "origin.git"), env=env)
    git(repo, "push", "-q", "origin", "main", env=env)


class Fixture(unittest.TestCase):
    START = staticmethod(checkout_with_an_origin)

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        base = Path(folder.name)
        copy_of(self.START, base)
        self.repo, self.origin, self.tools = base / "repo", base / "origin.git", base / "tools"
        self.gh_log, self.calls = base / "gh.log", base / "calls.log"
        self.tools.mkdir()
        self.gh_log.touch()
        self.calls.touch()
        self.env = clean_env(PATH=f"{self.tools}:{os.environ['PATH']}", SIDEA_POST_INTERVAL="1", SIDEA_POST_WAIT="2")
        self.env.pop("SIDEA_IOS_TESTS", None)
        self.env.pop("SIDEA_IOS_SIMULATOR", None)
        stub(self.tools, "sleep", "exit 0")
        for name in ("swift", "xcodegen", "xcodebuild", "swiftlint", "ruff", "shellcheck", "actionlint", "npm", "uv"):
            stub(self.tools, name, f'echo "{name} $*" >> "{self.calls}"')
        stub(self.tools, "xcrun", 'echo "{}"')
        self.gh("exit 0")

    def gh(self, body):
        stub(self.tools, "gh", f'echo "gh $*" >> "{self.gh_log}"\n{body}')

    def commit(self, path, text="changed\n"):
        return commit(self.repo, path, text, self.env)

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

    def test_the_bridge_tests_run_for_what_they_read_and_not_for_other_swift(self):
        for path, expected in (("bridge/b.py", True), ("scripts/test-bridge.sh", True),
                               ("Packages/SideAProtocol/Sources/SideAProtocolFixtures/Fixtures/v1/a.json", True),
                               ("Sources/SideA/A.swift", False), ("Tests/SideATests/B.swift", False)):
            with self.subTest(path=path):
                self.gh_log.write_text("")
                target = self.repo / path
                sha = self.commit(path, (target.read_text() if target.exists() else "") + "\n")
                self.env["SIDEA_IOS_TESTS"] = "skip"
                result = self.check()
                self.assertEqual(result.returncode, 0, result.stderr)
                ran = sorted(line.split(" test_a.py: Ran 1 test")[0] for line in result.stdout.splitlines() if " test_a.py: Ran 1 test" in line)
                self.assertEqual(ran, BRIDGE_PYTHONS if expected else [])
                self.assertIn("swift test", self.calls.read_text())
                self.assertTrue((self.repo / "Sources/SideA/Resources/a.py").exists(), "the Swift tests read the synced bridge")
                git(self.repo, "push", "-q", "origin", f"{sha}:main", env=self.env)

    def test_a_bridge_test_that_fails_twice_fails_the_gate_and_one_that_fails_once_does_not(self):
        flag = self.repo.parent / "ran"
        body = "import pathlib, unittest\nclass T(unittest.TestCase):\n    def test(self):\n        flag = pathlib.Path({!r})\n        ran = flag.exists()\n        flag.touch()\n        self.assertTrue({})\n"
        self.env["SIDEA_TEST_JOBS"] = "1"
        (self.repo / "bridge/tests/test_a.py").unlink()
        self.commit("bridge/tests/test_b.py", body.format(str(flag), "ran"))
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("now run alone: test_b.py", result.stderr)
        self.gh_log.write_text("")
        sha = self.commit("bridge/tests/test_b.py", body.format(str(flag), "False"))
        self.assertNotEqual(self.check().returncode, 0)
        self.assertEqual(self.posts(), [])
        self.assertFalse(self.marker(sha).exists())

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
        for step in ("ci", "run build"):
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
        # Nothing changed since HEAD, so nothing runs: the easiest pass to record by mistake.
        self.assertIn("it ran against HEAD, not origin/main", self.check("HEAD").stderr)
        self.assertEqual(self.posts(), [])
        result = self.check("HEAD~1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"not recording a pass for {sha}: it ran against HEAD~1, not origin/main", result.stderr)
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
        (self.repo / "scratch.txt").write_text("uncommitted, and no part of that commit")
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

# The title and an empty body: without them GitHub copies the commit messages, credit lines included, onto main.
MERGED = "merge pr merge 7 --squash --match-head-commit abc123 --subject Quit works on Linux (#7) --body"


class MergePrTests(Fixture):
    def setUp(self):
        super().setUp()
        (self.repo / "scripts/merge-pr.sh").write_text((ROOT / "scripts/merge-pr.sh").read_text())
        (self.repo / "scripts/merge-pr.sh").chmod(0o755)
        self.state = self.repo.parent / "state"
        self.sha = "abc123"
        self.env.update(SIDEA_MERGE_ATTEMPTS="3", SIDEA_MERGE_INTERVAL="0")
        self.reads = self.repo.parent / "reads"

    def install(self, status="", pr="OPEN\tfalse\tabc123"):
        self.state.write_text(status)
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"\necho success > "{self.state}"')
        self.gh(
            f'''case "$*" in
  "pr view 7 --json title"*) echo "Quit works on Linux" ;;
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
case "$*" in "pr view 7 --json title"*) echo "Quit works on Linux"; exit 0 ;; "pr view"*) kind=view ;; *"/status "*) kind=status ;; "pr merge"*) echo "merge $*" >> "{self.calls}"; exit 0 ;; esac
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
        self.assertEqual(self.calls.read_text().strip(), MERGED)

    def test_a_status_that_shows_up_late_is_waited_for_and_check_is_not_rerun(self):
        self.lag('''case $kind in view) printf 'OPEN\\tfalse\\tabc123\\n' ;; status) [[ $n -ge 3 ]] && echo success || echo "" ;; esac''')
        result = self.merge()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls.read_text().strip(), MERGED)

    def test_a_head_that_changes_while_waiting_is_refused(self):
        self.lag('''case $kind in view) [[ $n -ge 2 ]] && printf 'OPEN\\tfalse\\tdef456\\n' || printf 'OPEN\\tfalse\\tabc123\\n' ;; status) echo "" ;; esac''')
        result = self.merge()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("changed from abc123 to def456", result.stderr)
        self.assertEqual(self.calls.read_text(), "")

    def test_drafts_and_closed_prs_are_refused(self):
        for pr in ("OPEN\ttrue\tabc123", "MERGED\tfalse\tabc123"):
            with self.subTest(pr=pr):
                self.install(status="success", pr=pr)
                self.assertNotEqual(self.merge().returncode, 0)
                self.assertEqual(self.calls.read_text(), "")


def checkout_and_a_github(base):
    checkout_with_an_origin(base)
    repo, env = base / "repo", clean_env()
    (repo / "scripts/merge-pr.sh").write_text((ROOT / "scripts/merge-pr.sh").read_text())
    (repo / "scripts/merge-pr.sh").chmod(0o755)
    (repo / "Sources/SideA/Resources/icon.svg").touch()  # git keeps no empty folder, and the merge tree is a fresh checkout
    commit(repo, "docs/shared.md", "one\n", env)
    git(repo, "push", "-q", "origin", "HEAD:main", env=env)
    subprocess.run(["git", "clone", "-q", str(base / "origin.git"), str(base / "github")], env=env, check=True)


class MergeTogetherTests(Fixture):
    """Real branches and a real origin; only gh is a fake, and its merge squashes onto origin's main like GitHub does."""

    START = staticmethod(checkout_and_a_github)

    def setUp(self):
        super().setUp()
        self.env.update(SIDEA_MERGE_ATTEMPTS="1", SIDEA_MERGE_INTERVAL="0")
        self.prs = self.repo.parent / "prs"
        self.prs.mkdir()
        github = self.repo.parent / "github"
        self.gh(f'''case "$*" in
  "pr view"*"--json title"*) echo "Change $3" ;;
  "pr view"*) cat "{self.prs}/$3" ;;
  "pr merge"*) [[ ! -e "{self.prs}/$3.refused" ]] || {{ rm "{self.prs}/$3.refused"; echo "not mergeable yet" >&2; exit 1; }}
    [[ ! -e "{self.prs}/$3.never" ]] || exit 1
    cd "{github}" && git fetch -q origin main "pull/$3/head:pr$3" && git checkout -q --detach origin/main && git merge -q --squash "pr$3" >/dev/null && git commit -qm "$*" && git push -q origin HEAD:main ;;
esac''')

    def pr(self, number, path, text, state="OPEN", draft="false", mergeable="MERGEABLE"):
        git(self.repo, "checkout", "-q", "--detach", "origin/main", env=self.env)
        sha = self.commit(path, text)
        git(self.repo, "push", "-q", "origin", f"{sha}:refs/pull/{number}/head", env=self.env)
        git(self.repo, "checkout", "-q", "--detach", "origin/main", env=self.env)
        (self.prs / str(number)).write_text(f"{state}\t{draft}\t{sha}\t{mergeable}\n")
        return sha

    def merge(self, *numbers):
        return subprocess.run(["bash", "scripts/merge-pr.sh", *map(str, numbers)], cwd=self.repo, env=self.env, capture_output=True, text=True, check=False, timeout=120)

    def landed(self):
        git(self.repo, "fetch", "-q", "origin", "main", env=self.env)
        return [line.split()[2] for line in git(self.repo, "log", "--reverse", "--format=%s", "origin/main", env=self.env).splitlines() if line.startswith("pr merge")]

    def test_each_lands_by_itself_after_one_check_of_all_of_them(self):
        one, two = self.pr(1, "bridge/one.py", ""), self.pr(2, "Sources/SideA/Two.swift", "")
        result = self.merge(1, 2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.landed(), ["1", "2"])
        calls = self.calls.read_text()
        self.assertEqual(calls.count("swift test"), 2, calls)  # the app's and the daemon's, once each
        self.assertNotIn("not exactly what was checked", result.stderr)
        merges = [line for line in self.gh_log.read_text().splitlines() if "pr merge" in line]
        self.assertIn(f"--squash --match-head-commit {one} --subject Change 1 (#1) --body", merges[0])
        self.assertIn(f"--squash --match-head-commit {two} --subject Change 2 (#2) --body", merges[1])
        # A second run uses the same tree again.
        self.pr(3, "docs/three.md", "three\n")
        self.pr(4, "docs/four.md", "four\n")
        self.assertEqual(self.merge(3, 4).returncode, 0)
        self.assertEqual(self.landed(), ["1", "2", "3", "4"])

    def test_one_without_a_status_is_checked_on_top_of_main_in_the_tree_that_stays(self):
        head = self.pr(1, "bridge/one.py", "")
        self.commit("docs/newer.md", "newer\n")
        git(self.repo, "push", "-q", "origin", "HEAD:main", env=self.env)
        result = self.merge(1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.landed(), ["1"])
        (merged,) = [line for line in self.gh_log.read_text().splitlines() if "pr merge" in line]
        self.assertIn(f"--match-head-commit {head} ", merged)
        tree = self.marker("trees") / "together"
        self.assertTrue((tree / "docs/newer.md").exists() and (tree / "bridge/one.py").exists())
        self.assertNotIn("not exactly what was checked", result.stderr)

    def test_a_merge_waits_for_the_one_that_is_running_and_names_a_lock_left_behind(self):
        self.pr(1, "docs/one.md", "one\n")
        lock = self.marker("trees") / "together.lock"
        lock.mkdir(parents=True)
        (lock / "pid").write_text(str(os.getpid()))
        # The first wait ends with the other run done, as its trap leaves things.
        stub(self.tools, "sleep", f'rm -rf "{lock}"')
        result = self.merge(1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"waiting for the merge that is running now (process {os.getpid()})", result.stdout)
        self.assertEqual(self.landed(), ["1"])
        self.assertFalse(lock.exists())
        self.pr(2, "docs/two.md", "two\n")
        gone = subprocess.Popen(["true"])
        gone.wait()
        stub(self.tools, "sleep", "exit 0")
        lock.mkdir()
        (lock / "pid").write_text(str(gone.pid))
        result = self.merge(2)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"remove {lock}", result.stderr)
        self.assertTrue(lock.exists())
        self.assertEqual(self.landed(), ["1"])

    def test_a_lock_another_waiting_run_took_meanwhile_is_not_called_left_behind(self):
        self.pr(1, "docs/one.md", "one\n")
        lock = self.marker("trees") / "together.lock"
        lock.mkdir(parents=True)
        gone = subprocess.Popen(["true"])
        gone.wait()
        (lock / "pid").write_text(str(gone.pid))
        # During the first pause a run that is alive has the lock; during the next one it is done.
        stub(self.tools, "sleep", f'if [[ -e "{lock}.taken" ]]; then rm -rf "{lock}"; else touch "{lock}.taken"; echo {os.getpid()} > "{lock}/pid"; fi')
        result = self.merge(1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"(process {os.getpid()})", result.stdout)
        self.assertEqual(self.landed(), ["1"])

    def test_one_closed_during_the_check_is_named_at_once(self):
        head = self.pr(1, "bridge/one.py", "")
        (self.prs / "1.never").touch()
        stub(self.tools, "ruff", f"printf 'CLOSED\\tfalse\\t{head}\\tUNKNOWN\\n' > \"{self.prs / '1'}\"")
        result = self.merge(1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("#1 was closed or made a draft during the check", result.stderr)
        self.assertEqual(self.landed(), [])

    def test_one_that_comes_to_conflict_during_the_check_is_named_at_once(self):
        head = self.pr(1, "bridge/one.py", "")
        (self.prs / "1.never").touch()
        stub(self.tools, "ruff", f"printf 'OPEN\\tfalse\\t{head}\\tCONFLICTING\\n' > \"{self.prs / '1'}\"")
        result = self.merge(1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GitHub says #1 conflicts with what landed before it", result.stderr)
        self.assertEqual(sum("pr merge" in line for line in self.gh_log.read_text().splitlines()), 1)

    def test_one_that_conflicts_is_named_before_anything_is_waited_for(self):
        self.pr(1, "docs/one.md", "one\n", mergeable="CONFLICTING")
        lock = self.marker("trees") / "together.lock"
        lock.mkdir(parents=True)
        (lock / "pid").write_text(str(os.getpid()))
        result = self.merge(1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("GitHub says #1 conflicts with main", result.stderr)

    def test_a_merge_told_to_stop_keeps_its_lock_until_the_check_has_ended_and_merges_nothing(self):
        """The lock used to go at once while the build went on in the tree, and the next merge reset it underneath."""
        self.pr(1, "bridge/one.py", "")
        lock = self.marker("trees") / "together.lock"
        # A gate started in the background ignores SIGINT, and so would the script.
        self.addCleanup(signal.signal, signal.SIGINT, signal.signal(signal.SIGINT, signal.default_int_handler))
        for stop in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(stop=stop):
                started, go = self.repo.parent / f"started{stop}", self.repo.parent / f"go{stop}"
                stub(self.tools, "ruff", f'touch "{started}"\nwhile [[ -e "{started}" && ! -e "{go}" ]]; do /bin/sleep 0.05; done')
                with subprocess.Popen(["bash", "scripts/merge-pr.sh", "1"], cwd=self.repo, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as run:
                    for _ in range(600):
                        if started.exists():
                            break
                        time.sleep(0.05)
                    try:
                        run.send_signal(stop)
                        with self.assertRaises(subprocess.TimeoutExpired):
                            run.wait(0.5)
                        self.assertTrue(lock.exists())
                    finally:
                        go.touch()  # else leaving the block waits for it without end
                    try:
                        self.assertEqual(run.wait(60), 143)
                    finally:
                        run.kill()
                self.assertFalse(lock.exists())
                self.assertEqual(self.landed(), [])

    def test_a_push_during_the_check_is_named_and_not_merged(self):
        self.pr(1, "bridge/one.py", "")
        (self.prs / "1.never").touch()
        stub(self.tools, "ruff", f"printf 'OPEN\\tfalse\\tdef456\\tMERGEABLE\\n' > \"{self.prs / '1'}\"")
        result = self.merge(1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("#1 was pushed to during the check", result.stderr)
        self.assertEqual(self.landed(), [])

    def test_the_relays_packages_are_installed_only_when_the_relay_changed(self):
        self.commit("relay/package-lock.json", "{}\n")
        git(self.repo, "push", "-q", "origin", "HEAD:main", env=self.env)
        self.pr(1, "docs/one.md", "one\n")
        self.pr(2, "relay/a.ts", "")
        for number, installs in ((1, 0), (2, 1)):
            self.assertEqual(self.merge(number).returncode, 0)
            self.assertEqual(self.calls.read_text().count("relay ci --no-audit"), installs)

    def test_nothing_lands_when_the_check_fails(self):
        self.pr(1, "bridge/tests/test_a.py", "import unittest\nclass T(unittest.TestCase):\n    def test(self): self.fail()\n")
        self.pr(2, "docs/two.md", "two\n")
        for numbers in ((1,), (1, 2)):
            self.assertNotEqual(self.merge(*numbers).returncode, 0)
            self.assertEqual(self.landed(), [])

    def test_nothing_lands_when_a_gate_was_skipped(self):
        self.pr(1, "Packages/P/A.swift", "")
        self.pr(2, "docs/two.md", "two\n")
        self.env["SIDEA_IOS_TESTS"] = "skip"
        result = self.merge(1, 2)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("recorded no pass", result.stderr)
        self.assertEqual(self.landed(), [])

    def test_a_draft_a_closed_one_and_a_conflict_are_left_out_and_named(self):
        self.pr(1, "docs/shared.md", "two\n")
        self.pr(2, "docs/shared.md", "three\n")
        self.pr(3, "docs/three.md", "three\n", draft="true")
        self.pr(4, "docs/four.md", "four\n", state="CLOSED")
        self.pr(5, "docs/five.md", "five\n")
        self.pr(6, "docs/six.md", "six\n", mergeable="CONFLICTING")
        result = self.merge(1, 2, 3, 4, 5, 6)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.landed(), ["1", "5"])
        for line in ("left out #2: it conflicts", "left out #3: it is a draft", "left out #4: it is CLOSED", "left out #6: GitHub says it conflicts"):
            self.assertIn(line, result.stderr)

    def test_a_refusal_while_github_catches_up_is_tried_again_and_a_lasting_one_stops(self):
        self.pr(1, "docs/one.md", "one\n")
        self.pr(2, "docs/two.md", "two\n")
        self.pr(3, "docs/three.md", "three\n")
        (self.prs / "1.refused").touch()
        (self.prs / "2.never").touch()
        result = self.merge(1, 2, 3)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.landed(), ["1"])
        self.assertIn("were not tried: 2 3", result.stderr)

    def test_a_pull_request_pushed_to_a_moment_ago_is_left_out(self):
        self.pr(1, "docs/one.md", "one\n")
        self.pr(2, "docs/two.md", "two\n")
        (self.prs / "1").write_text(f"OPEN\tfalse\t{'0' * 40}\n")
        result = self.merge(1, 2)
        self.assertEqual(self.landed(), ["2"])
        self.assertIn("left out #1: it was just pushed to", result.stderr)


class RerunTests(Fixture):
    """A test that fails in the full `swift test` run gets one more go on its own, only when every failure was read."""

    PLAIN = "✘ Test flaky() failed after 0.001 seconds with 1 issue.\n"
    PARAMETERIZED = "✘ Test paramFails(value:) with 3 test cases failed after 0.001 seconds with 2 issues.\n"
    NAMED = '✘ Test "Has a display name" failed after 0.001 seconds with 1 issue.\n'
    SUITE = "✘ Suite Things failed after 0.001 seconds with 1 issue.\n"

    def run_swift(self, failures, issues, known=0):
        """`swift test` prints these failures and the run's summary and fails; the rerun fails only for paramFails."""
        self.swift_prints(failures, issues, known)
        result = self.swift_gate()
        return result, self.reruns()

    def swift_gate(self):
        return subprocess.run(["bash", "scripts/test-swift.sh"], cwd=self.repo, env=self.env, capture_output=True, text=True, check=False)

    def reruns(self):
        return [line for line in self.calls.read_text().splitlines() if "--filter" in line]

    def swift_prints(self, failures, issues, known=0):
        including = f" (including {known} known issue{'s' if known != 1 else ''})" if known else ""
        summary = f"✘ Test run with 9 tests in 2 suites failed after 0.1 seconds with {issues} issue{'s' if issues != 1 else ''}{including}.\n"
        (self.repo.parent / "full.log").write_text(failures + summary)
        stub(self.tools, "swift", f'''echo "swift $*" >> "{self.calls}"
if [[ "$*" == test ]]; then cat "{self.repo.parent / "full.log"}"; exit 1; fi
[[ "$*" != *paramFails* ]]''')

    def test_a_parameterized_failure_is_rerun_with_the_flaky_one_and_still_fails(self):
        self.swift_prints(self.PLAIN + self.PARAMETERIZED, issues=3)
        self.commit("bridge/b.py", "")
        result = self.check()
        self.assertEqual(self.reruns(), ["swift test --skip-build --filter (flaky|paramFails)"])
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
        result = self.swift_gate()
        self.assertEqual(self.reruns(), [])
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

    def test_the_hook_lints_a_pushed_branch_and_runs_everything_for_main(self):
        (self.repo / ".githooks/pre-push").write_text((ROOT / ".githooks/pre-push").read_text())
        (self.repo / ".githooks/pre-push").chmod(0o755)
        stub(self.repo / "scripts", "check.sh", f'echo "check $*" >> "{self.calls}"')
        git(self.repo, "add", "-A", env=self.env)
        git(self.repo, "commit", "-qm", "hook", env=self.env)
        sha = git(self.repo, "rev-parse", "HEAD", env=self.env)
        for branch, passed, expected in (("topic", False, [f"check --lint {sha}"]),
                                         ("main", False, [f"check --sha {sha}", f"check --post {sha} --wait"]),
                                         ("topic", True, [f"check --post {sha} --wait"])):
            with self.subTest(branch=branch, passed=passed):
                self.calls.write_text("")
                if passed:
                    self.marker(sha).parent.mkdir(parents=True, exist_ok=True)
                    self.marker(sha).write_text("check.sh vs origin/main: public-scan")
                refs = f"refs/heads/topic {sha} refs/heads/{branch} {'0' * 40}\n(delete) {'0' * 40} refs/heads/gone {sha}\nrefs/tags/v1 {sha} refs/tags/v1 {'0' * 40}\n"
                result = subprocess.run([".githooks/pre-push", "origin", "url"], cwd=self.repo, env=self.env, input=refs, capture_output=True, text=True, check=False)
                self.assertEqual(result.returncode, 0, result.stderr)
                for _ in range(50):
                    if sorted(self.calls.read_text().splitlines()) == sorted(expected):
                        break
                    time.sleep(0.1)
                self.assertEqual(sorted(self.calls.read_text().splitlines()), sorted(expected))


    def test_lint_runs_the_linters_and_the_scan_and_no_build_or_test(self):
        for path in ("bridge/b.py", "Sources/SideA/A.swift", "apps/ios/B.swift", "site/a.ts", "relay/a.ts", "Daemon/C.swift", "scripts/x.sh"):
            sha = self.commit(path, "")
        result = self.check("--lint", sha)
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = self.calls.read_text()
        for name in ("ruff", "swiftlint", "shellcheck"):
            self.assertIn(name, calls)
        for name in ("swift test", "xcodebuild", "npm"):
            self.assertNotIn(name, calls)
        self.assertNotIn("Ran 1 test", result.stdout + result.stderr)
        self.assertEqual(self.posts(), [])
        self.assertFalse(self.marker(sha).exists())


class RoutingTests(Fixture):
    def calls_for(self, path, text="changed\n"):
        self.commit(path, text)
        result = self.check("HEAD~1")
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.calls.read_text()

    def test_ios_only_swift_runs_swiftlint(self):
        self.env["SIDEA_IOS_SIMULATOR"] = "NAMED"
        self.assertRegex(self.calls_for("apps/ios/View.swift"), r"swiftlint lint .*--baseline \.swiftlint-baseline\.json")

    def test_python_outside_the_bridge_runs_ruff_on_scripts(self):
        self.assertIn("ruff check", self.calls_for("scripts/tool.py", ""))

    def test_gateway_change_runs_its_locked_tests(self):
        calls = self.calls_for("mcp_gateway/gateway.py")
        self.assertIn("uv run --project mcp_gateway --locked --group test python -m unittest discover -s mcp_gateway", calls)
        self.assertNotIn("swift test", calls)

    def test_shell_and_workflow_changes_run_shellcheck_and_actionlint(self):
        calls = self.calls_for("scripts/tool.sh", "#!/bin/sh\n")
        self.assertIn("shellcheck scripts/", calls)
        self.assertIn(" .githooks/", calls)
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
        daemon = "swift test --package-path Daemon --disable-build-manifest-caching"
        for path, runs in (("Daemon/Sources/A.swift", True), ("Sources/SideACore/A.swift", True), ("Packages/P/A.swift", True),
                           ("bridge/b.py", True), ("Package.swift", True), ("Sources/SideA/View.swift", False)):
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
        self.assertIn("swift test --package-path Daemon --disable-build-manifest-caching", self.calls.read_text().splitlines())
        self.assertIn("daemon-tests", self.posts()[0])
        self.assertIn("mcp-gateway", self.posts()[0])

    def test_every_build_of_the_daemon_looks_for_new_files(self):
        for name in ("check.sh", "linux-check.sh", "linux-e2e.sh", "package-sidead.sh"):
            builds = [line for line in (ROOT / "scripts" / name).read_text().splitlines()
                      if ("--package-path Daemon " in line and "swift " in line) or "sw daemon Daemon build --build-tests" in line]
            self.assertTrue(builds, name)
            for line in builds:
                with self.subTest(script=name, line=line.strip()[:80]):
                    self.assertIn("--disable-build-manifest-caching", line)

    def test_a_docs_only_change_runs_no_linter(self):
        self.assertEqual(self.calls_for("docs/a.md"), "")


if __name__ == "__main__":
    unittest.main()
