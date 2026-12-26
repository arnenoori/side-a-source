"""A login that goes to another computer with a session (docs/moving-sessions-prd.md, section 4.9).

A login lives on one computer at a time. Both CLIs replace the refresh token when they renew, so a
copy left in use behind a moved session would sign one of the two computers out. The sender
therefore takes the login out of its slot before it is sent (`hold`), and either deletes that copy
on the receiver's word that it has it (`release`) or puts it back (`restore`). The Mac's own login,
which every terminal on it uses, never leaves.
"""
from __future__ import annotations
import contextlib
from hostos import atomic_write_json as write_private
from pathlib import Path
import subprocess

import codex_bridge
import sidea_bridge as common

HELD = "Side A login held"
# A killed run leaves Claude Code's refresh lock behind, and it goes stale after 60 s: what puts a login back or takes one
# away can wait that long, and nothing else would do it later.
PATIENCE = 75


class Refused(ValueError):
    """Why a login stays where it is, as a sentence for the person moving the session."""


class OwnLogin(Refused):
    """The computer's own login, which every terminal on it uses, never leaves."""


def held_service(account):
    return f"{HELD} {account['id']}"


def find(root, identifier):
    config = common.read_json(root / "config.json", {}) or {}
    account = next((a for a in config.get("accounts", []) if a.get("id") == identifier), None)
    if account is None:
        raise Refused("That account isn't on this computer.")
    return config, account


def is_codex(account):
    return common.provider_of(account) == "codex"


def codex_file(root, account):
    return codex_bridge.prepare_profile(root, account["id"]) / "auth.json"


def held_file(root, account):
    return root / "runtime" / "moves" / "logins" / f"{account['id']}.json"


def delete_item(service):
    """Deletes a Keychain item, or refuses: a login left in place while it also goes elsewhere signs one computer out.
    An item that isn't there (security's 44, errSecItemNotFound) is deleted already."""
    try:
        result = subprocess.run(["security", "delete-generic-password", "-a", common.keychain_user(), "-s", service],
                                capture_output=True, timeout=15, check=False)
    except (OSError, subprocess.TimeoutExpired):
        result = None
    finally:
        common.read_secret.cache_clear()
    if result is None or result.returncode not in (0, 44):
        raise Refused("The Keychain didn't let Side A take the login out, so it stays on this computer.")


def rescued(account, login):
    """The backup when a renewal whose save failed left it there with a newer login than `login`: the only copy of
    the unspent refresh token, which must not be deleted."""
    common.read_secret.cache_clear()
    backup = common.read_secret(common.backup_service(account))
    return backup if (backup or {}).get("rescued") and common.expiry_of(backup) > common.expiry_of(login) else None


@contextlib.contextmanager
def slot_held(root, account, timeout=30):
    """The Keychain item the account's login is in, with nothing able to move or renew it meanwhile. The item is found
    under the locks: a trade that was finishing moves the login, and the old item is another account's by then."""
    with common.selection_lock(root), common.selection_lock(root, "renew.lock"):
        # One that was cut short still has copies of its logins, and the slots may not say whose they are: finished first.
        try:
            common.finish_swap(root)
        except common.Unconfirmed:
            if common.trade_holds(root, account):
                raise
        slot = common.home_slot(root, account)
        if slot == "mac":
            raise OwnLogin(f"{account['name']} is this computer's own Claude Code login.")
        # Claude Code's own lock, so no session on this login renews it between a read and the write that follows.
        with common.claude_refresh_lock(Path(common.slot_selector(root, slot)), timeout):
            common.read_secret.cache_clear()
            yield common.slot_service(root, slot)


def can(root, identifier):
    """Whether this account's login may leave with a session."""
    _, account = find(root, identifier)
    if is_codex(account):
        if codex_bridge.is_mac_login(account):
            return {"can": False, "why": f"{account['name']} is this computer's own Codex login."}
        ready = codex_bridge.login_email(codex_bridge.read_auth(codex_file(root, account).parent)) == account.get("email", "").casefold()
        return {"can": ready, "why": "" if ready else f"{account['name']} isn't signed in here."}
    if common.home_slot(root, account) == "mac":
        return {"can": False, "why": f"{account['name']} is this computer's own Claude Code login."}
    return {"can": True, "why": ""}


def hold(root, identifier):
    """Takes the login out of use here and returns it for sending. Until `release` or `restore` it sits where
    no session and no renewal reads it."""
    _, account = find(root, identifier)
    verdict = can(root, identifier)
    if not verdict["can"]:
        raise Refused(verdict["why"])
    if is_codex(account):
        path = codex_file(root, account)
        login = codex_bridge.read_auth(path.parent)
        if not login:
            raise Refused(f"{account['name']} isn't signed in here.")
        write_private(held_file(root, account), login)
        path.unlink(missing_ok=True)
    else:
        with slot_held(root, account) as service:
            login = common.owned_login(root, account, idle_ok=True)
            backup = rescued(account, login)
            if backup:
                # The live refresh token leaves with the session, not the spent one in the slot.
                login = {**login, "claudeAiOauth": backup["claudeAiOauth"]}
            common.write_secret(held_service(account), login)
            try:
                delete_item(service)
                # A backup would be put back into the empty slot by the next repair.
                delete_item(common.backup_service(account))
            except Refused:
                common.write_secret(service, login)
                with contextlib.suppress(Refused):
                    delete_item(held_service(account))
                raise
    return {"provider": common.provider_of(account), "email": account.get("email", ""), "name": account["name"], "login": login}


