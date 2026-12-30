"""Real TLS and Unix sockets, temporary CA, synthetic browser, no external connection."""
import asyncio
from base64 import urlsafe_b64encode
from hashlib import sha256
import json
from pathlib import Path
import re
from secrets import token_urlsafe
import ssl
import tempfile
import unittest
from urllib.parse import parse_qs, urlsplit
import uuid

from aiohttp import ClientSession, TCPConnector, web
import trustme

from gateway import Gateway
from main import admin_path, command, management, origin, tls
from oauth import CALLBACKS


class GatewayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.calls = []
        path = self.root / "runtime/cli/app.sock"
        path.parent.mkdir(mode=0o700, parents=True)
        app = await asyncio.start_unix_server(self.app_command, path=str(path))
        await self.enterAsyncContext(app)
        ca = trustme.CA()
        cert = ca.issue_cert("127.0.0.1")
        cert.private_key_pem.write_to_path(self.root / "key")
        cert.cert_chain_pems[0].write_to_path(self.root / "cert")
        # Bind first so every metadata and token check exercises the same fixed public origin.
        import socket
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        self.issuer = origin(f"https://127.0.0.1:{listener.getsockname()[1]}")
        self.gateway = Gateway(self.issuer, self.root, "test")
        await self.enterAsyncContext(management(self.gateway))
        runner = web.AppRunner(self.gateway.app(), access_log=None)
        await runner.setup()
        self.addAsyncCleanup(runner.cleanup)
        await web.SockSite(runner, listener, ssl_context=tls(self.root / "cert", self.root / "key")).start()
        trust = ssl.create_default_context()
        ca.configure_trust(trust)
        self.client = await self.enterAsyncContext(ClientSession(self.issuer, connector=TCPConnector(ssl=trust)))

    async def app_command(self, reader, writer):
        line = await reader.readline()
        self.assertTrue(line.startswith(b"mcp "))
        args = json.loads(line[4:])
        self.calls.append(args)
        if args["tool"] == "sidea_computers":
            result = {"computers": [{"computer": "local", "name": "Studio", "access": "control"},
                                    {"computer": "spare", "name": "Hidden", "access": "control"}]}
        else:
            result = {"thread": "sa-site"}
        writer.write(json.dumps({"result": result}).encode() + b"\n")
        await writer.drain()
        writer.close()

    async def connect(self, callback, permission):
        registered = await self.client.post("/register", json={"redirect_uris": [callback], "token_endpoint_auth_method": "none"})
        self.assertEqual(registered.status, 201)
        client = (await registered.json())["client_id"]
        verifier = token_urlsafe(48)
        challenge = urlsafe_b64encode(sha256(verifier.encode()).digest()).decode().rstrip("=")
        resource = self.issuer + "/mcp"
        params = {"client_id": client, "redirect_uri": callback, "state": "space + slash/&", "response_type": "code",
                  "code_challenge_method": "S256", "code_challenge": challenge, "resource": resource,
                  "scope": "sidea.read sidea.control offline_access"}
        visit = await self.client.get("/authorize", params=params)
        page = await visit.text()
        self.assertEqual(visit.status, 200, page)
        self.assertIn(CALLBACKS[callback], page)
        self.assertNotIn("Studio", page)
        self.assertEqual(visit.headers["Cache-Control"], "no-store")

        def nonce(html):
            return re.search('name="nonce" value="([^"]+)"', html).group(1)

        code = (await command(self.root, "pair"))["code"]
        form = {"nonce": nonce(page), "code": code, "decision": "allow"}
        choices = await self.client.post("/consent", data=form, headers={"Origin": self.issuer})
        selection = await choices.text()
        self.assertIn("Studio", selection)
        self.assertNotIn(code, selection)
        approved = await self.client.post("/consent", headers={"Origin": self.issuer}, allow_redirects=False,
                                          data={"nonce": nonce(selection), "decision": "allow", "access0": permission, "access1": "off"})
        self.assertEqual(approved.status, 303)
        location = approved.headers["Location"]
        self.assertEqual(location.split("?")[0], callback)
        result = parse_qs(urlsplit(location).query)
        self.assertEqual(result["iss"], [self.issuer])
        self.assertEqual(result["state"], [params["state"]])
        token = await self.client.post("/token", data={"client_id": client, "grant_type": "authorization_code", "resource": resource,
                                                       "redirect_uri": callback, "code": result["code"][0], "code_verifier": verifier})
        self.assertEqual(token.status, 200)
        return client, await token.json()

    async def rpc(self, token, method, params=None):
        return await self.client.post("/mcp", json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}},
                                      headers={"Authorization": "Bearer " + token, "Accept": "application/json, text/event-stream"})

    async def test_discovery_and_boundaries(self):
        challenge = await self.client.post("/mcp", json={})
        self.assertEqual(challenge.status, 401)
        metadata = "/.well-known/oauth-protected-resource/mcp"
        self.assertIn(self.issuer + metadata, challenge.headers["WWW-Authenticate"])
        resource = await (await self.client.get(metadata)).json()
        self.assertEqual(resource["resource"], self.issuer + "/mcp")
        self.assertEqual(resource["authorization_servers"], [self.issuer])
        server = await (await self.client.get("/.well-known/oauth-authorization-server")).json()
        self.assertEqual(server["issuer"], self.issuer)
        self.assertEqual(server["code_challenge_methods_supported"], ["S256"])
        self.assertEqual((await self.client.get("/admin")).status, 404)
        self.assertEqual((await self.client.post("/consent", headers={"Origin": "https://example.invalid"})).status, 403)
        expired = await self.client.post("/consent", data={"nonce": "expired", "code": "private"})
        self.assertEqual(expired.status, 400)
        self.assertIn("fresh code", await expired.text())
        self.assertNotIn("private", await expired.text())
        self.assertEqual((await self.client.get(metadata, headers={"Host": "example.invalid"})).status, 403)
        self.assertEqual((await self.client.get("/authorize?state=first&state=next")).status, 400)
        self.assertEqual((await self.client.post("/register", json={"redirect_uris": ["https://example.invalid/callback"]})).status, 400)
        self.assertEqual(admin_path(self.root).stat().st_mode & 0o777, 0o600)
        self.assertFalse(self.calls)

    async def test_clients_are_isolated_and_revocable(self):
        _, read = await self.connect("https://chatgpt.com/connector_platform_oauth_redirect", "read")
        client, control = await self.connect("https://claude.ai/api/mcp/auth_callback", "control")
        ro = read["access_token"]
        rw = control["access_token"]
        hello = await self.rpc(ro, "initialize", {"protocolVersion": "2025-11-25"})
        self.assertEqual((await hello.json())["result"]["protocolVersion"], "2025-11-25")
        ready = await self.client.post("/mcp", headers={"Authorization": "Bearer " + rw}, json={"jsonrpc": "2.0", "method": "notifications/initialized"})
        self.assertEqual(ready.status, 202)
        self.assertEqual(await ready.read(), b"")
        for token, count in ((ro, 4), (rw, 6)):
            tools = await (await self.rpc(token, "tools/list")).json()
            self.assertEqual(len(tools["result"]["tools"]), count)
            listing = await (await self.rpc(token, "tools/call", {"name": "sidea_computers"})).text()
            self.assertIn("Studio", listing)
            self.assertNotIn("Hidden", listing)
        args = {"computer": "local", "project": "/work/site", "agent": "claude", "prompt": "Private words", "requestId": str(uuid.uuid4())}
        before = len(self.calls)
        for token, target in ((ro, "local"), (rw, "spare")):
            refusal = await self.rpc(token, "tools/call", {"name": "sidea_start", "arguments": args | {"computer": target}})
            self.assertIn("error", await refusal.json())
        self.assertEqual(len(self.calls), before)
        response = await self.rpc(rw, "tools/call", {"name": "sidea_start", "arguments": args})
        self.assertIn("sa-site", await response.text())
        self.assertEqual(len(self.calls), before + 1)
        audit = await command(self.root, "activity")
        self.assertEqual(audit["activity"][0]["client"], "Claude")
        self.assertNotIn("Private words", str(audit))
        refresh = await self.client.post("/token", data={"client_id": client, "grant_type": "refresh_token", "refresh_token": control["refresh_token"]})
        current = (await refresh.json())["access_token"]
        self.assertEqual((await self.rpc(rw, "ping")).status, 401)
        self.assertEqual((await self.rpc(current, "ping")).status, 200)
        await command(self.root, "disconnect " + audit["activity"][0]["grant"])
        self.assertEqual((await self.rpc(current, "ping")).status, 401)
        self.assertEqual((await self.rpc(ro, "ping")).status, 200)
