from base64 import b64encode, urlsafe_b64encode
from hashlib import sha256
from secrets import token_urlsafe
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlsplit

from oauth import ACCESS_SECONDS, GRANT_SECONDS, OAuth, OAuthError

ISSUER = "https://example.invalid"
CLAUDE = "https://claude.ai/api/mcp/auth_callback"
CHATGPT = "https://chatgpt.com/connector_platform_oauth_redirect"


class OAuthTests(unittest.TestCase):
    def setUp(self):
        self.clock = self.enterContext(patch("oauth.monotonic", return_value=100))
        self.oauth = OAuth(ISSUER)
        self.register()

    def register(self, redirect=CLAUDE, method="none"):
        self.client = self.oauth.register({"redirect_uris": [redirect], "client_name": "arbitrary", "token_endpoint_auth_method": method})
        self.verifier = token_urlsafe(40)
        self.params = {"client_id": self.client["client_id"], "response_type": "code", "redirect_uri": redirect,
                       "resource": ISSUER + "/mcp", "state": "state&iss=x", "code_challenge_method": "S256",
                       "code_challenge": urlsafe_b64encode(sha256(self.verifier.encode()).digest()).decode().rstrip("=")}

    def exchange(self, **params):
        pending = self.oauth.begin(self.params | params)
        destination = self.oauth.finish(pending, {"local": True, "box": False})
        query = parse_qs(urlsplit(destination).query)
        self.assertEqual(query["iss"], [ISSUER])
        self.assertEqual(query["state"], [self.params["state"]])
        return {"grant_type": "authorization_code", "client_id": self.client["client_id"], "code": query["code"][0],
                "code_verifier": self.verifier, "redirect_uri": self.params["redirect_uri"], "resource": ISSUER + "/mcp"}

    def refresh(self, result):
        return {"grant_type": "refresh_token", "client_id": self.client["client_id"], "refresh_token": result["refresh_token"]}

    def test_registration_and_denial(self):
        self.assertTrue(self.oauth.metadata()["authorization_response_iss_parameter_supported"])
        for invalid in ([], [CLAUDE, CHATGPT], [None], [CLAUDE + "?foo"], ["https://example.invalid/"]):
            with self.assertRaises(OAuthError):
                self.oauth.register({"redirect_uris": invalid})
        for uri, label in ((CLAUDE, "Claude"), (CHATGPT, "ChatGPT")):
            self.register(uri)
            request = self.oauth.begin(self.params)
            self.assertEqual(request.label, label)
            self.assertTrue(request.control)
            query = parse_qs(urlsplit(self.oauth.finish(request, None)).query)
            self.assertEqual(query, {"iss": [ISSUER], "state": [self.params["state"]], "error": ["access_denied"]})
            with self.assertRaises(OAuthError):
                self.oauth.finish(request, {"local": True})

    def test_pkce_and_redirect_binding(self):
        for wrong in [{"redirect_uri": CHATGPT}, {"code_challenge_method": "plain"}, {"code_challenge": ""},
                      {"resource": ISSUER}, {"scope": "other"}, {"response_type": "token"}]:
            with self.assertRaises(OAuthError):
                self.oauth.begin(self.params | wrong)
        form = self.exchange()
        self.register()
        for wrong in [{"client_id": self.client["client_id"]}, {"redirect_uri": CHATGPT},
                      {"code_verifier": token_urlsafe(40)}, {"resource": ISSUER}]:
            with self.assertRaises(OAuthError):
                self.oauth.token(form | wrong)
        self.oauth.token(form)
        with self.assertRaises(OAuthError):
            self.oauth.token(form)

    def test_confidential_clients(self):
        for method in ("client_secret_basic", "client_secret_post"):
            self.register(CHATGPT, method)
            form = self.exchange()
            with self.assertRaises(OAuthError):
                self.oauth.token(form)
            with self.assertRaises(OAuthError):
                self.oauth.token(form, "Basic invalid")
            if method == "client_secret_post":
                result = self.oauth.token(form | {"client_secret": self.client["client_secret"]})
            else:
                data = form.pop("client_id") + ":" + self.client["client_secret"]
                result = self.oauth.token(form, "Basic " + b64encode(data.encode()).decode())
            self.assertEqual(self.oauth.verify(result["access_token"]).label, "ChatGPT")

    def test_scope_and_consent(self):
        with self.assertRaises(OAuthError):
            self.oauth.begin(self.params | {"scope": "sidea.control"})
        with self.assertRaises(OAuthError):
            self.oauth.register({"redirect_uris": [CLAUDE], "scope": "offline_access"})
        result = self.oauth.token(self.exchange(scope="sidea.read"))
        self.assertEqual(result["scope"], "sidea.read")
        self.assertNotIn("refresh_token", result)
        self.assertEqual(self.oauth.verify(result["access_token"]).computers, {"local": False, "box": False})
        both = self.oauth.token(self.exchange())
        self.assertEqual(self.oauth.verify(both["access_token"]).computers, {"local": True, "box": False})
        self.oauth.grants()[0].computers["local"] = True
        self.assertFalse(self.oauth.verify(result["access_token"]).computers["local"])

    def test_refresh_rotation_and_family_revocation(self):
        result = self.oauth.token(self.exchange(scope="sidea.read offline_access"))
        refresh = self.refresh(result)
        for wrong in [{"resource": ISSUER}, {"scope": "sidea.control"}]:
            with self.assertRaises(OAuthError):
                self.oauth.token(refresh | wrong)
        fresh = self.oauth.token(refresh)
        self.assertIsNone(self.oauth.verify(result["access_token"]))
        self.assertNotEqual(fresh["refresh_token"], result["refresh_token"])
        self.assertFalse(self.oauth.verify(fresh["access_token"]).computers["local"])
        with self.assertRaises(OAuthError):
            self.oauth.token(refresh)
        self.assertIsNone(self.oauth.verify(fresh["access_token"]))

    def test_revoke_and_disconnect(self):
        one, two = self.oauth.token(self.exchange()), self.oauth.token(self.exchange())
        form = {"client_id": self.client["client_id"], "token": one["refresh_token"]}
        self.oauth.revoke(form)
        self.oauth.revoke(form)
        self.assertIsNone(self.oauth.verify(one["access_token"]))
        with self.assertRaises(OAuthError):
            self.oauth.token(self.refresh(one))
        self.assertTrue(self.oauth.disconnect(self.oauth.verify(two["access_token"]).id))
        self.assertEqual(self.oauth.grants(), [])

    def test_expirations(self):
        pending = self.oauth.begin(self.params)
        self.clock.return_value += 601
        with self.assertRaises(OAuthError):
            self.oauth.finish(pending, {"local": True})
        form = self.exchange()
        self.clock.return_value += 61
        with self.assertRaises(OAuthError):
            self.oauth.token(form)
        result = self.oauth.token(self.exchange())
        self.clock.return_value += ACCESS_SECONDS
        self.assertIsNone(self.oauth.verify(result["access_token"]))
        fresh = self.oauth.token(self.refresh(result))
        self.clock.return_value += GRANT_SECONDS
        with self.assertRaises(OAuthError):
            self.oauth.token(self.refresh(fresh))
        self.assertEqual(self.oauth.grants(), [])
