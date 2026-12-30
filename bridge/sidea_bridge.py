#!/usr/bin/env python3
"""Side A's stdlib-only account bridge.

Every login lives in exactly one place. The account this Mac is signed in to keeps the
CLI's default Keychain item; every other account keeps its own profile slot. Side A never
copies a login between places: refresh tokens rotate, and two holders of one token
eventually invalidate each other. (A trade's copy, kept for an hour in case a session undoes it,
is only ever written back into an item the trade emptied; see heal_trades.) "Using" an account records which slot new `claude`
commands should read (CLAUDE_SECURESTORAGE_CONFIG_DIR, set by a small shell function).
Tokens are never logged or printed.
"""
from __future__ import annotations
import argparse
import contextlib
from collections import deque, namedtuple
import datetime
import fcntl
import functools
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import threading
import time
import unicodedata
import urllib.error
import uuid

# The bridge and its siblings live inside the signed app; a __pycache__ beside them breaks its seal. Set before any sibling
# is imported: importing one is what writes it.
sys.dont_write_bytecode = True

import hostos  # noqa: E402
from hostos import atomic_write_text as atomic_text, read_json  # noqa: E402
import setup  # noqa: E402

GLOBAL_SERVICE = "Claude Code-credentials"
# Endpoints Claude Code itself calls with the same login (CLI 2.1.292).
USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
PROFILE_URL = "https://api.anthropic.com/api/oauth/profile"
WINDOW_LABELS = {"five_hour": "5-hour", "seven_day": "Weekly", "seven_day_opus": "Weekly Opus",
                 "seven_day_sonnet": "Weekly Sonnet"}


def atomic_json(path: Path, value):
    hostos.atomic_write_json(path, value, separators=(",", ":"))


def account_by_id(config, identifier):
    if str(uuid.UUID(identifier)).lower() != identifier.lower():
        raise ValueError("Invalid account identifier")
    return next(a for a in config["accounts"] if a["id"] == identifier)


def provider_of(account):
    provider = account.get("provider", "claude")
    if provider not in {"claude", "codex", "antigravity"}: raise ValueError("Unsupported agent. Update Side A.")
    return provider


def profile_dir(root, identifier):
    uuid.UUID(identifier)
    return root / "profiles" / identifier


def prepare_profile(root, identifier):
    profile = profile_dir(root, identifier)
    profile.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(profile, 0o700)
    shared = root / "conversations"
    shared.mkdir(parents=True, exist_ok=True, mode=0o700)
    projects = profile / "projects"
    if projects.is_symlink():
        if projects.resolve() != shared.resolve():
            raise ValueError("Unexpected conversation directory. Profile left untouched.")
    elif projects.exists():
        raise ValueError("An independent conversation directory already exists. Profile left untouched.")
    else:
        projects.symlink_to(shared, target_is_directory=True)
    return profile


def clean_environment(profile):
    # Avoid inherited API keys, OAuth overrides, nested-session markers, or cloud
    # provider settings silently authenticating a different account.
    env = {k: os.environ[k] for k in (
        "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_ALL", "TERM",
        "COLORTERM", "SSH_AUTH_SOCK", "TERM_PROGRAM", "TERM_PROGRAM_VERSION"
    ) if k in os.environ}
    env["PATH"] = os.pathsep.join([
        str(Path.home() / ".local/bin"), str(Path.home() / ".npm-global/bin"), "/opt/homebrew/bin", "/usr/local/bin",
        "/usr/bin", "/bin", "/usr/sbin", "/sbin"
    ])
    env["CLAUDE_CONFIG_DIR"] = str(profile)
    return env


def claude_binary():
    path = setup.find_binary("claude")
    if path:
        return path
    raise ValueError("Install Claude Code first: https://code.claude.com/docs/en/setup")


def auth_status(root, account, binary=None):
    if provider_of(account) == "antigravity":
        import antigravity_bridge
        return antigravity_bridge.status(antigravity_profile(root, account))
    if provider_of(account) == "codex":
        from codex_bridge import account_status
        return account_status(root, account, binary)
    profile = prepare_profile(root, account["id"])
    env = clean_environment(profile)
    env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = selector_for(root, account)
    result = subprocess.run([binary or claude_binary(), "auth", "status", "--json"],
        env=env, capture_output=True, timeout=25, text=True, check=False)
    try:
        data = json.loads(result.stdout)
    except json.JSONDecodeError:
        raise ValueError("Claude did not return a valid account status. Update Claude Code and retry.") from None
    if not isinstance(data, dict):
        raise ValueError("Claude returned an unsupported account-status shape.")
    logged_in = result.returncode == 0 and data.get("loggedIn") is True
    method = data.get("authMethod", "")
    email = token_email(root, read_secret(home_service(root, account))) or data.get("email") or ""
    return {"loggedIn": logged_in and method == "claude.ai" and bool(email),
            "email": email, "authMethod": method}


def profile_service(root, identifier):
    # Mirrors the CLI: suffix = sha256 of the NFC config-dir path, first 8 hex chars.
    path = str(profile_dir(root, identifier))
    return f"{GLOBAL_SERVICE}-{hashlib.sha256(unicodedata.normalize('NFC', path).encode()).hexdigest()[:8]}"


def keychain_user():
    return os.environ.get("USER") or "claude-code-user"


class KeychainBusy(ValueError):
    """The Keychain didn't answer. Says nothing about whether a login is there."""


class SignInAgain(ValueError):
    code = "signin"

    def __init__(self, message, replaced_by=None):
        super().__init__(message)
        self.replaced_by = replaced_by


class LoginIdle(ValueError):
    code = "idle"


class RateLimited(ValueError):
    code = "rate-limited"


class Unconfirmed(ValueError):
    code = "unconfirmed"


# What `security` exits with when the item really isn't there (errSecItemNotFound).
KEYCHAIN_NOT_FOUND = 44


@functools.cache
def read_secret(service):
    # Logins are only written by renew(), under Claude Code's refresh lock. Only "no such item" is
    # an empty slot: anything else read as empty could put a backup over a live login.
    problem = ""
    for limit in (15, 45):
        try:
            result = subprocess.run(["security", "find-generic-password", "-a", keychain_user(), "-s", service, "-w"],
                                    capture_output=True, text=True, timeout=limit, check=False)
        except subprocess.TimeoutExpired:
            problem = f"no answer in {limit}s"
            continue
        if result.returncode == 0:
            break
        if result.returncode == KEYCHAIN_NOT_FOUND:
            return None
        problem = f"exit {result.returncode}"
        time.sleep(0.5)
    else:
        raise KeychainBusy(f"The Keychain didn't answer ({problem}); retrying later.")
    raw = result.stdout.strip()
    if not raw.startswith("{"):
        raw = bytes.fromhex(raw).decode()
    return json.loads(raw)


@contextlib.contextmanager
def selection_lock(root, name="selection.lock"):
    runtime = root / "runtime"
    runtime.mkdir(parents=True, exist_ok=True, mode=0o700)
    with open(runtime / name, "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def expired(blob, margin=60):
    return ((blob or {}).get("claudeAiOauth") or {}).get("expiresAt", 0) / 1000 < time.time() + margin


_identities = {}


def token_email(root, blob):
    token = ((blob or {}).get("claudeAiOauth") or {}).get("accessToken")
    if not token:
        return ""
    key = hashlib.sha256(token.encode()).hexdigest()[:24]
    if key in _identities:
        return _identities[key]
    path = root / "runtime" / "identity-cache.json"
    cache = read_json(path, {}) or {}
    entry = cache.get(key)
    if isinstance(entry, str) or (isinstance(entry, dict) and entry.get("retry", 0) > time.time()) or expired(blob):
        _identities[key] = entry if isinstance(entry, str) else ""
        return _identities[key]
    try:
        data = post_json(PROFILE_URL, None, {"Authorization": f"Bearer {token}", "anthropic-beta": "oauth-2025-04-20"}, method="GET")
        email = ((data.get("account") or {}).get("email") or "").casefold()
    except (urllib.error.URLError, ValueError, OSError):
        email = ""
    # Bridges run in parallel; re-read under a lock so one lookup never drops another's result.
    with selection_lock(root, "identity.lock"):
        cache = read_json(path, {}) or {}
        cache = dict(list(cache.items())[-50:])
        cache[key] = email or {"retry": time.time() + 600}
        atomic_json(path, cache)
    _identities[key] = email
    return email


def mac_email(root):
    return token_email(root, read_secret(GLOBAL_SERVICE))


def mac_unread(root):
    """The Mac has a live Claude login whose owner couldn't be looked up just now, so an empty mac_email isn't "no login".
    A session that renewed it while offline leaves it so for ten minutes. An expired one nobody uses isn't waited for."""
    blob = read_secret(GLOBAL_SERVICE)
    return bool(((blob or {}).get("claudeAiOauth") or {}).get("accessToken")) and not expired(blob) and not token_email(root, blob)


def account_for_email(config, email, provider="claude"):
    return next((a for a in config.get("accounts", []) if provider_of(a) == provider
                 and email and a.get("email", "").casefold() == email), None)


def homes_path(root):
    return root / "runtime" / "homes.json"


def home_slot(root, account):
    """Where the account's login lives: "mac" for the Mac login, else a profile id. A swap moves
    logins between slots, so an account's slot can be another account's profile."""
    email = account.get("email", "").casefold()
    if email and mac_email(root) == email:
        return "mac"
    homes = read_json(homes_path(root), {}) or {}
    slot = homes.get(account["id"])
    if slot and slot != "mac":
        profile_dir(root, slot)
        return slot
    slot, seen = account["id"], set()
    while slot not in seen:
        seen.add(slot)
        mover = next((other for other, held in homes.items() if held == slot and other != account["id"]), None)
        if not mover:
            return slot
        slot = mover
    raise SignInAgain(f"Sign in to {account['name']} again.")


def slot_service(root, slot):
    return GLOBAL_SERVICE if slot == "mac" else profile_service(root, slot)


def slot_selector(root, slot):
    return "" if slot == "mac" else str(profile_dir(root, slot))


def home_service(root, account):
    return slot_service(root, home_slot(root, account))


def owned_login(root, account, idle_ok=False):
    """The account's login, refusing a slot that holds someone else's or one not yet verified.
    An expired login is only returned unverified when the caller treats it as idle."""
    blob = read_secret(home_service(root, account))
    if not blob or "claudeAiOauth" not in blob:
        raise SignInAgain(f"Sign in to {account['name']} again.")
    owner = token_email(root, blob)
    if owner == account.get("email", "").casefold() and owner:
        return blob
    if not owner and expired(blob) and idle_ok:
        return blob
    if not owner:
        raise Unconfirmed("Can't confirm whose login this is yet; retrying later.")
    raise SignInAgain(f"Sign in to {account['name']} again; its saved login is now {owner}'s.", replaced_by=owner)


def selection_path(root):
    return root / "runtime" / "claude-selector"


def selector_for(root, account):
    return slot_selector(root, home_slot(root, account))


def write_selector(root, value):
    atomic_text(selection_path(root), value + "\n")


def global_account(config, root):
    """The account new `claude` commands use. One file is the source of truth: the selected
    profile path, or empty for the Mac login. A selection whose login no longer belongs
    to its account is ignored, so the answer always matches what the shell launches."""
    mac = account_for_email(config, mac_email(root))
    path = selection_path(root)
    chosen = path.read_text().strip() if path.exists() else ""
    if not chosen:
        return mac
    account = next((a for a in config.get("accounts", []) if provider_of(a) == "claude" and selector_for(root, a) == chosen), None)
    if account and token_email(root, read_secret(home_service(root, account))) in ("", account["email"].casefold()):
        # An unknown owner (lookup failing) keeps the choice; reads still refuse it until verified.
        return account
    return mac


def repair_selection(root, config):
    with selection_lock(root):
        # Fresh reads: a trade may have just moved logins.
        read_secret.cache_clear()
        write_pins(root, config)
        account = global_account(config, root)
        wanted = selector_for(root, account) if account else ""
        path = selection_path(root)
        if (path.read_text().strip() if path.exists() else "") != wanted:
            write_selector(root, wanted)
    return account


def post_json(url, body, headers=None, method="POST"):
    import urllib.request
    request = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(),  # noqa: S310 -- https endpoints the bridge names itself
        method=method, headers={"Content-Type": "application/json", "User-Agent": "claude-cli (side-a)", **(headers or {})})
    # A refresh token is spent once the endpoint answers, so a slow answer is worth waiting for.
    with urllib.request.urlopen(request, timeout=60 if url == TOKEN_URL else 20) as response:  # noqa: S310 -- https endpoints the bridge names itself
        return json.load(response)


def epoch(value):
    if value in (None, ""):
        return None
    if isinstance(value, (int, float)):
        # Milliseconds would put the reset thousands of years out.
        return float(value) / 1000 if value > 1e11 else float(value)
    return datetime.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()


def percent(value):
    """A usage reading within 0-100. Past the cap, as once paid credits run, Claude reports more than 100."""
    value = float(value or 0)
    return min(max(value, 0.0), 100.0) if math.isfinite(value) else 0.0


def claude_usage(root, config, account):
    blob = owned_login(root, account, idle_ok=True)
    if expired(blob):
        raise LoginIdle("Login idle; its last reading still applies.")
    oauth = blob["claudeAiOauth"]
    token = oauth["accessToken"]
    try:
        data = post_json(USAGE_URL, None, {"Authorization": f"Bearer {token}",
                                           "anthropic-beta": "oauth-2025-04-20"}, method="GET")
    except urllib.error.HTTPError as error:
        if error.code == 401:
            raise SignInAgain(f"Sign in to {account['name']} again; the login was rejected.") from None
        raise (RateLimited if error.code == 429 else ValueError)(f"Usage is unavailable right now (HTTP {error.code}).") from None
    windows = [{"id": key, "label": label, "percent": percent(data[key].get("utilization")),
                "resetsAt": epoch(data[key].get("resets_at"))}
               for key, label in WINDOW_LABELS.items() if isinstance(data.get(key), dict)]
    # Per-model weekly caps now arrive as scoped entries in `limits`, e.g. {"model": {"display_name": "Fable"}}.
    for limit in data.get("limits") or []:
        if not isinstance(limit, dict):
            continue
        model = ((limit.get("scope") or {}).get("model") or {}).get("display_name")
        if limit.get("kind") == "weekly_scoped" and model:
            windows.append({"id": "model:" + model.casefold(), "label": "Weekly " + model,
                            "percent": percent(limit.get("percent")), "resetsAt": epoch(limit.get("resets_at"))})
    return {"windows": windows, "stale": False, "capacity": plan_capacity(oauth), "extra": extra_usage(data)}


def extra_usage(data):
    spend = data.get("spend") if isinstance(data.get("spend"), dict) else {}
    money = lambda value: (value.get("amount_minor") or 0) / 10 ** (value.get("exponent") or 0) if isinstance(value, dict) else None
    legacy = data.get("extra_usage") if isinstance(data.get("extra_usage"), dict) else {}
    enabled = bool(spend.get("enabled", legacy.get("is_enabled")))
    used = money(spend.get("used"))
    if used is None:
        used = float(legacy.get("used_credits") or 0) / 100
    limit = money(spend.get("limit"))
    if limit is None and legacy.get("monthly_limit") is not None:
        limit = float(legacy["monthly_limit"]) / 100
    return {"enabled": enabled, "used": used, "limit": limit,
            "currency": (spend.get("used") or {}).get("currency") or legacy.get("currency") or "USD"}


def plan_capacity(oauth):
    tier = f"{oauth.get('rateLimitTier') or ''} {oauth.get('subscriptionType') or ''}".lower()
    return 20.0 if "20x" in tier or "ultra" in tier else 5.0 if "5x" in tier or "max" in tier else 1.0


def usage(root, config, account):
    if provider_of(account) == "antigravity":
        import antigravity_bridge
        profile = antigravity_profile(root, account)
        reading = antigravity_bridge.usage(profile)
        if profile is None:
            antigravity_profile(root, account)  # `agy` may have changed accounts while it was read
        return reading
    if provider_of(account) == "codex":
        import codex_bridge
        return codex_bridge.usage(root, account)
    return claude_usage(root, config, account)


def activate(root, config, account):
    """Point new `claude` commands at `account`'s own login. No login is copied or written."""
    if provider_of(account) == "codex":
        raise ValueError("Codex accounts are tracked here; switch Codex with `codex login`.")
    if provider_of(account) == "antigravity":
        raise ValueError("Choose an Antigravity account when starting a session.")
    blob = owned_login(root, account)
    if token_email(root, blob) != account.get("email", "").casefold():
        raise ValueError(f"Use {account['name']} once so Side A can confirm its login, then try again.")
    with selection_lock(root):
        write_selector(root, selector_for(root, account))


def adopt(root, account):
    """Record the Mac's own login as an account. Its login stays where it is."""
    if provider_of(account) == "antigravity":
        import antigravity_bridge
        result = antigravity_bridge.adopt()
        profile = profile_dir(root, account["id"])
        atomic_json(profile / ".side-a-antigravity-default", result)
        return result
    if provider_of(account) == "codex":
        import codex_bridge
        return codex_bridge.adopt(root, account)
    email = mac_email(root)
    if not email:
        raise ValueError("No Claude login was found on this Mac.")
    profile = prepare_profile(root, account["id"])
    data = read_json(Path.home() / ".claude.json", {}) or {}
    if (data.get("oauthAccount") or {}).get("emailAddress", "").casefold() == email:
        atomic_json(profile / ".claude.json", {"oauthAccount": data["oauthAccount"], "hasCompletedOnboarding": True})
    return {"email": email}


def antigravity_adopted(root, account):
    """The email an account was adopted with, while it borrows this computer's own `agy` login. None for one with its own."""
    adopted = read_json(profile_dir(root, account["id"]) / ".side-a-antigravity-default")
    return str(adopted.get("email") or "") if isinstance(adopted, dict) else None


def antigravity_profile(root, account):
    """Where the account's login is, None for `agy`'s own. That one may be somebody else's by now, whose limits aren't this account's."""
    adopted = antigravity_adopted(root, account)
    if adopted is None:
        return profile_dir(root, account["id"])
    import antigravity_bridge
    owner = antigravity_bridge.mac_login(root)
    if owner and adopted and owner.casefold() != adopted.casefold():
        raise SignInAgain(f"Antigravity on this computer is signed in as {owner} now.", replaced_by=owner)
    return None


