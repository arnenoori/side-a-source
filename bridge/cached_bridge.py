#!/usr/bin/env python3
"""Runs sidea_bridge.py from its compiled form, which this keeps in Side A's own folder.

Python compiles the script it is given on every start, and the bridge's modules too, since nothing may be written beside
them in the signed app: more work than most commands do. Python's own switch for another folder (`PYTHONPYCACHEPREFIX`)
moves the standard library's as well, so it covers only the modules beside this file here."""
import contextlib
from importlib.machinery import FileFinder, SourceFileLoader
from importlib.util import cache_from_source
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))


class Compiled(SourceFileLoader):
    folder = None

    def get_code(self, fullname):
        before = sys.pycache_prefix, sys.dont_write_bytecode
        sys.pycache_prefix, sys.dont_write_bytecode = self.folder, False
        try:
            return super().get_code(fullname)
        except (EOFError, ImportError, TypeError, ValueError):
            # Cut short on a full disk, say. Python would trip over it on every start.
            try:
                os.unlink(cache_from_source(self.path))
            except OSError:
                return self.source_to_code(self.get_data(self.path), self.path)
            return super().get_code(fullname)
        finally:
            sys.pycache_prefix, sys.dont_write_bytecode = before


def main(arguments):
    sys.dont_write_bytecode = True
    runtime = os.path.join(arguments[1], "runtime") if arguments[:1] == ["--root"] and len(arguments) > 1 else ""
    # The bridge makes `runtime` itself, readable by you alone; until it has, nothing is kept.
    if os.path.isabs(runtime) and os.path.isdir(runtime):
        Compiled.folder = os.path.join(runtime, "compiled")
        with contextlib.suppress(OSError):
            os.mkdir(Compiled.folder, 0o700)
        sys.path_importer_cache[HERE] = FileFinder(HERE, (Compiled, [".py"]))
    sys.path.insert(0, HERE)
    sys.argv[0] = os.path.join(HERE, "sidea_bridge.py")
    import sidea_bridge
    sidea_bridge.run()


if __name__ == "__main__":
    main(sys.argv[1:])
