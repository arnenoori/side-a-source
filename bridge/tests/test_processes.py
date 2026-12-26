"""The list of running processes, read from the kernel on a Mac and from ps everywhere else. The two must agree: what a
session's row says (stopped, its memory, which Codex processes are sessions) comes from it."""
import contextlib
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).parents[1]))
import hostos
import sessions

SLEEP = "import time; time.sleep(60)"


@unittest.skipUnless(hostos.DARWIN, "the kernel's own list is only read on a Mac")
class KernelListTests(unittest.TestCase):
    def setUp(self):
        sessions.COMMANDS.clear()
        self.addCleanup(sessions.COMMANDS.clear)

    def start(self, *args, **options):
        child = subprocess.Popen(args, **options)

        def stop():
            with contextlib.suppress(OSError):
                child.kill()
            child.wait()
            if child.stdin:
                child.stdin.close()
        self.addCleanup(stop)
        return child

    def until(self, condition, what):
        end = time.time() + 20
        while time.time() < end:
            if condition():
                return
            time.sleep(0.05)
        self.fail(f"{what} never happened")

    def words(self, pid):
        return sessions.process_tree()[3].get(pid)

    def test_it_says_what_ps_says(self):
        long = self.start(sys.executable, "-c", SLEEP, "é" * 100_000, "", "last")
        stopped = self.start("sleep", "60")
        os.kill(stopped.pid, signal.SIGSTOP)
        ended = self.start("true")
        family = [os.getpid(), long.pid, stopped.pid, ended.pid]
        self.until(lambda: [sessions.listed_tree(family)[4].get(pid, "")[:1] for pid in family[2:]] == ["T", "Z"], "the stop and the exit")
        self.until(lambda: SLEEP in hostos.command_line(long.pid), "the start")

        with patch.object(sessions, "listed_tree", side_effect=AssertionError("ps was asked")):
            memory, children, started, words, states = sessions.process_tree()
            sessions.measure(memory, family)
        listed = sessions.listed_tree(family)
        for pid in family:
            parent = next(parent for parent, kids in listed[1].items() if pid in kids)
            self.assertIn(pid, children[parent])
            self.assertEqual(started[pid], listed[2][pid])
        self.assertEqual([states[pid] for pid in family[2:]], ["T", "Z"])
        self.assertNotIn(states[os.getpid()], "TZ")
        self.assertEqual(words[long.pid].split(), listed[3][long.pid].split(None, 2)[:2])
        self.assertEqual(words[stopped.pid], "sleep 60")
        self.assertAlmostEqual(memory[long.pid], listed[0][long.pid], delta=0.3 * listed[0][long.pid])
        self.assertEqual((memory[ended.pid], words[ended.pid]), (0, ""))
        self.assertTrue(hostos.command_line(long.pid).endswith("é  last"))

    def test_a_process_that_ends_while_it_is_read_counts_as_nothing(self):
        child = self.start("sleep", "60")
        memory, children, _, _, _ = sessions.process_tree()
        self.assertIsNone(memory[child.pid])
        child.kill(); child.wait()
        self.assertEqual(sessions.footprint(child.pid, memory, children), (0, 1))
        self.assertEqual(hostos.command_line(child.pid), "")

    def test_only_ps_can_say_what_another_users_process_takes(self):
        self.assertIsNone(hostos.resident(1))
        memory = {1: None, os.getpid(): None}
        sessions.measure(memory, [1, os.getpid()])
        self.assertGreater(memory[1], 1)
        self.assertGreater(memory[os.getpid()], 1)

    def test_a_list_that_cannot_be_trusted_is_not_used(self):
        real = hostos.sysctl(1, 14, 0)
        size = hostos.PROCESS.size
        mine = next(at for at in range(0, len(real), size) if hostos.PROCESS.unpack_from(real, at)[2] == os.getpid())
        moved = bytes(real[:mine + 556]) + bytes(4) + bytes(real[mine + 556:-4])
        for raw in (bytes(real[:-8]), bytes(real[:mine]) + bytes(real[mine + size:]), moved, b""):
            with patch.object(hostos, "sysctl", return_value=memoryview(raw)):
                self.assertIsNone(hostos.processes())
                memory, _, _, words, _ = sessions.process_tree()
                self.assertGreater(memory[os.getpid()], 1)
                self.assertTrue(words[os.getpid()])
        with patch.object(hostos, "sysctl", side_effect=PermissionError):
            self.assertIn(os.getpid(), sessions.process_tree()[0])

    def test_the_list_may_grow_between_asking_its_size_and_reading_it(self):
        real, calls = hostos.libc().sysctl, []

        class Growing:
            @staticmethod
            def sysctl(mib, count, buffer, size, new, length):
                calls.append(buffer)
                if buffer is not None:
                    return real(mib, count, buffer, size, new, length)
                answer = real(mib, count, None, size, new, length)
                size._obj.value //= 3
                return answer
        with patch.object(hostos, "libc", return_value=Growing):
            self.assertIn(os.getpid(), [entry[0] for entry in hostos.processes()])
        self.assertGreater(len(calls), 2)

    def test_codex_is_found_by_the_name_it_was_started_as(self):
        # A shim called codex that is really another program, and one the shell turns into Codex after it was listed.
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        for name in ("resume", "login"):
            Path(folder.name, name).write_text("read\n")
        shim, login = (self.start("codex", name, executable="/bin/bash", cwd=folder.name, stdin=subprocess.PIPE) for name in ("resume", "login"))
        shell = self.start("/bin/bash", "-c", "read; exec -a /opt/bin/codex tail -f /dev/null", stdin=subprocess.PIPE)
        self.until(lambda: self.words(shell.pid) == "/bin/bash -c" and self.words(shim.pid) == "codex resume", "the start")
        shell.stdin.write(b"\n"); shell.stdin.flush()
        self.until(lambda: self.words(shell.pid) == "/opt/bin/codex -f", "the switch to Codex")
        _, children, _, words, _ = sessions.process_tree()
        parents = {child: parent for parent, kids in children.items() for child in kids}
        found = sessions.codex_pids(words, parents)
        self.assertIn(shim.pid, found); self.assertIn(shell.pid, found); self.assertNotIn(login.pid, found)

    def test_codex_started_through_node_is_its_child(self):
        wrapper = self.start(sys.executable, "-c", "import subprocess; subprocess.run(['codex'], executable='/usr/bin/tail')", "/opt/homebrew/bin/codex",
                             stdin=subprocess.PIPE)

        def found():
            _, children, _, words, _ = sessions.process_tree()
            parents = {child: parent for parent, kids in children.items() for child in kids}
            return [pid for pid in sessions.codex_pids(words, parents) if parents.get(pid) == wrapper.pid]
        self.until(lambda: len(found()) == 1, "Codex")

    def test_a_command_line_is_read_once_unless_it_is_codex(self):
        listed = [(50, 1, 100, "S", b"node"), (51, 1, 100, "S", b"codex-aarch64-ap")]
        with patch.object(hostos, "command_line", side_effect=lambda pid: f"program{pid} first second") as read:
            for _ in range(3):
                self.assertEqual(sessions.commands(listed), {50: "program50 first", 51: "program51 first"})
            self.assertEqual([call.args[0] for call in read.call_args_list], [50, 51, 51, 51])
            # The pid went to another process, and then that process became another program.
            sessions.commands([(50, 1, 200, "S", b"node")])
            sessions.commands([(50, 1, 200, "S", b"zsh")])
            self.assertEqual([call.args[0] for call in read.call_args_list[4:]], [50, 50])
        self.assertEqual(list(sessions.COMMANDS), [50])


class ListedTests(unittest.TestCase):
    def test_ps_is_the_list_where_the_kernel_has_none(self):
        with patch.object(hostos, "processes", return_value=None):
            memory, children, started, words, states = sessions.process_tree()
        me = os.getpid()
        self.assertGreater(memory[me], 1)
        self.assertIn(me, children[os.getppid()])
        self.assertLessEqual(started[me], time.time() + 1)
        self.assertTrue(words[me] and states[me])


if __name__ == "__main__":
    unittest.main()