def antigravity_account_command(root, config, account, command):
    import antigravity_bridge
    adopted = antigravity_adopted(root, account) is not None
    if command == "login":
        code = antigravity_bridge.login(profile_dir(root, account["id"]))
        if code == 0 and adopted:
            (profile_dir(root, account["id"]) / ".side-a-antigravity-default").unlink(missing_ok=True)
        return code
    if command == "logout":
        if adopted:
            # Adopted accounts borrow the terminal's login, which remains the user's to sign out.
            (profile_dir(root, account["id"]) / ".side-a-antigravity-default").unlink(missing_ok=True)
            return 0
        return antigravity_bridge.logout(profile_dir(root, account["id"]))
    if command == "status":
        print(json.dumps(auth_status(root, account)))
    elif command == "usage":
        print(json.dumps(usage(root, config, account)))
    elif command == "adopt":
        print(json.dumps(adopt(root, account)))
    elif command == "models":
        print(json.dumps(antigravity_bridge.models(antigravity_profile(root, account))))
    else:
        raise ValueError(f"Antigravity does not support the Side A {command} command.")
    return 0


SHELL_MARK = "# side-a shell integration"


def login_stamps(root, config):
    stamps = {}
    for account in config.get("accounts", []):
        if provider_of(account) == "claude" and account.get("ready"):
            stamps[account["id"]] = ((read_secret(home_service(root, account)) or {}).get("claudeAiOauth") or {}).get("expiresAt") or 0
    return stamps


def login_ends(root, config):
    ends = {}
    for account in config.get("accounts", []):
        if provider_of(account) == "claude" and account.get("ready"):
            end = ((read_secret(home_service(root, account)) or {}).get("claudeAiOauth") or {}).get("refreshTokenExpiresAt")
            if end:
                ends[account["id"]] = end
    return ends


def pool_path(root):
    return root / "runtime" / "pool"


def remote_pool_path(root):
    return root / "runtime" / "pool-remote"


def pins_path(root):
    return root / "runtime" / "accounts"


def pin_name(name):
    return re.sub(r"[^a-z0-9]+", "-", name.casefold()).strip("-") or "account"


def write_pins(root, config):
    """One file per Claude account holding its selector, so a terminal can stay on one account
    with `sidea use <name>` while Autopilot moves the rest. A slot holding another account's
    login gets no pin. The projects that chose an account follow the same logins."""
    folder = pins_path(root)
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    wanted, selectors = {}, {}
    for account in config.get("accounts", []):
        if provider_of(account) != "claude" or not account.get("ready"):
            continue
        if token_email(root, read_secret(home_service(root, account))) in ("", account.get("email", "").casefold()):
            wanted[pin_name(account["name"])] = selectors[account["id"]] = selector_for(root, account)
    for path in folder.iterdir():
        if path.name not in wanted and not path.name.startswith("."):
            path.unlink(missing_ok=True)
    for name, value in wanted.items():
        path = folder / name
        if not path.exists() or path.read_text().strip() != value:
            # A terminal reads its pin on every command, and one read empty would select the Mac's own login.
            atomic_text(path, value + "\n")
    write_projects(root, config, selectors)


def projects_path(root):
    """Which login `claude` uses in the projects that chose an account: a line each, the repository's git folder, a tab and
    the login's selector. The shell line reads it."""
    return root / "runtime" / "project-accounts"


def signed_out_selector(root, identifier):
    """Where a project's `claude` looks for the login of an account that has none just now: a folder with no login, so it
    asks for one rather than run on another account. Not named by the id, which would read as the account's own slot."""
    folder = root / "runtime" / "signed-out" / identifier / "claude"
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    return str(folder)


def write_projects(root, config, selectors):
    """`selectors` has the login of each account a terminal can use, by id. A project whose account was removed has none
    any more; ProjectAccounts.swift says what the choices mean."""
    path, lines = projects_path(root), []
    if config.get("projectAccounts") and shell_line_on():
        known = {a["id"] for a in config.get("accounts", []) if provider_of(a) == "claude"}
        for repository, identifier in sorted((config.get("projectAccounts") or {}).items()):
            if identifier in known and "\n" not in repository and "\t" not in repository:
                selector = selectors[identifier] if identifier in selectors else signed_out_selector(root, identifier)
                lines.append(f"{repository}\t{selector}\n")
    if not lines:
        path.unlink(missing_ok=True)
    elif not path.exists() or path.read_text() != "".join(lines):
        atomic_text(path, "".join(lines))


def continue_path(root):
    """Holds the app's pid while sessions Side A moves are to carry on without Claude Code asking which account to use
    (`syncAccountDialog` in AccountStore+Continue.swift)."""
    return root / "runtime" / "continue-accounts"


# Subcommands that read or change Codex's own login or config, so they need the real ~/.codex: `codex login` in
# the pool's home would leave the login there.
CODEX_OWN_LOGIN = "login|logout|mcp|mcp-server|plugin|app-server|app|remote-control|completion|update|doctor|sandbox|debug|apply|a|cloud|exec-server|features|agents|help"


def shell_snippet(root):
    import hosting

    selector = shlex.quote(str(root / "runtime" / "claude-selector"))
    pins = shlex.quote(str(pins_path(root)))
    host = shlex.quote(str(root / "runtime" / "sidea-tmux"))
    pool = shlex.quote(str(pool_path(root)))
    remote = shlex.quote(str(remote_pool_path(root)))
    codex_pool = shlex.quote(str(root / "runtime" / "codex-pool"))
    codex_remote = shlex.quote(str(root / "runtime" / "codex-pool-remote"))
    carry_on = shlex.quote(str(continue_path(root)))
    projects = shlex.quote(str(projects_path(root)))
    signed_out = shlex.quote(str(root / "runtime" / "signed-out"))
    # A preexec hook, not a `claude` function: an alias to a path (claude=~/.claude/local/claude)
    # would skip a function, but every command runs after preexec. One line, so removal stays simple.
    # SIDE_A_PIN, set by `sidea use`, keeps one terminal on one account. Files are read with $(<f),
    # not cat, which may be aliased; ${x:-} keeps it working under `set -u`. It also runs once when
    # sourced: for `source ~/.zshrc && claude`, preexec fired before the hook existed.
    # Pool mode sends an unpinned terminal's `claude` through the app that wrote the pool file, while that app runs and its
    # port answers: after a restart another process can have its number, and the CLI has no way out of a dead address.
    # Otherwise the command starts as if Side A weren't there. Only claude gets the key (the SDKs read the same variables), and a base URL or token
    # the user set is theirs. preexec passes the line as typed and expanded; sourcing passes none.
    # `codex` the same way, by a pool-only CODEX_HOME: it takes no base URL from the environment under a ChatGPT login.
    # Claude Code (2.1.339 and later) asks before a session goes on under another account. While the running app says the
    # user wants sessions carried on, `claude` starts with that question off, but not in a pinned terminal, on an endpoint
    # of the user's own or on another Mac's pool, and never over a value the user set. Nor for `claude --continue`: that
    # conversation may be another account's, such as an employer's, and the person who typed it is there to answer. The
    # mark that Side A set it is exported with it, so a shell inside a program that inherited both takes both back, and
    # sourcing the line sets neither: editors keep what a login shell exports.
    # A project that chose an account (projects_path) is a pinned terminal while the shell is in it, unless `sidea use`
    # pinned this one. _side_a_project finds the repository as ProjectAccounts.swift does, from files alone and only while
    # some project has chosen (in a folder that is gone, zsh's path for it ends at `.`); the chpwd hook looks again for `cd app && claude`, which moves after preexec ran.
    return (f"{SHELL_MARK}\n"
            f"_side_a_project() {{ emulate -L zsh; local d=${{PWD:A}} g= l= r= s=; while :; do "
            f"if [[ -e $d/.git/HEAD ]]; then g=$d/.git; break; elif [[ -f $d/.git ]]; then read -r l < $d/.git; g=${{l#gitdir: }}; [[ $g == /* ]] || g=$d/$g; "
            f"if [[ -f $g/commondir ]]; then read -r l < $g/commondir; [[ $l == /* ]] && g=$l || g=$g/$l; elif [[ ${{g:h:t}} == worktrees ]]; then g=${{g:h:h}}; fi; break; fi; "
            f"[[ $d == (/|.) ]] && return 1; d=${{d:h}}; done; "
            f"while IFS=$'\\t' read -r r s; do [[ $g -ef $r ]] && {{ REPLY=$s; return 0; }}; done < {projects}; return 1; }}; "
            f"_side_a_select() {{ local f={selector} u= k i w h c= x= y= p= mine= cmine= cc= xc= src= d= r= q= a= REPLY=; typeset -ga _side_a_line=(\"$@\"); [ $# -eq 0 ] && c=1; "
            f"for w in ${{(z)${{1:-}}}} ';' ${{(z)${{3:-}}}}; do [[ $w == (';'|'&&'|'||'|'|'|'&') ]] && a=; [[ $w == (*/|)claude ]] && c=1 a=1; [[ $w == (*/|)codex ]] && x=1; [[ $p == (*/|)codex && $w == ({CODEX_OWN_LOGIN}) ]] && y=1; "
            f"[[ -n $a && ( ${{(Q)w}} == ({hosting.EARLIER}) || $w == \\$* ) ]] && r=1; p=$w; done; "
            f"[ -n \"${{SIDE_A_POOL:-}}\" ] && [ \"${{ANTHROPIC_BASE_URL:-}}\" = \"${{_side_a_url:-}}\" ] && mine=1; "
            f"[ -n \"${{_side_a_codex:-}}\" ] && [ \"${{CODEX_HOME:-}}\" = \"$_side_a_codex\" ] && cmine=1; "
            f"[ -f {projects} ] && {{ [ -z \"${{SIDE_A_PIN:-}}\" ] || [ ! -f {pins}/\"$SIDE_A_PIN\" ]; }} && _side_a_project && q=1; "
            f"[ -n \"$c\" ] && [ -z \"${{SIDE_A_PIN:-}}$q\" ] && {{ [ -n \"$mine\" ] || [ -z \"${{ANTHROPIC_BASE_URL:-}}${{ANTHROPIC_AUTH_TOKEN:-}}\" ]; }} && cc=1; "
            f"[ -n \"$x\" ] && [ -z \"$y\" ] && {{ [ -n \"$cmine\" ] || [ -z \"${{CODEX_HOME:-}}\" ]; }} && xc=1; "
            f"if [ -n \"$cc$xc\" ]; then if [ -f {pool} ] && read -r u k i < {pool} && kill -0 \"$i\" 2>/dev/null && /usr/bin/nc -z -G 1 127.0.0.1 \"${{u##*:}}\" 2>/dev/null; then src={codex_pool}; "
            f"elif [ -f {remote} ] && read -r u k < {remote} && h=${{${{u#*://}}%%[:/]*}} && /usr/bin/nc -z -G 1 \"${{h//[\\[\\]]/}}\" \"${{${{${{u##*:}}%%/*}}:-80}}\" 2>/dev/null; then src={codex_remote}; else u=; fi; fi; "
            f"[ $# -gt 0 ] && [ -n \"$cc\" ] && [ -z \"$r\" ] && [ \"$src\" != {codex_remote} ] && [ -f {carry_on} ] && read -r d < {carry_on} && kill -0 \"$d\" 2>/dev/null || d=; "
            f"[ \"${{CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG:-}}\" = 1 ] || unset SIDE_A_DIALOG; "
            f"if [ -n \"$d\" ]; then [ -z \"${{CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG+x}}\" ] && export CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1 SIDE_A_DIALOG=1; "
            f"elif [ -n \"${{SIDE_A_DIALOG:-}}\" ]; then unset CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG SIDE_A_DIALOG; fi; "
            f"if [ -n \"$xc\" ] && [ -n \"$u\" ] && [ -f \"$src\"/config.toml ]; then export CODEX_HOME=\"$src\" SIDE_A_POOL_KEY=\"$k\"; _side_a_codex=\"$src\"; "
            f"elif [ -n \"$cmine\" ]; then unset CODEX_HOME SIDE_A_POOL_KEY; fi; "
            f"if [ -n \"$cc\" ] && [ -n \"$u\" ]; then "
            f"export ANTHROPIC_BASE_URL=\"$u\" ANTHROPIC_AUTH_TOKEN=\"$k\" SIDE_A_POOL=1; _side_a_url=\"$u\" _side_a_key=\"$k\"; unset CLAUDE_SECURESTORAGE_CONFIG_DIR; return; fi; "
            f"[ -n \"$mine\" ] && unset ANTHROPIC_BASE_URL; [ -n \"${{_side_a_key:-}}\" ] && [ \"${{ANTHROPIC_AUTH_TOKEN:-}}\" = \"$_side_a_key\" ] && unset ANTHROPIC_AUTH_TOKEN; unset SIDE_A_POOL; "
            f"[ -n \"${{SIDE_A_PIN:-}}\" ] && [ -f {pins}/\"$SIDE_A_PIN\" ] && f={pins}/\"$SIDE_A_PIN\"; "
            f"if [ -n \"$q\" ]; then export CLAUDE_SECURESTORAGE_CONFIG_DIR=\"$REPLY\"; [ -n \"$c\" ] && [ $# -gt 0 ] && [[ \"$REPLY\" == {signed_out}/* ]] && "
            f"echo \"This project's Claude account is signed out. Sign in to it in Side A, or run sidea use <account> to use another here.\" >&2; return 0; fi; "
            f"[ -f \"$f\" ] && export CLAUDE_SECURESTORAGE_CONFIG_DIR=\"$(<\"$f\")\" || unset CLAUDE_SECURESTORAGE_CONFIG_DIR; }}; "
            f"sidea() {{ local p=\"${{${{${{2:-}}:l}}// /-}}\"; if [ \"${{1:-}}\" = use ] && [ -f {pins}/\"$p\" ]; then export SIDE_A_PIN=\"$p\"; echo \"This terminal now uses $p.\"; "
            f"elif [ \"${{1:-}}\" = auto ]; then unset SIDE_A_PIN; echo \"This terminal follows Side A again.\"; "
            f"elif [ \"${{1:-}}\" = attach ] || [ \"${{1:-}}\" = ls ]; then {host} \"$@\"; "
            f"elif [ \"${{1:-}}\" = pool ] && [ \"${{2:-}}\" = join ] && [[ \"${{3:-}}\" == http://* ]] && [ -n \"${{4:-}}\" ]; then "
            f"(umask 077; print -r -- \"$3 $4\" > {remote}) && echo \"claude and codex here now use that Mac's pool while it's reachable.\"; "
            f"elif [ \"${{1:-}}\" = pool ] && [ \"${{2:-}}\" = leave ]; then rm -f {remote}; echo \"claude and codex here use this Mac's own logins again.\"; "
            f"else echo \"sidea use <account> keeps this terminal on one account; sidea auto follows Side A; sidea attach [name] opens a hosted session; sidea ls lists them. Accounts: $(ls {pins} 2>/dev/null | tr '\\n' ' ')\"; fi; }}; "
            f"_side_a_moved() {{ [ ! -f {projects} ] || _side_a_select \"${{_side_a_line[@]}}\"; }}; "
            f"autoload -Uz add-zsh-hook && add-zsh-hook preexec _side_a_select && add-zsh-hook chpwd _side_a_moved && _side_a_select\n")


HOST_MARK = "# side-a host terminal sessions"
# Interactive claude and codex outside tmux start hosted and attach this tab (docs/remote/hosting.md).
# An alias would win over a function, so it is taken over: remembered, then removed. Whatever shape
# the remembered alias has (FOO=1 claude, noglob claude, cd x && claude), its own `claude` calls the
# function again: _side_a_busy, a local and so seen by that nested call, sends it to the binary. The
# flag file is checked live, so turning the setting off works at once.
HOST_LINE = r"""typeset -gA _side_a_real; _side_a_hostbin=@BIN@; _side_a_hostflag=@FLAG@; _side_a_tui() { local agent=$1 a; shift; for a in "$@"; do case $a in (-p|--print|-v|--version|-V|-h|--help|--output-format|--output-format=*|--input-format|--input-format=*) return 1;; esac; done; case $agent:${1:-} in (claude:(mcp|config|doctor|update|upgrade|install|migrate-installer|setup-token|plugin|plugins|auth|agents)) return 1;; (codex:(exec|e|review|login|logout|mcp|mcp-server|plugin|app-server|remote-control|app|completion|update|doctor|sandbox|debug|apply|a|queue|archive|delete|unarchive|migrate-rollouts|cloud|exec-server|features|agents|help)) return 1;; esac; return 0; }; _side_a_host() { local agent=$1; shift; if [[ " ${_side_a_busy-} " == *" $agent "* ]]; then command $agent "$@"; elif [[ -o interactive && -t 0 && -t 1 && -z ${TMUX:-} && -z ${SIDE_A_HOSTED:-} && -z ${SIDE_A_NO_HOST:-} && -f $_side_a_hostflag && -x $_side_a_hostbin ]] && _side_a_tui $agent "$@"; then "$_side_a_hostbin" host $agent --cwd "$PWD" --origin terminal ${SIDE_A_PIN:+--pin} ${SIDE_A_PIN:+"$SIDE_A_PIN"} -- "$@"; else local _side_a_busy="${_side_a_busy-} $agent"; eval "${_side_a_real[$agent]:-$agent} \"\$@\""; fi; }; for _side_a_a in claude codex; do if (( $+aliases[$_side_a_a] )); then _side_a_real[$_side_a_a]=${aliases[$_side_a_a]}; unalias $_side_a_a; fi; eval "function $_side_a_a { _side_a_host $_side_a_a \"\$@\"; }"; done; unset _side_a_a"""


def host_flag(root):
    return root / "runtime" / "host-terminal"


def host_snippet(root):
    return (f"{HOST_MARK}\n" + HOST_LINE.replace("@BIN@", shlex.quote(str(root / "runtime" / "sidea-tmux")))
            .replace("@FLAG@", shlex.quote(str(host_flag(root)))) + "\n")


def rewrite_zshrc(root, shell=None, host=None):
    # Two switches flipped at once each read the file and write all of it: one at a time, or the later drops the other's line.
    with selection_lock(root, "zshrc.lock"):
        path = Path.home() / ".zshrc"
        text = path.read_text() if path.exists() else ""
        shell = SHELL_MARK in text if shell is None else shell
        host = HOST_MARK in text if host is None else host
        lines = text.splitlines(keepends=True)
        kept, skip = [], False
        for line in lines:
            if line.startswith((SHELL_MARK, HOST_MARK)):
                skip = True
                continue
            if skip:
                skip = False
                continue
            kept.append(line)
        text = "".join(kept)
        if len(kept) < len(lines):
            text = text.rstrip("\n") + "\n" if text.strip() else ""
        added = (shell_snippet(root) if shell else "") + (host_snippet(root) if host else "")
        if added:
            text = text.rstrip("\n") + ("\n\n" if text.strip() else "") + added
        path = path.resolve()
        temp = path.with_name(".zshrc.side-a")
        temp.write_text(text)
        if path.exists():
            os.chmod(temp, path.stat().st_mode & 0o777)
        os.replace(temp, path)


