"""The bridge runs on macOS's own Python with no packages installed, so it may import only the standard library and its own modules."""
import ast
import importlib.util
import sysconfig
import unittest
from pathlib import Path

BRIDGE = Path(__file__).resolve().parents[1]


def standard(name):
    try:
        spec = importlib.util.find_spec(name)
    except (ImportError, ValueError):
        return False
    if spec is None:
        return False
    if spec.origin in (None, "built-in", "frozen"):
        return True
    origin = Path(spec.origin).resolve()
    stdlib = Path(sysconfig.get_paths()["stdlib"]).resolve()
    return stdlib in origin.parents and "site-packages" not in origin.parts


def imports(tree):
    """(line, top-level module, inside a try) for every import. A guarded import is how the bridge reaches a newer module, such as tomllib."""
    found = []

    def visit(node, guarded):
        for child in ast.iter_child_nodes(node):
            if isinstance(child, ast.Import):
                found.extend((child.lineno, alias.name.split(".")[0], guarded) for alias in child.names)
            elif isinstance(child, ast.ImportFrom) and child.level == 0 and child.module:
                found.append((child.lineno, child.module.split(".")[0], guarded))
            visit(child, guarded or isinstance(child, ast.Try))

    visit(tree, False)
    return found


class StdlibOnlyTests(unittest.TestCase):
    def test_every_import_is_the_standard_library_or_a_bridge_module(self):
        own = {path.stem for path in BRIDGE.glob("*.py")}
        outside = []
        for path in sorted(BRIDGE.glob("*.py")):
            for line, name, guarded in imports(ast.parse(path.read_text(encoding="utf-8"))):
                if name in own or name == "__future__" or standard(name):
                    continue
                if guarded and name == "tomllib":
                    continue  # Python 3.11+; the bridge guards it because it also runs on 3.9
                outside.append(f"bridge/{path.name}:{line} imports {name}")
        self.assertEqual(outside, [], "the bridge is standard library only: drop the package, or guard a newer standard module with try/except ImportError")


if __name__ == "__main__":
    unittest.main()
