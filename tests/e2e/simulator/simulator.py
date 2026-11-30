"""The OpenAI endpoints litellm-mysubs reaches for a ChatGPT subscription,
answering with the answers of the real services: the published records of a
refusal, and for a sign-in that succeeds the form OpenAI and codex-rs document,
each with its source below.

OpenAI cannot run in docker, so the test stack gives this server the names
chatgpt.com, auth.openai.com and api.openai.com on a network without a route
out. It creates a certificate authority at its start, signs a server
certificate for those names, and writes the system bundle plus that authority
to /test-ca/ca-bundle.pem, which the proxy under test trusts through
SSL_CERT_FILE.

Every request is logged as `REQUEST <method> <path> host=<host>`, the token
endpoints with their grant type and client ID, never with a token.

«Sign in with ChatGPT» (class `SignInWithChatGPT`) follows the contract OpenAI
documents for open-source apps (https://developers.openai.com/siwc/token-sharing-open-source):
the authorize endpoint checks every parameter of «Registration and sign-in»
and answers 400 where one breaks it, the token endpoint checks code, PKCE,
client ID, redirect address and resource and rotates the refresh token, and
the Responses route refuses with `subscription_sharing_unsupported_capability`
every field and system message «Preview limitations» lists.

The test sets the bad cases with `POST /e2e/faults` (see `SignInWithChatGPT.FAULTS`):
a sign-in that goes wrong in one documented way, once, and a failure of the
token, revocation or Responses endpoint (a status 5xx, a broken connection, an
answer after a delay) until it is cleared. `GET /e2e/requests` returns the
requests received since the last reset.
"""

from __future__ import annotations

import base64
import datetime
import hashlib
import http.server
import itertools
import json
import os
import pathlib
import signal
import ssl
import sys
import tempfile
import threading
import time
import urllib.parse

import jwt
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import NameOID

HOSTS = ("chatgpt.com", "auth.openai.com", "api.openai.com")
CA_BUNDLE = pathlib.Path("/test-ca/ca-bundle.pem")
FIXTURES = pathlib.Path(__file__).parent / "fixtures"

#: The answers, each (status, content type, fixture):
#:
#: - codex-token-expired.json: the answer of the Codex backend to an access token
#:   it no longer accepts, as reported in https://github.com/openai/codex/issues/18769
#:   (sent as text/plain);
#: - oauth-refresh-token-reused.json: the answer of the token endpoint to a refresh
#:   token that was already spent, as logged in
#:   https://github.com/openclaw/openclaw/issues/62247 (HTTP 401);
#: - oauth-authorization-code.json: the answer of the token endpoint to an
#:   authorization code, with the fields OpenAI lists in the token reference of
#:   «Sign in with ChatGPT» (access_token, token_type, expires_in 3600,
#:   refresh_token, id_token, scope;
#:   https://developers.openai.com/siwc/token-sharing-open-source/token-reference),
#:   the three tokens codex-rs reads (`ExchangedTokens`, codex-rs/login/src/server.rs)
#:   and the account claim litellm-mysubs reads (`wire/codex.py`, `account_id`);
#: - codex-models.json: the catalog of the Codex backend, `{"models": [ModelInfo]}`
#:   (`ModelsResponse` in codex-rs/protocol/src/openai_models.rs, the model object of
#:   its test `model_info_defaults_availability_nux_to_none_when_omitted`, with the
#:   slug gpt-5.5);
#: - codex-responses-completed.sse: a completed answer as the stream of Responses API
#:   events (response.created … response.completed, OpenAI API reference «Streaming
#:   events»), the events litellm-mysubs reads (`turns.py`, `_CodexReader.feed`).
EXPIRED = (401, "text/plain", "codex-token-expired.json")
REUSED = (401, "application/json", "oauth-refresh-token-reused.json")
CODE_EXCHANGED = (200, "application/json", "oauth-authorization-code.json")
MODELS = (200, "application/json", "codex-models.json")
COMPLETED = (200, "text/event-stream", "codex-responses-completed.sse")

#: the code the simulated sign-in page hands out; the token endpoint accepts it
AUTHORIZATION_CODE = "e2e-authorization-code-of-the-test-stack"
#: the access token the code buys: the Codex backend answers it, and refuses every other
CONNECTED_TOKEN = json.loads((FIXTURES / CODE_EXCHANGED[2]).read_text())["access_token"]