def set_shell(root, enabled):
    if not enabled:
        # Shells already open keep the hook; with no selector it leaves their commands alone.
        with selection_lock(root):
            selection_path(root).unlink(missing_ok=True)
            projects_path(root).unlink(missing_ok=True)
    rewrite_zshrc(root, shell=enabled)


def set_host_terminal(root, enabled):
    flag = host_flag(root)
    if enabled:
        flag.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        flag.touch()
    else:
        flag.unlink(missing_ok=True)
    rewrite_zshrc(root, host=enabled)


def shell_line_on():
    # As bytes: a comment in another encoding is no reason to fail `active`, which asks this every time.
    with contextlib.suppress(OSError):
        return SHELL_MARK.encode() in (Path.home() / ".zshrc").read_bytes()
    return False


def host_terminal_installed(root):
    path = Path.home() / ".zshrc"
    text = path.read_text() if path.exists() else ""
    if HOST_MARK in text and (host_snippet(root) not in text or not host_flag(root).exists()):
        set_host_terminal(root, True)
    return HOST_MARK in text


def shell_installed(root):
    path = Path.home() / ".zshrc"
    text = path.read_text() if path.exists() else ""
    if SHELL_MARK in text and shell_snippet(root) not in text:
        rewrite_zshrc(root)
    return SHELL_MARK in text


@contextlib.contextmanager
def claude_refresh_lock(folder, timeout=30):
    """Holds Claude Code's own refresh lock for one login while Side A renews it. Claude Code keeps
    it in the login's storage folder (CLAUDE_SECURESTORAGE_CONFIG_DIR, or ~/.claude for the Mac
    login), so every session on that login waits for it, and the server never sees a refresh token
    used twice. Same format as Claude Code's lock library: a directory, stale after 60 s idle. Claude
    Code takes this one, then `<folder>.lock`, the only one a session from an older version knows."""
    path = Path(folder) / ".oauth_refresh.lock"
    legacy = Path(f"{os.path.realpath(folder)}.lock")
    deadline = time.time() + timeout
    def take(lock):
        while True:
            try:
                lock.mkdir()
                return
            except FileExistsError:
                try:
                    if time.time() - lock.stat().st_mtime > 60:
                        lock.rmdir()
                        continue
                except OSError:
                    pass
                if time.time() > deadline:
                    raise ValueError("Claude Code is refreshing a login right now; Side A will try again shortly.") from None
                time.sleep(0.5)
            except FileNotFoundError:
                lock.parent.mkdir(parents=True, exist_ok=True)
    take(path)
    try:
        take(legacy)
    except ValueError:
        with contextlib.suppress(OSError):
            path.rmdir()
        raise
    stop = threading.Event()
    def keep_fresh():
        while not stop.wait(5):
            for lock in (path, legacy):
                with contextlib.suppress(OSError):
                    os.utime(lock)
    threading.Thread(target=keep_fresh, daemon=True).start()
    keep = False
    try:
        yield
    except TradeStuck:
        # Both logins may sit in both items: the lock stays, so sessions wait until it goes stale
        # (60 s) instead of refreshing a shared login, and the next bridge run finishes the trade.
        keep = True
        raise
    finally:
        stop.set()
        if not keep:
            for lock in (legacy, path):
                with contextlib.suppress(OSError):
                    lock.rmdir()


def run_as(root, account, args, timeout):
    """Runs claude as the account's own login with clean settings. The child takes the login's
    refresh lock itself, so Side A must not hold it here."""
    env = clean_environment(prepare_profile(root, account["id"]))
    # The profile's clean settings keep the user's hooks and CLAUDE.md out; the selector
    # picks the account's own login, which the CLI refreshes itself if needed.
    env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = selector_for(root, account)
    return subprocess.run([claude_binary(), *args], env=env, cwd=root, capture_output=True,
                          text=True, timeout=timeout, stdin=subprocess.DEVNULL, check=False)


# Claude Code's own OAuth client and token endpoint: renewing here is the same request Claude Code makes.
TOKEN_URL = "https://platform.claude.com/v1/oauth/token"  # noqa: S105 -- an endpoint URL, not a secret
CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"


SWAP_JOURNAL = "Side A swap journal"
TRADE_WATCH = "Side A trade watch"
WATCH_SECONDS = 3600


class TradeStuck(ValueError):
    pass


def swapped_path(root):
    return root / "runtime" / "swapped.json"


def wake_sessions(root, slots, before=None):
    """Has the sessions running on `slots` read their login again, now that it changed. Where `.credentials.json` exists,
    Claude Code (2.1.358, on a Mac) keeps the login it has until that file's date changes, though the login itself is in
    the Keychain: a file left from long ago held sessions on a full account. Only the date is written, and a file that
    isn't there isn't made: without one, a session looks again by itself. With `before`, a file dated since then is left
    alone. Returns whether a date was changed."""
    woken = False
    # A session with only its login redirected still has its settings, and maybe this file, in ~/.claude.
    for folder in {str(Path.home() / ".claude"), *(slot_selector(root, slot) for slot in slots)} - {""}:
        path = Path(folder) / ".credentials.json"
        with contextlib.suppress(OSError):
            if before is None or path.stat().st_mtime < before:
                os.utime(path)
                woken = True
    return woken


def trade(login, item):
    """`login` placed in `item`: MCP logins belong to the item's sessions, so they stay."""
    moved = {k: v for k, v in login.items() if k != "mcpOAuth"}
    if item and "mcpOAuth" in item:
        moved["mcpOAuth"] = item["mcpOAuth"]
    return moved


def same_login(root, blob, login):
    """`blob` is `login`'s account: the same tokens, or, once a session renewed it, the same owner."""
    mine, theirs = (blob or {}).get("claudeAiOauth") or {}, (login or {}).get("claudeAiOauth") or {}
    if not mine or not theirs:
        return False
    if mine.get("refreshToken") and mine.get("refreshToken") == theirs.get("refreshToken"):
        return True
    owner = token_email(root, blob)
    return bool(owner) and owner == token_email(root, login)


def swap_locks(root, slots):
    with contextlib.ExitStack() as stack:
        for slot in slots:
            stack.enter_context(claude_refresh_lock(slot_selector(root, slot) or str(Path.home() / ".claude")))
        return stack.pop_all()


def slot_owner(root, config, slot):
    return account_for_email(config, token_email(root, read_secret(slot_service(root, slot))))


def swap(root, config, slot, other, share=False, folders=None):
    """Moves every session reading `slot` to `other`'s login: the login in `slot` and `other`'s
    trade Keychain items. Running sessions re-read their item within about 30 s. Nothing is
    copied: a journal is saved first, and finish_swap() completes the trade from it, now or
    after a crash. `share` lets `other`'s own sessions continue on the login from `slot`; the app
    asks for it only when that login still has room for every one of them. `folders`: where the app last saw the moved
    sessions run. One that started elsewhere since may be in a project that keeps this account, so the app looks again."""
    if provider_of(other) != "claude":
        raise ValueError("Only Claude accounts trade logins.")
    if slot != "mac":
        profile_dir(root, slot)
    with selection_lock(root), selection_lock(root, "renew.lock"):
        read_secret.cache_clear()
        finish_swap(root)
        # Resolved under the locks, so a trade that just finished is seen.
        account = slot_owner(root, config, slot)
        target = home_slot(root, other)
        if not account or account["id"] == other["id"] or target == slot:
            raise ValueError("These two logins can't trade places.")
        slots = [slot, target]
        if any(signing_in(root, s) for s in slots):
            raise ValueError("An account is signing in; trading later.")
        with swap_locks(root, slots):
            # Checked last, right before the writes, not from the app's last look: a session started
            # meanwhile must not get the full login.
            processes = slot_processes(root, config)
            if processes is None:
                raise ValueError(f"Running sessions couldn't be listed ({listing_problem}); trading later.")
            busy = set(processes.values())
            if target in busy and not share:
                raise ValueError("A session is using that account now.")
            if share and target in busy:
                models = slot_models({pid: s for pid, s in processes.items() if s == target}).get(target) or [None]
                if any(model is None or "fable" in model.lower() for model in models):
                    raise ValueError("A session on that account may use Fable now; trading later.")
            running = slot_folders({pid: s for pid, s in processes.items() if s in slots}) if folders else {}
            # A Mac hands an accented path over in either of its two Unicode forms.
            seen = {unicodedata.normalize("NFC", folder) for folder in folders or ()}
            if any(unicodedata.normalize("NFC", folder) not in seen for found in running.values() for folder in found):
                raise ValueError("A session just started on this account; trading later.")
            read_secret.cache_clear()
            logins = [read_secret(slot_service(root, slot)), owned_login(root, other)]
            if token_email(root, logins[0]) != account.get("email", "").casefold():
                raise Unconfirmed("Can't confirm whose login this is yet; retrying later.")
            moves = {other["id"]: slot}
            if home_slot(root, account) == slot:
                moves[account["id"]] = target
            # With sessions on both sides, a trade half done would leave both on one login, refreshing
            # it separately. Both items are rewritten as they are first, so a Keychain that refuses
            # writes stops the trade before anything moves.
            both = share and target in busy
            if both:
                for service, login in zip((slot_service(root, slot), slot_service(root, target)), logins):
                    write_secret(service, read_secret(service) or login)
            undo = {other["id"]: target, **({account["id"]: slot} if moves.get(account["id"]) else {})}
            write_secret(SWAP_JOURNAL, {"slots": slots, "moves": moves, "undo": undo,
                                        "logins": [trade(login, None) for login in logins]})
            # Finished while the refresh locks still hold, so no session refreshes a login that is
            # briefly in both items; a failure that outlasts this is finished by the next bridge run.
            attempts = 10 if both else 3
            for attempt in range(attempts):
                try:
                    finish_swap(root, locked=True)
                    # A `claude` typed before the app's next look finds its pin's or its project's login where it is now.
                    with contextlib.suppress(ValueError, OSError, subprocess.TimeoutExpired):
                        write_pins(root, config)
                    break
                except (ValueError, OSError, subprocess.TimeoutExpired):
                    if attempt == attempts - 1:
                        if both:
                            try:
                                undo_swap(root, slots, logins)
                            except (ValueError, OSError, subprocess.TimeoutExpired) as error:
                                raise TradeStuck("The trade couldn't finish or be undone; Side A finishes it on its next run.") from error
                        raise
                    time.sleep(2 if both else 1)


def undo_swap(root, slots, logins):
    """Puts both logins back where they were and drops the journal, for a trade between two running
    logins that couldn't finish. Called under the refresh locks, so neither login was renewed
    meanwhile. If even this fails, the journal stays and the next bridge run finishes the trade."""
    read_secret.cache_clear()
    services = [slot_service(root, slot) for slot in slots]
    items = [read_secret(service) for service in services]
    # Once both logins have moved, nothing is shared: the journal stays so the next run records the
    # trade (homes and limits) the way finish_swap does.
    if same_login(root, items[0], logins[1]) and same_login(root, items[1], logins[0]):
        return
    for service, item, login in zip(services, items, logins):
        if item != login:
            write_secret(service, login)
    wake_sessions(root, slots)
    subprocess.run(["security", "delete-generic-password", "-a", keychain_user(), "-s", SWAP_JOURNAL],
                   capture_output=True, timeout=15, check=False)
    read_secret.cache_clear()


def finish_swap(root, locked=False):
    """Completes a trade from its journal. Always forward, never back, using the newest copy of each
    login (a session may have renewed one), so each login ends in exactly one item. Callers hold
    selection.lock and renew.lock; the refresh locks are taken here unless `locked`."""
    read_secret.cache_clear()  # a journal read before the locks may already be finished
    journal = read_secret(SWAP_JOURNAL)
    if not journal:
        return
    slots, moves, logins = journal["slots"], journal["moves"], journal["logins"]
    with contextlib.ExitStack() as stack:
        if not locked:
            stack.enter_context(swap_locks(root, slots))
        services = [slot_service(root, slot) for slot in slots]
        read_secret.cache_clear()
        items = [read_secret(service) for service in services]
        # Only the two journaled logins are in these slots, and slots[0] is written first. One a session renewed
        # matches neither by its token, and its owner may not be looked up yet. The other slot doesn't tell: a session
        # that kept the login the trade moved out can have saved it back. So the trade waits for that lookup, since
        # taking it for the wrong one loses a login. An expired one can't be looked up at all: it is taken for the
        # login the other slot doesn't hold, or else for its slot's original.
        matched = [next((n for n in (0, 1) if same_login(root, item, logins[n])), None) for item in items]
        def which(index, item):
            if matched[index] is not None or not (item or {}).get("claudeAiOauth"):
                return matched[index]
            if not expired(item) and not token_email(root, item):
                raise Unconfirmed("Can't confirm whose login this is yet; retrying later.")
            return 1 if matched[1 - index] == 0 else index
        firsts = [item for i, item in enumerate(items) if which(i, item) == 0]
        seconds = [item for i, item in enumerate(items) if which(i, item) == 1]
        newest = lambda copies: max(copies, key=lambda blob: blob["claudeAiOauth"].get("expiresAt") or 0)
        latest = [trade(newest([logins[0]] + firsts), None), trade(newest([logins[1]] + seconds), None)]
        if latest != logins:
            # One renewed since is in its slot alone, which the first write below replaces: stopped after it, it would be gone.
            write_secret(SWAP_JOURNAL, {**journal, "logins": latest})
        wanted = [trade(latest[1], items[0]), trade(latest[0], items[1])]
        for service, item, blob in zip(services, items, wanted):
            if item != blob:
                write_secret(service, blob)
        homes = read_json(homes_path(root), {}) or {}
        homes.update(moves)
        # The Mac login is found by its owner, so only moves into other profiles are recorded.
        atomic_json(homes_path(root), {k: v for k, v in homes.items() if v not in (k, "mac")})
        # A statusline that was mid-write keeps its old file time, so readings from before are dropped.
        swapped = read_json(swapped_path(root), {}) or {}
        atomic_json(swapped_path(root), {**swapped, **{slot: time.time() for slot in slots}})
        wake_sessions(root, slots)
        for slot in slots:
            (live_dir(root) / f"{slot}.json").unlink(missing_ok=True)
        if "undo" in journal:
            with contextlib.suppress(ValueError, OSError, subprocess.TimeoutExpired):
                watch_trade(root, slots, [wanted[1], wanted[0]], journal["undo"])
        deleted = subprocess.run(["security", "delete-generic-password", "-a", keychain_user(), "-s", SWAP_JOURNAL],
                                 capture_output=True, timeout=15, check=False)
        read_secret.cache_clear()
        if deleted.returncode != 0 and read_secret(SWAP_JOURNAL):
            raise ValueError("The trade finished but its journal could not be removed; retrying.")


def in_trade(root, config, args):
    """Whether a command needs a login that an unfinished trade holds. `active` only looks."""
    if args.command == "active":
        return False
    if not getattr(args, "account", None) or args.command == "swap":
        return True
    return trade_holds(root, account_by_id(config, args.account))


def trade_holds(root, account):
    if provider_of(account) != "claude":
        return False
    journal = read_secret(SWAP_JOURNAL) or {}
    return account["id"] in journal.get("moves", {}) or home_slot(root, account) in journal.get("slots", [])


def watch_path(root):
    return root / "runtime" / "trade-watch.json"


def watch_service(entry):
    # One item per trade keeps each write small enough for stdin, out of process lists.
    return f"{TRADE_WATCH} {entry['id']}"


def forget_trade(root, entry):
    with selection_lock(root, "watch.lock"):
        index = read_json(watch_path(root), {}) or {}
        atomic_json(watch_path(root), {"trades": [e for e in index.get("trades", []) if e["id"] != entry["id"]]})
        subprocess.run(["security", "delete-generic-password", "-a", keychain_user(), "-s", watch_service(entry)],
                       capture_output=True, timeout=15, check=False)
    read_secret.cache_clear()


def watch_trade(root, slots, logins, homes):
    with selection_lock(root, "watch.lock"):
        index = read_json(watch_path(root), {}) or {}
        old = [e for e in index.get("trades", []) if set(e["slots"]) & set(slots) or time.time() - e["at"] >= WATCH_SECONDS]
        for entry in old:
            subprocess.run(["security", "delete-generic-password", "-a", keychain_user(), "-s", watch_service(entry)],
                           capture_output=True, timeout=15, check=False)
        entry = {"id": os.urandom(6).hex(), "at": time.time(), "slots": slots, "homes": homes}
        write_secret(watch_service(entry), {"logins": [{"claudeAiOauth": login["claudeAiOauth"]} for login in logins]})
        atomic_json(watch_path(root), {"trades": [e for e in index.get("trades", []) if e not in old] + [entry]})


def heal_trades(root, config):
    """A session that kept the login a trade moved out of its slot can save that login back there,
    over the login the trade moved in: one account then sits in both slots and the other has none,
    so it asks for a sign-in. Within an hour of a trade, that is undone. The overwritten account goes
    back into the slot it came from and each account is home again where it was. Returns what was
    put right, in words."""
    healed = []
    for entry in (read_json(watch_path(root), {}) or {}).get("trades", []):
        if time.time() - entry["at"] >= WATCH_SECONDS:
            forget_trade(root, entry)
        elif line := heal_trade(root, config, entry):
            healed.append(line)
    return healed


