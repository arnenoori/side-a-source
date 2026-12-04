"""Shared filesystem helpers and operating-system boundaries for the bridge."""
from __future__ import annotations
import contextlib
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

DARWIN = sys.platform == "darwin"
LINUX = sys.platform.startswith("linux")


@contextlib.contextmanager
def atomic_writer(path, mode=0o600):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, temporary = tempfile.mkstemp(dir=path.parent, prefix=".write-")
    try:
        with os.fdopen(fd, "wb") as stream:
            # Credentials must be private before any bytes reach disk.
            os.fchmod(stream.fileno(), mode)
            yield stream
        os.replace(temporary, path)
    finally:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(temporary)


def atomic_write_bytes(path, data, mode=0o600):
    with atomic_writer(path, mode) as stream:
        stream.write(data)


def atomic_write_text(path, text, mode=0o600):
    atomic_write_bytes(path, text.encode("utf-8"), mode)


def atomic_write_json(path, value, mode=0o600, **kwargs):
    atomic_write_text(path, json.dumps(value, **kwargs), mode)


def read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return default


def codex_home(*, use_environment=True):
    home = os.environ.get("CODEX_HOME") if use_environment else None
    return Path(home or Path.home() / ".codex")


def login_shell():
    """The shell a hosted pane starts: zsh on a Mac, the user's own on Linux, never one that isn't installed."""
    if DARWIN:
        return "/bin/zsh"
    for candidate in (os.environ.get("SHELL"), "/bin/bash", "/bin/sh"):
        if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return "/bin/sh"


def tmux_candidates():
    """Where a tmux is looked for besides the app's own build."""
    if DARWIN:
        return ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/opt/local/bin/tmux"]
    return [path for path in (os.environ.get("SIDEAD_TMUX"), shutil.which("tmux"), "/usr/bin/tmux", "/usr/local/bin/tmux") if path]


def has_launcher():
    """Whether `runtime/sidea-tmux`, the zsh launcher shell lines attach through, is written. The daemon starts hosted
    sessions itself, so a Linux host has no use for it."""
    return DARWIN


def exited(pid):
    """Whether `pid` has ended but its parent has yet to reap it, which `kill(pid, 0)` cannot tell from running. tmux 3.4,
    the oldest Linux hosting supports, can leave a remain-on-exit pane's process so until another of its children ends,
    and an agent that quit there would read as running. A Mac's tmux reaps it, and has no /proc to read."""
    if not LINUX:
        return False
    try:
        with open(f"/proc/{pid}/stat") as stat:
            # The name in parentheses may itself hold spaces and parentheses; the state follows the last one.
            return stat.read().rsplit(")", 1)[1].split()[0] in ("Z", "X")
    except (OSError, IndexError):
        return False


def system_terminfo():
    return ["/usr/share/terminfo"] if DARWIN else ["/usr/share/terminfo", "/lib/terminfo", "/etc/terminfo"]


def claude_dirs():
    """Every folder a Claude Code process may keep its sessions and transcripts in. A Mac has one, `~/.claude` (its other
    accounts move only the login). The Linux daemon runs each account with its own `CLAUDE_CONFIG_DIR`, so it lists those in
    the JSON file `SIDEAD_CLAUDE_DIRS_FILE` names, and they are read as well."""
    folders = [Path.home() / ".claude"]
    path = os.environ.get("SIDEAD_CLAUDE_DIRS_FILE")
    if path:
        try:
            for entry in json.loads(Path(path).read_text()):
                if not isinstance(entry, str):
                    continue
                folder = Path(entry)
                if folder.is_absolute() and folder not in folders:
                    folders.append(folder)
        except (OSError, ValueError):
            pass
    return folders
