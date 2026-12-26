"""The app runs these scripts from inside its signed bundle, so running one must not leave a __pycache__ there: it breaks
the signature and the update patches, which need the exact files that were shipped."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

BRIDGE = Path(__file__).resolve().parents[1]


class NoBytecodeTests(unittest.TestCase):
    def test_running_a_script_leaves_no_bytecode_beside_it(self):
        scripts = sorted(path.name for path in BRIDGE.glob("*.py") if "__main__" in path.read_text())
        self.assertIn("sidea_bridge.py", scripts)
        env = {key: value for key, value in os.environ.items() if key not in ("PYTHONDONTWRITEBYTECODE", "PYTHONPYCACHEPREFIX")}
        for script in scripts:
            with self.subTest(script=script), tempfile.TemporaryDirectory() as folder:
                for source in BRIDGE.glob("*.py"):
                    shutil.copy(source, folder)
                env["HOME"] = folder
                subprocess.run([sys.executable, str(Path(folder, script)), "--help"], env=env, stdin=subprocess.DEVNULL,
                               capture_output=True, timeout=60, check=False)
                self.assertFalse(Path(folder, "__pycache__").exists())


if __name__ == "__main__":
    unittest.main()