def heal_trade(root, config, entry):
    read_secret.cache_clear()
    saved = (read_secret(watch_service(entry)) or {}).get("logins")
    if not saved:
        return forget_trade(root, entry)
    slots = entry["slots"]
    services = [slot_service(root, slot) for slot in slots]
    items = [read_secret(service) for service in services]
    owners = [token_email(root, item) for item in items]
    before = [token_email(root, login) for login in saved]
    refresh = lambda blob: ((blob or {}).get("claudeAiOauth") or {}).get("refreshToken")
    expiry = lambda blob: ((blob or {}).get("claudeAiOauth") or {}).get("expiresAt") or 0
    if not all(before) or not all(owners):
        return None
    if owners == [before[1], before[0]]:
        # As traded. The copies follow renewals, so a login put back is its newest one.
        if any(expiry(item) > expiry(copy) for item, copy in zip((items[1], items[0]), saved)):
            with selection_lock(root, "watch.lock"):
                write_secret(watch_service(entry), {"logins": [{"claudeAiOauth": max(copy, item, key=expiry)["claudeAiOauth"]}
                                                               for copy, item in zip(saved, (items[1], items[0]))]})
        return None
    if owners[0] != owners[1] or owners[0] not in before:
        return None
    stayed = before.index(owners[0])
    lost = 1 - stayed
    # Only the copy the trade left in the lost slot is replaced, and only by a newer one in the other:
    # if the lost slot's copy was renewed since, it may be the one live login, so nothing is touched.
    if refresh(items[lost]) != refresh(saved[stayed]) or expiry(items[stayed]) <= expiry(items[lost]):
        return None
    processes = slot_processes(root, config)
    # Sessions started on that slot since run on the other login now, and a sign-in may be writing it.
    if processes is None or slots[lost] in set(processes.values()) or any(signing_in(root, slot) for slot in slots):
        return None
    with selection_lock(root), selection_lock(root, "renew.lock"), swap_locks(root, slots):
        read_secret.cache_clear()
        if [read_secret(service) for service in services] != items:
            return None
        write_secret(services[lost], trade(saved[lost], items[lost]))
        known = {account["id"] for account in config.get("accounts", [])}
        homes = read_json(homes_path(root), {}) or {}
        homes.update({k: v for k, v in entry["homes"].items() if k in known})
        atomic_json(homes_path(root), {k: v for k, v in homes.items() if v not in (k, "mac")})
        swapped = read_json(swapped_path(root), {}) or {}
        atomic_json(swapped_path(root), {**swapped, **{slot: time.time() for slot in slots}})
        wake_sessions(root, slots)
        for slot in slots:
            (live_dir(root) / f"{slot}.json").unlink(missing_ok=True)
    forget_trade(root, entry)
    name = lambda email: (account_for_email(config, email) or {}).get("name") or email
    return (f"A session saved {name(owners[0])}'s login over {name(before[lost])}'s after a trade; "
            f"the trade was undone and {name(before[lost])}'s login put back.")


BACKUP = "Side A login backup"


def backup_service(account):
    return f"{BACKUP} {account['id']}"


def rehome(root, config):
    """Points every Claude account at the slot that actually holds its login, from what the slots
    hold now rather than from homes.json. A `/login` typed in a session, or a session saving an old
    login back, changes a slot behind Side A's back; trusting the record then leaves accounts
    pointing at each other's logins (or two at one slot), and sign-ins refuse those slots.

    An account whose login is gone gets a free slot, and its newest login is put back there from
    its backup when no slot holds that login: overwriting a slot keeps no other copy, and the backup
    is a dormant copy that is never refreshed. Returns what was put right, in words."""
    # Signed out (not ready) accounts are left alone: putting their backup back would sign them in again.
    accounts = [a for a in config.get("accounts", []) if provider_of(a) == "claude" and a.get("email") and a.get("ready")]
    email = lambda account: account["email"].casefold()
    oauth = lambda blob: (blob or {}).get("claudeAiOauth") or {}
    with selection_lock(root), selection_lock(root, "renew.lock"):
        read_secret.cache_clear()
        if read_secret(SWAP_JOURNAL):
            return []
        homes = read_json(homes_path(root), {}) or {}
        current = {}
        for account in accounts:
            with contextlib.suppress(ValueError):
                current[account["id"]] = home_slot(root, account)
        slots = {"mac", *(a["id"] for a in accounts), *homes.values(), *current.values()}
        if any(signing_in(root, slot) for slot in slots):
            return []
        items = {slot: read_secret(slot_service(root, slot)) for slot in slots}
        owners = {slot: (token_email(root, blob) or None) if oauth(blob) else "" for slot, blob in items.items()}
        final, taken = {}, set()
        def claim(account, slot):
            final[account["id"]] = slot
            taken.add(slot)
        mac = owners["mac"]
        for account in accounts:
            if mac and email(account) == mac:
                claim(account, "mac")
        taken.add("mac")
        for account in accounts:
            slot = current.get(account["id"])
            if account["id"] not in final and slot not in taken and owners.get(slot) == email(account):
                claim(account, slot)
        for account in accounts:
            if account["id"] not in final:
                found = [slot for slot in slots if slot not in taken and owners[slot] == email(account)]
                if found:
                    claim(account, max(found, key=lambda slot: oauth(items[slot]).get("expiresAt") or 0))
        for account in accounts:
            slot = current.get(account["id"])
            if account["id"] not in final and slot and slot not in taken and owners.get(slot) is None:
                claim(account, slot)
        # A login no lookup can name yet (renewed while Side A was closed, then expired) may be the one an account
        # seems to have lost: its backup is spent then, so one no newer than that login is not put back until it says whose
        # it is. The account gets its free slot all the same, so it can be signed in to.
        unnamed = max((oauth(items[slot]).get("expiresAt") or 0 for slot in slots if owners[slot] is None and slot not in final.values()), default=0)
        restored, waiting = [], []
        # A trade's saved copies may still go back into a slot (heal_trades), so they count as held too.
        watched = [read_secret(watch_service(entry)) for entry in (read_json(watch_path(root), {}) or {}).get("trades", [])]
        live = {oauth(blob).get("refreshToken") for blob in [*items.values(), *(login for entry in watched for login in (entry or {}).get("logins", []))]} - {None}
        for account in accounts:
            if account["id"] in final:
                continue
            slot = current.get(account["id"])
            if slot in taken or owners.get(slot) != "":
                slot = account["id"] if account["id"] not in taken and owners.get(account["id"], "") == "" else str(uuid.uuid4())
            claim(account, slot)
            prepare_profile(root, slot)
            backup = read_secret(backup_service(account))
            if unnamed > (oauth(backup).get("expiresAt") or 0):
                waiting.append(account)
            elif oauth(backup).get("refreshToken") and oauth(backup)["refreshToken"] not in live:
                with contextlib.suppress(ValueError, OSError, subprocess.TimeoutExpired):
                    write_secret(slot_service(root, slot), backup)
                    restored.append(account)
        for account in accounts:
            blob = items.get(final[account["id"]])
            if owners.get(final[account["id"]]) == email(account) and oauth(blob).get("refreshToken"):
                saved = read_secret(backup_service(account))
                if oauth(saved).get("refreshToken") != oauth(blob)["refreshToken"] and \
                        (oauth(blob).get("expiresAt") or 0) >= (oauth(saved).get("expiresAt") or 0):
                    with contextlib.suppress(ValueError, OSError, subprocess.TimeoutExpired):
                        write_secret(backup_service(account), {"claudeAiOauth": oauth(blob)})
        others = {k: v for k, v in homes.items() if k not in final and v not in taken}
        # A spare copy of a login another item holds is spent the day it refreshes: the server then
        # rejects the other copy's refresh token. One that no running session reads goes.
        refresh = lambda slot: oauth(items.get(slot)).get("refreshToken")
        held = {refresh(slot) for slot in final.values()} - {None}
        spare = [slot for slot in slots if slot not in taken and slot not in others.values() and refresh(slot) in held]
        processes = slot_processes(root, config) if spare else {}
        if processes is not None:
            for slot in set(spare) - set(processes.values()):
                subprocess.run(["security", "delete-generic-password", "-a", keychain_user(), "-s", slot_service(root, slot)],
                               capture_output=True, timeout=15, check=False)
        wanted = {**others, **{account_id: slot for account_id, slot in final.items() if slot not in (account_id, "mac")}}
        moved = [a for a in accounts if a["id"] in current and current[a["id"]] != final[a["id"]]]
        if wanted == homes and not restored:
            return []
        atomic_json(homes_path(root), wanted)
        changed = {current[a["id"]] for a in moved} | {final[a["id"]] for a in moved}
        swapped = read_json(swapped_path(root), {}) or {}
        atomic_json(swapped_path(root), {**swapped, **{slot: time.time() for slot in changed}})
        wake_sessions(root, changed)
        for slot in changed:
            (live_dir(root) / f"{slot}.json").unlink(missing_ok=True)
        read_secret.cache_clear()
    found = lambda a: owners.get(final[a["id"]]) == email(a)
    return ([f"{a['name']} found its login in another slot." for a in moved if a not in restored and found(a)]
            + [f"{a['name']}'s login was overwritten; sign in to it again." for a in moved if a not in restored and a not in waiting and not found(a)]
            + [f"{a['name']}'s login was overwritten; Side A put back its last one." for a in restored])


def forget_backup(account):
    subprocess.run(["security", "delete-generic-password", "-a", keychain_user(), "-s", backup_service(account)],
                   capture_output=True, timeout=15, check=False)
    read_secret.cache_clear()


environment_failures = {}


def process_environment(pid):
    """A process's argv[0] and environment, exactly as the kernel holds them (what ps -E prints,
    without the ambiguity of argv text that looks like an environment variable). None when the kernel
    refuses: EINVAL for a zombie or a process that's exiting, and for another user's process."""
    if not hostos.DARWIN:
        return None
    try:
        found = procargs(hostos.process_arguments(pid))
    except OSError as error:
        environment_failures[pid] = error.strerror
        return None
    if found is None:
        environment_failures[pid] = "cut short"
    return found


def procargs(raw):
    found = hostos.split_arguments(raw)
    if found is None:
        return None
    path, argv, rest = found
    env = dict(entry.decode(errors="replace").split("=", 1) for entry in rest.split(b"\0") if b"=" in entry)
    return (argv[0] if argv else path).decode(errors="replace"), env


def busy_slots(root, config):
    """The slots running claude processes read their login from, from each process's environment
    (Claude Code's own rule: CLAUDE_SECURESTORAGE_CONFIG_DIR, else CLAUDE_CONFIG_DIR, empty is the
    Mac login). None when processes can't be listed, so nothing is traded blind."""
    processes = slot_processes(root, config)
    return None if processes is None else set(processes.values())


listing_problem = ""
pool_processes = {}
# Each listed process's PWD, for one whose own record doesn't say where it runs yet.
process_folders = {}
PS_LIMITS = (10, 40)
# Waits before reading an unreadable process again: most are exiting or between fork and exec.
ENVIRONMENT_RETRIES = (0.2, 1.0)


def listed_processes():
    global listing_problem  # noqa: PLW0603 -- the listing problem is one process-wide note, set by whichever listing fails
    for limit in PS_LIMITS:
        try:
            listing = subprocess.run(["ps", "-o", "pid=,comm=", "-U", keychain_user()], capture_output=True, text=True, timeout=limit, check=False)
        except subprocess.TimeoutExpired:
            listing_problem = f"ps took over {limit}s"
            continue
        except OSError as error:
            listing_problem = f"ps failed: {error.strerror or 'unknown'}"
            continue
        if listing.returncode == 0:
            return listing.stdout
        listing_problem = f"ps exit {listing.returncode}"
    return None


def process_state(pid):
    """What `ps` calls a process: "" when gone. Z is a zombie, and E in the flags means it's exiting."""
    try:
        os.kill(pid, 0)
    except OSError:
        return ""
    try:
        found = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True, timeout=10, check=False)
    except (OSError, subprocess.TimeoutExpired):
        return "unknown"
    return found.stdout.strip() if found.returncode == 0 else ""


def finished(state):
    return not state or state.startswith("Z") or "E" in state


def slot_processes(root, config):
    """Each running claude process's pid with the slot it reads its login from; None when unknown,
    with the reason in listing_problem. One process that stays unreadable could be reading either side
    of a trade, so it holds up every trade: a process that has finished can't read anything."""
    global listing_problem  # noqa: PLW0603 -- the listing problem is one process-wide note, set by whichever listing fails
    listing_problem = ""
    pool_processes.clear()
    process_folders.clear()
    output = listed_processes()
    if output is None:
        return None
    # Every profile on disk, not only listed accounts: a removed account's profile may hold a moved login.
    profiles = [p.name for p in (root / "profiles").glob("*") if p.is_dir()]
    services = {profile_service(root, slot): slot for slot in profiles + [a["id"] for a in config.get("accounts", [])]
                if is_uuid(slot)}
    services[GLOBAL_SERVICE] = "mac"
    busy = {}
    for line in output.splitlines():
        pid, _, command = line.strip().partition(" ")
        program = Path(command.strip())
        if not pid.isdigit() or (program.name != "claude" and program.parent.name != "versions"):
            continue
        pid = int(pid)
        found = process_environment(pid)
        for wait in ENVIRONMENT_RETRIES:
            if found is not None or finished(process_state(pid)):
                break
            time.sleep(wait)
            found = process_environment(pid)
        if found is None:
            state = process_state(pid)
            if finished(state):
                continue
            listing_problem = f"process {pid} ({state}) unreadable: {environment_failures.get(pid, 'unknown')}"
            return None
        env = found[1]
        process_folders[pid] = env.get("PWD") or ""
        # A pool session reaches Anthropic through Side A and reads no login.
        if env.get("SIDE_A_POOL") == "1":
            pool_processes[pid] = "pool"
            continue
        store = env.get("CLAUDE_SECURESTORAGE_CONFIG_DIR")
        if store is None:
            store = env.get("CLAUDE_CONFIG_DIR") or ""
        service = GLOBAL_SERVICE if not store else \
            f"{GLOBAL_SERVICE}-{hashlib.sha256(unicodedata.normalize('NFC', store).encode()).hexdigest()[:8]}"
        if service in services:
            busy[int(pid)] = services[service]
    return busy


# What Claude Code's rate_limit reply calls each limit ("You've hit your session limit · resets 1pm"),
# checked in this order: a monthly spend cap reply names the plan limit after it.
LIMIT_PHRASES = (("model:fable", "fable limit"), ("seven_day", "weekly limit"), ("five_hour", "session limit"),
                 ("five_hour", "5-hour limit"))
STALL_ERRORS = ("rate_limit", "server_error", "stored_login_refused")


# `resets`: when the limit in `limit` lifts, as its reply says; None when it doesn't.
ClaudeTail = namedtuple("ClaudeTail", "path mtime model model_at limit stall resets", defaults=(None,))


def active_tail(path, stamp, reach=8 << 20):
    from island_hook import lines_backward
    from sessions import parse

    reply, model, model_at = None, None, None
    distance = -1
    for line in lines_backward(path, reach, end=stamp.st_size, chunk=128 << 10):
        distance += len(line) + 1
        if b'"assistant"' not in line:
            continue
        entry = parse(line)
        if entry is None or entry.get("type") != "assistant" or entry.get("isSidechain"):
            continue
        if reply is None and distance <= 128 << 10:
            reply = entry
        message = entry.get("message")
        candidate = message.get("model") if isinstance(message, dict) else None
        if isinstance(candidate, str) and candidate and not candidate.startswith("<"):
            model = candidate
            with contextlib.suppress(ValueError, AttributeError, TypeError):
                model_at = epoch(entry.get("timestamp"))
            break
    limit, stall, resets = None, None, None
    code = (reply.get("error") or reply.get("apiError")) if reply else None
    if reply and (reply.get("isApiErrorMessage") or code == "stored_login_refused") and code in STALL_ERRORS and reply.get("timestamp"):
        with contextlib.suppress(ValueError, AttributeError, TypeError):
            at = epoch(reply["timestamp"])
            window = named_limit(reply) if code == "rate_limit" else None
            if window:
                limit = {"limit": window, "at": at}
                resets = named_reset(reply_text(reply), at)
            else:
                stall = {"error": code, "at": at}
    return ClaudeTail(path, stamp.st_mtime, model, model_at, limit, stall, resets)


def slot_folders(processes):
    """The folders each slot's sessions run in, for the projects that keep an account."""
    import sessions

    found = {}
    for pid, slot in (processes or {}).items():
        record = next((data for folder in hostos.claude_dirs() if (data := sessions.saved(folder / "sessions" / f"{pid}.json")[0])), {})
        folder = record.get("cwd") or process_folders.get(pid)
        if isinstance(folder, str) and folder:
            found.setdefault(slot, set()).add(folder)
    return {slot: sorted(folders) for slot, folders in found.items()}


def active_sessions(processes):
    import sessions

    readings, found = {}, {}
    folders = hostos.claude_dirs()
    for pid in processes or {}:
        record = next((data for folder in folders if (data := sessions.saved(folder / "sessions" / f"{pid}.json")[0])), {})
        session = record.get("sessionId")
        if not is_uuid(session):
            continue
        if session not in readings:
            path = sessions.claude_transcript(session)
            readings[session] = None
            if path is not None:
                with contextlib.suppress(OSError, ValueError, AttributeError, TypeError):
                    readings[session] = active_tail(path, path.stat())
        if readings[session] is not None:
            found[pid] = session, readings[session]
    return found


def reply_text(entry):
    content = (entry.get("message") or {}).get("content")
    return content if isinstance(content, str) else " ".join(part.get("text", "") for part in content or [] if isinstance(part, dict))


def named_limit(entry):
    """The limit a rate_limit reply names, or None: another service's 429 (Side A's pool, with every account out) names none."""
    text = reply_text(entry).casefold()
    return next((window for window, phrase in LIMIT_PHRASES if phrase in text), None)


MONTHS = ("jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec")
RESET_TEXT = re.compile(r"\bresets (?:([a-z]{3})[a-z]* (\d{1,2}),? at )?(\d{1,2})(?::(\d{2}))? ?([ap])m\b(?: \(([^)]*)\))?", re.IGNORECASE)


def named_reset(text, at):
    """When a limit reply sent at `at` says its limit resets ("resets Dec 29 at 11pm (America/Los_Angeles)", or only
    "resets 1pm" within a day), or None. Without a zone it is this computer's time."""
    found = RESET_TEXT.search(text)
    if not found:
        return None
    month, day, hour, minute, half, name = found.groups()
    zone = None
    try:
        if name:
            from zoneinfo import ZoneInfo
            zone = ZoneInfo(name)
        sent = datetime.datetime.fromtimestamp(at, zone)
        reset = sent.replace(hour=int(hour) % 12 + (12 if half.lower() == "p" else 0), minute=int(minute or 0), second=0, microsecond=0)
        if month:
            reset = reset.replace(month=MONTHS.index(month.lower()) + 1, day=int(day))
            if reset.timestamp() < at - 86400:
                reset = reset.replace(year=reset.year + 1)
        elif reset.timestamp() <= at:
            reset += datetime.timedelta(days=1)
        return reset.timestamp()
    # ZoneInfoNotFoundError is a KeyError.
    except (ImportError, KeyError, ValueError, OverflowError, OSError):
        return None


def session_limit(session_id):
    from sessions import claude_transcript

    path = claude_transcript(session_id)
    return active_tail(path, path.stat(), 128 << 10).limit if path else None


def stalled_sessions(processes, activity=None):
    activity = active_sessions(processes) if activity is None else activity
    return {session: tail.stall for pid, (session, tail) in activity.items() if pid in (processes or {}) and tail.stall}


def slot_models(processes, activity=None):
    activity = active_sessions(processes) if activity is None else activity
    found = {}
    for pid, slot in (processes or {}).items():
        reading = activity.get(pid)
        found.setdefault(slot, []).append(reading[1].model if reading else None)
    return found