def held(root, account):
    if is_codex(account):
        return common.read_json(held_file(root, account), None) if held_file(root, account).exists() else None
    common.read_secret.cache_clear()
    return common.read_secret(held_service(account))


def forget_held(root, account):
    if is_codex(account):
        held_file(root, account).unlink(missing_ok=True)
    else:
        delete_item(held_service(account))


def release(root, identifier):
    """The other computer holds the login: the copy kept aside here is deleted."""
    _, account = find(root, identifier)
    forget_held(root, account)
    return {"released": True}


def restore(root, identifier):
    """The login did not leave after all: it goes back into its slot."""
    _, account = find(root, identifier)
    login = held(root, account)
    if not login:
        return {"restored": False}
    # A trade between a hold cut short and this can have made it the computer's own login: it is in place then too.
    with contextlib.suppress(OwnLogin):
        store(root, account, login, keep_newer=True)
    # Back in its slot, the login is restored; a held copy the Keychain kept is read by nothing.
    with contextlib.suppress(Refused):
        forget_held(root, account)
    return {"restored": True}


def store(root, account, login, keep_newer=False):
    """`keep_newer`: a login of this account already in place stays when it is at least as new. A hold cut short leaves
    the login where it was, and one renewed since is the only live one; the copy held then is spent."""
    mine = account.get("email", "").casefold()
    if is_codex(account):
        if codex_bridge.login_email(login) != mine:
            raise Refused("That login belongs to another account.")
        path = codex_file(root, account)
        if not (keep_newer and codex_bridge.login_email(codex_bridge.read_auth(path.parent)) == mine):
            write_private(path, login)
        return
    if not isinstance(login, dict) or "claudeAiOauth" not in login:
        raise Refused("That isn't a Claude Code login.")
    common.prepare_profile(root, account["id"])
    with slot_held(root, account, PATIENCE) as service:
        current = common.read_secret(service)
        if keep_newer and common.refresh_of(current) and common.expiry_of(current) >= common.expiry_of(login):
            owner = mine if common.refresh_of(current) == common.refresh_of(login) else common.token_email(root, current)
            if not owner:
                # It may be another account's, and the held copy is then the only one.
                raise common.Unconfirmed(f"Side A can't confirm yet whose login {account['name']}'s place holds, so it kept the other copy.")
            if owner == mine:
                return
        common.write_secret(service, login)


def confirm_owner(root, account, login):
    """A Claude login that arrives is taken only when the profile endpoint says it is the account's: the label the
    sender put on it is not proof. An answer that can't be had (offline, or a login whose access token has expired)
    is not a yes either, so nothing is stored and the sender keeps its copy."""
    if not isinstance(login, dict) or "claudeAiOauth" not in login:
        raise Refused("That isn't a Claude Code login.")
    owner = common.token_email(root, login)
    if not owner:
        raise Refused(f"Side A couldn't confirm that the login that came is {account['name']}'s, so it wasn't stored.")
    if owner != account.get("email", "").casefold():
        raise Refused("That login belongs to another account.")


def receive(root, identifier, login):
    """Stores a login that arrived with a session into the account's slot on this computer."""
    config, account = find(root, identifier)
    if not is_codex(account):
        confirm_owner(root, account, login)
    store(root, account, login)
    with contextlib.suppress(ValueError, OSError, subprocess.TimeoutExpired):
        if not is_codex(account):
            common.write_pins(root, config)
    return {"stored": True}


def remove(root, identifier):
    """Deletes a login that arrived with a move that then did not start, so it exists only where it came from."""
    _, account = find(root, identifier)
    if is_codex(account):
        if not codex_bridge.is_mac_login(account):
            codex_file(root, account).unlink(missing_ok=True)
    else:
        # Never this computer's own login, whatever account the request names.
        with contextlib.suppress(OwnLogin), slot_held(root, account, PATIENCE) as service:
            keep = rescued(account, common.read_secret(service))
            delete_item(service)
            if not keep:
                delete_item(common.backup_service(account))
    return {"removed": True}


def run(request):
    root = Path(request["root"])
    action, account = request["action"], request.get("account", "")
    try:
        if action == "login-can":
            return can(root, account)
        # One at a time: a late restore would delete the copy the next move has just set aside.
        with common.selection_lock(root, "move-login.lock"):
            if action == "login-hold":
                return hold(root, account)
            if action == "login-release":
                return release(root, account)
            if action == "login-restore":
                return restore(root, account)
            if action == "login-receive":
                return receive(root, account, request["login"])
            if action == "login-remove":
                return remove(root, account)
    except (Refused, common.SignInAgain, common.Unconfirmed, common.KeychainBusy) as error:
        return {"refused": str(error)}
    except (subprocess.TimeoutExpired, OSError, KeyError, ValueError) as error:
        return {"refused": f"The login could not be handed over: {error}"}
    raise ValueError(f"Unknown move action: {action}")
