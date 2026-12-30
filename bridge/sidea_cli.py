#!/usr/bin/env python3
"""`sidea`: the command line Claude Code, Codex and Antigravity agents use to read Side A's live sessions and leave
state for the Mac and the phone (card checkpoints, session lineage, notes and stops, Quick Commands).

Every write goes to the same files the app reads, in the app's shapes: `remote/session-meta.json`
(SessionMetaStore), `quick-commands.json` (QuickCommandsStore) and `runtime/mail/<pid>.json` (SessionStore's mail).
Writes are atomic and private (0600). `--json` prints one JSON object on stdout, errors included.
"""
from __future__ import annotations
import argparse
import contextlib
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import sys
import time
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))

import hostos  # noqa: E402

MAX_CHECKPOINT_CHARS = 160
MAX_META_ENTRIES = 400
MAX_COMMANDS = 100
MAX_LABEL_CHARS = 80
MAX_TEXT_CHARS = 4000
# SessionStore.stopHold: a stop the session acted on keeps denying its tools this long, so a note can't go over it.
STOP_HOLD = 10
STATUSES = ("waiting", "busy", "idle", "finished", "stopped")
AGENTS = ("claude", "codex", "antigravity", "custom")
REDACTED = "[redacted]"

# Redact.swift's shapes, plus Side A's own sa1_ keys. A name can be the end of a longer one (`DB_PASSWORD`), and its quotes
# escaped, in JSON quoted inside JSON. ASCII words (`(?a)`): Chinese or Thai runs straight on into a key, with no space between.
_SECRET_PATTERNS = [
    # First, and whole: `PRIVATE_KEY=-----BEGIN …` would otherwise lose only its first word, and the rest no longer looks like a key.
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY(?: BLOCK)?-----[\s\S]*?(?:-----END [A-Z ]*PRIVATE KEY(?: BLOCK)?-----|$)"), REDACTED),
    # The scheme has a limit because the search tries every letter as its start: a long word took minutes without one.
    (re.compile(r"([a-zA-Z][a-zA-Z0-9+.-]{0,30}://)(?:[^/\s:@]+(?::[^/\s@]*)?|:[^/\s@]+)@"), r"\1" + REDACTED + "@"),
    (re.compile(r"(?ai)(\bauthorization\\*[\"']?\s*[:=]\s*\\*[\"']?)[^\r\n]+"), r"\1" + REDACTED),
    (re.compile(r"(?ai)(\bbearer\s+)[A-Za-z0-9._~+/=-]{12,}"), r"\1" + REDACTED),
    (re.compile(r"(?ai)((?:\b|_)(?:api[_-]?key|x-api-key|access[_-]?key|secret[_-]?key|private[_-]?key|access[_-]?token"
                r"|refresh[_-]?token|id[_-]?token|token|secret|client[_-]?secret|password|passwd|authorization)"
                r"\\*[\"']?\s*[:=]\s*\\*[\"']?)"
                # Not the next setting's name, as in `db_secret:` with `password: …` on the line below.
                r"(?![\w.-]*(?:key|token|secret|password|passwd|authorization)\\*[\"']?\s*[:=]\s)[^\s\"',;}]{6,}"), r"\1" + REDACTED),
] + [(re.compile(pattern, re.ASCII), REDACTED) for pattern in (
    r"sk-ant-[A-Za-z0-9_-]{8,}",
    r"\bsk-(?:proj-|svcacct-)?[A-Za-z0-9_-]{20,}",
    r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}",
    r"\bgithub_pat_[A-Za-z0-9_]{20,}",
    r"\bglpat-[A-Za-z0-9_-]{20,}",
    r"\bxox[abprs]-[A-Za-z0-9-]{10,}",
    r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b",
    r"\b(?:sk|rk)_(?:live|test)_[A-Za-z0-9]{10,}",
    r"\bsa1_[A-Za-z0-9_-]{8,}",
    r"\bAIza[0-9A-Za-z_-]{35}",
    r"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}",
)]


class CLIError(Exception):
    pass


def redact(text):
    for pattern, replacement in _SECRET_PATTERNS:
        text = pattern.sub(replacement, text)
    return text