def slot_quiet(processes, activity=None):
    activity = active_sessions(processes) if activity is None else activity
    quiet, now = {}, time.time()
    for pid, slot in (processes or {}).items():
        reading = activity.get(pid)
        if reading:
            quiet[slot] = min(quiet.get(slot, float("inf")), max(now - reading[1].mtime, 0))
    return quiet


# After a slot's login changes, replies in flight and Claude Code's 30 s login cache still speak for the previous one.
LOGIN_SETTLES = 120
# A reply gives its reset to the minute.
RESET_SLACK = 120


def slot_owners_path(root):
    return root / "runtime" / "slot-owners.json"


def note_slot_owners(root, slots):
    """Stamps a slot whose login changed without a trade (a `/login` typed in a session) as a trade stamps its own, so
    what its sessions said before isn't taken for the new account's. `signedIn` is that stamp."""
    path = slot_owners_path(root)

    def news():
        """Each slot whose owner or stamp isn't as noted. An owner that can't be looked up right now says nothing."""
        known, swapped = read_json(path, {}) or {}, read_json(swapped_path(root), {}) or {}
        owners = {slot: token_email(root, read_secret(slot_service(root, slot))) for slot in {"mac", *slots}}
        return known, swapped, {slot: email for slot, email in owners.items() if email
                                and [(known.get(slot) or {}).get(key) for key in ("email", "swapped")] != [email, swapped.get(slot)]}

    if not news()[2]:
        return
    # A trade writes its logins and then its stamp under this lock, so in here the two agree.
    with selection_lock(root):
        read_secret.cache_clear()
        known, swapped, changed = news()
        noted, stamped = dict(known), {}
        for slot, email in changed.items():
            before = known.get(slot) or {}
            noted[slot] = {**before, "email": email, "swapped": swapped.get(slot)}
            # A stamp since the last look is a trade's, which explains the new owner.
            if before.get("email") not in (None, email) and before.get("swapped") == swapped.get(slot):
                stamped[slot] = time.time()
                noted[slot].update(swapped=stamped[slot], signedIn=stamped[slot])
        if stamped:
            atomic_json(swapped_path(root), {**swapped, **stamped})
            wake_sessions(root, stamped)
        if noted != known:
            atomic_json(path, noted)


def known_resets(root, config):
    """When each Claude account's limits reset, by the app's last readings."""
    usage = (read_json(root / "runtime" / "usage-cache.json", {}) or {}).get("usage") or {}
    return {account["id"]: {window["id"]: window["resetsAt"] for window in (usage.get(account["id"]) or {}).get("windows") or []
                            if window.get("resetsAt")}
            for account in config.get("accounts", []) if provider_of(account) == "claude"}


def whose_limit(tail, account, changed, resets):
    """Whether a session's limit error is about its slot's login ("own"), the one the slot held before ("previous"), or
    can't be told ("unsure"). The reset it names tells accounts apart however late the reply came: a session left idle
    can wake on the login it had read long before. "own" needs that proof; the app reads the account before it believes
    an unsure one."""
    at = tail.limit["at"]
    if at <= changed:
        return "previous"
    named = set() if tail.resets is None else {
        other for other, windows in resets.items() if abs(windows.get(tail.limit["limit"], 0) - tail.resets) <= RESET_SLACK}
    if named == {account}:
        return "own"
    if named and account not in named:
        return "previous"
    return "previous" if at <= changed + LOGIN_SETTLES else "unsure"


def limit_errors(root, config, processes, activity=None):
    return session_limits(root, config, processes, activity)[0]


def session_limits(root, config, processes, activity=None):
    """The newest named limit per account, `unsure` when it may be the previous login's; and, per account, the sessions that stopped on the limit of the login their
    slot held before, which that account may send on: by when they stopped, and since when they can use it. A trade
    sends on the sessions it moved by itself, so of those only a stop that came after it is listed."""
    swapped = read_json(swapped_path(root), {}) or {}
    noted = read_json(slot_owners_path(root), {}) or {}
    resets = known_resets(root, config)
    activity = active_sessions(processes) if activity is None else activity
    owners, found, carried = {}, {}, {}
    for pid, slot in (processes or {}).items():
        if pid not in activity:
            continue
        session, tail = activity[pid]
        hit = tail.limit
        if not hit:
            continue
        if slot not in owners:
            owners[slot] = (slot_owner(root, config, slot) or {}).get("id")
        account = owners[slot]
        if not account:
            continue
        changed = swapped.get(slot, 0)
        whose = whose_limit(tail, account, changed, resets)
        if whose == "previous":
            if hit["at"] > changed or (noted.get(slot) or {}).get("signedIn") == changed:
                carried.setdefault(account, {})[session] = {"at": hit["at"], "since": max(changed, hit["at"])}
            continue
        hit = {**hit, "unsure": True} if whose == "unsure" else hit
        best = found.get(account)
        # A proven one says more than a newer one that isn't.
        if best is None or ("unsure" not in hit, hit["at"]) > ("unsure" not in best, best["at"]):
            found[account] = hit
        found[account] = {**found[account], "sessions": (best or {}).get("sessions", []) + [session]}
    return found, carried


def wake_left_behind(root, processes, carried):
    """Once more for sessions that stopped on their slot's previous login well after it changed: they still hold it.
    Once per stop, in words when it did something."""
    slots = set((processes or {}).values())
    swapped = read_json(swapped_path(root), {}) or {}
    settled = max((swapped.get(slot, 0) for slot in slots), default=0) + LOGIN_SETTLES
    late = max((stop["at"] for stops in carried.values() for stop in stops.values()), default=0)
    if late > settled and wake_sessions(root, slots, before=late):
        return ["Sessions stopped on the account they were moved off; Side A had them read their login again."]
    return []


def is_uuid(value):
    try:
        uuid.UUID(value)
        return True
    except (ValueError, TypeError):
        return False


def sign_in_slot(root, config, account):
    """The slot a sign-in writes: the account's own. Another account's login there blocks it while
    that is the other account's only good copy. A stray second copy (from a `/login` typed in a
    session, or a session that saved an old login over a trade) is signed in over, once the other
    account's home holds its own login, at least as new."""
    read_secret.cache_clear()
    slot = home_slot(root, account)
    blob = read_secret(slot_service(root, slot))
    held = token_email(root, blob)
    owner = account_for_email(config, held) if held and held != account.get("email", "").casefold() else None
    if owner:
        home = home_slot(root, owner)
        kept = read_secret(slot_service(root, home)) if home != slot else None
        expiry = lambda login: ((login or {}).get("claudeAiOauth") or {}).get("expiresAt") or 0
        if home == slot or token_email(root, kept) != held or expiry(kept) < expiry(blob):
            raise ValueError(f"{account['name']}'s slot holds {owner['name']}'s login; sign in again after Side A frees it.")
    return slot


def signing_in_path(root, slot):
    return root / "runtime" / f"signing-in-{slot}"


def signing_in(root, slot):
    try:
        os.kill(int(signing_in_path(root, slot).read_text()), 0)
        return True
    except (OSError, ValueError):
        return False


def busy_logins(root, config, processes):
    if processes is None:
        return None
    return [{"slot": slot, "account": (slot_owner(root, config, slot) or {}).get("id")} for slot in sorted(set(processes.values()))]


def verify_idle_owner(root, account, blob):
    """An expired login can't be looked up until it is renewed; until then the CLI's own
    record of who signed in must name this account."""
    if not token_email(root, blob) and (not account.get("email") or
            auth_status(root, account).get("email", "").casefold() != account["email"].casefold()):
        raise SignInAgain(f"Sign in to {account['name']} again.")


# security -i reads commands in chunks; Claude Code writes through stdin up to this length, argv beyond.
STDIN_LIMIT = 4032


def write_secret(service, blob):
    """Replaces a stored login exactly as Claude Code writes it: hex through stdin when it fits,
    so the token stays out of process lists, else as an argument like Claude Code does."""
    hexed = json.dumps(blob, separators=(",", ":")).encode().hex()
    command = f'add-generic-password -U -a "{keychain_user()}" -s "{service}" -X "{hexed}" '
    for _ in range(3):
        # A timeout's own text carries the arguments, which here can hold the token: it stops here.
        with contextlib.suppress(subprocess.TimeoutExpired, KeychainBusy):
            if len(command) <= STDIN_LIMIT:
                result = subprocess.run(["security", "-i"], input=command + "\n", capture_output=True, text=True, timeout=15, check=False)
            else:
                result = subprocess.run(["security", "add-generic-password", "-U", "-a", keychain_user(), "-s", service, "-X", hexed],
                                        capture_output=True, text=True, timeout=15, check=False)
            read_secret.cache_clear()
            if result.returncode == 0 and "error" not in result.stderr.lower() and read_secret(service) == blob:
                return
        time.sleep(0.5)
    raise KeychainBusy("The login could not be saved to the Keychain; retrying later.")


def renew(root, config, account, due=expired):
    """Renews an expired login exactly as Claude Code does, so its limits stay readable around the
    clock at no cost. Under Claude Code's refresh lock, and re-read inside it: if a session renewed
    the login first, that one is used, so a refresh token is never spent twice. `due` says which
    logins need it; the pool also renews one Anthropic just refused."""
    service = home_service(root, account)
    if not due(read_secret(service)):
        return
    verify_idle_owner(root, account, owned_login(root, account, idle_ok=True))
    # One Side A renewal or trade at a time; a trade in between moves the login, so re-resolve.
    with selection_lock(root, "renew.lock"):
        read_secret.cache_clear()
        if home_service(root, account) != service:
            return
        folder = selector_for(root, account) or str(Path.home() / ".claude")
        with claude_refresh_lock(folder):
            _renew(root, account, service, due, config)


def autopilot_note(root, line):
    """One line in autopilot.log, in the app's format. Never carries token material."""
    with contextlib.suppress(OSError):
        descriptor = os.open(root / "runtime" / "autopilot.log", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        with os.fdopen(descriptor, "a") as stream:
            stream.write(f"{time.strftime('%Y-%m-%dT%H:%M:%S', time.gmtime())} {line}\n")


@contextlib.contextmanager
def termination_held():
    """Keeps SIGTERM (the app's watchdog) from ending this process inside the block. A refresh token
    is spent when the endpoint answers, so dying before the answer is saved loses the login."""
    if threading.current_thread() is not threading.main_thread():
        yield
        return
    pending = []
    previous = signal.signal(signal.SIGTERM, lambda *_: pending.append(True))
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, previous)
        if pending:
            sys.exit(143)


class RenewalRefused(ValueError):
    """The token endpoint turned a refresh down: its HTTP status and OAuth error code only."""

    def __init__(self, status, code, on_hold):
        super().__init__(f"Renewing the login was refused (HTTP {status}, {code}); retrying later.")
        self.status, self.code = status, code
        # Claude Code's rule: only invalid_grant on 400 or 401 means the token is dead. A 403, or any
        # other code, can be a block or an outage that passes.
        self.ended = status in (400, 401) and code == "invalid_grant" and not on_hold


def refusal(error):
    """What a 4xx from the token endpoint said. The body is parsed for its code and nothing else is kept."""
    try:
        data = json.loads(error.read() or b"{}")
    except (ValueError, OSError, AttributeError):
        data = {}
    found = data.get("error") if isinstance(data, dict) else None
    code = found.get("type") if isinstance(found, dict) else found
    code = code if isinstance(code, str) and re.fullmatch(r"[a-z0-9_]{1,40}", code) else "none"
    return RenewalRefused(error.code, code, isinstance(data, dict) and bool(data.get("error_uri")))


def expiry_of(blob):
    return ((blob or {}).get("claudeAiOauth") or {}).get("expiresAt") or 0


def refresh_of(blob):
    return ((blob or {}).get("claudeAiOauth") or {}).get("refreshToken") or ""


def slot_label(slot):
    return slot if slot == "mac" else slot[:8]


def login_generations(root, config, account, service):
    """Every other copy of this account's login Side A may spend, newest first: other slots no running
    session reads, its backup, and a recent trade's saved copies. Each is (source, slot, blob), slot
    None for a dormant copy. A slot whose owner can't be confirmed is never spent."""
    processes = slot_processes(root, config)
    running = None if processes is None else set(processes.values())
    email = account.get("email", "").casefold()
    homes = read_json(homes_path(root), {}) or {}
    profiles = [p.name for p in (root / "profiles").glob("*") if p.is_dir() and is_uuid(p.name)]
    slots = {"mac", *profiles, *[slot for slot in homes.values() if is_uuid(slot)]}
    held = {slot: read_secret(slot_service(root, slot)) for slot in slots if slot_service(root, slot) != service}
    found = []
    for slot, blob in held.items():
        if refresh_of(blob) and token_email(root, blob) == email and running is not None and slot not in running:
            found.append((f"slot {slot_label(slot)}", slot, blob))
    # Spending a dormant copy of a token some slot still reads would end that slot's copy.
    live = {refresh_of(blob) for blob in held.values()} - {""}
    backup = read_secret(backup_service(account))
    if refresh_of(backup) and refresh_of(backup) not in live and token_email(root, backup) in ("", email):
        found.append(("backup", None, backup))
    # A trade's copies hold both accounts' logins, so one with no readable owner may be the other account's.
    dormant = []
    for entry in (read_json(watch_path(root), {}) or {}).get("trades", []):
        dormant += [("trade copy", login) for login in (read_secret(watch_service(entry)) or {}).get("logins", [])]
    for source, blob in dormant:
        if refresh_of(blob) and refresh_of(blob) not in live and token_email(root, blob) == email:
            found.append((source, None, blob))
    return sorted(found, key=lambda item: expiry_of(item[2]), reverse=True)


def session_running(root, config, slot):
    processes = slot_processes(root, config)
    return "unknown" if processes is None else "yes" if slot in processes.values() else "no"


def _renew(root, account, service, due=expired, config=None):
    # Fresh from the Keychain, not this run's cache: a session may have renewed it meanwhile.
    read_secret.cache_clear()
    blob = read_secret(service)
    if not due(blob):
        return
    config = config or {"accounts": [account]}
    slot = home_slot(root, account)
    note = lambda text: autopilot_note(root, f"{account['name']}: renewal {text} slot={slot_label(slot)}")
    # A save that failed last time left the only live copy in the backup: an older token is not sent.
    saved = read_secret(backup_service(account))
    if not (blob or {}).get("claudeAiOauth") and not (saved or {}).get("rescued"):
        # It was there before the locks: it left with a session that moved to another computer, and what copies of it
        # are left here are spent or live there.
        raise SignInAgain(f"Sign in to {account['name']} again.")
    spend = saved if (saved or {}).get("rescued") and expiry_of(saved) > expiry_of(blob) else blob
    with termination_held():
        refused = "status=none error=no_refresh_token"
        if refresh_of(spend):
            try:
                save_renewal(account, service, blob, spend, request_renewal(spend, note), note)
                note(f"ok status=200 {generation_age(spend)}")
                return
            except RenewalRefused as error:
                refused = f"status={error.status} error={error.code}"
                if not error.ended:
                    note(f"refused {refused} {generation_age(spend)} session-running={session_running(root, config, slot)}")
                    raise
        retry_generation(root, config, account, service, slot, due, blob, spend, refused, note)


def generation_age(login):
    return f"expired={int((time.time() - expiry_of(login) / 1000) // 60)}m"


def retry_generation(root, config, account, service, slot, due, blob, spent, refused, note):
    """The endpoint says `spent` is dead. Before the login counts as ended: a session may have renewed
    the slot meanwhile, and another copy Side A holds may be newer. An older copy is never sent, since
    a server that spots a reused token may end the whole login. One retry."""
    ended = f"Sign in to {account['name']} again; its login ended."
    read_secret.cache_clear()
    current = read_secret(service)
    changed = refresh_of(current) and refresh_of(current) != refresh_of(spent)
    if changed and not due(current):
        note(f"recovered by=session after {refused}")
        return
    others = login_generations(root, config, account, service)
    if changed:
        others.insert(0, ("slot again", None, current))
    newer = [other for other in others if expiry_of(other[2]) > expiry_of(spent) and refresh_of(other[2]) != refresh_of(spent)]
    facts = (f"{refused} {generation_age(spent)} session-running={session_running(root, config, slot)} "
             f"other-generations={len(others)} newer={len(newer)}")
    if not newer:
        note(f"ended {facts}")
        raise SignInAgain(ended)
    source, other_slot, login = max(newer, key=lambda other: expiry_of(other[2]))
    folder = (slot_selector(root, other_slot) or str(Path.home() / ".claude")) if other_slot else None
    with claude_refresh_lock(folder) if folder else contextlib.nullcontext():
        if other_slot:
            # Read before the lock: a session may have started on this slot, or spent this token, since.
            read_secret.cache_clear()
            if refresh_of(read_secret(slot_service(root, other_slot))) != refresh_of(login) or session_running(root, config, other_slot) != "no":
                note(f"retry-skipped from={source} copy-changed {facts}")
                raise RenewalRefused(0, "copy_changed", False)
        try:
            data = request_renewal(login, note)
        except RenewalRefused as error:
            note(f"retry-failed from={source} status={error.status} error={error.code} {facts}")
            if error.ended:
                raise SignInAgain(ended) from None
            raise
        note(f"recovered by={source} {facts}")
        save_renewal(account, service, blob, login, data, note)
        # The copy it came from was spent with this; only a slot no account calls home is cleared.
        if other_slot and other_slot not in (read_json(homes_path(root), {}) or {}).values():
            subprocess.run(["security", "delete-generic-password", "-a", keychain_user(), "-s", slot_service(root, other_slot)],
                           capture_output=True, timeout=15, check=False)
            read_secret.cache_clear()


def request_renewal(login, note):
    oauth = login["claudeAiOauth"]
    body = {"grant_type": "refresh_token", "refresh_token": oauth["refreshToken"], "client_id": CLIENT_ID}
    if oauth.get("scopes"):
        body["scope"] = " ".join(oauth["scopes"])
    try:
        data = post_json(TOKEN_URL, body)
    except urllib.error.HTTPError as error:
        if error.code in (400, 401, 403):
            raise refusal(error) from None
        note(f"failed status={error.code} error=none {generation_age(login)}")
        raise ValueError(f"Renewing the login failed (HTTP {error.code}); retrying later.") from None
    except OSError as error:
        # The token may have rotated with its answer lost; a later invalid_grant reads against this line.
        note(f"unanswered status=none error={type(error).__name__} {generation_age(login)}")
        raise
    if not data.get("access_token") or not data.get("expires_in"):
        raise ValueError("Renewing the login returned an unexpected answer; retrying later.")
    return data


