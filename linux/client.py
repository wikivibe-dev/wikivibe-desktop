"""WikiVibe desktop OAuth, account API and the shared agent runner."""

import base64
import hashlib
import hmac
import http.server
import json
import math
import secrets
import subprocess
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone

API = "https://api.wikivibe.dev"
ISSUER = "https://auth.wikivibe.dev"
GATEWAYS = (API + "/v1", "https://vapi.wikivibe.dev/v1")
CLIENT_ID = "desktop"
AGENTS = {
    "codex": "Codex", "omp": "oh-my-pi", "opencode": "OpenCode", "claude": "Claude Code",
    "pi": "Pi", "qwen": "Qwen Code", "droid": "Droid",
}
LIMIT = 2 * 1024 * 1024


class ClientError(Exception):
    pass


class Unauthorized(ClientError):
    pass


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def unreadable():
    return ClientError("WikiVibe returned an unreadable response.")


def object_value(value):
    if not isinstance(value, dict):
        raise unreadable()
    return value


def list_value(value):
    if not isinstance(value, list):
        raise unreadable()
    return value


def token_value(value):
    if not isinstance(value, str) or not value or not value.isascii() or any(not 33 <= ord(c) <= 126 for c in value):
        raise unreadable()
    return value


def display_text(value):
    return "".join(c for c in value if unicodedata.category(c) != "Cc") if isinstance(value, str) else ""


@dataclass(frozen=True, repr=False)
class Session:
    access: str
    refresh: str
    expires_at: float

    @classmethod
    def decode(cls, raw):
        data = object_value(json.loads(raw))
        expiry = data.get("expires_at")
        if type(expiry) not in (float, int) or not math.isfinite(expiry):
            raise unreadable()
        return cls(token_value(data.get("access")), token_value(data.get("refresh")), expiry)

    def encode(self):
        return json.dumps(vars(self))

    @classmethod
    def from_response(cls, response, previous=None):
        lifetime = response.get("expires_in")
        if lifetime is None:
            lifetime = 300
        if type(lifetime) is not int or not -(2**31) <= lifetime < 2**31:
            raise unreadable()
        refresh = response.get("refresh_token")
        if previous and refresh in (None, ""):
            refresh = previous.refresh
        return cls(token_value(response.get("access_token")), token_value(refresh), time.time() + max(lifetime, 0))


@dataclass(frozen=True)
class Wallet:
    regular: float
    bonus: float | None
    frozen: float | None
    currency_name: str
    currency_symbol: str

    def amount(self, value):
        suffix = f" {self.currency_name}" if self.currency_name and not self.currency_symbol else ""
        return f"{self.currency_symbol}{value:.2f}{suffix}"


@dataclass(frozen=True, repr=False)
class AccountKey:
    id: int
    name: str
    secret: str
    protocols: list | None

    def supports(self, agent):
        allowed = self.protocols
        if allowed is None:
            return True
        if agent == "codex":
            return "openai_responses" in allowed
        if agent == "claude":
            return "anthropic_messages" in allowed
        return "openai_responses" in allowed or "openai_chat_completions" in allowed


def protocol_list(value):
    if value is not None and any(not isinstance(p, str) for p in list_value(value)):
        raise unreadable()
    return value


def account_key(item):
    row = object_value(item)
    if row.get("status") != "active" or row.get("team_owner_disabled") is True:
        return None
    key = row.get("key")
    if (not isinstance(key, str) or not key or len(key) > 4096 or not key.isascii()
            or any(c.isspace() or ord(c) < 33 or ord(c) > 126 or c in "*$" for c in key)
            or key.startswith("!") or key.isupper() and all(c.isalnum() or c == "_" for c in key) and key[0].isalpha()):
        return None
    expiry = row.get("expires_at")
    if expiry is not None:
        try:
            if datetime.fromisoformat(expiry) <= datetime.now(timezone.utc):
                return None
        except (TypeError, ValueError):
            return None
    identifier = row.get("id")
    if type(identifier) is not int:
        raise unreadable()
    group = object_value(row["group"]) if row.get("group") is not None else {}
    protocols = protocol_list(group.get("allowed_client_protocols"))
    if row.get("routing_mode") == "auto" and not protocols:
        protocols = ["anthropic_messages", "openai_responses", "openai_chat_completions"]
    name = display_text(row.get("name")).replace(key, "[redacted]").strip() or f"Key {identifier}"
    return AccountKey(identifier, name, key, protocols)


