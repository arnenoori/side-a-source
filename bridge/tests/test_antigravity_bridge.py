"""Sanitized agy fixtures. Every CLI child is a local stand-in."""
from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import antigravity_bridge as agy
import hosting
import island_hook
import setup
import sidea_bridge as bridge

USAGE = """{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
  {"name":"Gemini Models","buckets":[
    {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.639,"reset_time":"2026-12-10T03:56:21Z"},
    {"id":"gemini-5h","window":"5h","remaining_fraction":1.1,"reset_time":-1}]},
  {"name":"Claude and GPT models","buckets":[
    {"id":"claude-gpt-5h","window":"5h","remaining_fraction":-0.1,"reset_time":"2026-12-04T08:00:00.125+01:00"},
    {"id":"claude-gpt-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}
]}}}"""

MODELS = """Fetching available models...
gemini-4-carbon-high\tGemini 4 Carbon (High)
gemini-pro-orchestrator-argon\tGemini Pro Orchestrator (Argon)
gemini-4-carbon-low\tGemini 4 Carbon - Low
gemini-4-carbon-xhigh\tGemini 4 Carbon (Extra high)
gemini-4-carbon-max\tGemini 4 Carbon Max
gemini-4-carbon-medium\tGemini 4 Carbon (Medium)
gemini-4-carbon-max\tDuplicate
"""

MODEL_OPTIONS = [
    {"id": "gemini-4-carbon", "title": "Gemini 4 Carbon", "agent": "antigravity", "efforts": ["low", "medium", "high", "xhigh", "max"]},
    {"id": "gemini-pro-orchestrator-argon", "title": "Gemini Pro Orchestrator (Argon)", "agent": "antigravity", "efforts": []},
]

ACCOUNT_ID = "ec33ebf9-0cba-4100-8142-c61503f6c587"
LOCAL_CONVERSATION = "5d7957ea-36da-42e0-a523-2968c06b0ea4"
HOOK_PAYLOAD = {"hookEventName": "PreToolUse", "toolCall": {"name": "read_file", "args": {"Path": "notes.md"}},
                "sessionId": ACCOUNT_ID, "cwd": "/workspace/alex"}

FAKE_AGY = r"""
import json, os, pathlib, sys

args = sys.argv[1:]
if args == ["--version"]:
    print("agy 1.5.24")
    sys.exit()
assert "GEMINI_API_KEY" not in os.environ
profile = os.environ.get("GEMINI_HOME")
if profile and args[0] != "-i":
    assert (pathlib.Path(os.environ["HOME"]) / ".gemini").resolve() == pathlib.Path(profile).resolve()
    assert os.environ["SSH_CONNECTION"]
folder = pathlib.Path(profile or pathlib.Path(os.environ["HOME"]) / ".gemini") / "antigravity-cli"
noted, saved = folder / "user_email", folder / "login"
older = (pathlib.Path(sys.argv[0]).parent / "agy-is-older").exists()
if args == ["login", "--status"]:
    with open(pathlib.Path(sys.argv[0]).parent / "asked", "a") as asked:
        asked.write("x")
    if older:
        sys.exit("Error: unexpected argument \"login\".")
    if not saved.exists():
        sys.exit("Error: not signed in; run 'agy login' to sign in")
    print(f"Signed in as {saved.read_text()} (Google OAuth).")
elif args == ["usage", "--json"]:
    print(USAGE)
elif args == ["models"]:
    print(MODELS)
elif args == ["conversations", "list", "--limit", "0"]:
    print("ID\tTitle")
    print(CONVERSATION + "\tA fictional conversation")
elif args[0] == "acp":
    assert pathlib.Path(args[2]).resolve() == pathlib.Path(profile).resolve()
    assert args[1] == "--gemini-dir"
    email = noted if older else saved
    if args[3:] == ["--login"]:
        email.parent.mkdir(parents=True, exist_ok=True)
        email.write_text("alex@example.com")
    else:
        for line in sys.stdin:
            message = json.loads(line)
            assert message["jsonrpc"] == "2.0"
            if message["method"] == "initialize":
                reply = {"protocolVersion": 1, "agentCapabilities": {"auth": {"logout": {}}}}
            else:
                assert message["method"] == "logout"
                email.unlink()
                reply = None
            print(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": reply}), flush=True)
elif args[0] == "-i":
    print(json.dumps({"argv": args, "home": os.environ["HOME"]}))
else:
    sys.exit(4)
"""


class AntigravityBridgeTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name)
        self.home = self.base / "home with spaces"
        self.root = self.base / "Side A"
        self.profile = self.root / "profiles" / ACCOUNT_ID
        self.binary = self.home / ".local/bin/agy"
        self.binary.parent.mkdir(parents=True)
        self.root.mkdir()
        self.binary.write_text(f"#!{sys.executable}\nUSAGE = {USAGE!r}\nMODELS = {MODELS!r}\nCONVERSATION = {ACCOUNT_ID!r}\n"+FAKE_AGY)
        self.binary.chmod(0o700)
        # Stands in for the Keychain, which only says when a login was saved.
        tools = self.base / "tools"
        tools.mkdir()
        self.keychain = self.base / "keychain"
        (tools / "security").write_text(f"#!/bin/sh\ncat '{self.keychain}' 2>/dev/null || exit 44\n")
        (tools / "security").chmod(0o700)
        self.env = {**os.environ, "HOME": str(self.home), "PATH": f"{tools}:{os.environ['PATH']}", "GEMINI_HOME": str(self.base / "unrelated"), "GEMINI_API_KEY": "fixture-key"}
        environment = patch.dict(os.environ, self.env, clear=True)
        environment.start()
        self.addCleanup(environment.stop)
        (self.root / "config.json").write_text(json.dumps({"accounts": [{"id": ACCOUNT_ID, "provider": "antigravity"}]}))

    def signs_in(self, email, saved="20261229175204Z"):
        """`agy login`, typed in a terminal."""
        login = self.home / ".gemini/antigravity-cli/login"
        login.parent.mkdir(parents=True, exist_ok=True)
        login.write_text(email)
        self.keychain.write_text(f'    "mdat"<timedate>=0x00  "{saved}"\n'.replace("0x00", f"0x{saved.encode().hex()}"))

    def times_asked(self):
        asked = self.binary.parent / "asked"
        return len(asked.read_text()) if asked.exists() else 0

    def started(self, *args):
        """What a command of the bridge prints, started as the app starts it."""
        result = subprocess.run([sys.executable, bridge.__file__, "--root", str(self.root), *args],
                                capture_output=True, text=True, timeout=30, env=self.env, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        return json.loads(result.stdout) if result.stdout else None

    def cli(self, *args):
        """The same command in this process, which keeps its own signals, process group and umask."""
        output = io.StringIO()
        with patch.object(sys, "argv", [bridge.__file__, "--root", str(self.root), *args]), patch.object(bridge.signal, "signal"), \
                patch.object(bridge.os, "setpgid"), patch.object(bridge.os, "umask"), contextlib.redirect_stdout(output):
            try:
                bridge.main()
            except SystemExit as ended:
                self.assertFalse(ended.code)
        return json.loads(output.getvalue()) if output.getvalue() else None

    def test_usage_contract(self):
        parsed = agy.parse_usage(USAGE)
        self.assertFalse(parsed["stale"])
        windows = parsed["windows"]
        self.assertEqual([window["id"] for window in windows],
                         ["five_hour", "seven_day", "gemini-weekly", "gemini-5h", "claude-gpt-5h", "claude-gpt-weekly"])
        self.assertEqual([window["label"] for window in windows],
                         ["5-hour", "Weekly", "Gemini Weekly", "Gemini 5h", "Claude/GPT 5h", "Claude/GPT Weekly"])
        self.assertEqual(windows[0]["percent"], 100)
        self.assertEqual(windows[0]["resetsAt"], 1796367600.125)
        self.assertAlmostEqual(windows[1]["percent"], 36.1)
        self.assertEqual(windows[1]["resetsAt"], 1796874981)
        self.assertEqual(windows[3]["percent"], 0)
        self.assertNotIn("resetsAt", windows[3])
        self.assertNotIn("resetsAt", windows[-1])
        self.assertEqual(agy.usage(self.profile), parsed)
        with self.assertRaisesRegex(ValueError, "status FAILED"):
            agy.parse_usage('{"status":"FAILED","command":null}')
        for invalid in ("{", "[]", '{"status":"SUCCESS","command":{}}', USAGE.replace("0.639", "true"),
                        USAGE.replace("1970-01-01T00:00:00Z", "2026-02-30T00:00:00Z"),
                        USAGE.replace("1970-01-01T00:00:00Z", "2026-12-10T03:56:21+00:60")):
            with self.subTest(invalid=invalid), self.assertRaisesRegex(ValueError, "malformed usage"):
                agy.parse_usage(invalid)

    def test_model_contract_and_binary_resolution(self):
        self.assertEqual(agy.parse_models(MODELS), MODEL_OPTIONS)
        self.assertEqual(agy.models(self.profile), MODEL_OPTIONS)
        self.assertEqual(agy.find_agy(), str(self.binary))
        self.assertEqual(agy.agy_version(), "1.5.24")
        override = self.base / "other-agy"
        override.symlink_to(self.binary)
        self.assertEqual(agy.find_agy(override), str(override))
        self.assertEqual(agy.find_agy(self.base / "missing"), str(self.binary))

    def test_cli_routes_profiles_adoption_usage_models_and_hosting(self):
        self.assertEqual(bridge.provider_of({"provider": "antigravity"}), "antigravity")
        self.assertEqual(self.started("models", "--agent", "antigravity"), MODEL_OPTIONS)
        self.assertEqual(self.cli("models", ACCOUNT_ID), MODEL_OPTIONS)
        self.assertEqual(self.cli("usage", ACCOUNT_ID), agy.parse_usage(USAGE))
        self.assertIsNone(self.started("login", ACCOUNT_ID))
        self.assertEqual(self.cli("status", ACCOUNT_ID),
                         {"loggedIn": True, "email": "alex@example.com", "authMethod": "oauth-personal"})
        launch = self.cli("hosting", "antigravity-env", ACCOUNT_ID)
        self.assertEqual(launch["args"], [])
        self.assertEqual(Path(launch["env"]["GEMINI_HOME"]), self.profile.resolve())
        self.assertEqual((Path(launch["env"]["SIDE_A_AGY_HOME"]) / ".gemini").resolve(), self.profile.resolve())
        self.assertEqual(self.cli("hosting", "antigravity-env", ACCOUNT_ID), launch)
        self.assertIsNone(self.cli("logout", ACCOUNT_ID))
        self.assertFalse((self.profile / "antigravity-cli/login").exists())

        self.signs_in("alex@example.com")
        self.assertEqual(self.cli("adopt", ACCOUNT_ID), {"email": "alex@example.com"})
        self.assertEqual(self.cli("status", ACCOUNT_ID)["email"], "alex@example.com")
        self.assertEqual(self.cli("hosting", "antigravity-env", ACCOUNT_ID), {"args": [], "env": {"GEMINI_HOME": str(self.home / ".gemini")}})
        self.assertIsNone(self.cli("logout", ACCOUNT_ID))
        self.assertEqual((self.home / ".gemini/antigravity-cli/login").read_text(), "alex@example.com")

    def test_the_login_agy_uses_is_found_and_asked_about_only_when_it_changed(self):
        self.assertEqual(self.started("antigravity-login"), {"email": ""})
        # Signing in shows at once, though nobody was there a moment ago.
        self.signs_in("alex@example.com")
        for _ in range(3):
            self.assertEqual(self.cli("antigravity-login"), {"email": "alex@example.com"})
        self.assertEqual(self.times_asked(), 2)
        self.signs_in("sam@example.com", saved="20261229180000Z")
        self.assertEqual(self.cli("antigravity-login"), {"email": "sam@example.com"})
        self.assertEqual(self.times_asked(), 3)
        # A login kept in a file shows no date, so it is asked about again after a while.
        kept = self.root / "runtime/antigravity-login.json"
        self.assertEqual(kept.stat().st_mode & 0o777, 0o600)
        for seconds, asked in ((3000, 3), (3700, 4)):
            kept.write_text(json.dumps({**json.loads(kept.read_text()), "at": agy.time.time() - seconds}))
            self.cli("antigravity-login")
            self.assertEqual(self.times_asked(), asked)
        self.binary.unlink()
        with patch.object(agy, "find_agy", return_value=None):
            self.assertEqual(self.cli("antigravity-login"), {"email": ""})

    def test_an_older_agy_is_known_by_the_email_it_notes(self):
        (self.binary.parent / "agy-is-older").touch()
        noted = self.home / ".gemini/antigravity-cli/user_email"
        noted.parent.mkdir(parents=True)
        noted.write_text("alex@example.com\n")
        self.assertEqual(self.cli("antigravity-login"), {"email": "alex@example.com"})
        self.assertEqual(self.cli("adopt", ACCOUNT_ID), {"email": "alex@example.com"})
        self.assertTrue(self.cli("status", ACCOUNT_ID)["loggedIn"])

    def test_an_adopted_account_never_shows_the_limits_of_the_account_agy_changed_to(self):
        self.signs_in("alex@example.com")
        self.cli("adopt", ACCOUNT_ID)
        self.assertEqual(self.cli("usage", ACCOUNT_ID), agy.parse_usage(USAGE))
        self.signs_in("sam@example.com", saved="20261229180000Z")
        for command in (("usage", ACCOUNT_ID), ("status", ACCOUNT_ID), ("models", ACCOUNT_ID), ("hosting", "antigravity-env", ACCOUNT_ID)):
            with self.subTest(command=command), self.assertRaises(bridge.SignInAgain) as refused:
                self.cli(*command)
            self.assertEqual(refused.exception.replaced_by, "sam@example.com")
        # Changed back, it reads again; changed while it is read, that reading is dropped.
        self.signs_in("Alex@example.com", saved="20261229190000Z")
        self.assertEqual(self.cli("usage", ACCOUNT_ID), agy.parse_usage(USAGE))
        read = agy.usage

        def changed_meanwhile(profile):
            self.signs_in("sam@example.com", saved="20261229200000Z")
            return read(profile)
        with patch.object(agy, "usage", changed_meanwhile), self.assertRaises(bridge.SignInAgain):
            self.cli("usage", ACCOUNT_ID)
        # Signing in to it again gives it a login of its own.
        self.assertIsNone(self.started("login", ACCOUNT_ID))
        self.assertEqual(self.cli("usage", ACCOUNT_ID), agy.parse_usage(USAGE))
        self.assertTrue(self.cli("status", ACCOUNT_ID)["loggedIn"])

    def test_a_signed_out_account_asks_for_a_sign_in(self):
        self.assertEqual(self.cli("status", ACCOUNT_ID), {"loggedIn": False, "email": "", "authMethod": ""})
        self.assertEqual(bridge.failure_line(agy.SignedOut("Sign in.")), "Side A[signin]: Sign in.")

    def test_merges_cli_and_brain_conversations_without_reading_transcripts(self):
        brain = self.profile / "antigravity/brain"
        (brain / ACCOUNT_ID).mkdir(parents=True)
        (brain / LOCAL_CONVERSATION).mkdir()
        (brain / "notes").mkdir()
        self.assertEqual(agy.list_conversations(self.profile),
                         [{"id": ACCOUNT_ID, "path": str(brain / ACCOUNT_ID)},
                          {"id": LOCAL_CONVERSATION, "path": str(brain / LOCAL_CONVERSATION)}])
        with patch.object(agy, "run_command", side_effect=OSError("offline")):
            self.assertEqual({row["id"] for row in agy.list_conversations(self.profile)}, {ACCOUNT_ID, LOCAL_CONVERSATION})

    def test_hooks_are_idempotent_isolated_and_listed_in_setup(self):
        user = {"format": {"PostToolUse": [{"matcher": "write_file", "hooks": [{"command": "format-notes"}]}]}}
        default = self.home / ".gemini/config/hooks.json"
        default.parent.mkdir(parents=True)
        default.write_text(json.dumps(user))
        codex = self.home / ".codex/hooks.json"
        codex.parent.mkdir()
        codex.write_text('{"hooks":{}}')
        old_codex = codex.read_bytes()
        self.assertTrue(self.cli("island", "on", "--agent", "antigravity")["antigravity"])
        installed = default.read_bytes()
        value = json.loads(installed)
        self.assertEqual(value["format"], user["format"])
        self.assertEqual(set(value["side-a-island"]), {"PreToolUse", "PostToolUse", "Stop"})
        self.assertEqual(codex.read_bytes(), old_codex)
        stamp = default.stat().st_mtime_ns
        self.assertTrue(self.cli("island", "sync", "--agent", "antigravity")["antigravity"])
        self.assertEqual(default.stat().st_mtime_ns, stamp)
        self.assertTrue(self.cli("island", "status", "--agent", "antigravity")["antigravity"])
        self.assertTrue(self.cli("island", "on", "--gemini-home", str(self.profile), "--permission-only")["antigravity"])
        self.assertEqual(set(json.loads(agy.hooks_path(self.profile).read_text())["side-a-island"]), {"PreToolUse"})
        self.assertTrue(agy.hooks_status(self.profile))
        self.assertEqual(default.read_bytes(), installed)
        with patch.object(setup, "find_binary", return_value=None):
            overview = setup.overview()
        self.assertIn({"name": "agy", "path": str(self.binary), "version": "1.5.24"}, overview["tools"])
        hooks = [hook for hook in overview["hooks"] if hook["agent"] == "antigravity"]
        self.assertEqual({hook["event"] for hook in hooks if hook["sideA"] == "Notch"}, {"PreToolUse", "PostToolUse", "Stop"})
        self.assertFalse(self.cli("island", "off", "--agent", "antigravity")["antigravity"])
        self.assertEqual(json.loads(default.read_text()), user)
        self.assertTrue(agy.hooks_status(self.profile))
        self.assertFalse(agy.install_hooks(False, self.profile))
        self.assertFalse(agy.install_hooks(False, self.profile))

    def test_malformed_hooks_are_backed_up_and_left_in_place(self):
        path = agy.hooks_path(self.profile)
        path.parent.mkdir(parents=True)
        for bad in (b'{"alex":', b"[]", b'{"alex":1,"alex":2}', b"\xff"):
            with self.subTest(bad=bad):
                path.write_bytes(bad)
                self.assertFalse(agy.hooks_status(self.profile))
                with self.assertRaisesRegex(ValueError, "saved a backup"):
                    agy.install_hooks(True, self.profile)
                self.assertEqual(path.read_bytes(), bad)
                self.assertIn(bad, [backup.read_bytes() for backup in path.parent.glob("hooks.json.broken-*")])

    @unittest.skipUnless(Path("/bin/zsh").is_file(), "Requires the hosted-session launcher shell")
    def test_launcher_runs_the_discovered_agy_with_a_prompt_as_one_argument(self):
        tmux = self.base / "fake tmux"
        tmux.write_text('#!/bin/sh\ncase "$*" in *has-session*) exit 1;; esac\nexit 0\n')
        tmux.chmod(0o700)
        with patch.object(hosting, "find_tmux", return_value=str(tmux)), patch.object(hosting.hostos, "has_launcher", return_value=True):
            hosting.install(self.root)
        self.assertEqual((self.root / "runtime/agy-path").read_text().strip(), str(self.binary))
        self.assertEqual((self.root / "runtime/sidea-tmux").read_text(), hosting.LAUNCHER)
        prompt = self.root / "runtime/prompt.txt"
        text = '--not-a-flag "quoted"\nsecond line; $HOME'
        prompt.write_text(text)
        launcher = self.root / "runtime/sidea-tmux"
        result = subprocess.run([str(launcher), "host", "antigravity", "--detach", "--cwd", str(self.root),
                                 "--prompt-file", str(prompt), "--"], capture_output=True, text=True, timeout=5, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        path = self.root / "runtime/hosted" / result.stdout.strip() / "launch.zsh"
        launch = self.cli("hosting", "antigravity-env", ACCOUNT_ID)
        process = subprocess.run(["/bin/zsh", "-f", str(path)], env={**self.env, **launch["env"]},
                                 capture_output=True, text=True, timeout=5, check=False)
        self.assertEqual(process.returncode, 0, process.stderr)
        self.assertEqual(json.loads(process.stdout), {"argv": ["-i", text], "home": launch["env"]["SIDE_A_AGY_HOME"]})
        self.assertFalse(prompt.exists())


class AntigravityHookTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(folder.cleanup)
        self.path = str(Path(folder.name) / "island.sock")

    def listener(self):
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(server.close)
        server.bind(self.path)
        server.settimeout(5)
        server.listen()
        return server

    def run_hook(self, payload, *, by_environment=False):
        args = [self.path] if by_environment else ["--agent", "antigravity", self.path]
        env = {**os.environ, "SIDE_A_AGENT": "antigravity"} if by_environment else None
        process = subprocess.Popen([sys.executable, island_hook.__file__, *args], env=env, stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.addCleanup(self.close_hook, process)
        process.stdin.write(json.dumps(payload).encode())
        process.stdin.close()
        process.stdin = None
        return process

    @staticmethod
    def close_hook(process):
        if process.poll() is None:
            process.kill()
        process.communicate(timeout=3)

    def test_nested_allow_and_snake_case_deny(self):
        server = self.listener()
        normalized = {"tool_name": "read_file", "tool_input": {"Path": "notes.md"}, "session_id": ACCOUNT_ID,
                      "cwd": "/workspace/alex", "hook_event_name": "PreToolUse"}
        for payload, answer, expected in [
            (HOOK_PAYLOAD, {"behavior": "allow"}, {"decision": "allow"}),
            (normalized, {"behavior": "deny", "message": "Alex declined."}, {"decision": "deny", "reason": "Alex declined."})
        ]:
            with self.subTest(expected=expected):
                process = self.run_hook(payload, by_environment=payload is normalized)
                conn, _ = server.accept()
                with conn, conn.makefile("rb") as stream:
                    conn.settimeout(3)
                    message = json.loads(stream.readline())
                    conn.sendall(json.dumps(answer).encode() + b"\n")
                stdout, stderr = process.communicate(timeout=3)
                self.assertEqual((process.returncode, stderr), (0, b""))
                self.assertEqual(json.loads(stdout), expected)
                self.assertEqual(message["agent"], "antigravity")
                self.assertEqual(message["request"], normalized)

    def test_stop_sends_conversation_id_without_requesting_a_decision(self):
        server = self.listener()
        process = self.run_hook({"hookEventName": "Stop", "conversationId": ACCOUNT_ID, "cwd": "/workspace/alex", "fullyIdle": True})
        conn, _ = server.accept()
        with conn, conn.makefile("rb") as stream:
            conn.settimeout(3)
            message = json.loads(stream.readline())
        self.assertEqual(message["request"]["session_id"], ACCOUNT_ID)
        self.assertEqual(message["request"]["hook_event_name"], "Stop")
        self.assertEqual(process.communicate(timeout=3), (b"", b""))

    def test_offline_refused_and_unanswered_leave_stdout_empty(self):
        self.assertEqual(self.run_hook(HOOK_PAYLOAD).communicate(timeout=3), (b"", b""))
        self.listener().close()
        self.assertEqual(self.run_hook(HOOK_PAYLOAD).communicate(timeout=3), (b"", b""))

        Path(self.path).unlink()
        with self.listener(), patch.object(island_hook, "ANTIGRAVITY_ANSWER_TIMEOUT", 0.01), patch("sys.stdin", io.StringIO(json.dumps(HOOK_PAYLOAD))):
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                island_hook.main([self.path, "--agent", "antigravity"])
            self.assertEqual(output.getvalue(), "")
