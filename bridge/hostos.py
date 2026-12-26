"""Shared filesystem helpers and operating-system boundaries for the bridge."""
from __future__ import annotations
import contextlib
import errno
import functools
import json
import os
from pathlib import Path
import shutil
import struct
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


@functools.lru_cache(maxsize=1)
def libc():
    import ctypes  # Only here and below: importing it takes longer than most commands' own work.
    return ctypes.CDLL(None, use_errno=True)


def sysctl(*name):
    """A Mac kernel value as bytes. Raises OSError when the kernel refuses."""
    import ctypes
    mib = (ctypes.c_int * len(name))(*name)
    size, room = ctypes.c_size_t(0), 0
    for _ in range(4):
        if libc().sysctl(mib, len(mib), None, ctypes.byref(size), None, 0) == 0:
            # The process list can grow between asking how large it is and reading it.
            room = max(size.value + size.value // 8, room * 2)
            size.value = room
            buffer = ctypes.create_string_buffer(room)
            if libc().sysctl(mib, len(mib), buffer, ctypes.byref(size), None, 0) == 0:
                return memoryview(buffer)[:size.value]
        if ctypes.get_errno() != errno.ENOMEM:
            break
    raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))


# struct kinfo_proc on a 64-bit Mac (sys/sysctl.h, sys/proc.h), 648 bytes: when the process started, its state, its pid,
# the first 16 bytes of its program's name and its parent.
PROCESS = struct.Struct("<q28xb3xi199x17s300xi84x")
STATES = "?IRSTZ"  # SIDL, SRUN, SSLEEP, SSTOP, SZOMB, in the letters ps prints


def processes():
    """Every process on this Mac as (pid, parent, start time, state, program name), in one call to the kernel. None where
    that can't be read or trusted, and the caller asks ps: the layout is Apple's to change, so a list that doesn't hold
    this process under its own parent is not used."""
    if not DARWIN:
        return None
    try:
        raw = sysctl(1, 14, 0)  # CTL_KERN, KERN_PROC, KERN_PROC_ALL
    except OSError:
        return None
    if len(raw) % PROCESS.size:
        return None
    found = [(pid, parent, started, STATES[state] if 0 < state < len(STATES) else "?", name.partition(b"\0")[0])
             for started, state, pid, name, parent in PROCESS.iter_unpack(raw)]
    me = (os.getpid(), os.getppid())
    return found if any(entry[:2] == me for entry in found) else None


def process_arguments(pid):
    """KERN_PROCARGS2: a process's arguments and environment as the kernel holds them (`split_arguments` reads it). Raises
    OSError when the kernel refuses: EINVAL for a zombie, a process that's exiting and another user's process."""
    return bytes(sysctl(1, 49, pid))


def split_arguments(raw):
    """(the executable's path, argv, what follows) from KERN_PROCARGS2: argc, the path and the NULs that pad it, argc
    NUL-ended arguments, then the environment. An argument may be empty, so argv is read one NUL at a time: splitting on
    runs of NULs would take an environment entry for the missing argument (the Swift twin is ProcessEnvironment in
    SideACore). None when it's cut short."""
    argc = int.from_bytes(raw[:4], "little")
    path_end = raw.find(b"\0", 4)
    if len(raw) <= 4 or path_end < 0:
        return None
    path, cursor, argv = raw[4:path_end], path_end, []
    while cursor < len(raw) and raw[cursor] == 0:
        cursor += 1
    while len(argv) < argc and cursor < len(raw):
        end = raw.find(b"\0", cursor)
        end = len(raw) if end < 0 else end
        argv.append(raw[cursor:end])
        cursor = end + 1
    return (path, argv, raw[cursor:]) if len(argv) == argc else None


def command_line(pid):
    """What `ps -o args=` prints for a process, or "" when the kernel won't say."""
    try:
        found = split_arguments(process_arguments(pid))
    except OSError:
        return ""
    return b" ".join(found[1]).decode(errors="replace") if found else ""


def resident(pid):
    """A process's resident memory in bytes: 0 once it has ended, None when it's another user's and only ps may ask."""
    import ctypes
    info = (ctypes.c_uint64 * 12)()  # struct proc_taskinfo; the second field is pti_resident_size
    if libc().proc_pidinfo(pid, 4, ctypes.c_uint64(0), info, ctypes.sizeof(info)) == ctypes.sizeof(info):  # PROC_PIDTASKINFO
        return info[1]
    return None if ctypes.get_errno() == errno.EPERM else 0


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
