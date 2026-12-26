"""The app starts the bridge through cached_bridge.py, which keeps its compiled form in Side A's folder. A start must do the
same with and without it, and a kept file that is old or damaged must never decide what runs."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

BRIDGE = Path(__file__).resolve().parents[1]


class CachedBridgeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        folder = Path(temp.name)
        self.scripts, self.root, self.home = folder / "Side A.app" / "bridge", folder / "Side A", folder / "home"
        for path in (self.scripts, self.root / "runtime", self.home):
            path.mkdir(parents=True)
        for source in BRIDGE.glob("*.py"):
            shutil.copy(source, self.scripts)

    def start(self, *args, script="cached_bridge.py"):
        env = {key: value for key, value in os.environ.items() if key not in ("PYTHONDONTWRITEBYTECODE", "PYTHONPYCACHEPREFIX", "CLAUDE_CONFIG_DIR")}
        done = subprocess.run([sys.executable, str(self.scripts / script), "--root", str(self.root), *args], env={**env, "HOME": str(self.home)},
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120, check=False)
        self.assertFalse((self.scripts / "__pycache__").exists())
        return done.returncode, done.stdout, done.stderr

    def kept(self):
        return {path.name.partition(".")[0]: path for path in (self.root / "runtime/compiled").rglob("*") if path.is_file()}

    def stamps(self):
        return {name: (path.stat().st_size, path.stat().st_mtime_ns) for name, path in self.kept().items()}

    def replace_answer(self, answer):
        """Another version of the script, the same length as the last."""
        path = self.scripts / "sidea_bridge.py"
        text = path.read_text().partition("\ndef build_parser():")[0]
        path.write_text(f"{text}\ndef build_parser():\n    print({answer!r})\n    raise SystemExit(0)\n\n\ndef run():\n    build_parser()\n")

    def test_every_answer_is_the_one_the_script_itself_gives(self):
        for args in (("hook", "status"), ("sessions", "recent"), ("status", "not-an-account"), ("nonsense",), ()):
            with self.subTest(args=args):
                plain = self.start(*args, script="sidea_bridge.py")
                self.assertEqual(self.start(*args), plain)
                self.assertEqual(self.start(*args), plain)

    def test_the_second_start_uses_what_the_first_kept(self):
        self.assertEqual(self.start("sessions", "recent")[0], 0)
        kept = self.kept()
        # The bridge's own modules, and none of Python's.
        self.assertLessEqual({"sidea_bridge", "sessions", "hostos"}, set(kept))
        self.assertLessEqual(set(kept), {path.stem for path in BRIDGE.glob("*.py")})
        self.assertEqual((self.root / "runtime/compiled").stat().st_mode & 0o077, 0)
        before = self.stamps()
        self.assertEqual(self.start("sessions", "recent")[0], 0)
        self.assertEqual(self.stamps(), before)

    def test_an_updated_script_is_what_runs(self):
        self.replace_answer("one")
        self.assertEqual(self.start("hook", "status")[1], "one\n")
        self.replace_answer("two")
        os.utime(self.scripts / "sidea_bridge.py", (1_700_000_000, 1_700_000_000))
        self.assertEqual(self.start("hook", "status")[1], "two\n")

    def test_a_damaged_file_is_written_again(self):
        right = self.start("sessions", "recent")
        whole = {name: path.read_bytes() for name, path in self.kept().items()}
        damage = {"cut short": lambda data: data[:len(data) // 2], "only its header": lambda data: data[:16], "empty": lambda data: b"",
                  "zeros": lambda data: bytes(len(data)), "zeros after its header": lambda data: data[:16] + bytes(len(data) - 16),
                  "not code": lambda data: data[:16] + b"N"}
        for name, hurt in damage.items():
            with self.subTest(damage=name):
                for module, path in self.kept().items():
                    path.write_bytes(hurt(whole[module]))
                self.assertEqual(self.start("sessions", "recent"), right)
                repaired = self.stamps()
                self.assertEqual({module: size for module, (size, _) in repaired.items()}, {module: len(data) for module, data in whole.items()})
                self.assertEqual(self.start("sessions", "recent"), right)
                self.assertEqual(self.stamps(), repaired)

    def test_it_runs_where_nothing_can_be_kept(self):
        right = self.start("hook", "status", script="sidea_bridge.py")
        (self.root / "runtime/compiled").write_text("a file where the folder should be")
        self.assertEqual(self.start("hook", "status"), right)
        (self.root / "runtime/compiled").unlink()
        (self.root / "runtime").rmdir()
        self.assertEqual(self.start("hook", "status"), right)
        self.assertFalse((self.root / "runtime/compiled").exists())

    def test_many_first_starts_at_once(self):
        env = {**os.environ, "HOME": str(self.home)}
        command = [sys.executable, str(self.scripts / "cached_bridge.py"), "--root", str(self.root), "hook", "status"]
        started = [subprocess.Popen(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for _ in range(6)]
        answers = [process.communicate(timeout=120) for process in started]
        self.assertEqual(answers, [answers[0]] * 6)
        self.assertEqual([process.returncode for process in started], [0] * 6)


if __name__ == "__main__":
    unittest.main()