def save_renewal(account, service, blob, login, data, note):
    """The answer holds the only live refresh token now, so a failed save tries again, then the backup,
    where the next renewal finds it."""
    oauth = dict(login["claudeAiOauth"])
    oauth.update(accessToken=data["access_token"], refreshToken=data.get("refresh_token") or oauth["refreshToken"],
                 expiresAt=int((time.time() + float(data["expires_in"])) * 1000))
    if data.get("refresh_token_expires_in"):
        oauth["refreshTokenExpiresAt"] = int((time.time() + float(data["refresh_token_expires_in"])) * 1000)
    for attempt in range(2):
        try:
            # Only the Claude login is replaced: MCP logins a session saved meanwhile are kept.
            read_secret.cache_clear()
            write_secret(service, {**(read_secret(service) or blob or {}), "claudeAiOauth": oauth})
            return
        except (ValueError, OSError, subprocess.TimeoutExpired):
            time.sleep(1 + attempt)
    note("save-failed status=200 error=keychain")
    write_secret(backup_service(account), {"claudeAiOauth": oauth, "rescued": True})
    raise KeychainBusy("The renewed login is in Side A's backup until the Keychain answers; retrying later.")


def token_hash(blob):
    token = ((blob or {}).get("claudeAiOauth") or {}).get("accessToken") or ""
    return hashlib.sha256(token.encode()).hexdigest()[:16]


def pool_token(root, config, account, refused=None):
    """The access token Side A's pool sends for `account`. It goes only to the app over this
    process's stdout; the login stays in its slot, refreshed under Claude Code's lock, so the pool
    never holds a second copy that could rotate the slot's one away. Renewed five minutes early, so
    no request starts on a token about to lapse, and when Anthropic refused the one whose hash is
    `refused` (unless a session renewed it meanwhile)."""
    if provider_of(account) != "claude":
        raise ValueError("Only Claude accounts join the pool.")
    renew(root, config, account, due=lambda blob: expired(blob, 300) or (refused is not None and token_hash(blob) == refused))
    read_secret.cache_clear()
    oauth = owned_login(root, account)["claudeAiOauth"]
    return {"accessToken": oauth["accessToken"], "expiresAt": oauth.get("expiresAt") or 0, "hash": token_hash({"claudeAiOauth": oauth})}


def prime(root, config, account):
    if provider_of(account) == "codex":
        from codex_bridge import prime as codex_prime
        return codex_prime(root, account)
    verify_idle_owner(root, account, owned_login(root, account, idle_ok=True))
    result = run_as(root, account, ["-p", "Reply with OK.", "--model", "haiku", "--max-turns", "1"], 120)
    if result.returncode != 0:
        raise ValueError(f"{account['name']} could not start its 5-hour window.")


def call_delegate(root, config):
    """How the app runs a call's delegate (docs/remote/call.md): claude as the account new `claude` commands use, from
    that account's clean profile as `prime` runs it, so the user's hooks, CLAUDE.md and settings stay out and nothing is
    written to them. The app adds its own arguments and runs it in an empty folder of its own."""
    account = global_account(config, root)
    if not account:
        raise ValueError("No Claude account in Side A holds this Mac's login.")
    owned_login(root, account, idle_ok=True)
    env = clean_environment(prepare_profile(root, account["id"]))
    env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = selector_for(root, account)
    return {"binary": claude_binary(), "env": env, "account": account["id"]}


def scan_transcript(path, previous=None):
    from sessions import parse

    previous = previous if previous and previous.get("offset", 0) <= path.stat().st_size else None
    totals = {key: list(values) for key, values in (previous or {}).get("totals", {}).items()}
    hours = {day: list(counts) for day, counts in (previous or {}).get("hours", {}).items()}
    # Duplicates of one response are adjacent, so the last few keys cover the seam.
    seen = {tuple(key) for key in (previous or {}).get("tail", [])}
    recent = list((previous or {}).get("tail", []))
    offset = (previous or {}).get("offset", 0)
    with open(path, "rb") as stream:
        stream.seek(offset)
        for line in stream:
            if not line.endswith(b"\n"):
                break
            offset += len(line)
            if b'"usage"' not in line:
                continue
            entry = parse(line)
            if entry is None:
                continue
            try:
                message = entry.get("message") or {}
                usage = message.get("usage") if isinstance(message, dict) else None
                if not isinstance(usage, dict) or not entry.get("timestamp"):
                    continue
                # Streaming writes one line per content block; count each API response once.
                key = (message.get("id"), entry.get("requestId"))
                if key != (None, None):
                    if key in seen:
                        continue
                    seen.add(key)
                    recent = (recent + [list(key)])[-20:]
                moment = datetime.datetime.fromisoformat(entry["timestamp"].replace("Z", "+00:00")).astimezone()
                day = moment.date().isoformat()
                hours.setdefault(day, [0] * 24)[moment.hour] += 1
                bucket = totals.setdefault(f"{day}\t{entry.get('cwd') or ''}\t{message.get('model') or ''}", [0, 0, 0, 0])
                for index, field in enumerate(("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")):
                    bucket[index] += int(usage.get(field) or 0)
            except (ValueError, TypeError, AttributeError):
                continue  # a line no version of Claude Code writes costs itself, not the transcript
    return {"totals": totals, "hours": hours, "offset": offset, "tail": recent}


def scan_codex(path, previous=None):
    """Token totals for one Codex session log, in the same shape as scan_transcript.
    Each token_count event carries the session's running total; counting the change
    between events keeps a repeated event from being counted twice."""
    previous = previous if previous and previous.get("offset", 0) <= path.stat().st_size else None
    totals = {key: list(values) for key, values in (previous or {}).get("totals", {}).items()}
    hours = {day: list(counts) for day, counts in (previous or {}).get("hours", {}).items()}
    state = dict((previous or {}).get("codex") or {"model": "", "cwd": "", "last": [0, 0, 0, 0]})
    offset = (previous or {}).get("offset", 0)
    with open(path, "rb") as stream:
        stream.seek(offset)
        for line in stream:
            if not line.endswith(b"\n"):
                break
            offset += len(line)
            if b'"turn_context"' not in line and b'"session_meta"' not in line and b'"token_count"' not in line:
                continue
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            try:
                payload = entry.get("payload") or {}
                if entry.get("type") in ("turn_context", "session_meta"):
                    state["model"] = payload.get("model") or state["model"]
                    state["cwd"] = payload.get("cwd") or state["cwd"]
                    continue
                info = (payload.get("info") or {}) if payload.get("type") == "token_count" else {}
                total, last = info.get("total_token_usage") or {}, info.get("last_token_usage") or {}
                if not (total or last) or not entry.get("timestamp"):
                    continue
                # Input includes cached input; split it so cached reads count as cache reads.
                vector = lambda usage: [int(usage.get("input_tokens") or 0) - int(usage.get("cached_input_tokens") or 0),
                                        int(usage.get("output_tokens") or 0), int(usage.get("cache_write_input_tokens") or 0),
                                        int(usage.get("cached_input_tokens") or 0)]
                now = vector(total) if total else None
                # Like ccusage: the turn's own usage when the running total moved (it can restart after
                # compaction), else the growth of the total. A repeated event moves nothing.
                delta = vector(last) if last and (now is None or now != state["last"]) else [max(a - b, 0) for a, b in zip(now or state["last"], state["last"])]
                if now is not None:
                    state["last"] = now
                if not any(delta):
                    continue
                moment = datetime.datetime.fromisoformat(entry["timestamp"].replace("Z", "+00:00")).astimezone()
                day = moment.date().isoformat()
                hours.setdefault(day, [0] * 24)[moment.hour] += 1
                bucket = totals.setdefault(f"{day}\t{state['cwd']}\t{state['model']}", [0, 0, 0, 0])
                for index, value in enumerate(delta):
                    bucket[index] += value
            except (ValueError, TypeError, AttributeError):
                continue
    return {"totals": totals, "hours": hours, "offset": offset, "codex": state}


def newest_transcript(paths, cutoff):
    newest = None
    for path in paths:
        try:
            stamp = path.stat()
        except OSError:
            continue
        if stamp.st_mtime > cutoff and (newest is None or stamp.st_mtime > newest[1].st_mtime):
            newest = path, stamp
    return newest


def indexed_claude_paths(root, cutoff):
    import sqlite3

    path = (root / "runtime" / "sessions.db").resolve()
    if path.is_file():
        with contextlib.suppress(sqlite3.Error), contextlib.closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True, timeout=0)) as db:
            return [Path(row[0]) for row in db.execute(
                "SELECT path FROM sessions WHERE last_ts>? AND agent='claude' AND path IS NOT NULL ORDER BY last_ts DESC LIMIT 20", (cutoff,))]
    return []


def recent_model(within=1800, *, root=None, activity=None):
    cutoff = time.time() - within
    tails = {tail.path: tail for _, tail in (activity or {}).values()}
    newest = max((tail for tail in tails.values() if tail.mtime > cutoff), key=lambda tail: tail.mtime, default=None)
    if root is not None:
        indexed = newest_transcript(indexed_claude_paths(root, cutoff), newest.mtime if newest else cutoff)
        if indexed:
            with contextlib.suppress(OSError, ValueError, AttributeError, TypeError):
                newest = tails[indexed[0]] if indexed[0] in tails else active_tail(*indexed, reach=2 << 20)
                tails[newest.path] = newest
    if newest and newest.model_at and newest.model_at > cutoff:
        return newest.model
    folder = Path.home() / ".claude" / "projects"
    fallback = newest_transcript(folder.glob("*/*.jsonl"), cutoff)
    if fallback:
        with contextlib.suppress(OSError, ValueError, AttributeError, TypeError):
            tail = tails[fallback[0]] if fallback[0] in tails else active_tail(*fallback, reach=2 << 20)
            if tail.model_at and tail.model_at > cutoff:
                return tail.model
    return None


def machine_identity(root):
    try:
        hardware = subprocess.run(["ioreg", "-rd1", "-c", "IOPlatformExpertDevice"], capture_output=True, text=True, timeout=5, check=False).stdout
        hardware = next(line.split('"')[-2] for line in hardware.splitlines() if "IOPlatformUUID" in line)
    except (OSError, subprocess.TimeoutExpired, StopIteration, IndexError):
        hardware = ""
    path = root / "machine-id"
    if hardware:
        path.write_text(hashlib.sha256(("side-a:" + hardware).encode()).hexdigest()[:32])
    elif not path.exists():
        path.write_text(str(uuid.uuid4()))
    try:
        name = subprocess.run(["scutil", "--get", "ComputerName"], capture_output=True, text=True, timeout=5, check=False).stdout.strip()
    except (OSError, subprocess.TimeoutExpired):
        name = ""
    return path.read_text().strip(), name or "This Mac"


def sync_machines(root, folder, merged, hours, since, days):
    """Shares this Mac's token totals and activity through a synced folder and adds every
    other Mac's. Only counts, project paths, account names and emails are written; logins never are."""
    folder = Path(folder) / "machines"
    own, name = machine_identity(root)
    config = read_json(root / "config.json", {}) or {}
    accounts = [{"name": a["name"], "email": a.get("email", ""), "provider": provider_of(a)} for a in config.get("accounts", [])]
    mine = {"name": name, "totals": merged, "hours": hours, "accounts": accounts}
    previous = read_json(folder / f"{own}.json", None) if (folder / f"{own}.json").exists() else None
    if not isinstance(previous, dict) or time.time() - float(previous.get("updated") or 0) > 86400 \
            or {k: v for k, v in previous.items() if k != "updated"} != mine:
        atomic_json(folder / f"{own}.json", {**mine, "updated": time.time()})
    week = (datetime.date.today() - datetime.timedelta(days=6)).isoformat()
    tokens = lambda totals: sum(sum(v) for k, v in totals.items() if k.split("\t", 1)[0] >= week)
    machines = [{"name": name, "tokens": tokens(merged), "updated": time.time(), "current": True}]
    known = {(a["provider"], a["email"].casefold()) for a in accounts if a["email"]}
    elsewhere = {}
    merged = {key: list(values) for key, values in merged.items()}
    hours = {day: list(counts) for day, counts in hours.items()}
    for path in sorted(folder.glob("*.json")):
        if path.stem == own:
            continue
        # An iCloud file evicted to a placeholder is skipped until macOS downloads it again.
        # Shared files are untrusted: a malformed one is skipped and every count is bounded.
        try:
            data = read_json(path, None)
            if not isinstance(data, dict) or time.time() - float(data.get("updated") or 0) > days * 86400:
                continue
            bound = lambda value, top: min(max(int(value), 0), top)
            totals = {str(k): [bound(v, 10**13) for v in values[:4]] + [0] * (4 - len(values[:4]))
                      for k, values in dict(data.get("totals") or {}).items() if str(k).count("\t") == 2 and str(k)[:10] >= since}
            counts = {str(day): [bound(c, 10**6) for c in list(values)[:24]] for day, values in dict(data.get("hours") or {}).items() if str(day) >= since}
            remote = [a for a in list(data.get("accounts") or []) if isinstance(a, dict)]
            updated = float(data["updated"])
        except (ValueError, TypeError, AttributeError, KeyError, OSError):
            continue
        for key, values in totals.items():
            bucket = merged.setdefault(key, [0, 0, 0, 0])
            for index, value in enumerate(values):
                bucket[index] += value
        for day, values in counts.items():
            total = hours.setdefault(day, [0] * 24)
            for hour, count in enumerate(values):
                total[hour] += count
        machines.append({"name": str(data.get("name") or "Another Mac")[:60], "tokens": tokens(totals), "updated": updated, "current": False})
        for account in remote:
            key = (account.get("provider"), str(account.get("email", "")).casefold())
            if key[1] and key[0] in ("claude", "codex") and key not in known:
                elsewhere.setdefault(key, {"name": str(account.get("name") or key[1]), "email": account["email"],
                                           "provider": key[0], "machine": machines[-1]["name"]})
    return merged, hours, machines, list(elsewhere.values())


def report(root, days=30, sync=None):
    cutoff = time.time() - days * 86400
    cache_path = root / "runtime" / "report-cache.json"
    cache = read_json(cache_path, {}) or {}
    fresh, merged, hours = {}, {}, {}
    dirty = False
    import sessions
    folders = [(Path.home() / ".claude" / "projects", "*/**/*.jsonl", scan_transcript), (root / "conversations", "*/**/*.jsonl", scan_transcript)] + \
              [(folder, "**/*.jsonl", scan_codex) for folder in sessions.codex_session_folders(root)]
    for folder, pattern, scan in folders:
        for path in folder.glob(pattern) if folder.is_dir() else []:
            try:
                stat = path.stat()
            except OSError:
                continue
            if stat.st_mtime < cutoff:
                continue
            signature = f"{stat.st_size}:{int(stat.st_mtime)}"
            entry = cache.get(str(path))
            if not entry or entry["signature"] != signature or "offset" not in entry:
                try:
                    entry = {"signature": signature, **scan(path, entry if entry and "offset" in entry else None)}
                except (OSError, ValueError, TypeError, AttributeError):
                    continue  # one transcript that has just gone, or holds a line no agent writes, doesn't cost the rest
                dirty = True
            fresh[str(path)] = entry
            for day, counts in entry["hours"].items():
                total = hours.setdefault(day, [0] * 24)
                for hour, count in enumerate(counts):
                    total[hour] += count
            for key, values in entry["totals"].items():
                bucket = merged.setdefault(key, [0, 0, 0, 0])
                for index, value in enumerate(values):
                    bucket[index] += value
    if dirty or len(fresh) != len(cache):
        atomic_json(cache_path, fresh)
    since = (datetime.date.today() - datetime.timedelta(days=days - 1)).isoformat()
    merged = {key: values for key, values in merged.items() if key.split("\t", 1)[0] >= since}
    hours = {day: counts for day, counts in hours.items() if day >= since}
    machines, elsewhere = [], []
    if sync:
        merged, hours, machines, elsewhere = sync_machines(root, sync, merged, hours, since, days)
    by_day, by_project, by_model, by_day_model = {}, {}, {}, {}
    for key, (inp, out, write, read) in merged.items():
        day, rest = key.split("\t", 1)
        project, model = rest.rsplit("\t", 1)
        if day < since or model.startswith("<"):
            continue
        for table, name in ((by_day, day), (by_project, project), (by_model, model), (by_day_model, (day, model))):
            row = table.setdefault(name, {"input": 0, "output": 0, "cacheWrite": 0, "cacheRead": 0})
            row["input"] += inp; row["output"] += out; row["cacheWrite"] += write; row["cacheRead"] += read
    rows = lambda table, label: sorted(({label: name, **value} for name, value in table.items() if name),
                                       key=lambda row: -(row["input"] + row["output"] + row["cacheWrite"] + row["cacheRead"]))
    return {"days": sorted(rows(by_day, "date"), key=lambda row: row["date"]),
            "projects": rows(by_project, "project"), "models": rows(by_model, "model"),
            "dayModels": sorted(({"date": day, "model": model, **value} for (day, model), value in by_day_model.items() if model),
                                key=lambda row: (row["date"], row["model"])),
            "activity": [{"date": day, "hours": counts} for day, counts in sorted(hours.items()) if day >= since],
            "machines": machines, "elsewhere": elsewhere}


HOOK_MARK = "side-a-limit"


def limit_marker(root):
    return root / "runtime" / "limit-hit"


def hook_command(root):
    # `touch` only: StopFailure output is ignored, and nothing is added to the conversation.
    return f"touch {shlex.quote(str(limit_marker(root)))} # {HOOK_MARK}"


def set_limit_hook(root, enabled):
    with selection_lock(root, "settings.lock"):
        _set_limit_hook(root, enabled)


def _set_limit_hook(root, enabled):
    path = claude_settings_path()
    settings = load_settings(path)
    if enabled:
        limit_marker(root).parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    group = {"matcher": "rate_limit", "hooks": [{"type": "command", "command": hook_command(root), "timeout": 5}]}
    set_hook(settings, path, "StopFailure", HOOK_MARK, group if enabled else None)
    drop_empty_hooks(settings)
    write_settings(settings)


# `island --claude-dir` sets this: a headless host runs each Claude account from a folder of its own (CLAUDE_CONFIG_DIR), and Claude
# Code reads its hooks from that folder, so the hook goes there. The Mac never sets it.
CLAUDE_DIR_VARIABLE = "SIDE_A_CLAUDE_DIR"


def claude_settings_path():
    folder = os.environ.get(CLAUDE_DIR_VARIABLE)
    return (Path(folder) if folder else Path.home() / ".claude") / "settings.json"


def load_settings(path):
    settings = read_json(path, {})
    if settings is None:
        return {}
    if not isinstance(settings, dict):
        raise ValueError(f"{path} isn't a settings object; Side A left it unchanged.")
    return settings


