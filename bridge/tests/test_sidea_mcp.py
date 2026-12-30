"""Exercise the stdio server through the real launcher and a throwaway app socket."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest

BRIDGE = Path(__file__).parents[1]
LAUNCHER = BRIDGE.parent / "scripts/sidea"
sys.path.insert(0, str(BRIDGE))
import sidea_mcp as mcp  # noqa: E402

START = {"computer": "local", "project": "/work/site", "agent": "codex", "prompt": "Review this\nthen report ✓",
         "requestId": "7176b496-621e-46f8-88af-7b9053efeccc"}
SEND = {"computer": "box", "thread": "sa-one", "sessionId": "current", "text": "Now add tests",
        "requestId": "b498587a-ce50-4b03-9323-d12870b81e99"}


def rpc(method, params=None, identifier=1):
    message = {"jsonrpc": "2.0", "method": method}
    if params is not None:
        message["params"] = params
    if identifier is not None:
        message["id"] = identifier
    return json.dumps(message).encode() + b"\n"


def call(tool, args, identifier=1):
    return rpc("tools/call", {"name": tool, "arguments": args}, identifier)


class MCPTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        path = self.root / "runtime/cli/app.sock"
        path.parent.mkdir(parents=True, mode=0o700)
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(self.listener.close)
        self.listener.bind(str(path))
        self.listener.settimeout(5)

    def launch(self, data, control=False):
        flags = ["--allow-control"] if control else []
        result = subprocess.run([str(LAUNCHER), "mcp", *flags], check=False, input=data, capture_output=True, timeout=10,
                                env={**os.environ, "SIDE_A_ROOT": str(self.root), "SIDE_A_PYTHON": sys.executable})
        self.assertEqual((result.returncode, result.stderr), (0, b""))
        return [json.loads(line) for line in result.stdout.splitlines()]

    def exchange(self, data, replies, control=False):
        self.listener.listen()
        frames = []

        def respond():
            for reply in replies:
                connection, _ = self.listener.accept()
                with connection:
                    connection.settimeout(5)
                    with connection.makefile("rb") as stream:
                        frames.append(stream.readline(65538))
                    connection.sendall(reply)

        with ThreadPoolExecutor(max_workers=1) as executor:
            pending = executor.submit(respond)
            responses = self.launch(data, control)
            pending.result()
        return frames, responses

    def test_handshake_notifications_ping_and_read_only(self):
        data = rpc("initialize", {"protocolVersion": "2025-06-18"}, "hello") + rpc("notifications/initialized", identifier=None)
        data += rpc("ping", identifier=0) + rpc("tools/list", identifier=2) + call("sidea_start", START, 3) + call("sidea_send", SEND, 4)
        hello, ping, catalog, start, send = self.launch(data)
        self.assertEqual(hello["id"], "hello")
        self.assertEqual(hello["result"]["protocolVersion"], "2025-06-18")
        self.assertIn("tools", hello["result"]["capabilities"])
        self.assertEqual(ping, {"jsonrpc": "2.0", "id": 0, "result": {}})
        tools = catalog["result"]["tools"]
        self.assertEqual([t["name"] for t in tools], ["sidea_computers", "sidea_projects", "sidea_sessions", "sidea_status"])
        self.assertTrue(all(t["annotations"]["readOnlyHint"] for t in tools))
        self.assertEqual([start["error"]["code"], send["error"]["code"]], [-32602, -32602])

    def test_control_catalog_and_single_line_wire(self):
        data = rpc("tools/list") + call("sidea_start", START, None) + call("sidea_start", START, 2) + call("sidea_send", SEND, 3)
        frames, (catalog, started, sent) = self.exchange(data, [b'{"result":{"thread":"sa-local"}}\n', b'{"result":{"sent":true}}\n'], True)
        tools = catalog["result"]["tools"]
        self.assertEqual([t["name"] for t in tools if not t["annotations"]["readOnlyHint"]], ["sidea_start", "sidea_send"])
        for entry in tools:
            schema = entry["inputSchema"]
            self.assertFalse(schema["additionalProperties"])
            self.assertEqual(set(schema["required"]), set(schema["properties"]))
        for frame, name, args in zip(frames, ["sidea_start", "sidea_send"], [START, SEND]):
            self.assertTrue(frame.startswith(b"mcp "))
            self.assertEqual(json.loads(frame[4:]), {"tool": name, **args})
        self.assertIn("✓".encode(), frames[0])
        self.assertEqual(started["id"], 2)
        self.assertEqual(json.loads(started["result"]["content"][0]["text"]), {"thread": "sa-local"})
        self.assertEqual(sent["result"]["structuredContent"], {"sent": True})

    def test_invalid_calls_never_reach_app(self):
        invalid = [call("sidea_computers", {"tool": "sidea_send"}), call("sidea_send", {**SEND, "sessionId": " "}),
                   call("sidea_start", {**START, "requestId": "bad"}), call("sidea_start", {**START, "agent": "other"}),
                   call("sidea_start", {**START, "prompt": True}), call("sidea_send", {"computer": "local"}),
                   call("sidea_send", {**SEND, "mode": "keys"}), call("sidea_unknown", {}), call(["sidea_start"], START)]
        replies = self.launch(b"".join(invalid), control=True)
        self.assertEqual([r["error"]["code"] for r in replies], [-32602] * len(invalid))

    def test_errors_and_recovery(self):
        data = b"invalid\n[]\n" + rpc("other") + b"x" * mcp.MAX_INPUT + rpc("ping") + rpc("initialize", {"protocolVersion": "new"})
        replies = self.launch(data)
        self.assertEqual([r["error"]["code"] for r in replies[:-1]], [-32700, -32600, -32601, -32600])
        self.assertEqual(replies[-1]["result"]["protocolVersion"], mcp.PROTOCOLS[0])

    def test_app_errors_and_legacy_app(self):
        call_data = call("sidea_computers", {})
        frames, replies = self.exchange(call_data * 4, [b'{"error":"Computer offline"}\n', b"no Unknown\n", b'{"result":{}}', b"oops\n"])
        self.assertEqual(frames, [b'mcp {"tool":"sidea_computers"}\n'] * 4)
        self.assertTrue(all(r["result"]["isError"] for r in replies))
        self.assertEqual(replies[0]["result"]["content"][0]["text"], "Computer offline")
        self.assertIn("Update", replies[1]["result"]["content"][0]["text"])

    def test_offline_and_command_size(self):
        offline, large = self.launch(call("sidea_status", {"computer": "local", "thread": "sa-one"}) +
                                     call("sidea_start", {**START, "prompt": "a" * mcp.MAX_COMMAND}), True)
        self.assertIn("Open Side A", offline["result"]["content"][0]["text"])
        self.assertIn("Shorten", large["result"]["content"][0]["text"])