def default_root():
    configured = os.environ.get("SIDE_A_ROOT")
    if configured:
        return Path(configured).expanduser()
    if hostos.LINUX:
        # sidead's state folder (Storage.swift): $SIDEAD_HOME, else $XDG_STATE_HOME/side-a.
        if os.environ.get("SIDEAD_HOME"):
            return Path(os.environ["SIDEAD_HOME"]).expanduser()
        return Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "side-a"
    return Path.home() / "Library/Application Support/SideA"


def version():
    """The version of the Side A this bridge ships in: the app bundle's Info.plist, or the checkout's."""
    here = Path(__file__).resolve().parent
    for plist in (here.parents[1] / "Info.plist", here.parent / "scripts" / "Info.plist"):
        with contextlib.suppress(OSError, ValueError, plistlib.InvalidFileException):
            found = plistlib.loads(plist.read_bytes()).get("CFBundleShortVersionString")
            if isinstance(found, str) and found:
                return found
    return "dev"


# MARK: Files


def read_object(path, kind):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        return kind()
    except (OSError, ValueError) as error:
        raise CLIError(f"{path} is unreadable ({error}). Fix or remove it.") from None
    if not isinstance(data, kind):
        raise CLIError(f"{path} has an unexpected shape. Fix or remove it.")
    return data


