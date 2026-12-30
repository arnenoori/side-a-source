"""Whose limit is it? Every order of the events that move logins and errors between accounts, to a depth, run through the
bridge's own note_slot_owners and session_limits. A failure prints the shortest order that breaks a rule."""
import calendar
from collections import namedtuple
import contextlib
import datetime
from pathlib import Path
import sys
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import sidea_bridge as bridge

LIMIT, DAY, START = "seven_day", 86400, 1_800_000_000
IDS = ("A", "B")
CONFIG = {"accounts": [{"id": i, "provider": "claude", "name": i, "email": f"{i.lower()}@example.com"} for i in IDS]}
Error = namedtuple("Error", "account at reset")
# holder: whose login the Mac slot has. read, true: each account's weekly reset as last read, and as it is.
# sessions: the login each one still uses, and the limit error it last got. traded: when Side A last traded the login itself.
World = namedtuple("World", "now holder read true full swapped noted sessions traded")


class Disk:
    """The three files the two functions share, in memory."""

    def __init__(self, world):
        self.files = {"swapped.json": dict(world.swapped), "slot-owners.json": {slot: dict(value) for slot, value in world.noted},
                      "usage-cache.json": {"usage": {i: {"windows": [{"id": LIMIT, "resetsAt": reset}]}
                                                     for i, reset in zip(IDS, world.read) if reset}}}

    def read(self, path, default=None):
        return self.files.get(path.name, default)

    def write(self, path, value):
        self.files[path.name] = value

    def saved(self):
        return (tuple(sorted(self.files["swapped.json"].items())),
                tuple((slot, tuple(sorted(value.items()))) for slot, value in sorted(self.files["slot-owners.json"].items())))


def look(world):
    disk = Disk(world)
    secret = lambda service: world.holder
    secret.cache_clear = lambda: None
    tails = {pid: (f"s{pid}", bridge.ClaudeTail(None, 0, None, None, {"limit": LIMIT, "at": error.at}, None, error.reset))
             for pid, (_, error) in enumerate(world.sessions) if error}
    with patch.multiple(bridge, read_json=disk.read, atomic_json=disk.write, read_secret=secret,
                        selection_lock=lambda *_: contextlib.nullcontext(), wake_sessions=lambda *_: False,
                        token_email=lambda root, holder: CONFIG["accounts"][holder]["email"]), \
            patch.object(bridge.time, "time", return_value=world.now):
        bridge.note_slot_owners(Path("/none"), {"mac"})
        swapped, noted = disk.saved()
        limits = bridge.session_limits(Path("/none"), CONFIG, dict.fromkeys(tails, "mac"), tails)
    return world._replace(swapped=swapped, noted=noted), limits


def put(values, index, value):
    return (*values[:index], value, *values[index + 1:])


def events(world):
    other, later = 1 - world.holder, world.now + 1
    yield f"/login {IDS[other]}", world._replace(holder=other, now=later)
    yield f"Side A trades to {IDS[other]}", world._replace(holder=other, now=later, swapped=(("mac", later),), traded=later)
    for index, (login, error) in enumerate(world.sessions):
        if login != world.holder:
            yield f"s{index} reads its login again", world._replace(sessions=put(world.sessions, index, (world.holder, error)))
        if world.full[login]:
            for reset, words in ((world.true[login], ""), (None, ", naming no reset")):
                refused = (login, Error(login, later, reset))
                yield f"{IDS[login]}'s limit stops s{index}{words}", world._replace(sessions=put(world.sessions, index, refused), now=later)
    for index, reset in enumerate(world.true):
        if world.read[index] != reset:
            yield f"{IDS[index]} is read", world._replace(read=put(world.read, index, reset))
    yield "an hour passes", world._replace(now=world.now + 3600)
    if world.full[0]:
        yield "A is reset early and fills up again", world._replace(true=put(world.true, 0, world.true[0] + 3 * DAY))


