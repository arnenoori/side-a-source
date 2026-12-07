import json
import os
from pathlib import Path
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


def git(cwd, *args):
    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                    "-C", str(cwd), *args], check=True, capture_output=True)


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
        self.repo = self.base / "repo"
        self.repo.mkdir()
        git(self.repo, "init")
        (self.repo / "a.txt").write_text("a")
        (self.repo / ".gitignore").write_text(".env\nnode_modules/\n")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-m", "first")
        self.merged, self.ahead, self.dirty, self.fresh = (self.base / name for name in ("merged", "ahead", "dirty", "fresh"))
        git(self.repo, "worktree", "add", "-b", "done", str(self.merged))
        (self.merged / "c.txt").write_text("c")
        git(self.merged, "add", ".")
        git(self.merged, "commit", "-m", "landed")
        git(self.repo, "merge", "--ff-only", "done")
        git(self.repo, "worktree", "add", "-b", "wip", str(self.ahead))
        (self.ahead / "b.txt").write_text("b")
        git(self.ahead, "add", ".")
        git(self.ahead, "commit", "-m", "more")
        git(self.repo, "worktree", "add", "-b", "messy", str(self.dirty))
        (self.dirty / "scratch.txt").write_text("untracked")
        git(self.repo, "worktree", "add", "-b", "new", str(self.fresh))
        self.root = self.base / "SideA"
        project = self.base / "home/.claude/projects/-repo"
        project.mkdir(parents=True)
        for sid, cwd in (("in-ahead", self.ahead), ("in-repo", self.repo)):
            (project / f"{sid}.jsonl").write_text(json.dumps({"type": "user", "uuid": sid, "timestamp": "2026-10-01T10:00:00Z", "cwd": str(cwd),
                                                              "message": {"content": f"Work in {cwd.name}"}}) + "\n")
        sessions.index(self.root)

    def listing(self):
        return {Path(w["path"]).name: w for w in cleanup.worktrees(self.root)["worktrees"]}

    def test_ignored_files_are_queried_once_even_when_the_query_fails(self):
        with patch.object(cleanup, 'cwds_in_use', return_value=set()), patch.object(cleanup, 'ignored', wraps=cleanup.ignored) as ignored:
            first = cleanup.worktrees(self.root)['worktrees']
        self.assertEqual(len(ignored.call_args_list), len(first))
        self.assertEqual(len({call.args[0] for call in ignored.call_args_list}), len(first))
        with patch.object(cleanup, 'cwds_in_use', return_value=set()), patch.object(cleanup, 'ignored', return_value=None) as ignored:
            second = cleanup.worktrees(self.root)['worktrees']
        self.assertEqual(len(ignored.call_args_list), len(second))
        self.assertTrue(all(row['refused'] == 'Could not list its ignored files.' for row in second))
        self.assertEqual([row['path'] for row in first], [row['path'] for row in second])

    def test_repo_discovery_uses_one_rev_parse_and_skips_non_repositories(self):
        outside = self.base / 'outside'; outside.mkdir()
        with patch.object(cleanup, 'git', wraps=cleanup.git) as calls:
            found = cleanup.repos([str(self.repo), str(self.ahead), str(outside), str(self.base / 'missing')])
        self.assertEqual(found, [str(self.repo)])
        self.assertEqual(calls.call_count, 2)
        self.assertTrue(all(call.args == ('rev-parse', '--path-format=absolute', '--git-common-dir', '--show-toplevel') for call in calls.call_args_list))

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
            cwds = cleanup.cwds_in_use()
        self.assertTrue(cleanup.in_use(str(self.ahead), cwds))
        self.assertFalse(cleanup.in_use(str(self.merged), cwds))
        with patch.object(cleanup.subprocess, "run", side_effect=OSError):
            self.assertIsNone(cleanup.cwds_in_use())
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

if __name__ == "__main__":
    unittest.main()