class Api:
    def __init__(self, origin=API, issuer=ISSUER):
        self.origin = origin
        self.issuer = issuer
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def request(self, url, *, token=None, body=None, panel=False, discard=False):
        headers = {"Accept": "application/json"}
        if token is not None:
            headers["Authorization"] = "Bearer " + token_value(token)
        if body is not None:
            headers["Content-Type"] = "application/json"
        request = urllib.request.Request(url, None if body is None else json.dumps(body).encode(), headers)
        try:
            with self.opener.open(request, timeout=12) as response:
                if discard:
                    return None
                raw = response.read(LIMIT + 1)
        except urllib.error.HTTPError as exc:
            exc.close()
            if panel and exc.code in (401, 403):
                raise Unauthorized("The WikiVibe session has expired.") from None
            raise ClientError(f"WikiVibe rejected the request (HTTP {exc.code}).") from None
        except (OSError, http.client.HTTPException):
            raise ClientError("Could not reach WikiVibe.") from None
        try:
            if len(raw) > LIMIT:
                raise ValueError()
            data = object_value(json.loads(raw))
        except (ValueError, RecursionError):
            raise unreadable() from None
        if not panel:
            return data
        if type(data.get("code")) is not int or data["code"] != 0:
            raise ClientError("WikiVibe did not accept the request.")
        return object_value(data.get("data"))

    def panel(self, path, *, session=None, body=None):
        return self.request(self.origin + "/api/v1/" + path, token=session.access if session else None, body=body, panel=True)

    def authorize_url(self, redirect, state, challenge):
        query = urllib.parse.urlencode({"client_id": CLIENT_ID, "redirect_uri": redirect,
                                       "state": state, "code_challenge": challenge, "code_challenge_method": "S256"})
        return f"{self.issuer}/api/v1/auth/sso/authorize?{query}"

    def exchange(self, code, verifier, redirect):
        data = self.panel("auth/sso/token", body={"client_id": CLIENT_ID, "redirect_uri": redirect,
                                                "code": code, "code_verifier": verifier})
        return Session.from_response(data)

    def refresh(self, session):
        data = self.panel("auth/refresh", body={"client_id": CLIENT_ID, "refresh_token": session.refresh})
        return Session.from_response(data, previous=session)

    def revoke(self, session):
        self.request(self.origin + "/api/v1/auth/logout", body={"refresh_token": session.refresh}, discard=True)

    def account(self, session):
        user = object_value(self.panel("auth/sso/me", session=session).get("user"))
        if type(user.get("id")) is not int:
            raise unreadable()
        return display_text(user.get("username")).strip() or display_text(user.get("email")).strip() or "WikiVibe"

    def wallet(self, session):
        settings = self.panel("settings/public")
        profile = self.panel("user/profile", session=session)

        def amount(key, required=False):
            value = profile.get(key)
            if type(value) in (float, int) and math.isfinite(value):
                return value
            if value is None and not required:
                return None
            raise ClientError("WikiVibe did not report a valid balance.")

        return Wallet(amount("balance", True), amount("bonus_balance"), amount("frozen_balance"),
                      display_text(settings.get("balance_unit_name")), display_text(settings.get("balance_unit_symbol")))

    def keys(self, session):
        rows = {}
        for page in range(1, 10_001):
            data = self.panel(f"keys?page={page}&page_size=100", session=session)
            pages = data.get("pages")
            if type(pages) is not int or not 0 <= pages <= 10_000:
                raise unreadable()
            for item in list_value(data.get("items")):
                key = account_key(item)
                if key is not None:
                    rows.setdefault(key.id, key)
            if page >= pages:
                return list(rows.values())
        raise unreadable()

    def models(self, gateway, key):
        if gateway not in GATEWAYS:
            raise ClientError("Unknown WikiVibe gateway.")
        data = self.request(gateway + "/models", token=key.secret)
        rows = {}
        for item in list_value(data.get("data")):
            item = object_value(item)
            model = item.get("id")
            if not isinstance(model, str) or not 1 <= len(model) <= 256 or key.secret in model or model != display_text(model):
                raise unreadable()
            if item.get("available") is False:
                continue
            row = {"id": model}
            if isinstance(item.get("type"), str):
                row["type"] = item["type"]
            protocols = protocol_list(item.get("protocols"))
            if protocols is not None:
                row["protocols"] = protocols
            rows.setdefault(model, row)
        if not rows:
            raise ClientError("No available models for this key.")
        return sorted(rows.values(), key=lambda row: row["id"])


class CallbackHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        result = None
        try:
            url = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(url.query, keep_blank_values=True, max_num_fields=32)
            states = query.get("state", [])
            if url.path == "/callback" and not url.netloc and len(states) == 1 and hmac.compare_digest(states[0].encode(), self.server.state.encode()):
                codes, errors = query.get("code", []), query.get("error", [])
                if len(codes) == 1 and codes[0] and not errors:
                    result = (codes[0], False)
                elif len(errors) == 1 and errors[0] and not codes:
                    result = (None, True)
        except ValueError:
            pass
        if result is not None:
            self.server.result = result
        body = (b"WikiVibe received the sign-in response. Return to the desktop app." if result
                else b"This is not the expected WikiVibe sign-in response.")
        self.send_response(200 if result else 400)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.end_headers()
        self.wfile.write(body)

    def setup(self):
        self.request.settimeout(2)
        super().setup()

    def log_message(self, *_args):
        pass


class CallbackServer(http.server.HTTPServer):
    def handle_error(self, *_args):
        pass  # Do not log callback URL or headers.


def sign_in(api, open_browser, cancelled, timeout=180):
    state = secrets.token_urlsafe(32)
    verifier = secrets.token_urlsafe(48)
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
    try:
        server = CallbackServer(("127.0.0.1", 0), CallbackHandler)
    except OSError:
        raise ClientError("Could not open the local sign-in listener.") from None
    with server:
        server.timeout = 0.2
        server.state = state
        server.result = None
        redirect = f"http://127.0.0.1:{server.server_port}/callback"
        open_browser(api.authorize_url(redirect, state, challenge))
        deadline = time.monotonic() + timeout
        while server.result is None and not cancelled.is_set() and time.monotonic() < deadline:
            server.handle_request()
        result = server.result
    if cancelled.is_set():
        return None
    if result is None:
        raise ClientError("The browser sign-in expired.")
    code, denied = result
    if denied:
        raise ClientError("Browser sign-in was declined.")
    session = api.exchange(code, verifier, redirect)
    return None if cancelled.is_set() else session


def run_agent(resources, home, request):
    node = resources / "node"
    runner = resources / "AgentSetup" / "runner.mjs"
    try:
        result = subprocess.run([node, runner], input=json.dumps(request).encode(), cwd=runner.parent,
                                env={"HOME": str(home), "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8"},
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=40, check=True)
        if len(result.stdout) > LIMIT:
            raise ValueError()
        report = object_value(json.loads(result.stdout))
    except (OSError, ValueError, subprocess.SubprocessError):
        raise ClientError("The bundled agent setup could not run.") from None
    if report.get("ok") is not True:
        raise ClientError(agent_error(report.get("error")))
    return report


def agent_error(code):
    return {
        "nodeMissing": "The bundled Node.js is not compatible.",
        "noCompatibleModels": "No compatible models for this agent.",
        "conflict": "The configuration changed. Review a new preview.",
        "locked": "Another configuration operation is in progress.",
        "invalidConfiguration": "The existing configuration could not be read.",
        "unsafePath": "The existing configuration path is unsafe.",
    }.get(code, "Agent setup failed.")