def broken(world, after, limits):
    """The rules, by the first one this look breaks."""
    found, carried = limits
    changed = dict(after.swapped).get("mac", 0)
    errors = {f"s{index}": error for index, (_, error) in enumerate(world.sessions) if error}
    holder = IDS[world.holder]
    if set(found) - {holder} or set(carried) - {holder}:
        return "an account that doesn't hold the login was named"
    hit = found.get(holder)
    if hit and not hit.get("unsure") and not any(IDS[errors[session].account] == holder for session in hit["sessions"]):
        return "an account was called full, for sure, by another account's error"
    for session, error in errors.items():
        own = IDS[error.account] == holder
        listed, passed = session in (hit or {}).get("sessions", []), session in carried.get(holder, {})
        if listed and passed:
            return "a session both waits for its account and is sent on by it"
        if own and error.at > changed and error.reset and world.read[world.holder] == error.reset and not (listed and not hit.get("unsure")):
            return "an account's own limit, naming its reset, wasn't believed"
        if not (listed or passed) and not (error.at <= changed and changed == world.traded):
            return "a stopped session was forgotten"
    return None


def explore(depth):
    """How many states were seen, and each rule broken with the shortest events that break it."""
    soon, late = START + DAY, START + 3 * DAY + 7200
    starts = [World(START, 0, read, (soon, late), full, (), (), ((0, None), (0, None)), None)
              for read in ((soon, late), (soon, None), (None, late), (None, None)) for full in ((True, False), (True, True))]
    came, edge, found = dict.fromkeys(starts), starts, {}
    for _ in range(depth):
        reached = []
        for world in edge:
            after, limits = look(world)
            rule = broken(world, after, limits)
            if rule and rule not in found:
                trail, at = [], world
                while came[at]:
                    at, event = came[at]
                    trail.insert(0, event)
                found[rule] = trail
            for event, reaches in [("Side A looks", after), *events(world)]:
                if reaches not in came:
                    came[reaches] = world, event
                    reached.append(reaches)
        edge = reached
    return len(came), found


class LimitProof(unittest.TestCase):
    def test_no_order_of_events_blames_an_account_for_anothers_limit(self):
        states, found = explore(5)
        self.assertEqual(found, {})
        self.assertGreater(states, 50_000)

    def test_the_rules_catch_the_bug_they_are_for(self):
        """28 December 2026: only a trade counted as a change of login, so a `/login` handed on the last account's limit."""
        with patch.object(bridge, "note_slot_owners"), \
                patch.object(bridge, "whose_limit", lambda tail, account, changed, resets: "previous" if tail.limit["at"] <= changed else "own"):
            _, found = explore(3)
        shortest = found["an account was called full, for sure, by another account's error"]
        self.assertEqual(set(shortest), {"A's limit stops s0", "/login B"})  # a session on its old login gets there in the other order

    def test_every_reset_a_reply_can_name_is_read_back(self):
        """Claude Code's wording for each hour of a year, sent up to a week ahead, over both clock changes."""
        zone = ZoneInfo("America/Los_Angeles")
        first = calendar.timegm((2026, 9, 1, 0, 0, 0))
        for hour in range(0, 365 * 24):
            reset = first + hour * 3600 + (hour % 6) * 600
            local = datetime.datetime.fromtimestamp(reset, zone)
            if local.fold or local.replace(fold=1).utcoffset() != local.utcoffset():
                continue  # the hour a clock change repeats has two readings; the usage read settles that one
            clock = f"{local.hour % 12 or 12}{f':{local.minute:02}' if local.minute else ''}{'am' if local.hour < 12 else 'pm'} (America/Los_Angeles)"
            ahead = (hour % 167 + 1) * 3600
            self.assertEqual(bridge.named_reset(f"resets {bridge.MONTHS[local.month - 1].title()} {local.day} at {clock}", reset - ahead), reset)
            if ahead < 23 * 3600:
                self.assertEqual(bridge.named_reset(f"resets {clock}", reset - ahead), reset)


if __name__ == "__main__":
    unittest.main()