#: «Sign in with ChatGPT», each (status, content type, fixture):
#:
#: - siwc-openid-configuration.json: the discovery document of auth.openai.com,
#:   recorded from https://auth.openai.com/.well-known/openid-configuration;
#: - siwc-invalid-token.json: the answer of api.openai.com to an access token it
#:   does not accept, recorded from POST https://api.openai.com/v1/responses;
#: - siwc-invalid-client.json: the answer of the token endpoint to a refresh with
#:   the registration entry `dynamic_agent_client`, recorded from POST
#:   https://auth.openai.com/api/accounts/oauth/token;
#: - oauth-refresh-token-reused.json (above): a spent refresh token, a code the
#:   documentation lists among the unusable refresh tokens («Refresh errors»);
#: - siwc-models.json: the catalog in the shape «Models and inference» documents,
#:   a `models` array of `slug`, `display_name` and `visibility`;
#: - siwc-responses-completed.sse and siwc-responses-function-call.sse: a text
#:   answer, the stream of codex-responses-completed.sse with a text of its own so
#:   a test tells the plan from the Codex login, and a function call, as Responses
#:   API events (OpenAI API reference «Streaming events»);
#: - siwc-seed.json: the registration seed.py writes to the volume.
SIWC_DISCOVERY = (200, "application/json", "siwc-openid-configuration.json")
SIWC_INVALID_TOKEN = (401, "application/json", "siwc-invalid-token.json")
SIWC_INVALID_CLIENT = (400, "application/json", "siwc-invalid-client.json")
SIWC_MODELS = (200, "application/json", "siwc-models.json")
SIWC_FUNCTION_CALL = (200, "text/event-stream", "siwc-responses-function-call.sse")
SIWC_COMPLETED = (200, "text/event-stream", "siwc-responses-completed.sse")
SIWC_SEED = json.loads((FIXTURES / "siwc-seed.json").read_text())