def peek_settings(path):
    try:
        settings = read_json(path, {})
    except (ValueError, OSError):
        return None
    return settings if isinstance(settings, dict) else None


def is_handler(handler, mark):
    return isinstance(handler, dict) and mark in str(handler.get("command", ""))


def hook_groups(settings, event):
    hooks = settings.get("hooks") if isinstance(settings, dict) else None
    groups = hooks.get(event) if isinstance(hooks, dict) else None
    return groups if isinstance(groups, list) else []


def has_hook(settings, event, mark):
    return any(is_handler(h, mark) for g in hook_groups(settings, event) if isinstance(g, dict)
               for h in (g.get("hooks") if isinstance(g.get("hooks"), list) else ()))


def set_hook(settings, path, event, mark, group=None):
    """Drops Side A's handlers with this mark from an event, then adds `group` when given. A group the user shares
    with them keeps the rest; anything Side A doesn't recognise stays as it is."""
    hooks = settings.setdefault("hooks", {})
    if not isinstance(hooks, dict) or not isinstance(hooks.get(event, []), list):
        raise ValueError(f"{path} has hooks Side A doesn't recognise; Side A left it unchanged.")
    groups = []
    for existing in hooks.get(event, []):
        handlers = existing.get("hooks", []) if isinstance(existing, dict) else None
        if not isinstance(handlers, list):
            groups.append(existing)
            continue
        kept = [h for h in handlers if not is_handler(h, mark)]
        if kept or not handlers:
            groups.append({**existing, "hooks": kept} if len(kept) != len(handlers) else existing)
    if group:
        groups.append(group)
    if groups:
        hooks[event] = groups
    else:
        hooks.pop(event, None)


def drop_empty_hooks(settings):
    if settings.get("hooks") == {}:
        settings.pop("hooks")


def write_settings(settings):
    write_json_file(claude_settings_path(), settings)


LIVE_MARK = "side-a-live"
# Every Claude Code reply hands the statusline the account's limits from the response
# headers, so saving them gives a live reading without calling the rate-limited usage endpoint.
# Each session's copy, under s/, gives its row the model, effort, context and cost; Claude Code writes the
# input compact and session_id first, so the shell finds the id without starting a process.
# Every session redraws this line all day, so the script starts nothing itself: zsh, which every Mac has, reads and
# renames with builtins, and the user's own statusline reads the saved copy, byte for byte what Claude Code sent.
LIVE_SCRIPT = """# side-a-live: saves each session's limits for Side A, then runs the original statusline.
umask 077
zmodload zsh/system
zmodload -F zsh/files b:zf_mv b:zf_rm
input=
while sysread -s 65536 chunk; do input+=$chunk; done
dir=LIVE_DIR
saved=
save() {
  { syswrite -- "$input" > "$1/.$2.$$" && exec 3< "$1/.$2.$$" && saved=1 && zf_mv -f "$1/.$2.$$" "$1/$2.json" ||
    zf_rm -f "$1/.$2.$$" } 2> /dev/null
}
if [[ $input == *'"rate_limits"'* ]]; then
  name=${CLAUDE_SECURESTORAGE_CONFIG_DIR%/}; name=${name##*/}
  save "$dir" "${name:-mac}"
fi
sid=${input#*'"session_id":"'}; sid=${sid%%'"'*}
[[ -n $sid && $sid != *[^0-9A-Za-z_-]* ]] && (( ${#sid} <= 64 )) && save "$dir/s" "$sid"
[[ -n $1 ]] || exit 0
[[ -n $saved ]] && exec /bin/sh -c "$1" <&3 3<&-
print -rn -- "$input" | /bin/sh -c "$1"
"""
# The command in the user's settings stays the released one, `/bin/sh …/statusline.sh`: a release that met another command
# would wrap it again and could never give the user's own line back.
LIVE_LAUNCHER = """#!/bin/sh
# side-a-live: hands over to the wrapper beside it.
exec /bin/zsh -f LIVE_SCRIPT "$@"
"""


def live_dir(root):
    return root / "runtime" / "live"


def live_wrapped(command):
    if not (isinstance(command, str) and command.startswith("/bin/sh ") and command.endswith(f" # {LIVE_MARK}")):
        return None
    words = shlex.split(command, comments=True)
    if len(words) not in (2, 3) or not words[1].endswith("/runtime/statusline.sh"):
        return None
    return words[2] if len(words) == 3 else ""


def set_live(root, enabled):
    with selection_lock(root, "settings.lock"):
        _set_live(root, enabled)


def _set_live(root, enabled):
    settings = load_settings(claude_settings_path())
    line = settings.get("statusLine")
    if line is not None and not (isinstance(line, dict) and line.get("type", "command") == "command"):
        return
    line = line or {}
    inner = live_wrapped(line.get("command"))
    command = (line.get("command") or "") if inner is None else inner
    if not isinstance(command, str):
        return
    if enabled:
        (live_dir(root) / "s").mkdir(parents=True, exist_ok=True, mode=0o700)
        script, launcher = (root / "runtime" / f"statusline.{kind}" for kind in ("zsh", "sh"))
        atomic_text(script, LIVE_SCRIPT.replace("LIVE_DIR", shlex.quote(str(live_dir(root)))))
        atomic_text(launcher, LIVE_LAUNCHER.replace("LIVE_SCRIPT", shlex.quote(str(script))))
        wrapped = f"/bin/sh {shlex.quote(str(launcher))}" + (f" {shlex.quote(command)}" if command else "")
        settings["statusLine"] = {**line, "type": "command", "command": f"{wrapped} # {LIVE_MARK}"}
    elif inner is None:
        return
    elif command:
        settings["statusLine"] = {**line, "command": command}
    else:
        settings.pop("statusLine")
    write_settings(settings)


def live_installed():
    settings = peek_settings(claude_settings_path()) or {}
    line = settings.get("statusLine") if isinstance(settings.get("statusLine"), dict) else {}
    return live_wrapped(line.get("command")) is not None


def live_limits(root, config):
    found = {}
    # A statusline Claude Code stopped mid-write leaves its temporary file behind.
    for path in live_dir(root).glob(".*.*"):
        with contextlib.suppress(OSError):
            if time.time() - path.stat().st_mtime > 60:
                path.unlink()
    swapped = read_json(swapped_path(root), {}) or {}
    for path in live_dir(root).glob("*.json"):
        try:
            name = path.stem
            account = next((a for a in config.get("accounts", []) if provider_of(a) == "claude" and home_slot(root, a) == name), None)
            with open(path) as stream:
                at = os.fstat(stream.fileno()).st_mtime
                payload = json.load(stream)
            limits = payload.get("rate_limits") or {}
            # Every session on a slot writes this file, and an idle one redraws with the limits of its
            # last reply, so the reading is as old as that reply.
            with contextlib.suppress(OSError, TypeError, KeyError):
                at = min(at, os.stat(payload["transcript_path"]).st_mtime)
            windows = [{"id": key, "label": label, "percent": percent(float(limits[key]["used_percentage"])),
                        "resetsAt": epoch(limits[key].get("resets_at"))}
                       for key, label in WINDOW_LABELS.items() if isinstance(limits.get(key), dict)]
            # A reply streaming for longer than this can still report the old account.
            if account and windows and at > swapped.get(name, 0) + LOGIN_SETTLES and at > found.get(account["id"], {}).get("at", 0):
                found[account["id"]] = {"at": at, "windows": windows}
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            continue
    return found


def limit_hook_installed():
    return has_hook(peek_settings(claude_settings_path()), "StopFailure", HOOK_MARK)


ISLAND_MARK = "side-a-island"
ISLAND_AGENTS = ("claude", "codex", "antigravity")
ISLAND_TIMEOUT = 86400
ISLAND_FOLLOW_UP = 3600
MAIL_FILE = '/"${CLAUDE_PID:-$PPID}".json ]'
MAIL_CHECK = MAIL_FILE + " || exec "
# Before a tool, the same look also finds Mad Max's file, there only while it is on.
GUARD_CHECK = "/mad-max ] || exec "
INBOX_MARK = "side-a-inbox"
INBOX_TIMEOUT = 86400
# Python exits 2 for a missing script, which asyncRewake would take as a follow-up, so both are tested first.
ISLAND_LAUNCHER = """#!/bin/sh
# side-a-island
[ -x PYTHON ] || exit 0
[ -f SCRIPT ] || exit 0
exec PYTHON -I -S SCRIPT SOCKET "$@"
"""

ISLAND_MAIL_LAUNCHER = """#!/bin/sh
# side-a-island
[ -e MAIL/"${CLAUDE_PID:-$PPID}".json ] || [ -e MAD_MAX ] || exit 0
[ -x PYTHON ] || exit 0
[ -f SCRIPT ] || exit 0
exec PYTHON -I -S SCRIPT SOCKET "$@"
"""


# Codex runs a turn's hooks in whatever process runs the turn, so its mail goes by thread id; a look at the folder
# is all a tool call costs while none waits.
ISLAND_CODEX_MAIL_LAUNCHER = """#!/bin/sh
# side-a-island
for mail in MAIL/codex/*.json; do break; done
[ -e "$mail" ] || [ -e MAD_MAX ] || exit 0
[ -x PYTHON ] || exit 0
[ -f SCRIPT ] || exit 0
exec PYTHON -I -S SCRIPT SOCKET "$@"
"""


def island_socket(root):
    return root / "runtime" / "island.sock"


def island_launcher(root):
    return root / "runtime" / "island-hook.sh"


def island_mail(root):
    return root / "runtime" / "mail"


def mad_max_gate(root):
    """Side A writes it while Mad Max is on; it holds that Side A's pid."""
    return root / "runtime" / "mad-max"


def island_mail_launcher(root, agent="claude"):
    return root / "runtime" / ("island-codex-mail.sh" if agent == "codex" else "island-mail.sh")


def island_command(root, agent, launcher=None):
    # The command never names Python or a version, so Codex keeps trusting it across updates.
    selector = "--agent antigravity" if agent == "antigravity" else agent
    return f"/bin/sh {shlex.quote(str(launcher or island_launcher(root)))} {selector} # {ISLAND_MARK}"


def island_mail_command(root, agent, event="PostToolUse"):
    """Runs around every tool call, so Claude Code's own shell looks for mail before it starts the launcher, and for Mad
    Max before a tool. Codex's command stays as it was: Codex runs a changed one only once the user trusts it again."""
    command = island_command(root, agent, island_mail_launcher(root, agent))
    if agent != "claude":
        return command
    mail = f"[ ! -e {shlex.quote(str(island_mail(root)))}"
    if event == "PreToolUse":
        return f"{mail}{MAIL_FILE} && [ ! -e {shlex.quote(str(mad_max_gate(root).parent))}{GUARD_CHECK}{command}"
    return f"{mail}{MAIL_CHECK}{command}"


def codex_hooks_path():
    return setup.codex_home() / "hooks.json"


def island_settings(agent):
    if agent == "claude":
        return claude_settings_path()
    if agent == "codex":
        return codex_hooks_path()
    raise ValueError(f"No shared hook settings for {agent}.")


def write_island_launcher(root):
    runtime = root / "runtime"
    runtime.mkdir(parents=True, exist_ok=True, mode=0o700)
    script = runtime / "island_hook.py"
    script.write_text(Path(__file__).with_name("island_hook.py").read_text())
    island_mail(root).mkdir(exist_ok=True, mode=0o700)
    for template, path in ((ISLAND_LAUNCHER, island_launcher(root)), (ISLAND_MAIL_LAUNCHER, island_mail_launcher(root)),
                           (ISLAND_CODEX_MAIL_LAUNCHER, island_mail_launcher(root, "codex"))):
        launcher = template.replace("PYTHON", shlex.quote(sys.executable)).replace("SCRIPT", shlex.quote(str(script)))
        for name, place in (("SOCKET", island_socket(root)), ("MAIL", island_mail(root)), ("MAD_MAX", mad_max_gate(root))):
            launcher = launcher.replace(name, shlex.quote(str(place)))
        path.write_text(launcher)


# Claude Code added PostModelSwitch in 2.1.251; an older one might reject a settings file naming it.
MODEL_SWITCH_SINCE = (2, 1, 251)


@functools.cache
def claude_versions():
    """The version of every claude this Mac has where Side A looks, None for one that wouldn't say. The native
    installer links claude to versions/<version>, so most are read without starting one."""
    found = []
    for path in setup.installed_binaries("claude"):
        real = path.resolve()
        text = real.name if real.parent.name == "versions" else ""
        if not re.fullmatch(r"\d+\.\d+\.\d+", text):
            with contextlib.suppress(OSError, subprocess.TimeoutExpired):
                text = subprocess.run([str(path), "--version"], capture_output=True, text=True, timeout=5, stdin=subprocess.DEVNULL, check=False).stdout
        match = re.search(r"\b(\d+)\.(\d+)\.(\d+)\b", text)
        found.append(tuple(int(part) for part in match.groups()) if match else None)
    return found


def model_switch_hook():
    """PostModelSwitch is installed only when every claude found is known to have it."""
    versions = claude_versions()
    return bool(versions) and all(version is not None and version >= MODEL_SWITCH_SINCE for version in versions)


def set_island(root, agent, enabled, permission_only=False, gemini_home=None):
    """Opt-in PermissionRequest hook for Claude Code (~/.claude/settings.json) or Codex (~/.codex/hooks.json).
    `permission_only` (a headless host, which has no island to stop, reply or write notes from) adds that hook alone;
    turning it off always removes every hook Side A added."""
    with selection_lock(root, "settings.lock"):
        if enabled:
            write_island_launcher(root)
        if agent == "antigravity":
            import antigravity_bridge
            antigravity_bridge.install_hooks(enabled, gemini_home, command=island_command(root, agent), permission_only=permission_only)
            return
        # Before the settings are read: it may run each claude for its version, and Claude Code writes the same file
        # (a /model) without Side A's lock, so slow work between the read and the write would put back an old copy.
        model_switch = agent == "claude" and enabled and not permission_only and model_switch_hook()
        path = island_settings(agent)
        settings = load_settings(path)
        # Claude's Stop hook waits in the background for a follow-up (asyncRewake wakes the idle session);
        # Codex has no background hooks, so its Stop hook only says the session is done.
        stop = {"asyncRewake": True, "timeout": ISLAND_FOLLOW_UP} if agent == "claude" else {"timeout": 5}
        command = island_command(root, agent)
        events = [("PermissionRequest", command, {"timeout": ISLAND_TIMEOUT, "statusMessage": "Waiting for your answer in Side A"})]
        if not (enabled and permission_only):
            events.append(("Stop", command, stop))
            # Notes and stops sent to a working session from Side A. Codex runs a new handler only once the user trusts it.
            events += [(event, island_mail_command(root, agent, event), {"timeout": 5}) for event in mail_events(agent)]
            if agent == "claude":
                events.append(("PostModelSwitch", command, {"timeout": 30}) if model_switch else ("PostModelSwitch", None, {}))
        for event, command, handler in events:
            group = None
            if enabled and command:
                group = {"hooks": [{"type": "command", "command": command, **handler}]}
                group = group if event in ("Stop", "PostModelSwitch") else {"matcher": "*", **group}
            set_hook(settings, path, event, ISLAND_MARK, group)
        drop_empty_hooks(settings)
        if agent == "claude":
            write_settings(settings)
        elif enabled or path.exists():
            write_json_file(path, settings)


def write_json_file(path, value):
    """Writes a JSON file the user owns, keeping its mode, a symlink, and their non-ASCII text as it is. Nothing is
    written when the file already holds this value (a missing file counts as {}), so its formatting stays theirs."""
    try:
        if (read_json(path, {}) or {}) == value:
            return
    except (ValueError, OSError):
        pass
    path.parent.mkdir(parents=True, exist_ok=True)
    path = path.resolve()
    mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
    atomic_text(path, json.dumps(value, indent=2, ensure_ascii=False) + "\n", mode)


def mail_events(agent):
    """Where the mail hook runs: before a tool (a stop) and after one (a note). Codex has no PostToolUseFailure."""
    return ("PreToolUse", "PostToolUse", "PostToolUseFailure") if agent == "claude" else ("PreToolUse", "PostToolUse")


def island_current(agent):
    settings = peek_settings(island_settings(agent))
    if settings is None:
        return True
    marked = lambda event: has_hook(settings, event, ISLAND_MARK)
    events = ("PermissionRequest", "Stop") + mail_events(agent)
    if not all(marked(event) for event in events):
        return False
    # PostModelSwitch comes with a Claude Code that has it and goes if that Claude Code is replaced by an older one.
    # The mail hooks of 0.5.75 and before started the launcher on every tool call; 0.5.76's didn't look for Mad Max.
    return agent != "claude" or (marked("PostModelSwitch") == model_switch_hook()
                                 and all(has_hook(settings, event, GUARD_CHECK if event == "PreToolUse" else MAIL_CHECK) for event in mail_events(agent)))


def island_installed(agent, gemini_home=None):
    if agent == "antigravity":
        import antigravity_bridge
        return antigravity_bridge.hooks_status(gemini_home)
    return has_hook(peek_settings(island_settings(agent)), "PermissionRequest", ISLAND_MARK)


def set_inbox(root, enabled):
    with selection_lock(root, "settings.lock"):
        if enabled:
            write_island_launcher(root)
            (root / "runtime" / "inbox").mkdir(exist_ok=True, mode=0o700)
        path = island_settings("claude")
        settings = load_settings(path)
        command = f"/bin/sh {shlex.quote(str(island_launcher(root)))} claude inbox # {INBOX_MARK}"
        group = {"hooks": [{"type": "command", "command": command, "asyncRewake": True, "timeout": INBOX_TIMEOUT}]}
        for event in ("SessionStart", "Stop"):
            set_hook(settings, path, event, INBOX_MARK, group if enabled else None)
        drop_empty_hooks(settings)
        write_settings(settings)


def inbox_installed():
    return has_hook(peek_settings(island_settings("claude")), "SessionStart", INBOX_MARK)


def island_state(root, agents, state, permission_only=False, gemini_home=None):
    for agent in agents:
        if state == "sync":
            if agent == "antigravity":
                if island_installed(agent, gemini_home):
                    set_island(root, agent, True, permission_only, gemini_home)
            elif island_installed(agent):
                write_island_launcher(root)
                if not island_current(agent):
                    set_island(root, agent, True)
        elif state != "status":
            set_island(root, agent, state == "on", permission_only, gemini_home)
            if agent == "claude" and state == "off" and inbox_installed():
                set_inbox(root, False)
    result = {agent: island_installed(agent) for agent in ("claude", "codex")} if set(agents) & {"claude", "codex"} else {}
    if "antigravity" in agents:
        result["antigravity"] = island_installed("antigravity", gemini_home)
    return result


