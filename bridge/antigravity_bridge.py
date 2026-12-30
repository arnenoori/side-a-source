"""Antigravity CLI, account profiles, and Side A's one named hook group."""
from __future__ import annotations

import contextlib
import datetime
import json
import math
import os
from pathlib import Path
import re
import select
import shlex
import shutil
import subprocess
import tempfile
import time
import uuid

import hostos

HOOK_NAME = "side-a-island"
EFFORTS = ("low", "medium", "high", "xhigh", "max")
USAGE_SUMMARIES = {"5h": ("five_hour", "5-hour"), "weekly": ("seven_day", "Weekly")}
GROUP_LABELS = {"Gemini Models": "Gemini", "Claude and GPT models": "Claude/GPT"}
VERSION = re.compile(r"(?:agy\s+)?v?([0-9]+\.[0-9]+\.[0-9]+(?:-[\w.-]+)?(?:\+[\w.-]+)?)")
TIMESTAMP = re.compile(r"([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(\.[0-9]+)?(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])")
CONVERSATION_ID = re.compile(r"\b[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\b", re.IGNORECASE)
AUTH_SIGN_IN = "please sign in to view account usage"
SIGNED_IN = re.compile(r"^Signed in as ([^\s@]+@[^\s@]+)", re.MULTILINE)
SIGNED_OUT = "not signed in"
# `agy` takes seconds to answer, so it is asked again only once it saved a login, or after this long. Sooner while nobody
# is known to be signed in, or when it keeps the login in a file, where a change doesn't show.
KNOWN_LOGIN_SECONDS, UNKNOWN_LOGIN_SECONDS = 3600, 600
ACP_TIMEOUT = 15
ACP_READ_LIMIT = 1 << 20


def find_agy(override=None):
    candidates = [override, Path.home() / ".local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy", shutil.which("agy")]
    for candidate in candidates:
        if candidate:
            path = Path(candidate).expanduser()
            if path.is_file() and os.access(path, os.X_OK):
                return str(path.absolute())
    return None


def require_agy(binary=None):
    found = find_agy() if binary is None else str(binary)
    if not found:
        raise ValueError("Install Antigravity CLI first: https://antigravity.google/docs/getting-started?tab=cli")
    return found


def gemini_directory(profile_dir=None):
    return Path(profile_dir).expanduser().absolute() if profile_dir is not None else Path.home() / ".gemini"


def hosting_environment(profile_dir=None):
    env = {"GEMINI_HOME": str(gemini_directory(profile_dir))}
    if profile_dir is not None:
        # agy 1.5 uses the shared OS keyring unless it sees an SSH session.
        env.update(SSH_CONNECTION="127.0.0.1 0 127.0.0.1 0", AGY_ACP_FORCE_FILE_STORAGE="1")
    return env


def hosting_launch(profile_dir=None):
    env = hosting_environment(profile_dir)
    if profile_dir is not None:
        profile = gemini_directory(profile_dir)
        home = profile / ".side-a-home"
        home.mkdir(parents=True, exist_ok=True, mode=0o700)
        link = home / ".gemini"
        try:
            link.symlink_to(profile, target_is_directory=True)
        except FileExistsError:
            if not link.is_symlink() or link.resolve() != profile.resolve():
                raise ValueError("Unexpected Antigravity home layout. Side A left it unchanged.") from None
        env["SIDE_A_AGY_HOME"] = str(home)
    return {"args": [], "env": env}


def clean_environment(profile_dir=None):
    allowed = ("HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TERM", "COLORTERM",
               "SSH_AUTH_SOCK", "SSL_CERT_FILE", "SSL_CERT_DIR", "PATH")
    env = {key: os.environ[key] for key in allowed if key in os.environ}
    env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
    if profile_dir is not None:
        env.update(hosting_environment(profile_dir))
    return env