class SignInWithChatGPT:
    """The state of the simulated «Sign in with ChatGPT»: registered clients, codes, tokens."""

    REGISTRATION = "dynamic_agent_client"
    SCOPES = frozenset("openid profile email offline_access resource.invoke chatgpt.tokens.use.direct".split())
    RESOURCE = "https://api.openai.com/v1"
    #: fields the plan route refuses (Preview limitations, «Unsupported fields»)
    REFUSED = (
        "background", "conversation", "max_output_tokens", "max_tool_calls", "metadata", "moderation",
        "multi_agent", "prompt", "prompt_cache_retention", "safety_identifier", "temperature",
        "top_logprobs", "top_p", "truncation", "user", "previous_response_id",
    )
    KID = "e2e-signing-key"
    #: what a user of the test says to meet an exhausted plan, and a user the plan refuses
    #: (Errors and recovery, «Structured Responses errors»: the limit arrives as
    #: `response.failed` after the stream began, the eligibility before it)
    EXHAUSTED = "e2e: exhaust the plan"
    NOT_ELIGIBLE = "e2e: not eligible"
    #: a plan whose usage OpenAI cannot check, and a capability the route refuses
    USAGE_UNAVAILABLE = "e2e: usage unavailable"
    UNSUPPORTED = "e2e: unsupported capability"

    #: The faults a test sets, per kind. `signin` holds for the next sign-in alone:
    #: the user declines the plan (`access_denied`), OpenAI returns no issued client
    #: ID to a registration or another one to a returning sign-in, grants the sign-in
    #: without `chatgpt.tokens.use.direct`, refuses the code, or answers the code with
    #: an ID token whose signature, issuer, audience, expiry, nonce or account does not
    #: hold. The endpoint faults hold until cleared: `status_<code>` answers that status,
    #: `broken` closes the connection without an answer, `silent:<s>` closes it after s
    #: seconds without having done anything, `delay:<s>` does the call and answers after
    #: s seconds.
    FAULTS = {
        "signin": (
            "access_denied", "no_client_id", "other_client_id", "no_plan_scope", "invalid_grant",
            "bad_signature", "other_issuer", "other_audience", "expired", "other_nonce", "other_account",
        ),
        "token": None,
        "revoke": None,
        "responses": None,
    }
    PLAN_SCOPES = "chatgpt.tokens.use.direct email offline_access openid profile resource.invoke"

    @staticmethod
    def failed_stream(code: str, message: str) -> bytes:
        created = {"type": "response.created", "sequence_number": 0, "response": {"id": "resp_e2e_failed", "object": "response", "status": "in_progress", "model": "gpt-5.5", "output": []}}
        failed = {
            "type": "response.failed",
            "sequence_number": 1,
            "response": {"id": "resp_e2e_failed", "object": "response", "status": "failed", "model": "gpt-5.5", "output": [], "error": {"code": code, "message": message}},
        }
        return "".join(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n" for event in (created, failed)).encode()

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        jwk = json.loads(jwt.algorithms.RSAAlgorithm.to_jwk(self.key.public_key()))
        self.jwks = {"keys": [{**jwk, "kid": self.KID, "use": "sig", "alg": "RS256"}]}
        self.numbers = itertools.count(1)
        #: client ID → host ID and subject of its registration
        self.clients = {SIWC_SEED["client_id"]: {"host": SIWC_SEED["host_id"], "subject": SIWC_SEED["subject"]}}
        self.codes: dict[str, dict] = {}
        self.access: set[str] = set()
        #: refresh token → client ID; a spent one moves to `spent`
        self.refresh = {SIWC_SEED["refresh_token"]: SIWC_SEED["client_id"]}
        self.spent: set[str] = set()
        #: a key OpenAI does not publish, for an ID token whose signature does not hold
        self.foreign_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        self.faults: dict[str, str] = {kind: "" for kind in self.FAULTS}
        #: every request since the last reset, as logged
        self.requests: list[str] = []

    def set_faults(self, faults: dict) -> tuple[int, str, bytes]:
        """`POST /e2e/faults`: {"signin": "...", "token": "...", ...}, an empty value clears."""
        with self.lock:
            for kind, value in faults.items():
                value = str(value or "")
                allowed = self.FAULTS.get(kind, ())
                if kind not in self.FAULTS or (
                    value
                    and not (
                        value in allowed
                        if allowed
                        else value == "broken" or value.startswith(("status_", "delay:", "silent:"))
                    )
                ):
                    return 400, "application/json", json.dumps({"error": f"unknown fault {kind}={value}"}).encode()
                self.faults[kind] = value
            return 200, "application/json", json.dumps(self.faults).encode()

    def endpoint_fault(self, kind: str) -> str:
        with self.lock:
            return self.faults.get(kind, "")

    @staticmethod
    def refuse(error: str, description: str) -> tuple[int, str, bytes]:
        return 400, "application/json", json.dumps({"error": error, "error_description": description}).encode()

    def authorize(self, query: dict[str, str]) -> tuple[int, str, bytes] | str:
        """The redirect target after the user signed in, or the refusal of a broken request."""
        client = query.get("client_id", "")
        redirect = query.get("redirect_uri", "")
        if query.get("response_type") != "code":
            return self.refuse("unsupported_response_type", "response_type must be code")
        if not (redirect.startswith("http://127.0.0.1:") and redirect.endswith("/auth/callback")):
            return self.refuse("invalid_request", "redirect_uri must be http://127.0.0.1:<port>/auth/callback")
        if set(query.get("scope", "").split()) != self.SCOPES:
            return self.refuse("invalid_scope", "scope must be " + " ".join(sorted(self.SCOPES)))
        if query.get("resource") != self.RESOURCE:
            return self.refuse("invalid_target", "resource must be " + self.RESOURCE)
        if query.get("code_challenge_method") != "S256" or not query.get("code_challenge"):
            return self.refuse("invalid_request", "PKCE with S256 is required")
        if not query.get("state") or not query.get("nonce"):
            return self.refuse("invalid_request", "state and nonce are required")
        host = query.get("ext_agent_host_id", "")
        if not host.startswith(("urn:uuid:", "urn:ietf:params:oauth:jwk-thumbprint:", "did:key:")):
            return self.refuse("invalid_request", "ext_agent_host_id is required")
        with self.lock:
            fault, self.faults["signin"] = self.faults["signin"], ""
            if fault == "access_denied":
                # the user declined the use of the plan (RFC 6749, section 4.1.2.1)
                return redirect + "?" + urllib.parse.urlencode(
                    {"error": "access_denied", "error_description": "The user denied the request", "state": query["state"]}
                )
            if client == self.REGISTRATION:
                if not query.get("agent_name_hint") or query.get("id_token_hint"):
                    return self.refuse("invalid_request", "a registration carries agent_name_hint and no id_token_hint")
                client = f"oaiapp_e2e-{next(self.numbers)}"
                self.clients[client] = {"host": host, "subject": f"user-e2e-{client}"}
                returned = "" if fault == "no_client_id" else client
            elif client in self.clients:
                if query.get("agent_name_hint"):
                    return self.refuse("invalid_request", "agent_name_hint belongs to the registration only")
                if self.clients[client]["host"] != host:
                    return self.refuse("invalid_request", "the host of this client sent another ext_agent_host_id")
                returned = "oaiapp_e2e-another-client" if fault == "other_client_id" else ""
            else:
                return self.refuse("invalid_client", "unknown client_id")
            code = f"e2e-siwc-code-{next(self.numbers)}"
            self.codes[code] = {
                "client": client,
                "challenge": query["code_challenge"],
                "redirect": redirect,
                "nonce": query["nonce"],
                "fault": fault,
            }
        scopes = self.PLAN_SCOPES
        if fault == "no_plan_scope":
            scopes = scopes.replace("chatgpt.tokens.use.direct ", "")
        answer = {"code": code, "scope": scopes, "state": query["state"]}
        if returned:
            answer["client_id"] = returned
        return redirect + "?" + urllib.parse.urlencode(answer)

    def _tokens(self, client: str, nonce: str | None, fault: str = "") -> bytes:
        number = next(self.numbers)
        access, refresh = f"e2e-siwc-access-{number}", f"e2e-siwc-refresh-{number}"
        self.access.add(access)
        self.refresh[refresh] = client
        now = int(time.time())
        claims = {
            "iss": "https://auth.example.org" if fault == "other_issuer" else "https://auth.openai.com",
            "aud": "oaiapp_e2e-someone-else" if fault == "other_audience" else client,
            "sub": "user-e2e-another-account" if fault == "other_account" else self.clients[client]["subject"],
            "email": SIWC_SEED["email"],
            "iat": now - 7200 if fault == "expired" else now,
            "exp": now - 3600 if fault == "expired" else now + 3600,
        }
        if nonce is not None:
            claims["nonce"] = "e2e-another-nonce" if fault == "other_nonce" else nonce
        key = self.foreign_key if fault == "bad_signature" else self.key
        id_token = jwt.encode(claims, key, algorithm="RS256", headers={"kid": self.KID})
        scopes = self.PLAN_SCOPES
        if fault == "no_plan_scope":
            scopes = scopes.replace("chatgpt.tokens.use.direct ", "")
        return json.dumps(
            {
                "access_token": access,
                "refresh_token": refresh,
                "id_token": id_token,
                "token_type": "Bearer",
                "expires_in": 3600,
                "scope": scopes,
                "earliest_refresh_at": now + 300,
            }
        ).encode()

    def token(self, form: dict[str, str]) -> tuple[int, str, bytes]:
        grant = form.get("grant_type")
        client = form.get("client_id", "")
        with self.lock:
            if grant == "authorization_code":
                pending = self.codes.pop(form.get("code", ""), None)
                verifier = form.get("code_verifier", "")
                challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
                if (
                    pending is None
                    or pending["client"] != client
                    or pending["challenge"] != challenge
                    or pending["redirect"] != form.get("redirect_uri")
                    or form.get("resource") != self.RESOURCE
                    or pending["fault"] == "invalid_grant"
                ):
                    return 400, "application/json", b'{"error": "invalid_grant"}'
                return 200, "application/json", self._tokens(client, pending["nonce"], pending["fault"])
            if grant == "refresh_token":
                if client not in self.clients or form.get("resource") != self.RESOURCE:
                    return _fixture(SIWC_INVALID_CLIENT)
                token = form.get("refresh_token", "")
                if self.refresh.get(token) != client:
                    return _fixture(REUSED)
                del self.refresh[token]
                self.spent.add(token)
                return 200, "application/json", self._tokens(client, None)
        return 400, "application/json", b'{"error": "unsupported_grant_type"}'

    def revoke(self, form: dict[str, str]) -> tuple[int, str, bytes]:
        with self.lock:
            token = form.get("token", "")
            if form.get("token_type_hint") == "refresh_token" and self.refresh.get(token) == form.get("client_id"):
                del self.refresh[token]
                self.spent.add(token)
        return 200, "application/json", b""

    def valid(self, authorization: str) -> bool:
        with self.lock:
            return authorization.removeprefix("Bearer ") in self.access

    def responses(self, body: dict) -> tuple[int, str, bytes]:
        """A Responses request of the plan route: refused where it breaks the documented limits."""

        def unsupported(param: str) -> tuple[int, str, bytes]:
            error = {
                "message": f"Unsupported parameter for ChatGPT plan usage: '{param}'.",
                "type": "invalid_request_error",
                "param": param,
                "code": "subscription_sharing_unsupported_capability",
            }
            return 400, "application/json", json.dumps({"error": error}).encode()

        if body.get("store") is not False:
            return unsupported("store")
        if body.get("stream") is not True:
            return unsupported("stream")
        if not isinstance(body.get("input"), list):
            return unsupported("input")
        for field in self.REFUSED:
            if field in body:
                return unsupported(field)
        for item in body["input"]:
            if item.get("role") == "system":
                return unsupported("input")
            if isinstance(item.get("content"), list):
                for part in item["content"]:
                    if part.get("type") not in ("input_text", "input_image", "output_text"):
                        return unsupported("input")
        said = [item.get("content") for item in body["input"] if item.get("role") == "user"]
        last = said[-1] if said else ""
        if last == self.EXHAUSTED:
            return 200, "text/event-stream", self.failed_stream(
                "subscription_sharing_usage_limit_exceeded", "You have reached the usage limit of your ChatGPT plan."
            )
        if last == self.NOT_ELIGIBLE:
            error = {
                "message": "ChatGPT plan usage is not available for this user.",
                "type": "invalid_request_error",
                "param": None,
                "code": "subscription_sharing_user_not_eligible",
            }
            return 403, "application/json", json.dumps({"error": error}).encode()
        if last == self.USAGE_UNAVAILABLE:
            error = {
                "message": "ChatGPT plan usage could not be checked right now.",
                "type": "server_error",
                "param": None,
                "code": "subscription_sharing_usage_unavailable",
            }
            return 503, "application/json", json.dumps({"error": error}).encode()
        if last == self.UNSUPPORTED:
            return unsupported("reasoning")
        answered = any(item.get("type") == "function_call_output" for item in body["input"])
        if body.get("tools") and not answered:
            return _fixture(SIWC_FUNCTION_CALL)
        return _fixture(SIWC_COMPLETED)


SIWC = SignInWithChatGPT()


def _fixture(answer: tuple[int, str, str | None]) -> tuple[int, str, bytes]:
    status, content_type, fixture = answer
    return status, content_type, (FIXTURES / fixture).read_bytes() if fixture else b'{"detail":"Not Found"}'


def _name(common: str) -> x509.Name:
    return x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common)])


