import json
from pathlib import Path
import threading
import unittest
from unittest.mock import Mock, patch

import transport


def rpc(method, params=None):
    return json.dumps({"jsonrpc": "2.0", "id": 0, "method": method, "params": params or {}}).encode()


def call(tool, **args):
    return rpc("tools/call", {"name": tool, "arguments": args})


START = {"computer": "one", "project": "/work/site", "agent": "claude", "prompt": "Review it",
         "requestId": "7176b496-621e-46f8-88af-7b9053efeccc"}
SEND = {"computer": "one", "thread": "sa-test", "sessionId": "current", "text": "Finish this",
        "requestId": "b498587a-ce50-4b03-9323-d12870b81e99"}


class TransportTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.grants = {"one": True, "two": False}
        self.active = Mock(return_value=True)
        self.record = Mock()
        self.ask = self.enterContext(patch.object(transport.mcp, "ask", return_value={"thread": "sa-test"}))
        self.root = Path("/example")

    async def request(self, body):
        return await transport.dispatch(body, self.root, self.grants, "test", self.active, self.record)

    async def test_protocol_and_catalog(self):
        status, reply = await self.request(rpc("initialize", {"protocolVersion": "2025-06-18"}))
        self.assertEqual(status, 200)
        self.assertEqual(reply["result"]["protocolVersion"], "2025-06-18")
        self.assertEqual(await self.request(rpc("ping")), (200, {"jsonrpc": "2.0", "id": 0, "result": {}}))
        notice = b'{"jsonrpc":"2.0","method":"notifications/initialized"}'
        self.assertEqual(await self.request(notice), (202, None))
        self.assertEqual(await self.request(call("sidea_start", **START).replace(b'"id": 0, ', b'')), (202, None))
        _, reply = await self.request(rpc("tools/list"))
        tools = reply["result"]["tools"]
        self.assertEqual(len(tools), 6)
        for tool in tools:
            scopes = ["sidea.read"] if tool["annotations"]["readOnlyHint"] else ["sidea.read", "sidea.control"]
            self.assertEqual(tool["_meta"]["securitySchemes"], [{"type": "oauth2", "scopes": scopes}])
        self.grants["one"] = False
        _, reply = await self.request(rpc("tools/list"))
        self.assertEqual([tool["name"] for tool in reply["result"]["tools"]],
                         ["sidea_computers", "sidea_projects", "sidea_sessions", "sidea_status"])
        self.assertIn("error", (await self.request(call("sidea_start", **START)))[1])
        self.ask.assert_not_called()

    async def test_discovery_intersects_app_and_grant_in_both_encodings(self):
        self.ask.return_value = {"computers": [{"computer": "one", "name": "A", "access": "read"},
                                               {"computer": "two", "name": "B", "access": "control"},
                                               {"computer": "three", "name": "Private", "access": "control"}]}
        _, reply = await self.request(call("sidea_computers"))
        expected = {"computers": [{"computer": "one", "name": "A", "access": "read"}, {"computer": "two", "name": "B", "access": "read"}]}
        self.assertEqual(reply["result"]["structuredContent"], expected)
        self.assertEqual(json.loads(reply["result"]["content"][0]["text"]), expected)
        self.assertNotIn("Private", json.dumps(reply))

    async def test_refuse_ungranted_and_malformed_calls_before_socket(self):
        for body in [call("sidea_sessions", computer="other"), call("sidea_projects", computer=["one"]),
                     call("sidea_status", computer="One", thread="sa-one"),
                     call("sidea_start", **{**START, "computer": "two"}), call("sidea_send", **{**SEND, "computer": "two"}),
                     call("sidea_start", **{**START, "agent": "other"}), call("sidea_send", **{**SEND, "requestId": "bad"}),
                     call("sidea_computers", toolName="sidea_start"), rpc("tools/call", {"name": ["sidea_start"]}),
                     call("sidea_start", **START).replace(b'"computer":', b'"computer":"two", "computer":')]:
            _, reply = await self.request(body)
            self.assertIn("error", reply)
        self.ask.assert_not_called()
        self.record.assert_not_called()

    async def test_no_socket_for_bad_framing(self):
        for body in (b'invalid', b'{}', b'[]', b'{"jsonrpc":"2.0","method":"ping","id":true}',
                     call("sidea_start", **START).replace(b'"Review it"', b'"\\ud800"')):
            self.assertEqual((await self.request(body))[0], 400)
        self.assertEqual(await self.request(b'x' * (transport.MAX_INPUT + 1)), (413, None))
        self.ask.assert_not_called()

    async def test_authorized_writes_off_event_loop_record_only_action_and_outcome(self):
        main = threading.get_ident()

        def launch(root, command):
            self.assertNotEqual(threading.get_ident(), main)
            self.assertEqual(command, {"tool": "sidea_start", **START})
            return {"thread": "sa-test"}

        self.ask.side_effect = launch
        _, reply = await self.request(call("sidea_start", **START))
        self.assertEqual(reply["result"]["structuredContent"], {"thread": "sa-test"})
        self.record.assert_called_once_with("sidea_start", "one", "accepted")
        self.ask.side_effect = transport.mcp.ToolError("Session not available")
        _, reply = await self.request(call("sidea_send", **SEND))
        self.assertTrue(reply["result"]["isError"])
        self.record.assert_called_with("sidea_send", "one", "failed")
        self.assertEqual(self.ask.call_count, 2)

    async def test_revocation_while_queued_or_waiting_for_response(self):
        self.active.side_effect = [True, False]
        self.assertEqual(await self.request(call("sidea_send", **SEND)), (401, None))
        self.ask.assert_not_called()
        self.active.side_effect = [True, True, False]
        self.assertEqual(await self.request(call("sidea_sessions", computer="two")), (401, None))
        self.ask.assert_called_once_with(self.root, {"tool": "sidea_sessions", "computer": "two"})
        self.record.assert_not_called()
