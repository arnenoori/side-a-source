"""The app sends the transcripts that just changed to a helper that keeps running. It must leave the same index as the
process of its own each pass used to get."""
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

BRIDGE = Path(__file__).resolve().parents[1] / "sidea_bridge.py"


class IndexHelperTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(os.path.realpath(temp.name))
        self.home = self.folder / "home"
        self.project = self.home / ".claude/projects/-code-app"
        self.rollouts = self.home / ".codex/sessions/2026/12/24"
        for path in (self.project / "s1/subagents", self.rollouts):
            path.mkdir(parents=True)
        self.env = {**{key: value for key, value in os.environ.items() if key not in ("CLAUDE_CONFIG_DIR", "CODEX_HOME")}, "HOME": str(self.home)}
        self.helper = subprocess.Popen(self.command("helper", "serve"), env=self.env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       stderr=subprocess.DEVNULL, text=True)
        self.addCleanup(self.stop)
        self.asked = 0
        self.generations = {"alone": [], "helper": []}

    def command(self, root, *args):
        return [sys.executable, str(BRIDGE), "--root", str(self.folder / root), "sessions", *args]

    def stop(self):
        self.helper.stdin.close()
        self.assertEqual(self.helper.wait(timeout=60), 0)
        self.helper.stdout.close()

    def ask(self, *args):
        self.asked += 1
        self.helper.stdin.write(json.dumps({"id": self.asked, "args": list(args)}) + "\n")
        self.helper.stdin.flush()
        reply = json.loads(self.helper.stdout.readline())
        self.assertEqual(reply.pop("id"), self.asked)
        return reply

    def index(self, *paths):
        """One pass each way, over the same files."""
        args = ["index", "--seconds", "20", *(part for path in paths for part in ("--path", str(path)))]
        alone = subprocess.run(self.command("alone", *args), env=self.env, capture_output=True, text=True, timeout=120, check=False)
        self.assertEqual(alone.returncode, 0, alone.stderr)
        result = json.loads(alone.stdout)
        self.assertEqual(self.ask(*args), {"result": result})
        self.assertEqual(self.contents("helper"), self.contents("alone"))
        return result

    def contents(self, root):
        db = sqlite3.connect(self.folder / root / "runtime/sessions.db")
        try:
            tables = [name for (name,) in db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
            found = {}
            for table in tables:
                # When a view was last used is a clock's reading, not content.
                columns = [row[1] for row in db.execute(f"PRAGMA table_info('{table}')") if (table, row[1]) != ("view_state", "used")]
                rows = [dict(zip(columns, row)) for row in db.execute(f"SELECT {','.join(columns)} FROM '{table}'")] if columns else []
                for row in rows if table == "view_state" else ():
                    # A random mark, new when a view is made again: which one it is in turn must match, not the mark.
                    marks = self.generations[root]
                    if row["generation"] not in marks:
                        marks.append(row["generation"])
                    row["generation"] = marks.index(row["generation"])
                found[table] = sorted(map(repr, rows))
            return found
        finally:
            db.close()

    def write(self, path, *entries, mode="a", end="\n"):
        with open(path, mode) as stream:
            stream.write("".join(json.dumps(entry) + "\n" for entry in entries)[:-1] + end)

    @staticmethod
    def said(kind, ident, text):
        content = text if kind == "user" else [{"type": "text", "text": text}]
        return {"type": kind, "uuid": ident, "timestamp": "2026-12-24T10:00:00Z", "cwd": "/code/app", "message": {"content": content}}

    def test_the_index_is_the_one_separate_processes_leave(self):
        session, other = self.project / "s1.jsonl", self.project / "s2.jsonl"
        self.write(session, self.said("user", "u1", "Make the search faster"))
        self.assertEqual(self.index(session)["indexed"], 1)
        self.write(session, self.said("assistant", "a1", "The búsqueda is faster " * 400))
        self.write(other, self.said("user", "u2", "Another conversation"))
        self.assertEqual(self.index(session, other), {"remaining": 0, "indexed": 2, "sessions": 2})
        # Nothing new, and a line still being written, whose rest comes in the next pass.
        self.assertEqual(self.index(session)["indexed"], 0)
        line = json.dumps(self.said("assistant", "a2", "written in two halves"))
        with open(session, "a") as stream:
            stream.write(line[:60])
        self.index(session)
        with open(session, "a") as stream:
            stream.write(line[60:] + "\n")
        self.index(session)
        found = self.ask("search", "halves")["result"]["sessions"]
        self.assertEqual([row["id"] for row in found], ["s1"])
        agent = self.project / "s1/subagents/agent-7.jsonl"
        self.write(agent, {**self.said("user", "u3", "Look for the slow query"), "isSidechain": True, "agentId": "7"})
        self.index(agent)
        rollout = self.rollouts / "rollout-2026-12-24T10-00-00-0199aaaa-0000-7000-8000-000000000001.jsonl"
        self.write(rollout, {"timestamp": "2026-12-24T10:00:00Z", "type": "session_meta",
                             "payload": {"id": "0199aaaa-0000-7000-8000-000000000001", "cwd": "/code/app"}},
                   {"timestamp": "2026-12-24T10:00:01Z", "type": "response_item",
                    "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "Write the tests"}]}})
        self.assertEqual(self.index(rollout)["indexed"], 1)
        # A transcript started over, one that isn't JSON, one that went, and a file that is no transcript.
        self.write(session, self.said("user", "u9", "Started over"), mode="w")
        self.index(session)
        other.write_text("not json\n[1, 2]\n" + json.dumps(self.said("user", "u4", "after the noise")) + "\n")
        self.index(other)
        session.unlink()
        self.index(session, other, self.project / "never-there.jsonl", self.home / "notes.txt")

    def test_only_the_catch_up_is_refused(self):
        self.assertEqual(self.ask("index", "--seconds", "1"), {"error": "Not available here"})
        self.assertEqual(self.ask("serve"), {"error": "Not available here"})
        path = self.project / "s1.jsonl"
        self.write(path, self.said("user", "u1", "Still answers"))
        self.assertEqual(self.ask("index", "--path", str(path))["result"]["indexed"], 1)

    def test_a_pass_already_under_way_is_waited_out(self):
        path = self.project / "s1.jsonl"
        self.write(path, self.said("user", "u1", "Hello"))
        self.index(path)
        self.write(path, self.said("user", "u2", "Again"))
        with open(self.folder / "helper/runtime/sessions.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            self.assertEqual(self.ask("index", "--path", str(path)), {"result": {"remaining": -1, "indexed": 0, "sessions": 0}})
        self.assertEqual(self.ask("index", "--path", str(path))["result"]["indexed"], 1)

    def test_a_deleted_index_is_started_over(self):
        path = self.project / "s1.jsonl"
        self.write(path, self.said("user", "u1", "Hello"))
        self.index(path)
        for file in (self.folder / "helper/runtime").glob("sessions.db*"):
            file.unlink()
        self.generations = {"alone": [], "helper": []}
        self.assertEqual(self.ask("index", "--path", str(path)), {"result": {"remaining": 0, "indexed": 1, "sessions": 1}})
        self.assertEqual(self.contents("helper"), self.contents("alone"))


if __name__ == "__main__":
    unittest.main()