def certificates(directory: pathlib.Path) -> tuple[pathlib.Path, pathlib.Path, bytes]:
    """A fresh authority and a server certificate for HOSTS, valid for one day."""
    now = datetime.datetime.now(datetime.timezone.utc)
    ca_key = ec.generate_private_key(ec.SECP256R1())
    ca = (
        x509.CertificateBuilder()
        .subject_name(_name("litellm e2e test authority"))
        .issuer_name(_name("litellm e2e test authority"))
        .public_key(ca_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=1))
        .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True, key_cert_sign=True, crl_sign=True, content_commitment=False,
                key_encipherment=False, data_encipherment=False, key_agreement=False,
                encipher_only=False, decipher_only=False,
            ),
            critical=True,
        )
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(ca_key.public_key()), critical=False)
        .sign(ca_key, hashes.SHA256())
    )
    key = ec.generate_private_key(ec.SECP256R1())
    # Python 3.13 verifies with VERIFY_X509_STRICT, which refuses a certificate
    # without the key identifiers: «Missing Authority Key Identifier»
    ca_identifier = ca.extensions.get_extension_for_class(x509.SubjectKeyIdentifier).value
    server = (
        x509.CertificateBuilder()
        .subject_name(_name(HOSTS[0]))
        .issuer_name(ca.subject)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(now - datetime.timedelta(minutes=5))
        .not_valid_after(now + datetime.timedelta(days=1))
        .add_extension(x509.SubjectAlternativeName([x509.DNSName(h) for h in HOSTS]), critical=False)
        .add_extension(x509.ExtendedKeyUsage([x509.oid.ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
        .add_extension(x509.SubjectKeyIdentifier.from_public_key(key.public_key()), critical=False)
        .add_extension(
            x509.AuthorityKeyIdentifier.from_issuer_subject_key_identifier(ca_identifier),
            critical=False,
        )
        .sign(ca_key, hashes.SHA256())
    )
    key_path = directory / "server.key"
    cert_path = directory / "server.pem"
    key_path.write_bytes(
        key.private_bytes(
            serialization.Encoding.PEM,
            serialization.PrivateFormat.PKCS8,
            serialization.NoEncryption(),
        )
    )
    cert_path.write_bytes(server.public_bytes(serialization.Encoding.PEM))
    return key_path, cert_path, ca.public_bytes(serialization.Encoding.PEM)


def publish_bundle(ca_pem: bytes) -> None:
    """The system bundle plus the test authority, written in one replace."""
    system = pathlib.Path(os.environ.get("SSL_CERT_FILE", "")).read_bytes()
    fd, temporary = tempfile.mkstemp(dir=CA_BUNDLE.parent, prefix=".bundle-")
    with os.fdopen(fd, "wb") as handle:
        handle.write(system.rstrip(b"\n") + b"\n" + ca_pem)
    os.chmod(temporary, 0o644)
    os.replace(temporary, CA_BUNDLE)


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def _answer(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        url = urllib.parse.urlsplit(self.path)
        path = url.path
        note = ""
        grant = ""
        form = {key: values[0] for key, values in urllib.parse.parse_qs(body.decode("utf-8", "replace")).items()}
        query = {key: values[0] for key, values in urllib.parse.parse_qs(url.query).items()}
        if path == "/oauth/token":
            grant = form.get("grant_type", "")
            note = f" grant_type={grant}"
        elif path == "/api/accounts/oauth/token":
            note = f" grant_type={form.get('grant_type', '')} client_id={form.get('client_id', '')}"
        elif path == "/api/accounts/oauth/revoke":
            note = f" token_type_hint={form.get('token_type_hint', '')} client_id={form.get('client_id', '')}"
        elif path == "/api/accounts/authorize":
            note = (
                f" client_id={query.get('client_id', '')} agent_name_hint={query.get('agent_name_hint', '')}"
                f" id_token_hint={'yes' if query.get('id_token_hint') else 'no'}"
            )
        elif path == "/v1/responses" and body:
            try:
                sent = json.loads(body)
                parts = [
                    str(part.get("type"))
                    for item in sent.get("input") or []
                    if isinstance(item.get("content"), list)
                    for part in item["content"]
                ]
                note = f" model={sent.get('model')} fields={','.join(sorted(sent))}" + (f" parts={','.join(parts)}" if parts else "")
            except ValueError:
                note = " body=not-json"
        if path == "/e2e/faults" and self.command == "POST":
            self._send(*SIWC.set_faults(json.loads(body or b"{}")))
            return
        if path == "/e2e/requests" and self.command == "GET":
            with SIWC.lock:
                logged = list(SIWC.requests)
            self._send(200, "application/json", json.dumps(logged).encode())
            return
        line = f"REQUEST {self.command} {path} host={self.headers.get('Host', '')}{note}"
        print(line, flush=True)
        with SIWC.lock:
            SIWC.requests.append(line)
        fault = SIWC.endpoint_fault(
            {
                "/api/accounts/oauth/token": "token",
                "/api/accounts/oauth/revoke": "revoke",
                "/v1/responses": "responses",
            }.get(path, "")
        )
        if fault == "broken" or fault.startswith("silent:"):
            # no answer at all: the client sees the connection closed
            if fault.startswith("silent:"):
                time.sleep(float(fault.removeprefix("silent:")))
            self.close_connection = True
            return
        if fault.startswith("delay:"):
            time.sleep(float(fault.removeprefix("delay:")))
        elif fault.startswith("status_"):
            status = int(fault.removeprefix("status_"))
            error = {"message": f"simulated failure with HTTP {status}", "type": "server_error", "param": None, "code": None}
            self._send(status, "application/json", json.dumps({"error": error}).encode())
            return
        if (self.command, path) == ("GET", "/oauth/authorize"):
            self._authorize(urllib.parse.parse_qs(url.query))
            return
        if (self.command, path) == ("GET", "/api/accounts/authorize"):
            target = SIWC.authorize(query)
            if isinstance(target, str):
                self._redirect(target)
                return
            self._send(*target)
            return
        connected = self.headers.get("Authorization", "") == "Bearer " + CONNECTED_TOKEN
        signed_in = SIWC.valid(self.headers.get("Authorization", ""))
        if (self.command, path) == ("POST", "/backend-api/codex/responses"):
            self._send(*_fixture(COMPLETED if connected else EXPIRED))
        elif (self.command, path) == ("GET", "/backend-api/codex/models"):
            self._send(*_fixture(MODELS if connected else EXPIRED))
        elif (self.command, path) == ("POST", "/oauth/token"):
            self._send(*_fixture(CODE_EXCHANGED if grant == "authorization_code" else REUSED))
        elif (self.command, path) == ("GET", "/.well-known/openid-configuration"):
            self._send(*_fixture(SIWC_DISCOVERY))
        elif (self.command, path) == ("GET", "/.well-known/jwks.json"):
            self._send(200, "application/json", json.dumps(SIWC.jwks).encode())
        elif (self.command, path) == ("POST", "/api/accounts/oauth/token"):
            self._send(*SIWC.token(form))
        elif (self.command, path) == ("POST", "/api/accounts/oauth/revoke"):
            self._send(*SIWC.revoke(form))
        elif (self.command, path) == ("GET", "/v1/models"):
            self._send(*_fixture(SIWC_MODELS if signed_in else SIWC_INVALID_TOKEN))
        elif (self.command, path) == ("POST", "/v1/responses"):
            self._send(*(SIWC.responses(json.loads(body or b"{}")) if signed_in else _fixture(SIWC_INVALID_TOKEN)))
        else:
            self._send(*_fixture((404, "application/json", None)))

    def _redirect(self, target: str) -> None:
        self.send_response(302)
        self.send_header("Location", target)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def _send(self, status: int, content_type: str, payload: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def _authorize(self, query: dict[str, list[str]]) -> None:
        """The sign-in page of OpenAI after the user signed in: the redirect to the
        registered address with the code and the state of the request (RFC 6749,
        section 4.1.2)."""
        redirect = query.get("redirect_uri", [""])[0]
        state = query.get("state", [""])[0]
        target = redirect + "?" + urllib.parse.urlencode({"code": AUTHORIZATION_CODE, "state": state})
        self.send_response(302)
        self.send_header("Location", target)
        self.send_header("Content-Length", "0")
        self.end_headers()

    do_GET = do_POST = do_PUT = do_DELETE = _answer

    def log_message(self, format: str, *args: object) -> None:
        return


#: the line tests/run-e2e.sh reads the log after: what the simulator logged before
#: it belongs to an earlier state of the test stack
RESET_MARK = "SIMULATOR RESET"


def reset(signum: int, frame: object) -> None:
    """SIGHUP: the state of «Sign in with ChatGPT» back to the seed, without a restart,
    so the certificate authority the proxies trust stays the same."""
    global SIWC
    SIWC = SignInWithChatGPT()
    print(RESET_MARK, flush=True)


def main() -> None:
    signal.signal(signal.SIGHUP, reset)
    with tempfile.TemporaryDirectory() as directory:
        key_path, cert_path, ca_pem = certificates(pathlib.Path(directory))
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert_path, key_path)
        server = http.server.ThreadingHTTPServer(("0.0.0.0", 443), Handler)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        publish_bundle(ca_pem)
        print(f"simulator: serving {', '.join(HOSTS)} on port 443", file=sys.stderr, flush=True)
        server.serve_forever()


if __name__ == "__main__":
    main()
