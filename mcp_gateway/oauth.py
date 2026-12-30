"""Single-owner OAuth server. Only the Mac's consent flow can approve a pending request.
The HTTP and tool dispatch threads share the same grants. A restart forgets all registrations and grants.
"""

from base64 import b64decode, urlsafe_b64encode
from dataclasses import dataclass, field, replace
from functools import wraps
from hashlib import sha256
import re
from secrets import compare_digest, token_urlsafe
from threading import RLock
from time import monotonic, time
from urllib.parse import unquote_plus, urlencode, urlsplit

CALLBACKS = {
    "https://claude.ai/api/mcp/auth_callback": "Claude",
    "https://chatgpt.com/connector_platform_oauth_redirect": "ChatGPT",
}
SCOPES = ("sidea.read", "sidea.control", "offline_access")
METHODS = ("none", "client_secret_post", "client_secret_basic")
GRANT_TYPES = ("authorization_code", "refresh_token")
ACCESS_SECONDS = 3600
GRANT_SECONDS = 30 * 86400
MAX_CLIENTS = 256
MAX_GRANTS = 64
MAX_ROTATIONS = 2048


class OAuthError(Exception):
    def __init__(self, error: str = "invalid_request", status: int = 400):
        super().__init__(error)
        self.error = error
        self.status = status


def _hash(text: str) -> bytes:
    return sha256(text.encode()).digest()


def _scope(value: str) -> tuple[str, ...]:
    selected = set(value.split())
    if "sidea.read" not in selected or selected.difference(SCOPES):
        raise OAuthError("invalid_scope")
    return tuple(name for name in SCOPES if name in selected)


@dataclass(frozen=True)
class _Client:
    redirect: str
    method: str
    secret_hash: bytes | None
    scopes: tuple[str, ...]
    refresh: bool


@dataclass(frozen=True)
class Pending:
    label: str
    control: bool
    client_id: str
    state: str | None
    challenge: str
    refresh: bool
    expires: float
    nonce: str = field(default_factory=lambda: token_urlsafe(24))


@dataclass(frozen=True)
class Grant:
    id: str
    label: str
    computers: dict[str, bool]


@dataclass
class _Family:
    grant: Grant
    client_id: str
    scopes: tuple[str, ...]
    expires: float
    access: bytes = b""
    access_until: float = 0
    refresh: bytes = b""
    used: set[bytes] = field(default_factory=set)


@dataclass(frozen=True)
class _Code:
    request: Pending
    computers: dict[str, bool]
    expires: float


def _serialized(method):
    @wraps(method)
    def run(self, *args, **kwargs):
        with self._lock:
            return method(self, *args, **kwargs)
    return run