def agy_version(binary=None):
    try:
        result = subprocess.run([require_agy(binary), "--version"], env=clean_environment(),
                                capture_output=True, text=True, timeout=5, stdin=subprocess.DEVNULL, check=False)
    except (ValueError, OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode == 0:
        for line in (result.stdout + "\n" + result.stderr).splitlines():
            match = VERSION.fullmatch(line.strip())
            if match:
                return match[1]
    return None


@contextlib.contextmanager
def command_environment(profile_dir):
    env = clean_environment(profile_dir)
    if profile_dir is None:
        yield env
        return
    profile = gemini_directory(profile_dir)
    profile.mkdir(parents=True, exist_ok=True, mode=0o700)
    # Standalone agy subcommands can still look under HOME/.gemini. Both paths must land in the same profile.
    with tempfile.TemporaryDirectory(prefix="sidea-agy-") as home:
        (Path(home) / ".gemini").symlink_to(profile, target_is_directory=True)
        yield {**env, "HOME": home}


def run_command(arguments, profile_dir, binary=None, timeout=25):
    with command_environment(profile_dir) as env:
        return subprocess.run([require_agy(binary), *arguments], env=env, cwd=env.get("HOME"),
                              capture_output=True, text=True, encoding="utf-8", timeout=timeout, stdin=subprocess.DEVNULL, check=False)


def finite_number(value):
    if type(value) not in (int, float):
        raise ValueError("Expected a number.")
    value = float(value)
    if not math.isfinite(value):
        raise ValueError("Expected a finite number.")
    return value


def reset_epoch(value):
    if value is None:
        return None
    if isinstance(value, str):
        match = TIMESTAMP.fullmatch(value)
        if not match:
            raise ValueError("Expected an ISO 8601 timestamp.")
        date = datetime.datetime.fromisoformat(match[1] + match[3].replace("Z", "+00:00"))
        value = date.timestamp() + float("0" + (match[2] or ""))
    seconds = finite_number(value)
    return seconds if seconds > 0 else None


def parse_usage(payload):
    try:
        if isinstance(payload, (str, bytes)):
            payload = json.loads(payload)
        status = payload["status"]
        if not isinstance(status, str):
            raise ValueError("Expected a status string.")
    except (TypeError, KeyError, ValueError):
        raise ValueError("Antigravity returned malformed usage data.") from None
    if status != "SUCCESS":
        raise ValueError(f"Antigravity usage returned status {status}.")
    summaries = {}
    buckets = []
    try:
        command = payload["command"]
        groups = command["data"]["groups"]
        if command["name"] != "usage" or not isinstance(groups, list):
            raise ValueError("Expected usage groups.")
        for group in groups:
            name = group["name"]
            if not isinstance(name, str) or not isinstance(group["buckets"], list):
                raise ValueError("Expected a named group with buckets.")
            label = GROUP_LABELS.get(name, name)
            for bucket in group["buckets"]:
                identifier, window = bucket["id"], bucket["window"]
                if not isinstance(identifier, str) or not isinstance(window, str):
                    raise ValueError("Expected named usage windows.")
                percent = min(max((1.0 - finite_number(bucket["remaining_fraction"])) * 100.0, 0.0), 100.0)
                reset = reset_epoch(bucket.get("reset_time"))
                reading = {"id": identifier, "label": label + " " + ("Weekly" if window == "weekly" else window), "percent": percent}
                if reset is not None:
                    reading["resetsAt"] = reset
                buckets.append(reading)
                if window in USAGE_SUMMARIES:
                    summary_id, summary_label = USAGE_SUMMARIES[window]
                    if summary_id not in summaries or summaries[summary_id]["percent"] < percent:
                        summaries[summary_id] = {**reading, "id": summary_id, "label": summary_label}
    except (TypeError, KeyError, ValueError, OverflowError):
        raise ValueError("Antigravity returned malformed usage data.") from None
    return {"windows": [summaries[key] for key, _ in USAGE_SUMMARIES.values() if key in summaries] + buckets, "stale": False}


def usage_payload(profile_dir, binary=None):
    result = run_command(["usage", "--json"], profile_dir, binary)
    if result.returncode != 0:
        if AUTH_SIGN_IN in (result.stderr + result.stdout).lower():
            raise SignedOut("Sign in to Antigravity before reading usage.")
        if not result.stdout.strip():
            raise ValueError("Antigravity usage failed. It requires agy 1.5.22 or newer.")
    try:
        payload = json.loads(result.stdout)
    except ValueError:
        raise ValueError("Antigravity returned malformed usage data.") from None
    if result.returncode != 0:
        parse_usage(payload)
        raise ValueError("Antigravity usage failed.")
    return payload


class SignedOut(ValueError):
    code = "signin"


def usage(profile_dir=None, binary=None):
    return parse_usage(usage_payload(profile_dir, binary))


def base_title(title, effort):
    labels = (effort, "extra high") if effort == "xhigh" else (effort,)
    for label in labels:
        for suffix in (f" ({label})", f" - {label}", f" {label}"):
            if title.lower().endswith(suffix):
                return title[:-len(suffix)]
    return title


def parse_models(text):
    grouped = {}
    for line in text.splitlines():
        identifier, sep, title = line.partition("\t")
        identifier, title = identifier.strip(), title.strip()
        if not (sep and title and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._:/-]*", identifier)):
            continue
        base, _, suffix = identifier.rpartition("-")
        effort = suffix if base and suffix in EFFORTS else None
        key = base if effort else identifier
        model = grouped.setdefault(key, {"id": key, "title": base_title(title, effort) if effort else title,
                                        "agent": "antigravity", "efforts": []})
        if effort:
            model["efforts"].append(effort)
        else:
            model["title"] = title
    for model in grouped.values():
        model["efforts"] = [effort for effort in EFFORTS if effort in model["efforts"]]
    return list(grouped.values())


def models(profile_dir=None, binary=None):
    result = run_command(["models"], profile_dir, binary)
    if result.returncode != 0:
        raise ValueError("Antigravity could not list models.")
    return parse_models(result.stdout)


def login_email(profile_dir=None):
    """Who a profile's `agy` is signed in as, "" for nobody. None when it can't say: before 1.5.28 it has no `login --status`."""
    result = run_command(["login", "--status"], profile_dir)
    if match := SIGNED_IN.search(result.stdout):
        return match[1].rstrip(".")
    return "" if result.returncode == 1 and SIGNED_OUT in (result.stderr + result.stdout).lower() else None


def noted_email(profile_dir=None):
    """The email an older `agy` left in a file, "" without one."""
    with contextlib.suppress(OSError, UnicodeError):
        return (gemini_directory(profile_dir) / "antigravity-cli/user_email").read_text(encoding="utf-8").strip()
    return ""


def login_stamp():
    """When `agy` last saved this Mac's login, from the Keychain item's date and never its secret. "" without one."""
    try:
        result = subprocess.run(["security", "find-generic-password", "-s", "gemini", "-a", "antigravity-unified"],
                                capture_output=True, text=True, timeout=5, stdin=subprocess.DEVNULL, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    match = re.search(r'"mdat"<timedate>=(\S+)', result.stdout)
    return match[1] if match else ""


def mac_login(root):
    """The email this computer's own `agy` is signed in to, "" for none."""
    if not find_agy():
        return ""
    path = Path(root) / "runtime" / "antigravity-login.json"
    stamp = login_stamp()
    kept = None
    with contextlib.suppress(OSError, ValueError):
        kept = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(kept, dict) and kept.get("stamp") == stamp and isinstance(kept.get("email"), str):
        good_for = KNOWN_LOGIN_SECONDS if stamp and kept["email"] else UNKNOWN_LOGIN_SECONDS
        if 0 <= time.time() - finite_number(kept.get("at")) < good_for:
            return kept["email"]
    email = login_email()
    if email is None:
        email = noted_email()
    # The date from before asking: a login saved meanwhile is asked about again.
    hostos.atomic_write_json(path, {"email": email, "stamp": stamp, "at": time.time()})
    return email


def status(profile_dir=None):
    email = login_email(profile_dir)
    if email is None:
        try:
            parse_usage(usage_payload(profile_dir))
        except SignedOut:
            email = ""
        else:
            return {"loggedIn": True, "email": noted_email(profile_dir), "authMethod": "oauth-personal"}
    return {"loggedIn": bool(email), "email": email, "authMethod": "oauth-personal" if email else ""}


def adopt():
    result = status()
    if not result["loggedIn"]:
        raise SignedOut("No Antigravity login was found on this computer.")
    return {"email": result["email"]}


def acp_command(profile_dir, *args):
    return [require_agy(), "acp", "--gemini-dir", str(gemini_directory(profile_dir)), *args]


def login(profile_dir):
    command = acp_command(profile_dir, "--login")
    with command_environment(profile_dir) as env:
        return subprocess.call(command, env=env, cwd=env.get("HOME"))


def acp_reply(process, method, params, identifier, deadline):
    process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": identifier, "method": method, "params": params}).encode() + b"\n")
    process.stdin.flush()
    pending = b""
    while (remaining := deadline - time.monotonic()) > 0:
        if not select.select([process.stdout], [], [], remaining)[0]:
            break
        chunk = os.read(process.stdout.fileno(), 65536)
        if not chunk:
            break
        pending += chunk
        if len(pending) > ACP_READ_LIMIT:
            break
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            try:
                response = json.loads(line)
            except ValueError:
                continue
            if not isinstance(response, dict) or response.get("id") != identifier or "method" in response:
                continue
            if "result" in response and "error" not in response:
                return response["result"]
            raise ValueError(f"Antigravity could not complete ACP {method}.")
    raise ValueError(f"Antigravity did not answer ACP {method}.")


def logout(profile_dir):
    command = acp_command(profile_dir)
    with command_environment(profile_dir) as env, subprocess.Popen(
            command, env=env, cwd=env.get("HOME"), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL) as process:
        try:
            deadline = time.monotonic() + ACP_TIMEOUT
            result = acp_reply(process, "initialize", {"protocolVersion": 1, "clientCapabilities": {}}, 1, deadline)
            if not isinstance(result, dict) or result.get("protocolVersion") != 1:
                raise ValueError("Antigravity returned an unsupported ACP version.")
            if "logout" not in (result.get("agentCapabilities", {}).get("auth") or {}):
                raise ValueError("This Antigravity version does not support sign-out. Update agy and retry.")
            acp_reply(process, "logout", {}, 2, deadline)
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                process.kill()
    return 0


def hooks_path(gemini_home=None):
    return gemini_directory(gemini_home) / "config/hooks.json"


def read_hooks(path):
    def unique_keys(pairs):
        values = dict(pairs)
        if len(values) != len(pairs):
            raise ValueError("Duplicate hook keys.")
        return values

    def invalid_constant(value):
        raise ValueError(f"Invalid JSON constant: {value}")

    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return {}, None
    try:
        hooks = json.loads(raw, object_pairs_hook=unique_keys, parse_constant=invalid_constant)
    except ValueError:
        return None, raw
    return (hooks, None) if isinstance(hooks, dict) else (None, raw)


def hooks_status(gemini_home=None):
    try:
        hooks, _ = read_hooks(hooks_path(gemini_home))
    except OSError:
        return False
    entry = (hooks or {}).get(HOOK_NAME)
    return isinstance(entry, dict) and entry.get("enabled") is not False and bool(entry.get("PreToolUse"))


def install_hooks(enable, gemini_home=None, *, command=None, permission_only=False):
    path = hooks_path(gemini_home).resolve()
    hooks, malformed = read_hooks(path)
    if malformed is not None:
        with tempfile.NamedTemporaryFile(dir=path.parent, prefix="hooks.json.broken-", delete=False) as backup:
            backup.write(malformed)
        raise ValueError(f"Antigravity hooks are malformed. Side A saved a backup at {backup.name} and left hooks unchanged.")
    if enable:
        if command is None:
            launcher = Path.home() / "Library/Application Support/SideA/runtime/island-hook.sh"
            command = f"/bin/sh {shlex.quote(str(launcher))} --agent antigravity"
        approval = {"type": "command", "command": command, "timeout": 35}
        notice = {**approval, "timeout": 5}
        entry = {"PreToolUse": [{"matcher": "*", "hooks": [approval]}]}
        if not permission_only:
            entry.update(PostToolUse=[{"matcher": "*", "hooks": [notice]}], Stop=[notice])
        if hooks.get(HOOK_NAME) == entry:
            return True
        hooks[HOOK_NAME] = entry
    elif HOOK_NAME in hooks:
        del hooks[HOOK_NAME]
    else:
        return False
    mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
    hostos.atomic_write_text(path, json.dumps(hooks, indent=2, ensure_ascii=False) + "\n", mode)
    return enable


def list_conversations(profile_dir=None):
    ids = {}
    with contextlib.suppress(OSError, ValueError, subprocess.TimeoutExpired):
        result = run_command(["conversations", "list", "--limit", "0"], profile_dir, timeout=5)
        if result.returncode == 0:
            for line in result.stdout.splitlines():
                match = CONVERSATION_ID.search(line)
                if match:
                    identifier = str(uuid.UUID(match[0]))
                    ids.setdefault(identifier, {"id": identifier})
    with contextlib.suppress(OSError):
        for folder in sorted((gemini_directory(profile_dir) / "antigravity/brain").iterdir()):
            if CONVERSATION_ID.fullmatch(folder.name) and folder.is_dir() and not folder.is_symlink():
                identifier = str(uuid.UUID(folder.name))
                ids.setdefault(identifier, {"id": identifier})["path"] = str(folder)
    return list(ids.values())
