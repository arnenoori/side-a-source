import functools
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1]))
import cleanup
import sessions

OLD = time.time() - 200 * 86400
CWDS_IN_USE = cleanup.cwds_in_use


def git(cwd, *args):
    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                    "-C", str(cwd), *args], check=True, capture_output=True)


@functools.cache
def checkouts():
    """A repository with a worktree in each state, made once: git is most of what these tests wait for, and each gets its own copy."""
    folder = tempfile.TemporaryDirectory()
    unittest.addModuleCleanup(folder.cleanup)
    base = Path(folder.name).resolve()
    repo, merged, ahead, dirty = (base / name for name in ("repo", "merged", "ahead", "dirty"))
    repo.mkdir()
    git(repo, "init")
    (repo / "a.txt").write_text("a")
    (repo / ".gitignore").write_text(".env\nnode_modules/\n")
    git(repo, "add", ".")
    git(repo, "commit", "-m", "first")
    git(repo, "worktree", "add", "-b", "done", str(merged))
    (merged / "c.txt").write_text("c")
    git(merged, "add", ".")
    git(merged, "commit", "-m", "landed")
    git(repo, "merge", "--ff-only", "done")
    git(repo, "worktree", "add", "-b", "wip", str(ahead))
    (ahead / "b.txt").write_text("b")
    git(ahead, "add", ".")
    git(ahead, "commit", "-m", "more")
    git(repo, "worktree", "add", "-b", "messy", str(dirty))
    (dirty / "scratch.txt").write_text("untracked")
    git(repo, "worktree", "add", "-b", "new", str(base / "fresh"))
    return base


def asked_about(pid):
    """The real cwds_in_use with its lsof asked about one process and this one: all of a busy Mac's take it seconds, or its whole
    time limit. The third doesn't exist, so lsof ends with 1 as it does when it can't read every process."""
    run = subprocess.run

    def narrowed(command, **options):
        return run([*command, "-p", f"{pid},{os.getpid()},999999"] if command[0] == "lsof" else command, **options)
    with patch.object(cleanup.subprocess, "run", side_effect=narrowed):
        return CWDS_IN_USE()


class CleanupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        base = Path(self.temp.name).resolve()
        self.home, self.root = base / "home", base / "SideA"
        self.project = self.home / ".claude/projects/-code-app"
        self.project.mkdir(parents=True)
        home = patch.object(Path, "home", return_value=self.home)
        home.start()
        self.addCleanup(home.stop)
        self.addCleanup(self.temp.cleanup)

    def transcript(self, sid, age=OLD, companion=False):
        path = self.project / f"{sid}.jsonl"
        path.write_text(json.dumps({"type": "user", "uuid": sid, "timestamp": "2026-01-01T10:00:00Z", "cwd": "/code/app",
                                    "message": {"content": f"Prompt for {sid}"}}) + "\n")
        if companion:
            sub = self.project / sid / "subagents"
            sub.mkdir(parents=True)
            (sub / "agent-1.jsonl").write_text("{}\n")
            os.utime(sub / "agent-1.jsonl", (age, age))
        os.utime(path, (age, age))
        return path

    def test_disk_buckets_match_archive_candidates_in_one_walk(self):
        now = time.time()
        for sid, days in [('young', 10), ('month', 45), ('quarter', 100), ('pinned', 200), ('running', 200)]:
            self.transcript(sid, age=now - days * 86400, companion=True)
        codex = self.home / '.codex/sessions/2026/01/01'
        codex.mkdir(parents=True)
        rollout = codex / 'rollout-2026-01-01-thread.jsonl'
        rollout.write_text('{}\n'); os.utime(rollout, (OLD, OLD))
        (codex / 'other.txt').write_text('extra bytes')
        expected = {}
        with patch.object(cleanup, 'running_ids', return_value={'running'}):
            for days in (30, 60, 90):
                old = list(cleanup.old_conversations(self.root, days, ['pinned']))
                expected[str(days)] = {'days': days, 'count': len(old), 'bytes': sum(item[3] for item in old)}
            scandir = os.scandir
            with patch.object(cleanup.os, 'scandir', wraps=scandir) as scans, \
                 patch.object(cleanup, 'transcripts', side_effect=AssertionError('second traversal')), \
                 patch.object(cleanup, 'size_of', side_effect=AssertionError('second traversal')):
                report = cleanup.disk(self.root, keep=['pinned'], days_list=[30, 60, 90])
            walked = [str(call.args[0]) for call in scans.call_args_list]
        self.assertEqual(len(walked), len(set(walked)))
        self.assertEqual(report['buckets'], expected)
        self.assertEqual(report['old'], expected['90'])
        self.assertEqual(report['conversations'], 6)
        self.assertEqual(report['projects'][0]['conversations'], 5)
        self.assertEqual(report['total'], cleanup.size_of(self.home / '.claude/projects') + cleanup.size_of(self.home / '.codex/sessions'))
        self.assertNotIn('buckets', cleanup.disk(self.root))

    def test_disk_keeps_linked_project_totals_without_following_nested_directory_links(self):
        self.transcript('old', companion=True)
        (self.project / 'nested-link').symlink_to(self.project, target_is_directory=True)
        (self.project.parent / 'linked-project').symlink_to(self.project, target_is_directory=True)
        report = cleanup.disk(self.root, days_list=[90])
        self.assertEqual(report['conversations'], 2)
        self.assertEqual(report['claude'], cleanup.size_of(self.project) * 2)
        self.assertEqual(report['buckets']['90']['bytes'], sum(item[3] for item in cleanup.old_conversations(self.root)))

    def test_archive_moves_old_skips_pinned_and_running_then_restores(self):
        old = self.transcript("old", companion=True)
        self.transcript("pinned")
        self.transcript("running")
        self.transcript("fresh", age=time.time())
        registry = self.home / ".claude/sessions"
        registry.mkdir(parents=True)
        (registry / f"{os.getpid()}.json").write_text(json.dumps({"pid": os.getpid(), "sessionId": "running"}))
        sessions.index(self.root)
        self.assertEqual(len(sessions.recent(self.root)["sessions"]), 4)

        report = cleanup.disk(self.root, keep=["pinned"])
        self.assertEqual(report["old"]["count"], 1)
        self.assertEqual(report["projects"][0]["path"], "/code/app")

        result = cleanup.archive(self.root, 90, keep=["pinned"])
        self.assertEqual([Path(m["path"]).name for m in result["moved"]], ["old.jsonl"])
        self.assertGreater(result["bytes"], 0)
        self.assertFalse(old.exists())
        archived = self.root / "archive/.claude/projects/-code-app"
        self.assertTrue((archived / "old.jsonl").exists())
        self.assertTrue((archived / "old/subagents/agent-1.jsonl").exists())
        self.assertEqual({p.stem for p in self.project.glob("*.jsonl")}, {"pinned", "running", "fresh"})
        self.assertNotIn("old", {s["id"] for s in sessions.recent(self.root)["sessions"]})

        back = cleanup.restore(self.root)
        self.assertEqual([Path(p).name for p in back["restored"]], ["old.jsonl"])
        self.assertTrue(old.exists() and (self.project / "old/subagents/agent-1.jsonl").exists())
        self.assertLess(old.stat().st_mtime, time.time() - 100 * 86400)
        self.assertFalse(any((self.root / "archive").rglob("*.jsonl")))
        self.assertIn("old", {s["id"] for s in sessions.recent(self.root)["sessions"]})

    def test_restore_never_overwrites(self):
        self.transcript("old")
        cleanup.archive(self.root, 90)
        self.transcript("old", age=time.time())
        result = cleanup.restore(self.root)
        self.assertEqual(result["restored"], [])
        self.assertEqual(len(result["skipped"]), 1)
        self.assertTrue((self.root / "archive/.claude/projects/-code-app/old.jsonl").exists())

    def test_archive_counts_only_what_moved_and_reports_failures(self):
        self.transcript("taken", companion=True)
        self.transcript("broken")
        self.transcript("fine")
        archived = self.root / "archive/.claude/projects/-code-app"
        archived.mkdir(parents=True)
        (archived / "taken.jsonl").write_text("already here\n")
        real = cleanup.shutil.move

        def move(source, destination):
            if source.endswith("broken.jsonl"):
                raise PermissionError(13, "Permission denied")
            return real(source, destination)

        sessions.index(self.root)
        with patch.object(cleanup.shutil, "move", side_effect=move):
            result = cleanup.archive(self.root, 90)
        self.assertEqual([Path(m["path"]).name for m in result["moved"]], ["fine.jsonl"])
        self.assertEqual(result["errors"], ["broken.jsonl: Permission denied"])
        self.assertTrue((self.project / "taken.jsonl").exists() and (self.project / "taken/subagents/agent-1.jsonl").exists())
        self.assertFalse((archived / "taken").exists())
        self.assertEqual({s["id"] for s in sessions.recent(self.root)["sessions"]}, {"taken", "broken"})

    def test_codex_profile_history_is_counted_archived_and_restored(self):
        own = self.home / ".codex/sessions/2026/01/01"
        shared = self.root / "codex-conversations/sessions/2026/01/01"
        paths = []
        for folder, name in ((own, "rollout-2026-01-01-mine"), (shared, "rollout-2026-01-01-profile")):
            folder.mkdir(parents=True)
            path = folder / f"{name}.jsonl"
            path.write_text(json.dumps({"type": "session_meta", "payload": {"id": name[-7:], "cwd": "/code/app"}}) + "\n")
            os.utime(path, (OLD, OLD))
            paths.append(path)
        report = cleanup.disk(self.root)
        self.assertEqual((report["conversations"], report["old"]["count"]), (2, 2))
        self.assertEqual(report["codex"], sum(path.stat().st_size for path in paths))
        result = cleanup.archive(self.root, 90)
        self.assertEqual(sorted(Path(m["path"]).name for m in result["moved"]), sorted(path.name for path in paths))
        self.assertFalse(any(path.exists() for path in paths))
        back = cleanup.restore(self.root)
        self.assertEqual(sorted(back["restored"]), sorted(str(path) for path in paths))
        self.assertTrue(all(path.exists() for path in paths))


class WorktreeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        home = patch.object(Path, "home", return_value=self.base / "home")
        home.start()
        self.addCleanup(home.stop)
        in_use = patch.object(cleanup, "cwds_in_use", return_value=set())
        in_use.start()
        self.addCleanup(in_use.stop)
        made = checkouts()
        shutil.copytree(made, self.base, dirs_exist_ok=True)
        # A worktree and its repository name each other by full path.
        for link in (*self.base.glob("*/.git/worktrees/*/gitdir"), *(path for path in self.base.glob("*/.git") if path.is_file())):
            link.write_text(link.read_text().replace(str(made), str(self.base)))
        self.repo, self.merged, self.ahead, self.dirty = (self.base / name for name in ("repo", "merged", "ahead", "dirty"))
        self.root = self.base / "SideA"
        project = self.base / "home/.claude/projects/-repo"
        project.mkdir(parents=True)
        for sid, cwd in (("in-ahead", self.ahead), ("in-repo", self.repo), ("no-repo", self.base / "home"), ("gone", self.base / "missing")):
            (project / f"{sid}.jsonl").write_text(json.dumps({"type": "user", "uuid": sid, "timestamp": "2026-10-01T10:00:00Z", "cwd": str(cwd),
                                                              "message": {"content": f"Work in {cwd.name}"}}) + "\n")
        sessions.index(self.root)

    def listing(self):
        return {Path(w["path"]).name: w for w in cleanup.worktrees(self.root)["worktrees"]}

    def test_ignored_files_are_queried_once_even_when_the_query_fails(self):
        with patch.object(cleanup, 'ignored', wraps=cleanup.ignored) as ignored:
            first = cleanup.worktrees(self.root)['worktrees']
        self.assertEqual(len(ignored.call_args_list), len(first))
        self.assertEqual(len({call.args[0] for call in ignored.call_args_list}), len(first))
        with patch.object(cleanup, 'ignored', return_value=None) as ignored:
            second = cleanup.worktrees(self.root)['worktrees']
        self.assertEqual(len(ignored.call_args_list), len(second))
        self.assertTrue(all(row['refused'] == 'Could not list its ignored files.' for row in second))
        self.assertEqual([row['path'] for row in first], [row['path'] for row in second])

    def test_lists_each_worktrees_state_and_what_counts_as_in_use(self):
        found = self.listing()
        self.assertEqual(set(found), {"merged", "ahead", "dirty", "fresh"})
        self.assertEqual((found["merged"]["branch"], found["merged"]["merged"], found["merged"]["dirty"]), ("done", True, False))
        self.assertEqual((found["ahead"]["merged"], found["ahead"]["dirty"]), (False, False))
        self.assertTrue(found["dirty"]["dirty"])
        self.assertLess(found["merged"]["age"], 600)
        self.assertEqual((found["merged"]["inUse"], found["merged"]["refused"]), (False, None))
        self.assertFalse(found["fresh"]["merged"])
        with patch.object(cleanup.time, "time", return_value=time.time() + 8 * 86400):
            self.assertTrue(self.listing()["fresh"]["merged"])
        registry = Path.home() / ".claude/sessions"
        registry.mkdir(parents=True)
        (registry / f"{os.getpid()}.json").write_text(json.dumps({"pid": os.getpid(), "cwd": str(self.ahead / "sub")}))
        (registry / "1.json").write_text(json.dumps({"pid": 1, "cwd": str(self.merged)}))
        with patch.object(cleanup.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "p1\nfcwd\nn/\n", "")):
            cwds = CWDS_IN_USE()
        self.assertTrue(cleanup.in_use(str(self.ahead), cwds))
        self.assertFalse(cleanup.in_use(str(self.merged), cwds))
        with patch.object(cleanup.subprocess, "run", side_effect=OSError):
            self.assertIsNone(CWDS_IN_USE())
        self.assertIn("Could not check", cleanup.refusal(str(self.merged), None))

    def test_removal_refuses_whatever_would_lose_work_and_removes_a_clean_merged_worktree(self):
        self.assertFalse(cleanup.remove_worktree(str(self.dirty))["removed"])
        self.assertTrue((self.dirty / "scratch.txt").exists())
        self.assertFalse(cleanup.remove_worktree(str(self.repo))["removed"])
        lone = self.base / "lone"
        git(self.repo, "worktree", "add", "--detach", str(lone))
        (lone / "d.txt").write_text("d")
        git(lone, "add", ".")
        git(lone, "commit", "-m", "only here")
        (self.merged / "node_modules/pkg").mkdir(parents=True)
        (self.merged / "node_modules/pkg/index.js").write_text("x")
        found = self.listing()
        self.assertIsNone(found["lone"]["branch"])
        self.assertIn("no branch", found["lone"]["refused"])
        self.assertEqual((found["merged"]["refused"], found["merged"]["regenerable"]), (None, ["node_modules"]))
        result = cleanup.remove_worktree(str(lone))
        self.assertFalse(result["removed"])
        self.assertIn("no branch", result["error"])
        self.assertTrue((lone / "d.txt").exists())
        (self.merged / ".env").write_text("SECRET=1")
        self.assertIn(".env", self.listing()["merged"]["refused"])
        result = cleanup.remove_worktree(str(self.merged))
        self.assertFalse(result["removed"])
        self.assertIn(".env", result["error"])
        self.assertTrue((self.merged / ".env").exists())
        (self.merged / ".env").unlink()
        process = subprocess.Popen(["sleep", "30"], cwd=self.merged)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        with patch.object(cleanup, "cwds_in_use", lambda: asked_about(process.pid)):
            found = self.listing()["merged"]
            self.assertTrue(found["inUse"])
            self.assertEqual(found["refused"], "A session is working here.")
            self.assertEqual(cleanup.remove_worktree(str(self.merged))["error"], "A session is working here.")
            self.assertTrue(self.merged.exists())
            process.kill()
            process.wait()
            self.assertTrue(cleanup.remove_worktree(str(self.merged))["removed"])
        self.assertFalse(self.merged.exists())
        self.assertTrue(self.repo.exists())

    def test_an_ignored_file_in_a_source_folder_named_like_an_output_is_kept(self):
        """Any folder called build or target counted as output, so its .env went with the worktree though the folder is in git."""
        git(self.repo, "worktree", "add", "-b", "source", str(self.base / "source"))
        tree = self.base / "source"
        (tree / "build/dist").mkdir(parents=True)
        (tree / "build/release.py").write_text("ship()")
        git(tree, "add", "-f", "build/release.py")
        git(tree, "commit", "-m", "a build folder of its own")
        (tree / "build/dist/app").write_text("made")
        (self.repo / ".git/info/exclude").write_text(".env\ndist/\n")
        self.assertEqual(cleanup.ignored(str(tree)), ([], ["dist"]))
        (tree / "build/.env").write_text("SECRET=1")
        self.assertEqual(cleanup.ignored(str(tree))[0], ["build/.env"])
        self.assertFalse(cleanup.remove_worktree(str(tree))["removed"])
        self.assertTrue((tree / "build/.env").exists())

    def test_every_folder_named_like_an_output_is_looked_at_for_source(self):
        """Only the outermost one was, and a name git quotes was looked up by its quoted form."""
        tree = self.base / "nested"
        git(self.repo, "worktree", "add", "-b", "nested", str(tree))
        for folder in ("build/dist", "\u00e9/build"):
            (tree / folder).mkdir(parents=True)
            (tree / folder / "a.py").write_text("ship()")
        git(tree, "add", "-f", ".")
        git(tree, "commit", "-m", "source in both")
        (self.repo / ".git/info/exclude").write_text(".env\n")
        for folder in ("build/dist", "\u00e9/build"):
            (tree / folder / ".env").write_text("SECRET=1")
            self.assertEqual(cleanup.ignored(str(tree)), ([f"{folder}/.env"], []))
            self.assertFalse(cleanup.remove_worktree(str(tree))["removed"])
            (tree / folder / ".env").unlink()

    def test_untracked_work_counts_whatever_the_users_status_settings_hide(self):
        git(self.repo, "config", "status.showUntrackedFiles", "no")
        self.assertFalse(cleanup.remove_worktree(str(self.dirty))["removed"])
        self.assertTrue((self.dirty / "scratch.txt").exists())
        self.assertTrue(self.listing()["dirty"]["dirty"])

    def test_a_program_the_repository_names_as_its_monitor_never_runs(self):
        ran = self.base / "ran"
        monitor = self.base / "monitor.sh"
        monitor.write_text(f"#!/bin/sh\ntouch '{ran}'\n")
        monitor.chmod(0o755)
        git(self.repo, "config", "core.fsmonitor", str(monitor))
        self.listing()
        cleanup.remove_worktree(str(self.dirty))
        self.assertFalse(ran.exists())

    def test_a_file_git_was_told_to_pass_over_is_kept(self):
        for flag in ("--skip-worktree", "--assume-unchanged"):
            tree = self.base / flag.strip("-")
            git(self.repo, "worktree", "add", "-b", tree.name, str(tree))
            name = "passed-over.txt"
            (tree / name).write_text("as committed")
            git(tree, "add", name)
            git(tree, "commit", "-m", "a file")
            git(tree, "update-index", flag, name)
            (tree / name).write_text("mine")
            self.assertFalse(cleanup.remove_worktree(str(tree))["removed"])
            self.assertEqual((tree / name).read_text(), "mine")


if __name__ == "__main__":
    unittest.main()