@contextlib.contextmanager
def locked(path):
    """Serialises read-modify-write between `sidea` runs; the app writes these files whole, never partially."""
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open(path.with_name(path.name + ".lock"), "a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


def meta_path(root):
    return root / "remote" / "session-meta.json"


def commands_path(root):
    return root / "quick-commands.json"


def mail_folder(root):
    return root / "runtime" / "mail"


def read_meta(root):
    entries = read_object(meta_path(root), dict)
    return {key: value for key, value in entries.items() if isinstance(value, dict)}


def clean_checkpoint(text):
    if text is None:
        return None
    cleaned = " ".join(redact(text).replace("\r", "\n").split("\n")).strip()
    return cleaned[:MAX_CHECKPOINT_CHARS] or None


def mutate_meta(root, session, update, now=None):
    """SessionMetaStore.mutate: an entry left empty is dropped, and only the newest 400 are kept. Optional fields are
    omitted, as Swift's encoder does."""
    now = time.time() if now is None else now
    path = meta_path(root)
    with locked(path):
        entries = read_meta(root)
        item = dict(entries.get(session) or {})
        item.setdefault("muted", False)
        if update.__code__.co_argcount >= 2:
            update(item, entries)
        else:
            update(item)
        item = {key: value for key, value in item.items() if value is not None}
        item["muted"] = bool(item.get("muted"))
        item["updatedAt"] = now
        if not any(item.get(key) is not None for key in ("checkpoint", "parentSessionID", "lastReadAt")) and not item["muted"]:
            entries.pop(session, None)
        else:
            entries[session] = item
        if len(entries) > MAX_META_ENTRIES:
            newest = sorted(entries.items(), key=lambda pair: pair[1].get("updatedAt") or 0, reverse=True)[:MAX_META_ENTRIES]
            entries = dict(newest)
        hostos.atomic_write_json(path, entries, separators=(",", ":"))
        return entries.get(session)


def set_checkpoint(root, session, text, now=None):
    cleaned = clean_checkpoint(text)

    def update(item):
        item["checkpoint"] = cleaned
    return mutate_meta(root, session, update, now)


def set_parent(root, session, parent, now=None):
    parent = (parent or "").strip() or None
    if parent == session:
        raise CLIError("A session can't be its own parent.")

    def update(item, entries):
        if parent:
            seen, current = {session}, parent
            while current:
                if current in seen:
                    raise CLIError(f"{parent} already descends from {session}; that would make a cycle.")
                seen.add(current)
                current = (entries.get(current) or {}).get("parentSessionID")
        item["parentSessionID"] = parent
    return mutate_meta(root, session, update, now)


# MARK: Mail


def leave_mail(root, pid, kind, text=None, now=None):
    """SessionStore.leaveMail for a Claude session: a note joins one the session hasn't taken, never goes over a stop it
    hasn't finished acting on, and a stop replaces whatever is there. The unread note is claimed by rename first, the way
    island_hook takes notes, so a hook can't take it while it's being joined."""
    now = time.time() if now is None else now
    if pid <= 1:
        raise CLIError("Name the session's process id with --pid.")
    folder = mail_folder(root)
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    file = folder / f"{pid}.json"
    mail = {"kind": kind}
    if kind == "note":
        text = (text or "").strip()
        if not text:
            raise CLIError("The note is empty.")
        mail["text"] = text
        left = read_mail(file)
        if left.get("kind") == "stop":
            since = left.get("since")
            if not isinstance(since, (int, float)) or now - since < STOP_HOLD:
                raise CLIError("A stop is waiting for that session; send the note once it has stopped.")
    elif text and text.strip():
        mail["text"] = text.strip()
    claim = file.with_name(file.name + ".joining")
    claimed = False
    if kind == "note":
        with contextlib.suppress(FileNotFoundError):
            os.rename(file, claim)
            claimed = True
    if claimed:
        left = read_mail(claim)
        if left.get("kind") == "note" and isinstance(left.get("text"), str) and left["text"]:
            mail["text"] = left["text"] + "\n\n" + mail["text"]
    try:
        hostos.atomic_write_json(file, mail, separators=(",", ":"))
    except OSError:
        if claimed:
            os.rename(claim, file)
        raise
    if claimed:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(claim)
    return {"pid": pid, "path": str(file), **mail}


def read_mail(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


# MARK: Quick Commands


def read_commands(root):
    return [entry for entry in read_object(commands_path(root), list) if isinstance(entry, dict)]


def project_of(command):
    project = command.get("project")
    return project.strip() if command.get("scope") == "project" and isinstance(project, str) and project.strip() else None


def applies(command, project):
    """QuickCommandsStore.matching's project rule: global commands, and those scoped to this project (any case)."""
    scoped = project_of(command)
    return scoped is None or (project is not None and scoped.casefold() == project.casefold())


def add_command(root, label, text, kind="prompt", scope="global", project=None, agent=None, submit=False):
    label, text = (label or "").strip(), (text or "").strip()
    project = (project or "").strip() or None
    if not label or not text:
        raise CLIError("A Quick Command needs a label and text.")
    if len(label) > MAX_LABEL_CHARS:
        raise CLIError(f"Keep the label to {MAX_LABEL_CHARS} characters.")
    if len(text) > MAX_TEXT_CHARS:
        raise CLIError(f"Keep the text to {MAX_TEXT_CHARS} characters.")
    if scope == "project" and not project:
        raise CLIError("A project-scoped command needs --project.")
    if kind == "shell" and any(ord(c) < 32 or ord(c) == 127 for c in label + text):
        raise CLIError("A shell command can't hold control characters or line breaks.")
    command = {"id": str(uuid.uuid4()).upper(), "label": label, "text": text, "kind": kind, "scope": scope, "submitImmediately": bool(submit)}
    if scope == "project":
        command["project"] = project
    if agent:
        command["agent"] = agent
    path = commands_path(root)
    with locked(path):
        commands = read_commands(root)
        if len(commands) >= MAX_COMMANDS:
            raise CLIError(f"Side A keeps at most {MAX_COMMANDS} Quick Commands; remove one first.")
        commands.append(command)
        hostos.atomic_write_text(path, json.dumps(commands, indent=2, sort_keys=True))
    return command


def remove_command(root, identifier):
    path = commands_path(root)
    with locked(path):
        commands = read_commands(root)
        kept = [command for command in commands if str(command.get("id", "")).strip() != identifier.strip()]
        if len(kept) == len(commands):
            raise CLIError(f"No Quick Command has id {identifier}.")
        hostos.atomic_write_text(path, json.dumps(kept, indent=2, sort_keys=True))
    return next(command for command in commands if command not in kept)


# MARK: Sessions


def live_sessions(root):
    import sessions
    return sessions.live(root).get("sessions", [])


def ancestors(pid):
    """This process's ancestry, nearest first, from one ps call."""
    import sessions
    _, children, *_ = sessions.process_tree()
    parents = {child: parent for parent, kids in children.items() for child in kids}
    chain, current = [], pid
    while current in parents and current not in chain and current > 1:
        chain.append(current)
        current = parents[current]
    return chain


def resolve(rows, identifier):
    """A session by id, pid, a unique id prefix, or `self` (the session this command runs inside)."""
    identifier = identifier.strip()
    if identifier in ("self", "."):
        by_pid = {row.get("pid"): row for row in rows}
        found = next((by_pid[pid] for pid in ancestors(os.getpid()) if pid in by_pid), None)
        if found is None:
            raise CLIError("This command isn't running inside a live Side A session; name the session id.")
        return found
    exact = [row for row in rows if row.get("id") == identifier or (identifier.isdigit() and row.get("pid") == int(identifier))]
    if exact:
        return exact[0]
    prefixed = [row for row in rows if identifier and str(row.get("id") or "").startswith(identifier)]
    if len(prefixed) > 1:
        raise CLIError(f"{identifier} matches {len(prefixed)} sessions; give more of the id.")
    return prefixed[0] if prefixed else None


def session_key(root, identifier):
    """The key a write goes under. Only `self` and a pid need the live list; any other id is taken as given."""
    if identifier.strip() in ("self", ".") or identifier.strip().isdigit():
        row = resolve(live_sessions(root), identifier)
        if row is None or not row.get("id"):
            raise CLIError(f"No live session has pid {identifier}.")
        return row["id"]
    if not identifier.strip():
        raise CLIError("Name the session id.")
    return identifier.strip()


def project_name(cwd):
    return Path(cwd).name if cwd else None


def port_numbers(row):
    return sorted({entry.get("port") for entry in row.get("ports") or [] if isinstance(entry.get("port"), int)})


def summary(row, meta):
    entry = meta.get(row.get("id")) or {}
    return {"id": row.get("id"), "pid": row.get("pid"), "agent": row.get("agent"), "status": row.get("status"),
            "name": row.get("name"), "title": row.get("title"), "cwd": row.get("cwd"), "project": project_name(row.get("cwd")),
            "since": row.get("since"), "waitingFor": row.get("waitingFor"), "activity": row.get("activity"),
            "flag": row.get("flag"), "hosted": row.get("hosted"), "prUrl": row.get("prUrl"), "ports": port_numbers(row),
            "checkpoint": entry.get("checkpoint"), "parentSessionID": entry.get("parentSessionID")}


def list_sessions(root, statuses=(), project=None, agent=None):
    meta = read_meta(root)
    rows = []
    for row in live_sessions(root):
        if statuses and row.get("status") not in statuses:
            continue
        if agent and row.get("agent") != agent:
            continue
        if project:
            cwd = str(row.get("cwd") or "")
            if project.casefold() != (project_name(cwd) or "").casefold() and project.casefold() not in cwd.casefold():
                continue
        rows.append(summary(row, meta))
    return rows


def show_session(root, identifier):
    meta = read_meta(root)
    row = resolve(live_sessions(root), identifier)
    if row is None:
        entry = meta.get(identifier.strip())
        if entry is None:
            raise CLIError(f"No live session matches {identifier}.")
        return {"id": identifier.strip(), "live": False, "checkpoint": entry.get("checkpoint"),
                "parentSessionID": entry.get("parentSessionID"), "muted": bool(entry.get("muted")), "ports": []}
    entry = meta.get(row.get("id")) or {}
    children = [key for key, value in meta.items() if value.get("parentSessionID") == row.get("id")]
    return {**row, "live": True, "project": project_name(row.get("cwd")), "checkpoint": entry.get("checkpoint"),
            "parentSessionID": entry.get("parentSessionID"), "muted": bool(entry.get("muted")), "children": children,
            "ports": [{"port": p.get("port"), "pid": p.get("pid"), "command": p.get("command"), "started": p.get("started")}
                      for p in row.get("ports") or []]}


def session_ports(root, identifier=None):
    rows = live_sessions(root)
    if identifier:
        row = resolve(rows, identifier)
        if row is None:
            raise CLIError(f"No live session matches {identifier}.")
        rows = [row]
    found = []
    for row in rows:
        for entry in row.get("ports") or []:
            found.append({"session": row.get("id"), "project": project_name(row.get("cwd")), "port": entry.get("port"),
                          "pid": entry.get("pid"), "command": entry.get("command"), "url": f"http://localhost:{entry.get('port')}"})
    return sorted(found, key=lambda entry: (entry["port"] or 0, entry["session"] or ""))


# MARK: Doctor


def find_tool(name):
    if name == "tmux":
        bundled = Path(__file__).resolve().parents[1] / "Helpers" / "tmux"
        for candidate in [str(bundled), *hostos.tmux_candidates(), shutil.which("tmux")]:
            if candidate and os.path.isfile(candidate) and os.access(candidate, os.X_OK):
                return candidate
        return None
    if name in ("claude", "codex", "gh"):
        import setup
        with contextlib.suppress(Exception):
            found = setup.find_binary(name)
            if found:
                return found
    return shutil.which(name)


def doctor(root):
    checks = [{"name": "python3", "ok": sys.version_info[:2] >= (3, 9), "path": sys.executable,
               "detail": ".".join(map(str, sys.version_info[:3]))}]
    for name in ("tmux", "gh", "claude", "codex"):
        path = find_tool(name)
        checks.append({"name": name, "ok": bool(path), "path": path,
                       "detail": None if path else ("Side A hosts sessions in tmux." if name == "tmux" else "not installed")})
    data = {"name": "data", "ok": True, "path": str(root), "detail": None}
    problems = []
    if not root.is_dir():
        problems.append("missing (is Side A installed and opened once?)")
    else:
        if root.stat().st_mode & 0o077:
            problems.append("readable by other users")
        if not os.access(root, os.W_OK):
            problems.append("not writable")
        for path, kind in ((root / "config.json", dict), (meta_path(root), dict), (commands_path(root), list)):
            try:
                read_object(path, kind)
            except CLIError as error:
                problems.append(str(error))
    if problems:
        data.update(ok=False, detail="; ".join(problems))
    checks.append(data)
    # Only Python and the data folder are needed; one agent is enough.
    agent = any(check["ok"] for check in checks if check["name"] in ("claude", "codex"))
    ok = checks[0]["ok"] and data["ok"] and agent
    return {"ok": ok, "version": version(), "root": str(root), "checks": checks}


# MARK: Skill


def skill_text():
    return f"""---
name: sidea-cli
description: Read Side A's live Claude Code and Codex sessions, their ports and checkpoints, and leave notes, stops, checkpoints and Quick Commands for the user, with the `sidea` command (Side A {version()}).
---

# sidea (Side A {version()})

Side A watches every Claude Code and Codex session on this Mac. `sidea` lets you read that state and leave a short
status for the user. Add `--json` to any command for one JSON object on stdout (errors too: `{{"error": ...}}`, exit 1).
Session ids accept the full id, a unique prefix, a pid, or `self` (the session you are running in).

## Tell the user where you are

- `sidea session checkpoint self "Tests green; wiring the settings pane"` sets the one-line status on your session card
  (Mac and phone). Keep it under 160 characters; secrets are redacted. Update it at milestones, not every step.
- `sidea session checkpoint self --clear` clears it when you finish.
- `sidea session parent self <parent-id>` records which session started you (`--clear` removes it).

## Read other sessions

- `sidea sessions list --json` lists live sessions: id, pid, agent, status (waiting, busy, idle, finished, stopped),
  project, checkpoint, ports. Filter with `--status busy`, `--project <name>`, `--agent codex`.
- `sidea sessions show <id> --json` gives one session in full, with its checkpoint, parent and children.

## Ports

- `sidea sessions ports self --json` lists the ports your session's processes listen on, with a localhost URL.
- `sidea sessions ports --all --json` lists them for every live session. Use this instead of running `lsof` yourself.

## Mail another session (Claude Code)

- `sidea session mail --pid <pid> --note "text"` leaves a note the session reads after its next tool call. A note
  joins one it hasn't read yet.
- `sidea session mail --pid <pid> --stop` stops the session before its next tool call. Only stop a session the user asked you to.

## Quick Commands

- `sidea quick-commands list --project <name> --json` lists the reusable prompts the user keeps.
- `sidea quick-commands add --label "Run tests" --text "run the tests and fix what fails" [--scope project --project <name>]`
- `sidea quick-commands remove <id>`

## Health

- `sidea doctor --json` checks python3, tmux, gh, claude, codex and Side A's data folder.

Never edit Side A's files under its data folder by hand; `sidea` writes them in the shape the app reads.
"""


# MARK: Command line


def build_parser():
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--json", action="store_true", default=argparse.SUPPRESS, help="print JSON")
    common.add_argument("--root", type=Path, default=argparse.SUPPRESS, help="Side A's data folder")
    parser = argparse.ArgumentParser(prog="sidea", description="Side A for agents: sessions, ports, checkpoints, mail and Quick Commands.",
                                     parents=[common])
    parser.add_argument("--version", action="version", version=f"sidea {version()}")
    commands = parser.add_subparsers(dest="command", required=True)

    mcp = commands.add_parser("mcp", parents=[common], allow_abbrev=False, help="serve Side A tools over MCP on stdin and stdout")
    mcp.add_argument("--allow-control", action="store_true", help="also allow starting and messaging hosted sessions")

    skills = commands.add_parser("skills", parents=[common], help="print agent guides").add_subparsers(dest="action", required=True)
    skills.add_parser("list", parents=[common])
    get = skills.add_parser("get", parents=[common])
    get.add_argument("name")

    listing = commands.add_parser("sessions", parents=[common], help="read live sessions").add_subparsers(dest="action", required=True)
    sessions_list = listing.add_parser("list", parents=[common])
    sessions_list.add_argument("--status", action="append", default=[], help="waiting, busy, idle, finished or stopped (repeat or comma-separate)")
    sessions_list.add_argument("--project")
    sessions_list.add_argument("--agent", choices=AGENTS)
    show = listing.add_parser("show", parents=[common])
    show.add_argument("id")
    ports = listing.add_parser("ports", parents=[common])
    ports.add_argument("id", nargs="?")
    ports.add_argument("--all", action="store_true")

    session = commands.add_parser("session", parents=[common], help="change one session").add_subparsers(dest="action", required=True)
    checkpoint = session.add_parser("checkpoint", parents=[common])
    checkpoint.add_argument("id")
    checkpoint.add_argument("text", nargs="?")
    checkpoint.add_argument("--clear", action="store_true")
    parent = session.add_parser("parent", parents=[common])
    parent.add_argument("id")
    parent.add_argument("parent", nargs="?")
    parent.add_argument("--clear", action="store_true")
    mail = session.add_parser("mail", parents=[common])
    mail.add_argument("--pid", type=int, required=True)
    kind = mail.add_mutually_exclusive_group(required=True)
    kind.add_argument("--note")
    kind.add_argument("--stop", action="store_true")

    quick = commands.add_parser("quick-commands", parents=[common], help="the user's Quick Commands").add_subparsers(dest="action", required=True)
    quick_list = quick.add_parser("list", parents=[common])
    quick_list.add_argument("--project")
    add = quick.add_parser("add", parents=[common])
    add.add_argument("--label", required=True)
    add.add_argument("--text", required=True)
    add.add_argument("--kind", choices=("prompt", "shell"), default="prompt")
    add.add_argument("--scope", choices=("global", "project"), default=None)
    add.add_argument("--project")
    add.add_argument("--agent", choices=AGENTS)
    add.add_argument("--submit", action="store_true", help="send it straight away instead of filling the prompt")
    remove = quick.add_parser("remove", parents=[common])
    remove.add_argument("id")

    commands.add_parser("doctor", parents=[common], help="check tools and Side A's data folder")
    return parser


def statuses(values):
    found = [part.strip() for value in values for part in value.split(",") if part.strip()]
    unknown = [value for value in found if value not in STATUSES]
    if unknown:
        raise CLIError(f"Unknown status {', '.join(unknown)}; use {', '.join(STATUSES)}.")
    return found


def run(args, root):
    """(JSON result, text for people)."""
    if args.command == "skills":
        if args.action == "list":
            return {"skills": [{"name": "sidea-cli", "version": version()}]}, "sidea-cli"
        if args.name != "sidea-cli":
            raise CLIError(f"No skill named {args.name}; try `sidea skills list`.")
        text = skill_text()
        return {"name": "sidea-cli", "version": version(), "markdown": text}, text.rstrip("\n")
    if args.command == "sessions":
        if args.action == "list":
            rows = list_sessions(root, statuses(args.status), args.project, args.agent)
            lines = [f"{row['id']}  {row['pid']}  {row['agent']}  {row['status']}  {row['project'] or '-'}"
                     + (f"  ports {','.join(map(str, row['ports']))}" if row["ports"] else "")
                     + (f"  \u2014 {row['checkpoint']}" if row["checkpoint"] else "") for row in rows]
            return {"sessions": rows}, "\n".join(lines) or "No live sessions."
        if args.action == "show":
            found = show_session(root, args.id)
            keys = ("id", "live", "pid", "agent", "status", "name", "title", "cwd", "checkpoint", "parentSessionID", "children", "prUrl")
            lines = [f"{key}: {found[key]}" for key in keys if found.get(key) not in (None, [], "")]
            lines += [f"port: {p['port']} ({p.get('command') or '?'}, pid {p.get('pid')})" for p in found["ports"]]
            return {"session": found}, "\n".join(lines)
        if not args.id and not args.all:
            raise CLIError("Name a session (an id, a pid or `self`), or pass --all.")
        found = session_ports(root, None if args.all else args.id)
        lines = [f"{p['port']}  {p['url']}  {p.get('command') or '?'}  pid {p['pid']}  {p['session']}" for p in found]
        return {"ports": found}, "\n".join(lines) or "No listening ports."
    if args.command == "session":
        if args.action == "checkpoint":
            if args.clear == (args.text is not None):
                raise CLIError("Give the checkpoint text, or --clear.")
            if args.text is not None and clean_checkpoint(args.text) is None:
                raise CLIError("The checkpoint is empty; use --clear to remove it.")
            key = session_key(root, args.id)
            entry = set_checkpoint(root, key, None if args.clear else args.text) or {}
            return {"id": key, "checkpoint": entry.get("checkpoint")}, entry.get("checkpoint") or "Checkpoint cleared."
        if args.action == "parent":
            if args.clear == (args.parent is not None):
                raise CLIError("Give the parent session id, or --clear.")
            key = session_key(root, args.id)
            parent = None if args.clear else session_key(root, args.parent)
            entry = set_parent(root, key, parent) or {}
            return {"id": key, "parentSessionID": entry.get("parentSessionID")}, entry.get("parentSessionID") or "Parent cleared."
        result = leave_mail(root, args.pid, "stop" if args.stop else "note", args.note)
        return {"mail": result}, f"Left a {result['kind']} for pid {args.pid}."
    if args.command == "quick-commands":
        if args.action == "list":
            commands = [command for command in read_commands(root) if args.project is None or applies(command, args.project)]
            commands.sort(key=lambda c: (0 if project_of(c) else 1, str(c.get("label", "")).casefold()))
            lines = [f"{c.get('id')}  {c.get('label')}" + (f"  [{project_of(c)}]" if project_of(c) else "") for c in commands]
            return {"commands": commands}, "\n".join(lines) or "No Quick Commands."
        if args.action == "add":
            scope = args.scope or ("project" if args.project else "global")
            command = add_command(root, args.label, args.text, args.kind, scope, args.project, args.agent, args.submit)
            return {"command": command}, f"Added {command['id']}."
        removed = remove_command(root, args.id)
        return {"removed": removed}, f"Removed {removed.get('label')}."
    found = doctor(root)
    lines = [f"{'ok ' if check['ok'] else 'no '} {check['name']}: {check['path'] or '-'}" + (f" ({check['detail']})" if check["detail"] else "")
             for check in found["checks"]]
    return found, "\n".join([f"sidea {found['version']}", *lines])


def printable(text):
    """What a terminal may be given: an escape sequence in a session's or a folder's name could set the clipboard or rewrite
    what is on screen, so control characters and changes of direction are written out. `--json` escapes them by itself."""
    return re.sub("[\\x00-\\x08\\x0b-\\x1f\\x7f-\\x9f\\u202a-\\u202e\\u2066-\\u2069]", lambda found: f"\u27e6U+{ord(found[0]):04X}\u27e7", text)


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    as_json = getattr(args, "json", False)
    root = Path(getattr(args, "root", None) or default_root()).expanduser()
    os.umask(0o077)
    if args.command == "mcp":
        import sidea_mcp
        return sidea_mcp.serve(root, version(), args.allow_control)
    try:
        result, text = run(args, root)
    except (CLIError, OSError, ValueError) as error:
        message = str(error)
        if as_json:
            print(json.dumps({"error": message}))
        else:
            print(f"sidea: {printable(message)}", file=sys.stderr)
        return 1
    print(json.dumps(result) if as_json else printable(text))
    if args.command == "doctor" and not result["ok"]:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