def run_sessions(root, args):
    import sessions
    if args.action == "index":
        result = sessions.index(root, args.seconds, args.path)
    elif args.action == "recent":
        result = sessions.recent(root, args.agent, args.project, args.days, args.automated, limit=args.limit or 300, pinned=args.pin or (),
                                 only=args.only if args.only is not None or not args.only_none else [])
    elif args.action == "search":
        result = sessions.search(root, args.text, args.agent, args.project, args.days, args.automated)
    elif args.action == "show" and args.format == "remote":
        result = sessions.page(root, args.text, args.limit, args.before, args.after, args.around, args.agent_id, args.turns, args.max_bytes,
                               args.context)
    elif args.action == "show":
        result = sessions.show(root, args.text, args.limit or 4000, args.around)
    elif args.action == "message":
        if args.seq is None or not args.generation:
            raise ValueError("message needs --seq and --generation")
        result = sessions.message(root, args.text, args.seq, args.generation, args.agent_id)
    elif args.action == "image":
        result = sessions.image(root, args.text, args.recheck)
    elif args.action == "images":
        result = sessions.images(root, args.text, min(args.limit or 200, 1000), float(args.before) if args.before else None)
    elif args.action == "turn-diff":
        result = sessions.turn_diff(root, args.text, args.turn)
    elif args.action == "rename":
        result = sessions.rename_live(args.text, args.name)
    elif args.action == "handoff-link":
        result = sessions.record_handoff(root, json.loads(args.text))
    elif args.action == "handoffs":
        result = sessions.handoffs(root, min(args.limit or 500, 2000))
    elif args.action == "cut":
        result = sessions.cut(root, args.text, args.before)
    else:
        result = sessions.live(root)
    return result


def serve_sessions(root, parser):
    import sessions
    import sqlite3
    pending, condition, output = deque(), threading.Condition(), threading.Lock()
    current, ended = None, False
    previous = sessions.PERSIST_DB
    sessions.PERSIST_DB = True

    def reply(value):
        with output:
            sys.stdout.write(json.dumps(value) + "\n")
            sys.stdout.flush()

    def is_search(request):
        args = request.get("args") if isinstance(request, dict) else None
        return isinstance(args, list) and bool(args) and args[0] == "search"

    def read():
        nonlocal ended
        try:
            for line in sys.stdin:
                try:
                    request = json.loads(line)
                except ValueError:
                    request = None
                with condition:
                    if is_search(request):
                        older = [item for item in pending if is_search(item)]
                        for item in older:
                            pending.remove(item)
                            reply({"id": item.get("id"), "cancelled": True})
                        if current is not None and is_search(current["request"]):
                            current["cancelled"] = True
                            sessions.interrupt_search()
                    pending.append(request)
                    condition.notify()
        finally:
            with condition:
                ended = True
                condition.notify()

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    try:
        while True:
            with condition:
                condition.wait_for(lambda: pending or ended)
                if not pending:
                    break
                request = pending.popleft()
                current = {"request": request, "cancelled": False}
                if is_search(request):
                    sessions.reset_search()
            ident = request.get("id") if isinstance(request, dict) else None
            try:
                # Intermixed parsing also accepts `show --limit 1 -- <id>` on Python 3.9.
                args = parser.parse_intermixed_args(request["args"])
                # The catch-up on the whole history takes seconds and has a process of its own.
                if args.action == "serve" or (args.action == "index" and not args.path):
                    raise ValueError("Not available here")
                answer = {"id": ident, "result": run_sessions(root, args)}
            except SystemExit:
                answer = {"id": ident, "error": "Invalid request"}
            except sqlite3.OperationalError as error:
                answer = {"id": ident, "cancelled": True} if "interrupted" in str(error).lower() else {"id": ident, "error": str(error)}
            except Exception as error:
                answer = {"id": ident, "error": str(error) or type(error).__name__}
            with condition:
                if current["cancelled"]:
                    answer = {"id": ident, "cancelled": True}
                current = None
            reply(answer)
    finally:
        sessions.close_databases()
        sessions.reset_search()
        sessions.PERSIST_DB = previous



def build_parser():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", type=Path, required=True)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ["login", "status", "logout", "usage", "activate", "adopt", "prime", "renew", "forget"]:
        commands.add_parser(name).add_argument("account")
    pool_command = commands.add_parser("pool-token")
    pool_command.add_argument("account")
    pool_command.add_argument("--refused")
    codex_pool_command = commands.add_parser("codex-pool-token")
    codex_pool_command.add_argument("account")
    codex_pool_command.add_argument("--refused")
    codex_home_command = commands.add_parser("codex-pool-home")
    codex_home_command.add_argument("--url")
    codex_home_command.add_argument("--remote", action="store_true")
    swap_command = commands.add_parser("swap")
    swap_command.add_argument("slot")
    swap_command.add_argument("account")
    swap_command.add_argument("--share", action="store_true")
    swap_command.add_argument("--folder", action="append")
    commands.add_parser("active")
    commands.add_parser("antigravity-login")
    commands.add_parser("call-delegate")
    commands.add_parser("report").add_argument("--sync", type=Path)
    commands.add_parser("hook").add_argument("state", choices=["on", "off", "status"])
    commands.add_parser("shell").add_argument("state", choices=["on", "off", "status"])
    commands.add_parser("host-terminal").add_argument("state", choices=["on", "off", "status"])
    hosting_command = commands.add_parser("hosting")
    hosting_command.add_argument("action", choices=["install", "codex-env", "antigravity-env"])
    hosting_command.add_argument("account", nargs="?")
    hosting_command.add_argument("--bundled")
    models_command = commands.add_parser("models")
    models_command.add_argument("account", nargs="?")
    models_command.add_argument("--agent", choices=["antigravity"], default="antigravity")
    commands.add_parser("live").add_argument("state", choices=["on", "off", "status"])
    island_command_parser = commands.add_parser("island")
    island_command_parser.add_argument("state", choices=["on", "off", "status", "sync", "trust"])
    island_command_parser.add_argument("--agent", choices=ISLAND_AGENTS, action="append")
    island_command_parser.add_argument("--permission-only", action="store_true")
    island_command_parser.add_argument("--claude-dir", type=Path)
    island_command_parser.add_argument("--gemini-home", type=Path)
    inbox_parser = commands.add_parser("inbox")
    inbox_parser.add_argument("state", choices=["on", "off", "status"])
    sessions_command = commands.add_parser("sessions")
    sessions_command.add_argument("action", choices=["index", "recent", "search", "show", "live", "serve", "message", "image", "images", "turn-diff", "rename", "handoff-link", "handoffs", "cut"])
    sessions_command.add_argument("text", nargs="?", default="")
    sessions_command.add_argument("--agent", choices=["claude", "codex"])
    sessions_command.add_argument("--project")
    sessions_command.add_argument("--days", type=float)
    sessions_command.add_argument("--seconds", type=float, default=20)
    sessions_command.add_argument("--automated", action="store_true")
    sessions_command.add_argument("--path", action="append")
    sessions_command.add_argument("--pin", action="append")
    sessions_command.add_argument("--limit", type=int)
    sessions_command.add_argument("--around")
    sessions_command.add_argument("--format", choices=["default", "remote"], default="default")
    sessions_command.add_argument("--before")
    sessions_command.add_argument("--after")
    sessions_command.add_argument("--seq", type=int)
    sessions_command.add_argument("--generation")
    sessions_command.add_argument("--agent-id")
    sessions_command.add_argument("--max-bytes", type=int)
    sessions_command.add_argument("--context", type=int)
    sessions_command.add_argument("--recheck", action="store_true")
    sessions_command.add_argument("--turns", action="store_true")
    sessions_command.add_argument("--turn")
    sessions_command.add_argument("--only", action="append")
    sessions_command.add_argument("--only-none", action="store_true")
    sessions_command.add_argument("--name")
    commands.add_parser("setup").add_argument("action", choices=["overview", "mcp-health"])
    cleanup_command = commands.add_parser("cleanup")
    cleanup_command.add_argument("action", choices=["disk", "archive", "restore", "worktrees", "remove-worktree"])
    cleanup_command.add_argument("path", nargs="?")
    cleanup_command.add_argument("--days", type=float, default=90)
    cleanup_command.add_argument("--keep", action="append", default=[])
    cleanup_command.add_argument("--days-list", type=lambda text: [int(value) for value in text.split(",")])
    commands.add_parser("move")
    parser.sessions = sessions_command
    return parser


def main():
    # The app's watchdog sends SIGTERM; exiting normally runs the finally blocks that release
    # Claude Code's refresh lock, instead of leaving every session on that login waiting a minute.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    with contextlib.suppress(OSError):
        os.setpgid(0, 0)
    parser = build_parser()
    args = parser.parse_args()
    root = args.root.expanduser().resolve()
    os.umask(0o077)
    if args.command == "report":
        print(json.dumps(report(root, sync=args.sync)))
        return
    if args.command == "hook":
        if args.state != "status":
            set_limit_hook(root, args.state == "on")
        print(json.dumps({"installed": limit_hook_installed()}))
        return
    if args.command == "live":
        if args.state != "status":
            set_live(root, args.state == "on")
        print(json.dumps({"installed": live_installed()}))
        return
    if args.command == "island":
        if args.state == "trust":
            if args.agent and "codex" not in args.agent:
                raise ValueError("Hook trust checks are available for Codex.")
            # Codex runs a hook only once the user trusts it: whether the mail hooks are, for the line notes show.
            import codex_bridge
            trust = codex_bridge.mail_hooks_trust(root, codex_hooks_path().parent) if island_installed("codex") else "off"
            print(json.dumps({"codexMail": trust}))
            return
        if args.claude_dir:
            os.environ[CLAUDE_DIR_VARIABLE] = str(args.claude_dir.expanduser())
        agents = args.agent or (("antigravity",) if args.gemini_home else ISLAND_AGENTS)
        print(json.dumps(island_state(root, agents, args.state, args.permission_only, args.gemini_home)))
        return
    if args.command == "inbox":
        if args.state != "status":
            set_inbox(root, args.state == "on")
        print(json.dumps({"inbox": inbox_installed()}))
        return
    if args.command == "shell":
        if args.state != "status":
            set_shell(root, args.state == "on")
        print(json.dumps({"installed": shell_installed(root)}))
        return
    if args.command == "host-terminal":
        if args.state != "status":
            set_host_terminal(root, args.state == "on")
        print(json.dumps({"installed": host_terminal_installed(root)}))
        return
    if args.command == "hosting" and args.action == "install":
        import hosting
        print(json.dumps(hosting.install(root, args.bundled)))
        return
    if args.command == "hosting" and args.action == "antigravity-env":
        import antigravity_bridge
        profile = None
        if args.account:
            account = account_by_id(read_json(root / "config.json"), args.account)
            if provider_of(account) != "antigravity":
                raise ValueError("Pick an Antigravity account.")
            profile = antigravity_profile(root, account)
        print(json.dumps(antigravity_bridge.hosting_launch(profile)))
        return
    if args.command == "antigravity-login":
        import antigravity_bridge
        print(json.dumps({"email": antigravity_bridge.mac_login(root)}))
        return
    if args.command == "models" and args.account is None:
        import antigravity_bridge
        print(json.dumps(antigravity_bridge.models()))
        return
    if args.command == "setup":
        print(json.dumps(setup.overview(root) if args.action == "overview" else setup.mcp_health()))
        return
    if args.command == "cleanup":
        import cleanup
        if args.action == "disk":
            result = cleanup.disk(root, args.days, args.keep, args.days_list)
        elif args.action == "archive":
            result = cleanup.archive(root, args.days, args.keep)
        elif args.action == "restore":
            result = cleanup.restore(root)
        elif args.action == "worktrees":
            result = cleanup.worktrees(root)
        elif args.path:
            result = cleanup.remove_worktree(args.path)
        else:
            raise ValueError("Name the worktree to remove.")
        print(json.dumps(result))
        return
    if args.command == "move":
        import move
        request = json.loads(sys.stdin.read())
        if str(request.get("action", "")).startswith("login-"):
            import move_login
            print(json.dumps(move_login.run({**request, "root": str(root)})))
            return
        print(json.dumps(move.run(request)))
        return
    if args.command == "sessions" and args.action == "serve":
        serve_sessions(root, parser.sessions)
        return
    if args.command == "sessions":
        import sqlite3
        try:
            result = run_sessions(root, args)
        except sqlite3.Error as error:
            raise ValueError(f"Session search is unavailable: {error}. It needs SQLite 3.34 or later.") from None
        print(json.dumps(result))
        return
    if args.command == "codex-pool-home":
        import codex_bridge
        print(json.dumps({"home": codex_bridge.sync_pool_home(root, args.url, args.remote)}))
        return
    config = read_json(root / "config.json")
    if args.command in ("login", "status", "logout", "usage", "activate", "adopt", "prime", "renew", "forget", "models"):
        account = account_by_id(config, args.account)
        if provider_of(account) == "antigravity":
            code = antigravity_account_command(root, config, account, args.command)
            if code:
                sys.exit(code)
            return
        if args.command == "models":
            raise ValueError("Pick an Antigravity account.")
    # A trade interrupted by a crash is completed before any login is read or written.
    if read_secret(SWAP_JOURNAL):
        read_secret.cache_clear()
        try:
            with selection_lock(root), selection_lock(root, "renew.lock"):
                finish_swap(root)
        except Unconfirmed:
            # Only what reads or writes the logins being traded waits for the lookup that finishes it.
            if in_trade(root, config, args):
                raise
    if args.command == "active":
        import codex_bridge
        try:
            healed = [] if read_secret(SWAP_JOURNAL) else heal_trades(root, config)
        except (ValueError, OSError, KeyError, subprocess.TimeoutExpired):
            healed = []
        with contextlib.suppress(ValueError, OSError, KeyError, subprocess.TimeoutExpired):
            healed += rehome(root, config)
        with contextlib.suppress(ValueError, OSError):
            codex_bridge.refresh_pool_homes(root)
        mac = mac_email(root)
        processes = slot_processes(root, config)
        all_processes = {**(processes or {}), **pool_processes}
        activity = active_sessions(all_processes)
        with contextlib.suppress(ValueError, OSError, KeyError, subprocess.TimeoutExpired):
            note_slot_owners(root, set((processes or {}).values()))
        limits, carried = session_limits(root, config, processes, activity)
        healed += wake_left_behind(root, processes, carried)
        print(json.dumps({"healed": healed, "busyProblem": listing_problem if processes is None else None, "accountID": (repair_selection(root, config) or {}).get("id"),
                          "email": "" if account_for_email(config, mac) else mac, "unread": mac_unread(root),
                          "codexAccountID": (codex_bridge.global_account(config) or {}).get("id"),
                          "codexEmail": codex_bridge.global_email(), "claudeModel": recent_model(root=root, activity=activity),
                          "logins": login_stamps(root, config), "loginEnds": login_ends(root, config),
                          "live": live_limits(root, config), "busy": busy_logins(root, config, processes),
                          "limits": limits, "carried": carried, "stalled": stalled_sessions(all_processes, activity),
                          "models": slot_models(processes, activity), "quiet": slot_quiet(processes, activity), "folders": slot_folders(processes)}))
        return
    if args.command == "swap":
        swap(root, config, args.slot, account_by_id(config, args.account), share=args.share, folders=args.folder)
        return
    if args.command == "call-delegate":
        print(json.dumps(call_delegate(root, config)))
        return
    if args.command == "hosting":
        import codex_bridge
        account = account_by_id(config, args.account)
        if provider_of(account) != "codex":
            raise ValueError("Pick a Codex account.")
        codex_bridge.owned(root, account)
        command, env = codex_bridge.invocation(root, account)
        print(json.dumps({"args": command[1:], "env": {"CODEX_HOME": env["CODEX_HOME"]}}))
        return
    account = account_by_id(config, args.account)
    if args.command == "usage":
        print(json.dumps(usage(root, config, account)))
    elif args.command == "activate":
        activate(root, config, account)
    elif args.command == "adopt":
        print(json.dumps(adopt(root, account)))
    elif args.command == "renew":
        renew(root, config, account)
    elif args.command == "pool-token":
        print(json.dumps(pool_token(root, config, account, refused=args.refused)))
    elif args.command == "codex-pool-token":
        import codex_bridge
        if provider_of(account) != "codex":
            raise ValueError("Pick a Codex account.")
        print(json.dumps(codex_bridge.pool_token(root, account, refused=args.refused)))
    elif args.command == "forget":
        forget_backup(account)
    elif args.command == "prime":
        prime(root, config, account)
    elif provider_of(account) == "codex":
        import codex_bridge
        if args.command == "status":
            print(json.dumps(codex_bridge.account_status(root, account)))
        else:
            sys.exit(subprocess.call(codex_bridge.command(root) + [args.command],
                env=codex_bridge.environment(root, account), cwd=root, stdin=subprocess.DEVNULL))
    elif args.command == "status":
        print(json.dumps(auth_status(root, account)))
    else:
        command = [claude_binary(), "auth", args.command]
        if args.command == "login":
            command.append("--claudeai")
            if account.get("email"):
                command += ["--email", account["email"]]
        if args.command == "logout":
            forget_backup(account)
        with contextlib.suppress(ValueError, OSError, KeyError, subprocess.TimeoutExpired):
            rehome(root, config)
        env = clean_environment(prepare_profile(root, account["id"]))
        # Into the account's own slot: its profile may hold another account's login after a swap.
        # The slot is marked under selection.lock, so no trade moves a login into it meanwhile.
        with selection_lock(root):
            slot = sign_in_slot(root, config, account)
            env["CLAUDE_SECURESTORAGE_CONFIG_DIR"] = slot_selector(root, slot)
            signing_in_path(root, slot).write_text(str(os.getpid()))
        try:
            code = subprocess.call(command, env=env, cwd=root, stdin=subprocess.DEVNULL)
        finally:
            signing_in_path(root, slot).unlink(missing_ok=True)
        sys.exit(code)


def failure_line(error):
    """What the app reads on stderr; a bracketed code is what it acts on, so an account's name never decides."""
    code = getattr(error, "code", None)
    line = f"Side A[{code}]: {error}" if isinstance(code, str) else f"Side A: {error}"
    # Not getattr: on Python 3.9 an HTTPError without a body raises KeyError for any attribute it lacks.
    owner = vars(error).get("replaced_by")
    return f"{line}\nSide A[replaced-by]: {json.dumps(owner)}" if isinstance(owner, str) and owner else line


def run():
    try:
        main()
    except (ValueError, KeyError, StopIteration, OSError, subprocess.TimeoutExpired) as error:
        print(failure_line(error), file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    run()