class OAuth:
    def __init__(self, issuer: str):
        parsed = urlsplit(issuer)
        if not parsed.hostname or issuer != f"https://{parsed.netloc}" or parsed.username is not None:
            raise ValueError("Expected an HTTPS origin")
        self._lock = RLock()
        self.issuer = issuer
        self._clients: dict[str, _Client] = {}
        self._pending: dict[str, Pending] = {}
        self._codes: dict[bytes, _Code] = {}
        self._families: dict[str, _Family] = {}

    def metadata(self) -> dict:
        return {
            "issuer": self.issuer, "authorization_endpoint": self.issuer + "/authorize",
            "token_endpoint": self.issuer + "/token", "registration_endpoint": self.issuer + "/register",
            "revocation_endpoint": self.issuer + "/revoke", "response_types_supported": ["code"],
            "authorization_response_iss_parameter_supported": True, "code_challenge_methods_supported": ["S256"],
            "token_endpoint_auth_methods_supported": list(METHODS), "revocation_endpoint_auth_methods_supported": list(METHODS),
            "grant_types_supported": list(GRANT_TYPES), "scopes_supported": list(SCOPES),
        }

    def _prune(self):
        now = monotonic()
        self._pending = {key: item for key, item in self._pending.items() if item.expires > now}
        self._codes = {key: item for key, item in self._codes.items() if item.expires > now}
        self._families = {key: item for key, item in self._families.items() if item.expires > now}

    @_serialized
    def register(self, data: dict) -> dict:
        if not isinstance(data, dict):
            raise OAuthError("invalid_client_metadata")
        redirects = data.get("redirect_uris")
        if not isinstance(redirects, list) or len(redirects) != 1 or not isinstance(redirects[0], str) or redirects[0] not in CALLBACKS:
            raise OAuthError("invalid_redirect_uri")
        method = data.get("token_endpoint_auth_method", "none")
        grants = data.get("grant_types", list(GRANT_TYPES))
        scope = data.get("scope", " ".join(SCOPES))
        if (method not in METHODS or data.get("response_types", ["code"]) != ["code"] or not isinstance(scope, str)
                or not isinstance(grants, list) or "authorization_code" not in grants or any(g not in GRANT_TYPES for g in grants)):
            raise OAuthError("invalid_client_metadata")
        scopes = _scope(scope)
        self._prune()
        if len(self._clients) >= MAX_CLIENTS:
            busy = {f.client_id for f in self._families.values()} | {p.client_id for p in self._pending.values()}
            busy.update(c.request.client_id for c in self._codes.values())
            idle = next((key for key in self._clients if key not in busy), None)
            if idle is None:
                raise OAuthError("temporarily_unavailable", 503)
            del self._clients[idle]
        client_id = token_urlsafe(24)
        secret = token_urlsafe(32) if method != "none" else None
        self._clients[client_id] = _Client(redirects[0], method, _hash(secret) if secret else None, scopes, "refresh_token" in grants)
        result = {
            "client_id": client_id, "client_id_issued_at": int(time()), "client_name": CALLBACKS[redirects[0]],
            "redirect_uris": redirects, "token_endpoint_auth_method": method, "response_types": ["code"],
            "grant_types": grants, "scope": " ".join(scopes),
        }
        if secret:
            result.update(client_secret=secret, client_secret_expires_at=0)
        return result

    def _check_resource(self, params: dict[str, str]):
        if "resource" in params and params["resource"] != self.issuer + "/mcp":
            raise OAuthError("invalid_target")

    @_serialized
    def begin(self, params: dict[str, str]) -> Pending:
        self._prune()
        client_id = params.get("client_id", "")
        client = self._clients.get(client_id)
        if not client or params.get("redirect_uri") != client.redirect:
            raise OAuthError()
        self._check_resource(params)
        challenge = params.get("code_challenge", "")
        if (params.get("response_type") != "code" or params.get("code_challenge_method") != "S256"
                or not re.fullmatch("[a-zA-Z0-9_-]{43}", challenge) or len(params.get("state", "")) > 4096):
            raise OAuthError()
        scopes = _scope(params["scope"]) if "scope" in params else client.scopes
        if not set(scopes).issubset(client.scopes):
            raise OAuthError("invalid_scope")
        if len(self._pending) >= MAX_CLIENTS:
            raise OAuthError("temporarily_unavailable", 503)
        pending = Pending(CALLBACKS[client.redirect], "sidea.control" in scopes, client_id, params.get("state"), challenge,
                          client.refresh and "offline_access" in scopes, monotonic() + 600)
        self._pending[pending.nonce] = pending
        return pending

    @_serialized
    def finish(self, pending: Pending, computers: dict[str, bool] | None) -> str:
        self._prune()
        if self._pending.pop(pending.nonce, None) is not pending:
            raise OAuthError()
        client = self._clients[pending.client_id]
        params = {"iss": self.issuer}
        if pending.state is not None:
            params["state"] = pending.state
        if not computers:
            params["error"] = "access_denied"
        elif len(self._codes) + len(self._families) >= MAX_GRANTS:
            params["error"] = "temporarily_unavailable"
        else:
            approved = {key: pending.control and value is True for key, value in computers.items()}
            code = token_urlsafe(32)
            self._codes[_hash(code)] = _Code(pending, approved, monotonic() + 60)
            params["code"] = code
        return client.redirect + "?" + urlencode(params)

    def _authenticate(self, form: dict[str, str], authorization: str | None) -> str:
        client_id = form.get("client_id", "")
        secret = form.get("client_secret", "")
        method = "client_secret_post" if "client_secret" in form else "none"
        if authorization is not None:
            scheme, _, value = authorization.partition(" ")
            if scheme.lower() != "basic" or "client_secret" in form:
                raise OAuthError("invalid_client", 401)
            try:
                username, password = b64decode(value, validate=True).decode().split(":", 1)
            except ValueError:
                raise OAuthError("invalid_client", 401) from None
            basic_id = unquote_plus(username)
            if client_id and basic_id != client_id:
                raise OAuthError("invalid_client", 401)
            client_id, secret, method = basic_id, unquote_plus(password), "client_secret_basic"
        client = self._clients.get(client_id)
        if not client or method != client.method or (client.secret_hash and not compare_digest(_hash(secret), client.secret_hash)):
            raise OAuthError("invalid_client", 401)
        return client_id

    def _exchange(self, form: dict[str, str], client_id: str) -> _Family:
        key = _hash(form.get("code", ""))
        code = self._codes.get(key)
        verifier = form.get("code_verifier", "")
        if not code or code.request.client_id != client_id or not re.fullmatch(r"[A-Za-z0-9._~-]{43,128}", verifier):
            raise OAuthError("invalid_grant")
        challenge = urlsafe_b64encode(_hash(verifier)).decode().rstrip("=")
        if form.get("redirect_uri") != self._clients[client_id].redirect or not compare_digest(code.request.challenge, challenge):
            raise OAuthError("invalid_grant")
        del self._codes[key]
        scopes = ["sidea.read"]
        if any(code.computers.values()):
            scopes.append("sidea.control")
        if code.request.refresh:
            scopes.append("offline_access")
        grant = Grant(token_urlsafe(16), code.request.label, code.computers)
        lifetime = GRANT_SECONDS if code.request.refresh else ACCESS_SECONDS
        family = _Family(grant, client_id, tuple(scopes), monotonic() + lifetime)
        self._families[grant.id] = family
        return family

    def _refresh(self, form: dict[str, str], client_id: str) -> _Family:
        key = _hash(form.get("refresh_token", ""))
        for family in self._families.values():
            if family.client_id != client_id:
                continue
            if key in family.used or (key == family.refresh and len(family.used) >= MAX_ROTATIONS):
                self.disconnect(family.grant.id)
                raise OAuthError("invalid_grant")
            if key == family.refresh:
                if "scope" in form and _scope(form["scope"]) != family.scopes:
                    raise OAuthError("invalid_scope")
                family.used.add(key)
                return family
        raise OAuthError("invalid_grant")

    @_serialized
    def token(self, form: dict[str, str], authorization: str | None = None) -> dict:
        self._prune()
        client_id = self._authenticate(form, authorization)
        self._check_resource(form)
        grant_type = form.get("grant_type")
        if grant_type == "authorization_code":
            family = self._exchange(form, client_id)
        elif grant_type == "refresh_token":
            family = self._refresh(form, client_id)
        else:
            raise OAuthError("unsupported_grant_type")
        access = token_urlsafe(32)
        family.access = _hash(access)
        now = monotonic()
        family.access_until = min(now + ACCESS_SECONDS, family.expires)
        result = {"access_token": access, "token_type": "Bearer", "expires_in": max(1, round(family.access_until - now)),
                  "scope": " ".join(family.scopes)}
        if "offline_access" in family.scopes:
            refresh = token_urlsafe(32)
            family.refresh = _hash(refresh)
            result["refresh_token"] = refresh
        return result

    @_serialized
    def revoke(self, form: dict[str, str], authorization: str | None = None):
        client_id = self._authenticate(form, authorization)
        if not form.get("token"):
            raise OAuthError()
        key = _hash(form["token"])
        for family in self._families.values():
            if family.client_id == client_id and key in (family.access, family.refresh):
                self.disconnect(family.grant.id)
                return

    @_serialized
    def verify(self, bearer: str) -> Grant | None:
        key = _hash(bearer)
        now = monotonic()
        for family in self._families.values():
            if family.access_until > now and compare_digest(key, family.access):
                return replace(family.grant, computers=family.grant.computers.copy())
        return None

    @_serialized
    def grants(self) -> list[Grant]:
        self._prune()
        return [replace(f.grant, computers=f.grant.computers.copy()) for f in self._families.values()]

    @_serialized
    def disconnect(self, grant_id: str) -> bool:
        return self._families.pop(grant_id, None) is not None
