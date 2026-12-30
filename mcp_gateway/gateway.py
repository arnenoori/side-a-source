"""One owner's public MCP resource and OAuth endpoints. Administration lives on a separate Unix socket."""
import asyncio
from collections import deque
from datetime import datetime, timezone
import json
import time
from urllib.parse import parse_qsl, urlsplit

from aiohttp import web

import transport
from consent import Consent
from oauth import SCOPES, OAuth, OAuthError

CSP = ("default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'; "
       "form-action 'self' https://claude.ai https://chatgpt.com")
SECURE = {"Cache-Control": "no-store", "Pragma": "no-cache", "Referrer-Policy": "same-origin",
          "Content-Security-Policy": CSP, "X-Frame-Options": "DENY", "X-Content-Type-Options": "nosniff",
          "Strict-Transport-Security": "max-age=86400"}


def fields(raw):
    pairs = parse_qsl(raw, keep_blank_values=True, strict_parsing=True, max_num_fields=128, errors="strict")
    if len(dict(pairs)) != len(pairs):
        raise ValueError("Repeated field")
    return dict(pairs)


def error(code, status=400, **headers):
    return web.json_response({"error": code}, status=status, headers=headers)


class Gateway:
    def __init__(self, issuer, root, version):
        self.issuer = issuer
        self.authority = urlsplit(issuer).netloc
        self.root = root
        self.version = version
        self.oauth = OAuth(issuer)
        self.consent = Consent()
        self.audit = deque(maxlen=100)
        self.limits = {}
        self.inflight = 0

    def app(self):
        app = web.Application(middlewares=[self.guard], client_max_size=transport.MAX_INPUT + 1,
                              handler_args={"auto_decompress": False, "keepalive_timeout": 15})
        for path in ("/.well-known/oauth-protected-resource/mcp", "/.well-known/oauth-protected-resource"):
            app.router.add_get(path, self.resource)
        app.router.add_get("/.well-known/oauth-authorization-server", self.metadata)
        app.router.add_get("/authorize", self.authorize)
        app.router.add_post("/consent", self.approve)
        app.router.add_post("/register", self.register)
        app.router.add_post("/token", self.token)
        app.router.add_post("/revoke", self.revoke)
        app.router.add_route("*", "/mcp", self.mcp)
        return app

    def limited(self, name, maximum):
        # One owner, including behind a reverse proxy. Never rely on a forwarded address.
        hits = self.limits.setdefault(name, deque())
        now = time.monotonic()
        while hits and hits[0] <= now - 60:
            hits.popleft()
        if len(hits) >= maximum:
            return True
        hits.append(now)
        return False

    @web.middleware
    async def guard(self, request, handler):
        try:
            if (request.headers.getall("Host", []) != [self.authority]
                    or request.headers.getall("Origin", [self.issuer]) != [self.issuer]):
                response = error("invalid_origin", 403)
            elif (len(request.headers.getall("Authorization", [])) > 1 or "Content-Encoding" in request.headers
                  or (request.query_string and request.path != "/authorize")):
                response = error("invalid_request")
            elif request.path in {"/authorize", "/register", "/consent", "/token", "/revoke"} and self.limited(request.path, 60):
                response = error("slow_down", 429, **{"Retry-After": "60"})
            else:
                async with asyncio.timeout(60):
                    response = await handler(request)
        except OAuthError as exc:
            response = error(exc.error, exc.status)
        except (ValueError, UnicodeError, RecursionError):
            response = error("invalid_request")
        except web.HTTPException as exc:
            response = error("invalid_request", exc.status)
        except TimeoutError:
            response = error("temporarily_unavailable", 504)
        except transport.mcp.ToolError:
            response = web.Response(status=503, text="Open a compatible Side A on your Mac and enable MCP Access in Settings > Sessions. Start connecting again.")
        except Exception:
            # No tracebacks or URLs in the public server's log. A request can contain a code or a prompt.
            response = error("server_error", 500)
        response.headers.update(SECURE)
        return response

    async def resource(self, request):
        return web.json_response({"resource": self.issuer + "/mcp", "authorization_servers": [self.issuer],
                                  "bearer_methods_supported": ["header"], "scopes_supported": SCOPES,
                                  "resource_name": "Side A"})

    async def metadata(self, request):
        return web.json_response(self.oauth.metadata())

    async def register(self, request):
        if request.content_type != "application/json":
            return error("invalid_client_metadata", 415)
        data = transport.mcp.decode(await request.read())
        if not isinstance(data, dict):
            return error("invalid_client_metadata")
        return web.json_response(self.oauth.register(data), status=201)

    async def authorize(self, request):
        if request.method != "GET":
            return error("invalid_request", 405)
        pending = self.oauth.begin(fields(request.rel_url.raw_query_string))
        return web.Response(text=self.consent.begin(pending), content_type="text/html")

    @staticmethod
    async def form(request):
        if request.content_type != "application/x-www-form-urlencoded":
            raise ValueError("Expected form")
        return fields((await request.read()).decode())

    async def computers(self):
        result = await asyncio.to_thread(transport.mcp.ask, self.root, {"tool": "sidea_computers"})
        return result["computers"]

    async def approve(self, request):
        form = await self.form(request)
        try:
            result = await self.consent.submit(form, self.computers)
        except ValueError:
            return web.Response(status=400, text=(
                "Side A could not approve this connection. Check MCP Access in Settings > Sessions, "
                "restart setup in your chat app and use a fresh code. Choose at least one computer."
            ))
        if isinstance(result, str):
            return web.Response(text=result, content_type="text/html")
        pending, choices = result
        return web.Response(status=303, headers={"Location": self.oauth.finish(pending, choices)})

    async def token(self, request):
        return web.json_response(self.oauth.token(await self.form(request), request.headers.get("Authorization")))

    async def revoke(self, request):
        self.oauth.revoke(await self.form(request), request.headers.get("Authorization"))
        return web.Response()

    def challenge(self):
        challenge = (f'Bearer resource_metadata="{self.issuer}/.well-known/oauth-protected-resource/mcp", '
                     f'scope="{" ".join(SCOPES)}"')
        return error("invalid_token", 401, **{"WWW-Authenticate": challenge})

    async def mcp(self, request):
        authorization = request.headers.get("Authorization", "")
        scheme, _, bearer = authorization.partition(" ")
        grant = self.oauth.verify(bearer) if scheme.lower() == "bearer" and bearer else None
        if grant is None:
            return self.challenge()
        if request.method != "POST":
            return error("method_not_allowed", 405, Allow="POST")
        if request.content_type != "application/json":
            return error("invalid_request", 415)
        if request.headers.get("MCP-Protocol-Version", "2025-03-26") not in transport.PROTOCOLS:
            return error("invalid_protocol_version")
        if self.inflight >= 8 or self.limited("calls", 240):
            return error("slow_down", 429, **{"Retry-After": "5"})

        def active():
            return self.oauth.verify(bearer) == grant

        def record(tool, computer, outcome):
            self.audit.append({"time": datetime.now(timezone.utc).isoformat(timespec="seconds"), "grant": grant.id,
                               "client": grant.label, "computer": computer, "tool": tool, "outcome": outcome})

        self.inflight += 1
        try:
            body = await request.read()
            status, reply = await transport.dispatch(body, self.root, grant.computers, self.version, active, record)
            if status == 401 or not active():
                return self.challenge()
            if reply is None:
                return web.Response(status=status)
            return web.json_response(reply, status=status, dumps=lambda obj: json.dumps(obj, allow_nan=False))
        finally:
            self.inflight -= 1

    def admin(self, command):
        if command == "pair":
            return {"code": self.consent.pair_code(), "expiresIn": 300, "url": self.issuer + "/mcp"}
        if command == "status":
            return {"url": self.issuer + "/mcp",
                    "grants": [{"id": g.id, "client": g.label, "computers": {k: "control" if v else "read" for k, v in g.computers.items()}}
                               for g in self.oauth.grants()]}
        if command == "activity":
            return {"activity": list(self.audit)}
        if command.startswith("disconnect "):
            return {"disconnected": self.oauth.disconnect(command.removeprefix("disconnect "))}
        return {"error": "Unknown command"}
