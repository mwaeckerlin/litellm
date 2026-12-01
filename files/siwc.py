"""«Sign in with ChatGPT»: OpenAI's own sign-in for open-source apps, as a
subscription provider of the proxy beside litellm-mysubs.

The flow is the one OpenAI documents for ChatGPT plan usage in open-source and
locally hosted apps (https://developers.openai.com/siwc/token-sharing-open-source):

- registration through `client_id=dynamic_agent_client` with the app name and
  the host ID of this proxy, which is created once and kept on the volume;
  later sign-ins reuse the issued client ID;
- PKCE, `state` and `nonce` per attempt, a loopback redirect on 127.0.0.1 whose
  address the administrator pastes into the page, the code exchange at the
  token endpoint, the ID token verified against OpenAI's JWKS;
- inference on `POST https://api.openai.com/v1/responses` with `store: false`
  and `stream: true`, without the fields the route refuses, and the renewal of
  the rotating tokens, serialized across the workers of the proxy.

The card lives on the subscription page of litellm-mysubs, under the same
administrator check, and the models it applies are served as `siwc/<slug>`.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import functools
import hashlib
import html
import json
import os
import pathlib
import secrets
import tempfile
import time
import urllib.parse
import uuid
from collections.abc import AsyncIterator, Callable, Mapping
from dataclasses import asdict, dataclass
from typing import Any, ClassVar, Final

import httpx

PROVIDER: Final = "openai-siwc"
LABEL: Final = "Use your ChatGPT plan"
#: the custom provider of LiteLLM that serves the models, and the prefix of their names
CUSTOM_PROVIDER: Final = "siwc"
MODEL_PREFIX: Final = CUSTOM_PROVIDER + "/"
#: the app name OpenAI shows the user at the registration, the same on every installation
AGENT_NAME: Final = "LiteLLM"

ISSUER: Final = "https://auth.openai.com"
DISCOVERY_URL: Final = ISSUER + "/.well-known/openid-configuration"
AUTHORIZE_URL: Final = ISSUER + "/api/accounts/authorize"
TOKEN_URL: Final = ISSUER + "/api/accounts/oauth/token"
API_BASE: Final = "https://api.openai.com/v1"
RESOURCE: Final = API_BASE
REDIRECT_URI: Final = "http://127.0.0.1:1455/auth/callback"
CALLBACK_ORIGIN: Final = "http://127.0.0.1:1455"
REGISTRATION_CLIENT: Final = "dynamic_agent_client"
PLAN_SCOPE: Final = "chatgpt.tokens.use.direct"
SCOPES: Final = "openid profile email offline_access resource.invoke " + PLAN_SCOPE
USAGE_URL: Final = "https://chatgpt.com/settings/usage"

#: refresh errors after which the refresh token is spent for good
#: (Errors and recovery, «Refresh errors»)
UNUSABLE_REFRESH: Final = frozenset(
    {
        "invalid_grant",
        "invalid_refresh_token",
        "token_expired",
        "refresh_token_expired",
        "refresh_token_invalidated",
        "refresh_token_reused",
    }
)

#: a pending sign-in is valid as long as the code of the provider, ten minutes
PENDING_TTL_S: Final = 600.0

#: the status the client receives per structured error code (Errors and recovery,
#: «Structured Responses errors»)
ERROR_STATUS: Final[Mapping[str, int]] = {
    "subscription_sharing_user_not_eligible": 403,
    "subscription_sharing_usage_limit_exceeded": 429,
    "subscription_sharing_usage_unavailable": 503,
    "subscription_sharing_unsupported_capability": 400,
    "subscription_sharing_route_not_supported": 403,
    "subscription_sharing_invalid_user": 401,
    "chatpass_v2_scope_not_authorized": 403,
    "chatpass_v2_invalid_authorization_context": 403,
    "subscription_sharing_user_unavailable": 503,
}


class SignInError(RuntimeError):
    """A step of the sign-in that failed, with the message the administrator reads."""


class SignInEnded(SignInError):
    """OpenAI refused the refresh token for good: the tokens are removed."""

    def __init__(self, code: str) -> None:
        self.code = code
        super().__init__(
            f"OpenAI ended the sign-in ({code}); connect «Sign in with ChatGPT» again on the subscription page"
        )


class SettingError(ValueError):
    """A setting of «Sign in with ChatGPT» that is not valid; it stops the start."""


@dataclass(frozen=True, slots=True)
class Settings:
    """The times of the renewal and of the calls to OpenAI, set by the operator."""

    renew_interval_s: float = 60.0
    renew_before_s: float = 300.0
    request_renew_before_s: float = 60.0
    http_timeout_s: float = 30.0
    response_timeout_s: float = 600.0
    revoke_retries_s: tuple[float, ...] = (0.0, 1.0, 3.0)

    #: the variable of each setting
    VARIABLES: ClassVar[dict[str, str]] = {
        "renew_interval_s": "SIWC_RENEW_INTERVAL_S",
        "renew_before_s": "SIWC_RENEW_BEFORE_S",
        "request_renew_before_s": "SIWC_REQUEST_RENEW_BEFORE_S",
        "http_timeout_s": "SIWC_HTTP_TIMEOUT_S",
        "response_timeout_s": "SIWC_RESPONSE_TIMEOUT_S",
        "revoke_retries_s": "SIWC_REVOKE_RETRIES_S",
    }

    @property
    def lock_timeout_s(self) -> float:
        """How long a step waits for `siwc.json`: a holder renews with at most one call to
        OpenAI, and two waiters may stand before it."""
        return 3 * self.http_timeout_s

    @classmethod
    def from_environ(cls, environ: Mapping[str, str]) -> Settings:
        values: dict[str, Any] = {}
        for field, variable in cls.VARIABLES.items():
            raw = environ.get(variable, "").strip()
            if not raw:
                continue
            default = getattr(cls(), field)
            if isinstance(default, tuple):
                try:
                    delays = tuple(float(part) for part in raw.split(","))
                except ValueError:
                    delays = ()
                if not delays or any(delay < 0 for delay in delays):
                    raise SettingError(
                        f"{variable}={raw!r} is not a comma separated list of seconds of 0 or more "
                        f"(default {','.join(f'{delay:g}' for delay in default)})"
                    )
                values[field] = delays
                continue
            try:
                seconds = float(raw)
            except ValueError:
                seconds = 0.0
            if not seconds > 0:
                raise SettingError(f"{variable}={raw!r} is not a number of seconds greater than 0 (default {default:g})")
            values[field] = seconds
        return cls(**values)


# -- storage -------------------------------------------------------------------


class Store:
    """`siwc.json` on the subscription volume: the host ID, the registration and the models.

    Every change runs read, decide and write under the lock file of litellm-mysubs,
    so a renewal of one worker and an action on the page of another never write over
    each other; the file is replaced atomically with mode 0600.
    """

    def __init__(self, path: pathlib.Path, lock_timeout_s: float) -> None:
        self.path = path
        self.lock_timeout_s = lock_timeout_s

    def read(self) -> dict[str, Any]:
        try:
            info = self.path.stat()
        except FileNotFoundError:
            return {}
        if info.st_mode & 0o077:
            raise SignInError(
                f"{self.path} can be read by others (mode {info.st_mode & 0o777:o}); "
                "the proxy uses it only with mode 0600, set it with chmod 600"
            )
        try:
            text = self.path.read_text(encoding="utf-8")
            if not text.strip():
                # a file the write cut short, not the absence of a registration
                raise SignInError(
                    f"{self.path} is empty; restore it from a backup, or remove it to register the proxy again"
                )
            return json.loads(text)
        except (OSError, ValueError) as error:
            raise SignInError(f"{self.path} cannot be read: {error}") from error

    def _busy(self, error: Exception) -> SignInError:
        return SignInError(
            f"another worker of the proxy has held {self.path} for more than {self.lock_timeout_s:g} s; "
            f"try again ({error})"
        )

    def _write(self, data: Mapping[str, Any]) -> None:
        fd, temporary = tempfile.mkstemp(dir=self.path.parent, prefix=".siwc-")
        try:
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(data, handle, indent=2, sort_keys=True)
                # on disk before the name points at it: the file carries a rotated refresh token
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, self.path)
        except BaseException:
            with contextlib.suppress(FileNotFoundError):
                os.unlink(temporary)
            raise

    @contextlib.asynccontextmanager
    async def change(self) -> AsyncIterator[dict[str, Any]]:
        """The stored data for one decision; written back when the block ends without error."""
        from litellm_mysubs.credentials.lock import LockBusyError, async_file_lock

        try:
            async with async_file_lock(self.path, timeout_s=self.lock_timeout_s):
                data = self.read()
                before = json.dumps(data, sort_keys=True)
                yield data
                if json.dumps(data, sort_keys=True) != before:
                    self._write(data)
        except LockBusyError as error:
            raise self._busy(error) from error


def _connected(registration: Mapping[str, Any] | None) -> bool:
    return bool(registration and registration.get("access_token") and registration.get("refresh_token"))


# -- OpenAI endpoints ------------------------------------------------------------


def _b64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def _oauth_error(response: httpx.Response) -> str:
    """The machine-readable code of a refused OAuth request: `error` as a string, or
    `error.code` in the shape of the API errors."""
    with contextlib.suppress(Exception):
        payload = response.json()
        error = payload.get("error")
        if isinstance(error, str):
            return error
        if isinstance(error, Mapping) and error.get("code"):
            return str(error["code"])
    return f"HTTP {response.status_code}"


class Unreachable(SignInError):
    """OpenAI did not answer a call: no connection, a broken one, or no answer in time."""


class OpenAI:
    """The discovery document, the JWKS, the token, revocation and model endpoints of OpenAI.

    Every call ends within `http_timeout_s`, connection and answer together, so a renewal
    holds `siwc.json` no longer than that."""

    def __init__(self, settings: Settings) -> None:
        self.settings = settings
        self._discovery: dict[str, Any] | None = None
        self._keys: dict[str, Any] = {}

    async def _call(self, method: str, url: str, **kwargs: Any) -> httpx.Response:
        timeout = self.settings.http_timeout_s

        async def send() -> httpx.Response:
            async with httpx.AsyncClient(timeout=timeout) as client:
                response = await client.request(method, url, **kwargs)
                await response.aread()
                return response

        try:
            return await asyncio.wait_for(send(), timeout)
        except TimeoutError as error:
            raise Unreachable(f"OpenAI did not answer {method} {url} within {timeout:g} s") from error
        except httpx.HTTPError as error:
            raise Unreachable(f"OpenAI could not be reached at {url}: {type(error).__name__} {error}".strip()) from error

    async def discovery(self) -> dict[str, Any]:
        if self._discovery is None:
            response = await self._call("GET", DISCOVERY_URL)
            if response.status_code != 200:
                raise SignInError(f"OpenAI did not serve its discovery document {DISCOVERY_URL} (HTTP {response.status_code})")
            self._discovery = response.json()
        return self._discovery

    async def _key(self, kid: str) -> Any:
        import jwt

        if kid not in self._keys:
            uri = (await self.discovery())["jwks_uri"]
            response = await self._call("GET", uri)
            if response.status_code != 200:
                raise SignInError(f"OpenAI did not serve its signing keys {uri} (HTTP {response.status_code})")
            self._keys = {str(key.get("kid")): jwt.PyJWK(key).key for key in response.json().get("keys", [])}
        if kid not in self._keys:
            raise SignInError(f"the ID token of OpenAI is signed with the key {kid!r}, which OpenAI does not publish")
        return self._keys[kid]

    async def verify_id_token(self, token: str, *, client_id: str, nonce: str) -> dict[str, Any]:
        """The claims of an ID token whose signature, issuer, audience, expiry and nonce hold."""
        import jwt

        claimed: dict[str, Any] = {}
        with contextlib.suppress(jwt.PyJWTError):
            claimed = jwt.decode(token, options={"verify_signature": False})
        try:
            header = jwt.get_unverified_header(token)
            claims = jwt.decode(
                token,
                await self._key(str(header.get("kid"))),
                algorithms=["RS256"],
                audience=client_id,
                issuer=ISSUER,
                options={"require": ["exp", "iat", "sub", "aud", "iss"]},
            )
        except jwt.InvalidSignatureError as error:
            raise SignInError("the signature of the ID token of OpenAI matches no key OpenAI publishes") from error
        except jwt.ExpiredSignatureError as error:
            raise SignInError("the ID token of OpenAI has expired") from error
        except jwt.InvalidIssuerError as error:
            raise SignInError(
                f"the ID token was issued by {claimed.get('iss')!r}, not by {ISSUER}"
            ) from error
        except jwt.InvalidAudienceError as error:
            raise SignInError(
                f"the ID token was issued for {claimed.get('aud')!r}, not for the client {client_id} of this proxy"
            ) from error
        except jwt.PyJWTError as error:
            raise SignInError(f"the ID token of OpenAI does not verify: {error}") from error
        if claims.get("nonce") != nonce:
            raise SignInError("the ID token of OpenAI carries another nonce than this sign-in")
        return claims

    async def token(self, form: Mapping[str, str]) -> httpx.Response:
        return await self._call("POST", TOKEN_URL, data=dict(form), headers={"Accept": "application/json"})

    async def revoke(self, refresh_token: str, client_id: str) -> bool:
        """Ends the renewable session; True when OpenAI confirmed it with HTTP 200.

        A failure of OpenAI (5xx) or of the connection is tried again after each delay of
        `revoke_retries_s`; any other answer is final."""
        endpoint = (await self.discovery()).get("revocation_endpoint")
        if not endpoint:
            return False
        form = {"token": refresh_token, "token_type_hint": "refresh_token", "client_id": client_id}
        for delay in self.settings.revoke_retries_s:
            await asyncio.sleep(delay)
            try:
                response = await self._call("POST", endpoint, data=form)
            except Unreachable:
                continue
            if response.status_code == 200:
                return True
            if response.status_code < 500:
                return False
        return False

    async def models(self, access_token: str) -> httpx.Response:
        return await self._call("GET", API_BASE + "/models", headers={"Authorization": "Bearer " + access_token})


# -- the sign-in -------------------------------------------------------------------


@dataclass(frozen=True, slots=True)
class Pending:
    state: str
    nonce: str
    verifier: str
    client_id: str | None
    created: float


class SignIn:
    """The sign-in, the renewal and the models of «Sign in with ChatGPT»."""

    def __init__(self, store: Store, settings: Settings) -> None:
        self.store = store
        self.settings = settings
        self.openai = OpenAI(settings)
        self._sweep: asyncio.Task[None] | None = None

    # -- state

    def registration(self) -> dict[str, Any]:
        """The stored registration; a `siwc.json` that cannot be read raises `SignInError`
        with the reason, which the card and every step show."""
        return dict(self.store.read().get("registration") or {})

    def connected(self) -> bool:
        """For the metrics: a `siwc.json` that cannot be read counts as not connected."""
        try:
            return _connected(self.registration())
        except SignInError:
            return False

    def models(self) -> list[str]:
        try:
            return [str(slug) for slug in self.store.read().get("models") or []]
        except Exception:
            return []

    @property
    def discovered(self) -> list[dict[str, str]] | None:
        """The models the last «See models» listed, kept in the file for every worker."""
        try:
            listed = self.store.read().get("discovered")
        except Exception:
            return None
        return None if listed is None else [dict(model) for model in listed]

    def state(self) -> dict[str, Any]:
        registration = self.registration()
        expires = float(registration.get("expires_at") or 0)
        return {
            "provider": PROVIDER,
            "label": LABEL,
            "connected": _connected(registration),
            "registered": bool(registration.get("client_id")),
            "account": registration.get("email") or "",
            "expires_in_s": max(0, int(expires - time.time())) if _connected(registration) and expires else None,
            "applied": [MODEL_PREFIX + slug for slug in self.models()],
        }

    # -- authorization

    async def begin(self) -> str:
        """The address of OpenAI's sign-in for this attempt.

        The attempt is kept in `siwc.json`, so the paste may reach another worker of
        the proxy, or the same one after a restart, within the ten minutes."""
        now = time.time()
        async with self.store.change() as data:
            if not data.get("host_id"):
                data["host_id"] = "urn:uuid:" + str(uuid.uuid4())
            host_id = str(data["host_id"])
            registration = dict(data.get("registration") or {})
            client_id = registration.get("client_id") or None
            pending = Pending(
                state=secrets.token_urlsafe(24),
                nonce=secrets.token_urlsafe(24),
                verifier=secrets.token_urlsafe(48),
                client_id=client_id,
                created=now,
            )
            attempts = {
                key: value
                for key, value in (data.get("pending") or {}).items()
                if now - float(value.get("created") or 0) < PENDING_TTL_S
            }
            attempts[pending.state] = asdict(pending)
            data["pending"] = attempts
        query: dict[str, str] = {"client_id": client_id or REGISTRATION_CLIENT}
        if client_id is None:
            query["agent_name_hint"] = AGENT_NAME
        query["ext_agent_host_id"] = host_id
        if client_id is not None and registration.get("id_token"):
            query["id_token_hint"] = str(registration["id_token"])
        if client_id is not None and registration.get("email"):
            query["login_hint"] = str(registration["email"])
        query.update(
            {
                "response_type": "code",
                "redirect_uri": REDIRECT_URI,
                "scope": SCOPES,
                "resource": RESOURCE,
                "state": pending.state,
                "nonce": pending.nonce,
                "code_challenge_method": "S256",
                "code_challenge": _b64url(hashlib.sha256(pending.verifier.encode("ascii")).digest()),
            }
        )
        return AUTHORIZE_URL + "?" + urllib.parse.urlencode(query, quote_via=urllib.parse.quote)

    async def complete(self, pasted: str) -> dict[str, Any]:
        """Closes the sign-in with the address the browser landed on."""
        query = urllib.parse.parse_qs(urllib.parse.urlsplit(pasted.strip()).query)

        def one(name: str) -> str:
            return (query.get(name) or [""])[0]

        async with self.store.change() as data:
            attempts = dict(data.get("pending") or {})
            found = attempts.pop(one("state"), None) if one("state") else None
            data["pending"] = attempts
        pending = Pending(**found) if isinstance(found, Mapping) else None
        if pending is None or time.time() - pending.created >= PENDING_TTL_S:
            raise SignInError(
                "the pasted address belongs to no sign-in of this page, or it is older than ten minutes; "
                "press «Continue with ChatGPT» again and paste the address the new window lands on"
            )
        if one("error"):
            if one("error") == "access_denied":
                raise SignInError("the use of the ChatGPT plan was declined at OpenAI; nothing was stored")
            raise SignInError(f"OpenAI refused the sign-in: {one('error')} {one('error_description')}".strip())
        if not one("code"):
            raise SignInError("the pasted address carries no code; paste the whole address of the window")
        returned = one("client_id")
        if pending.client_id is None:
            if not returned or returned == REGISTRATION_CLIENT:
                raise SignInError(
                    "OpenAI returned no issued client ID, so the registration is incomplete; "
                    "nothing was stored, press «Continue with ChatGPT» again"
                )
            client_id = returned
        else:
            if returned and returned != pending.client_id:
                raise SignInError(
                    f"OpenAI returned the client ID {returned}, this proxy is registered as {pending.client_id}; "
                    "nothing was replaced"
                )
            client_id = pending.client_id

        response = await self.openai.token(
            {
                "grant_type": "authorization_code",
                "client_id": client_id,
                "code": one("code"),
                "code_verifier": pending.verifier,
                "redirect_uri": REDIRECT_URI,
                "resource": RESOURCE,
            }
        )
        if response.status_code != 200:
            code = _oauth_error(response)
            if code == "invalid_grant":
                raise SignInError("OpenAI refused the code (invalid_grant); press «Continue with ChatGPT» again")
            raise SignInError(f"OpenAI refused the code exchange: {code}; press «Continue with ChatGPT» again")
        tokens = response.json()
        try:
            claims = await self.openai.verify_id_token(
                str(tokens.get("id_token") or ""), client_id=client_id, nonce=pending.nonce
            )
        except SignInError as error:
            raise SignInError(f"{error}; nothing was stored, press «Continue with ChatGPT» again") from error
        scopes = sorted(str(tokens.get("scope") or "").split())
        now = time.time()

        async with self.store.change() as data:
            previous = dict(data.get("registration") or {})
            if pending.client_id is not None and previous.get("subject") and previous["subject"] != claims["sub"]:
                raise SignInError(
                    "OpenAI signed in another ChatGPT account than the one this proxy is registered for; "
                    "nothing was replaced"
                )
            registration: dict[str, Any] = {
                "email": str(claims.get("email") or previous.get("email") or ""),
                "issuer": ISSUER,
                "subject": str(claims["sub"]),
                "client_id": client_id,
                "ext_agent_host_id": str(data.get("host_id") or ""),
                "id_token": str(tokens.get("id_token") or ""),
                "token_type": str(tokens.get("token_type") or "Bearer"),
                "expires_in": int(tokens.get("expires_in") or 0),
                "expires_at": now + float(tokens.get("expires_in") or 0),
                "scopes": scopes,
                "saved_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
                "welcomed": bool(previous.get("welcomed")),
            }
            if PLAN_SCOPE in scopes and tokens.get("refresh_token"):
                registration["access_token"] = str(tokens.get("access_token") or "")
                registration["refresh_token"] = str(tokens["refresh_token"])
            data["registration"] = registration
            data.pop("discovered", None)
        if PLAN_SCOPE not in scopes:
            raise SignInError(
                "you signed in, but OpenAI did not grant the use of the ChatGPT plan "
                f"({PLAN_SCOPE}); press «Continue with ChatGPT» again and allow it"
            )
        if not tokens.get("refresh_token"):
            raise SignInError("OpenAI returned no refresh token (offline_access); press «Continue with ChatGPT» again")
        return registration

    async def welcomed(self) -> None:
        async with self.store.change() as data:
            registration = dict(data.get("registration") or {})
            registration["welcomed"] = True
            data["registration"] = registration

    # -- renewal

    async def refresh(self, *, spent: str | None = None, skew_s: float | None = None) -> dict[str, Any] | None:
        """Renews the tokens under the lock; None when nothing is connected.

        `spent` is a refresh token the caller saw refused or about to expire: when the
        file already carries another one, a peer renewed and its result is adopted.
        With `skew_s`, only a token that expires within that time is renewed.
        """
        from litellm._logging import verbose_proxy_logger

        again = f"the sign-in is kept and its renewal tried again within {self.settings.renew_interval_s:g} s"
        async with self.store.change() as data:
            registration = dict(data.get("registration") or {})
            if not _connected(registration):
                return None
            if spent is not None and registration["refresh_token"] != spent:
                return registration
            if skew_s is not None and float(registration.get("expires_at") or 0) - time.time() > skew_s:
                return registration
            try:
                response = await self.openai.token(
                    {
                        "grant_type": "refresh_token",
                        "client_id": str(registration["client_id"]),
                        "refresh_token": str(registration["refresh_token"]),
                        "resource": RESOURCE,
                    }
                )
            except Unreachable as error:
                raise Unreachable(f"{error}; {again}") from error
            if response.status_code == 200:
                tokens = response.json()
                now = time.time()
                registration["access_token"] = str(tokens.get("access_token") or "")
                registration["refresh_token"] = str(tokens.get("refresh_token") or registration["refresh_token"])
                if tokens.get("id_token"):
                    registration["id_token"] = str(tokens["id_token"])
                registration["expires_in"] = int(tokens.get("expires_in") or 0)
                registration["expires_at"] = now + float(tokens.get("expires_in") or 0)
                if tokens.get("scope"):
                    registration["scopes"] = sorted(str(tokens["scope"]).split())
                registration["saved_at"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
                data["registration"] = registration
                return registration
            code = _oauth_error(response)
            status = f"HTTP {response.status_code}" + ("" if code.startswith("HTTP ") else f", {code}")
            if code in UNUSABLE_REFRESH or response.status_code == 401:
                registration.pop("access_token", None)
                registration.pop("refresh_token", None)
                data["registration"] = registration
                verbose_proxy_logger.warning(
                    "siwc: OpenAI refused the refresh token (%s), credential removed; connect the subscription again",
                    code,
                )
                ended = SignInEnded(code)
            elif response.status_code >= 500:
                raise Unreachable(f"OpenAI could not renew the sign-in ({status}); {again}")
            else:
                raise SignInError(f"OpenAI refused the renewal ({status}); {again}")
        raise ended

    async def access_token(self, model: str = "") -> tuple[str, str]:
        """The access token for a request and its refresh token, renewed shortly before expiry.

        A renewal OpenAI refuses for good answers 401; a renewal that fails otherwise keeps
        the sign-in and answers 503, so the client tries again."""
        try:
            registration = self.registration()
        except SignInError as error:
            raise _error(500, f"{PROVIDER}: {error}", model) from error
        if not _connected(registration):
            raise _auth_error(f"No API key for provider: {PROVIDER}")
        before = self.settings.request_renew_before_s
        if float(registration.get("expires_at") or 0) - time.time() <= before:
            try:
                renewed = await self.refresh(spent=str(registration["refresh_token"]), skew_s=before)
            except SignInEnded as error:
                raise _auth_error(str(error)) from error
            except SignInError as error:
                raise _error(503, f"{PROVIDER}: {error}", model) from error
            if renewed is None or not _connected(renewed):
                raise _auth_error(f"No API key for provider: {PROVIDER}")
            registration = renewed
        return str(registration["access_token"]), str(registration["refresh_token"])

    async def _sweep_forever(self) -> None:
        from litellm._logging import verbose_proxy_logger

        while True:
            try:
                await self.refresh(skew_s=self.settings.renew_before_s)
            except SignInEnded:
                pass
            except SignInError as error:
                verbose_proxy_logger.warning("siwc: the renewal failed: %s", error)
            except Exception:
                verbose_proxy_logger.exception(
                    "siwc: the renewal failed; it is tried again in %g s", self.settings.renew_interval_s
                )
            await asyncio.sleep(self.settings.renew_interval_s)

    def start(self) -> None:
        if self._sweep is None or self._sweep.done():
            self._sweep = asyncio.get_running_loop().create_task(self._sweep_forever())

    async def stop(self) -> None:
        if self._sweep is not None:
            self._sweep.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await self._sweep

    # -- sign-out

    async def disconnect(self) -> bool:
        """Revokes the renewable session and removes the tokens; True when OpenAI confirmed."""
        registration = self.registration()
        confirmed = False
        if registration.get("refresh_token") and registration.get("client_id"):
            # an unreachable OpenAI leaves the session open there, the tokens go here all the same
            with contextlib.suppress(Exception):
                confirmed = await self.openai.revoke(str(registration["refresh_token"]), str(registration["client_id"]))
        async with self.store.change() as data:
            kept = dict(data.get("registration") or {})
            for name in ("access_token", "refresh_token", "id_token"):
                kept.pop(name, None)
            data["registration"] = kept
            data["models"] = []
            data.pop("discovered", None)
        apply_models([])
        return confirmed

    # -- models

    async def discover(self) -> list[dict[str, str]]:
        token, _ = await self.access_token()
        response = await self.openai.models(token)
        if response.status_code != 200:
            raise SignInError(f"OpenAI did not list the models (HTTP {response.status_code}): {_oauth_error(response)}")
        listed = [
            {"slug": str(model["slug"]), "display_name": str(model.get("display_name") or model["slug"])}
            for model in response.json().get("models", [])
            if model.get("visibility") == "list" and model.get("slug")
        ]
        async with self.store.change() as data:
            data["discovered"] = listed
        return listed

    async def apply(self, chosen: list[str]) -> tuple[list[str], list[str]]:
        async with self.store.change() as data:
            known = {str(model.get("slug")) for model in data.get("discovered") or []}
            if not known:
                raise SignInError("no model list to apply; press «See models» first")
            slugs = [slug for slug in (name.removeprefix(MODEL_PREFIX) for name in chosen) if slug in known]
            before = [str(slug) for slug in data.get("models") or []]
            data["models"] = slugs
        apply_models(slugs)
        added = [MODEL_PREFIX + slug for slug in slugs if slug not in before]
        removed = [MODEL_PREFIX + slug for slug in before if slug not in slugs]
        return added, removed

    def reapply(self) -> int:
        """The applied models into the Router at the start; without a sign-in they answer
        401 «No API key for provider: openai-siwc» until it is connected again."""
        return apply_models(self.models())


def _auth_error(message: str) -> Exception:
    import litellm

    return litellm.exceptions.AuthenticationError(message=message, llm_provider=PROVIDER, model="")


# -- the Router ------------------------------------------------------------------

MANAGED_BY: Final = "siwc"


def deployment(slug: str) -> dict[str, Any]:
    """The Router entry of one model. Its `api_base` makes it a deployment with an address
    of its own, which litellm-mysubs leaves to LiteLLM instead of answering it by its name
    (`plugin.py`, `is_operator_deployment`). `cooldown_time: 0` keeps the Router from
    parking the only deployment of the model after a refusal, so every client gets the
    refusal of OpenAI itself (a dead sign-in, an exhausted plan) instead of «All
    deployments for selected model are in cooldown»."""
    return {
        "model_name": MODEL_PREFIX + slug,
        "litellm_params": {"model": MODEL_PREFIX + slug, "custom_llm_provider": CUSTOM_PROVIDER, "api_base": API_BASE},
        "model_info": {"id": MODEL_PREFIX + slug, "managed_by": MANAGED_BY, "mode": "chat", "cooldown_time": 0},
    }


def apply_models(slugs: list[str]) -> int:
    """Replaces the deployments of this provider in the proxy's Router, keeping every other."""
    from litellm.proxy import proxy_server

    router = getattr(proxy_server, "llm_router", None)
    if router is None:
        return 0
    kept = [d for d in (router.model_list or []) if (d.get("model_info") or {}).get("managed_by") != MANAGED_BY]
    gone = {
        (d.get("litellm_params") or {}).get("model")
        for d in (router.model_list or [])
        if (d.get("model_info") or {}).get("managed_by") == MANAGED_BY
    } - {MODEL_PREFIX + slug for slug in slugs}
    router.set_model_list(kept + [deployment(slug) for slug in slugs])
    # The Router only ever adds to `deployment_names`, and a name that stays there is routed to
    # the Router as a specific deployment, which answers 429 «No deployments available» for a
    # model that was removed. Without it the name is unknown, as a name never applied is.
    stale = [name for name in gone if name]
    if stale and hasattr(router, "deployment_names"):
        still_named = {(d.get("litellm_params") or {}).get("model") for d in (router.model_list or [])}
        router.deployment_names = [
            name for name in list(router.deployment_names) if name not in stale or name in still_named
        ]
    return len(slugs)


def is_model(model: str) -> bool:
    """Whether a requested model is a deployment of this provider in the Router."""
    from litellm.proxy import proxy_server

    router = getattr(proxy_server, "llm_router", None)
    return any(
        d.get("model_name") == model and (d.get("model_info") or {}).get("managed_by") == MANAGED_BY
        for d in (getattr(router, "model_list", None) or [])
    )


# -- inference ---------------------------------------------------------------------

#: fields of a chat request that have a meaning on the Responses route of the plan
_PASSED: Final = ("parallel_tool_calls",)


def _text(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(str(part.get("text") or "") for part in content if isinstance(part, Mapping))
    return "" if content is None else str(content)


def _user_content(content: Any) -> Any:
    if not isinstance(content, list):
        return _text(content)
    parts: list[dict[str, Any]] = []
    for part in content:
        if not isinstance(part, Mapping):
            continue
        if part.get("type") == "text":
            parts.append({"type": "input_text", "text": str(part.get("text") or "")})
        elif part.get("type") == "image_url":
            image = part.get("image_url")
            url = image.get("url") if isinstance(image, Mapping) else image
            parts.append({"type": "input_image", "image_url": str(url)})
    return parts


def request_body(slug: str, messages: list[Any], params: Mapping[str, Any]) -> dict[str, Any]:
    """A chat completion as a Responses request of the plan route: `store: false`,
    `stream: true`, system messages as `instructions`, tools as function tools, and
    none of the fields the route refuses (Preview limitations)."""
    instructions: list[str] = []
    items: list[dict[str, Any]] = []
    for message in messages:
        role = message.get("role")
        content = message.get("content")
        if role in ("system", "developer"):
            instructions.append(_text(content))
        elif role == "user":
            items.append({"role": "user", "content": _user_content(content)})
        elif role == "assistant":
            if _text(content):
                items.append({"role": "assistant", "content": _text(content)})
            for call in message.get("tool_calls") or []:
                function = call.get("function") or {}
                items.append(
                    {
                        "type": "function_call",
                        "call_id": str(call.get("id")),
                        "name": str(function.get("name")),
                        "arguments": str(function.get("arguments") or "{}"),
                    }
                )
        elif role == "tool":
            items.append(
                {"type": "function_call_output", "call_id": str(message.get("tool_call_id")), "output": _text(content)}
            )
    body: dict[str, Any] = {"model": slug, "input": items, "store": False, "stream": True}
    if instructions:
        body["instructions"] = "\n\n".join(text for text in instructions if text)
    tools = [
        {
            "type": "function",
            "name": str(tool["function"].get("name")),
            "description": str(tool["function"].get("description") or ""),
            "parameters": tool["function"].get("parameters") or {"type": "object", "properties": {}},
        }
        for tool in params.get("tools") or []
        if isinstance(tool, Mapping) and tool.get("type") == "function" and isinstance(tool.get("function"), Mapping)
    ]
    if tools:
        body["tools"] = tools
        choice = params.get("tool_choice")
        if isinstance(choice, str):
            body["tool_choice"] = choice
        elif isinstance(choice, Mapping) and isinstance(choice.get("function"), Mapping):
            body["tool_choice"] = {"type": "function", "name": str(choice["function"].get("name"))}
    if params.get("reasoning_effort"):
        body["reasoning"] = {"effort": str(params["reasoning_effort"])}
    for name in _PASSED:
        if name in params and tools:
            body[name] = params[name]
    return body


def _error(status: int, message: str, model: str) -> Exception:
    import litellm

    kinds: dict[int, Any] = {
        400: litellm.exceptions.BadRequestError,
        401: litellm.exceptions.AuthenticationError,
        403: litellm.exceptions.PermissionDeniedError,
        404: litellm.exceptions.NotFoundError,
        429: litellm.exceptions.RateLimitError,
        503: litellm.exceptions.ServiceUnavailableError,
    }
    kind = kinds.get(status)
    if kind is litellm.exceptions.PermissionDeniedError:
        response = httpx.Response(403, request=httpx.Request("POST", API_BASE + "/responses"))
        return kind(message=message, llm_provider=PROVIDER, model=model, response=response)
    if kind is not None:
        return kind(message=message, llm_provider=PROVIDER, model=model)
    return litellm.exceptions.APIError(status_code=status, message=message, llm_provider=PROVIDER, model=model)


def _describe(code: str, message: str) -> str:
    text = f"{PROVIDER}: {message or code}" + (f" ({code})" if code and code not in message else "")
    if code == "subscription_sharing_usage_limit_exceeded":
        text += f"; Manage usage: {USAGE_URL}"
    return text


def _refusal(response: httpx.Response, body: str, model: str) -> Exception:
    code, message = "", body.strip()
    with contextlib.suppress(Exception):
        payload = json.loads(body)
        error = payload.get("error")
        if isinstance(error, Mapping):
            code, message = str(error.get("code") or ""), str(error.get("message") or message)
        elif isinstance(payload.get("detail"), str):
            message = payload["detail"]
    status = ERROR_STATUS.get(code, response.status_code)
    return _error(status, _describe(code, message), model)


@dataclass(slots=True)
class _Call:
    index: int
    call_id: str
    name: str
    arguments: str = ""


class Answer:
    """The events of one Responses stream, as text, tool calls and usage."""

    def __init__(self, model: str) -> None:
        self.model = model
        self.text = ""
        self.calls: dict[int, _Call] = {}
        self.usage: dict[str, int] | None = None
        self.finish_reason: str | None = None

    def feed(self, event: Mapping[str, Any]) -> list[dict[str, Any]]:
        """The stream chunks this event yields."""
        kind = event.get("type")
        if kind == "response.output_text.delta":
            delta = str(event.get("delta") or "")
            self.text += delta
            return [_chunk(text=delta)]
        if kind == "response.output_item.added" and (event.get("item") or {}).get("type") == "function_call":
            item = event["item"]
            call = _Call(len(self.calls), str(item.get("call_id")), str(item.get("name")), str(item.get("arguments") or ""))
            self.calls[int(event.get("output_index", call.index))] = call
            return [_chunk(tool=call, arguments=call.arguments, first=True)]
        if kind == "response.function_call_arguments.delta":
            call = self.calls.get(int(event.get("output_index", -1)))
            if call is None:
                return []
            delta = str(event.get("delta") or "")
            call.arguments += delta
            return [_chunk(tool=call, arguments=delta)]
        if kind in ("response.completed", "response.incomplete"):
            usage = (event.get("response") or {}).get("usage") or {}
            self.usage = {
                "prompt_tokens": int(usage.get("input_tokens") or 0),
                "completion_tokens": int(usage.get("output_tokens") or 0),
                "total_tokens": int(usage.get("total_tokens") or 0),
            }
            if kind == "response.incomplete":
                self.finish_reason = "length"
            else:
                self.finish_reason = "tool_calls" if self.calls else "stop"
            return [_chunk(finish=self.finish_reason, usage=self.usage)]
        if kind in ("response.failed", "error"):
            error = (event.get("response") or {}).get("error") if kind == "response.failed" else event
            error = error or {}
            code = str(error.get("code") or "")
            raise _error(ERROR_STATUS.get(code, 502), _describe(code, str(error.get("message") or "")), self.model)
        return []


def _chunk(
    *,
    text: str = "",
    tool: _Call | None = None,
    arguments: str = "",
    first: bool = False,
    finish: str | None = None,
    usage: dict[str, int] | None = None,
) -> dict[str, Any]:
    tool_use = None
    if tool is not None:
        tool_use = {
            "id": tool.call_id if first else None,
            "type": "function",
            "function": {"name": tool.name if first else None, "arguments": arguments},
            "index": tool.index,
        }
    return {
        "text": text,
        "tool_use": tool_use,
        "is_finished": finish is not None,
        "finish_reason": finish or "",
        "usage": usage,
        "index": 0,
    }


class Inference:
    """The LiteLLM custom provider `siwc`: chat completions answered from the plan."""

    def __init__(self, sign_in: SignIn) -> None:
        self.sign_in = sign_in

    async def events(self, slug: str, messages: list[Any], params: Mapping[str, Any]) -> AsyncIterator[dict[str, Any]]:
        """The decoded events of the answer; a refused token is renewed once and the request repeated.

        Only an applied model is served: after «Sign out», or for a model never applied,
        the name is refused before anything is sent."""
        model = MODEL_PREFIX + slug
        try:
            self.sign_in.registration()
        except SignInError as error:
            raise _error(500, f"{PROVIDER}: {error}", model) from error
        if slug not in self.sign_in.models():
            raise _error(
                404,
                f"{PROVIDER}: {model} is not applied on this proxy; connect «Sign in with ChatGPT» "
                "and apply the model on the subscription page",
                model,
            )
        body = request_body(slug, messages, params)
        token, refresh = await self.sign_in.access_token(model)
        settings = self.sign_in.settings
        timeout = httpx.Timeout(settings.response_timeout_s, connect=settings.http_timeout_s)
        for attempt in (1, 2):
            try:
                async with httpx.AsyncClient(timeout=timeout) as client:
                    async with client.stream(
                        "POST",
                        API_BASE + "/responses",
                        json=body,
                        headers={
                            "Authorization": "Bearer " + token,
                            "Content-Type": "application/json",
                            "Accept": "text/event-stream",
                        },
                    ) as response:
                        if response.status_code == 401 and attempt == 1:
                            refused = (await response.aread()).decode("utf-8", "replace")
                            try:
                                renewed = await self.sign_in.refresh(spent=refresh)
                            except SignInEnded as error:
                                raise _error(401, f"{_describe('', _api_message(refused))}; {error}", model) from error
                            except SignInError as error:
                                raise _error(503, f"{PROVIDER}: {error}", model) from error
                            if renewed is None or not _connected(renewed):
                                raise _error(401, f"No API key for provider: {PROVIDER}", model)
                            token, refresh = str(renewed["access_token"]), str(renewed["refresh_token"])
                            continue
                        if response.status_code != 200:
                            raise _refusal(response, (await response.aread()).decode("utf-8", "replace"), model)
                        completed = False
                        async for line in response.aiter_lines():
                            if not line.startswith("data:"):
                                continue
                            data = line[5:].strip()
                            if not data or data == "[DONE]":
                                continue
                            event = json.loads(data)
                            yield event
                            if event.get("type") in ("response.completed", "response.incomplete"):
                                completed = True
                        if not completed:
                            raise _error(502, f"{PROVIDER}: the answer of OpenAI ended without response.completed", model)
                        return
            except httpx.TimeoutException as error:
                raise _error(
                    503,
                    f"{PROVIDER}: OpenAI did not answer in time ({type(error).__name__}; "
                    f"{settings.http_timeout_s:g} s to connect, {settings.response_timeout_s:g} s between two parts "
                    "of the answer); try again",
                    model,
                ) from error
            except httpx.HTTPError as error:
                raise _error(
                    503, f"{PROVIDER}: the connection to OpenAI failed ({type(error).__name__}: {error}); try again", model
                ) from error

    @staticmethod
    def slug(model: str) -> str:
        return model.removeprefix(MODEL_PREFIX)

    async def acompletion(self, model: str, messages: list[Any], optional_params: dict[str, Any], **_: Any) -> Any:
        import litellm

        answer = Answer(MODEL_PREFIX + self.slug(model))
        async for event in self.events(self.slug(model), messages, optional_params):
            answer.feed(event)
        message: dict[str, Any] = {"role": "assistant", "content": answer.text or None}
        if answer.calls:
            message["tool_calls"] = [
                {"id": call.call_id, "type": "function", "function": {"name": call.name, "arguments": call.arguments}}
                for call in sorted(answer.calls.values(), key=lambda call: call.index)
            ]
        return litellm.ModelResponse(
            model=self.slug(model),
            choices=[{"index": 0, "message": message, "finish_reason": answer.finish_reason or "stop"}],
            usage=answer.usage or {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0},
        )

    async def astreaming(
        self, model: str, messages: list[Any], optional_params: dict[str, Any], **_: Any
    ) -> AsyncIterator[dict[str, Any]]:
        answer = Answer(MODEL_PREFIX + self.slug(model))
        async for event in self.events(self.slug(model), messages, optional_params):
            for chunk in answer.feed(event):
                yield chunk


def _api_message(body: str) -> str:
    with contextlib.suppress(Exception):
        error = json.loads(body).get("error")
        if isinstance(error, Mapping):
            return str(error.get("message") or error.get("code") or body)
    return body.strip()


def custom_handler(sign_in: SignIn) -> Any:
    """The handler LiteLLM calls for `siwc/<slug>`, a CustomLLM over `Inference`."""
    from litellm.llms.custom_llm import CustomLLM

    inference = Inference(sign_in)

    class SignInWithChatGPT(CustomLLM):
        async def acompletion(self, *args: Any, **kwargs: Any) -> Any:  # type: ignore[override]
            return await inference.acompletion(**kwargs)

        async def astreaming(self, *args: Any, **kwargs: Any) -> Any:  # type: ignore[override]
            async for chunk in inference.astreaming(**kwargs):
                yield chunk

    return SignInWithChatGPT()


# -- the card on the subscription page ------------------------------------------------


def _card(sign_in: SignIn, base: str, logo: str) -> str:
    head = (
        f'<section class="card" id="{PROVIDER}">\n'
        f'  <header><img class="logo" src="{html.escape(logo)}" alt="" aria-hidden="true">\n'
        f"    <h2>{html.escape(LABEL)}</h2>"
    )
    try:
        registration = sign_in.registration()
        state = sign_in.state()
    except SignInError as error:
        return (
            head
            + '<span class="chip off">not readable</span></header>\n'
            + f'<div class="error">{html.escape(str(error))}</div>\n'
            + "</section>"
        )
    if not state["connected"]:
        return (
            head
            + '<span class="chip off">not connected</span></header>\n'
            + _CONNECT.format(base=base, provider=PROVIDER)
            + "</section>"
        )
    detail = [state["account"]] if state["account"] else []
    seconds = state["expires_in_s"]
    if seconds is not None:
        detail.append("expires in " + (f"{seconds // 60} min" if seconds < 3600 else f"{seconds // 3600} h"))
    if state["applied"]:
        detail.append(f"{len(state['applied'])} in Router")
    detail.append("renews automatically")
    if sign_in.discovered is None:
        body = _DISCOVER.format(base=base, detail=html.escape(" · ".join(detail)))
    else:
        chosen = set(sign_in.models())
        rows = "".join(
            _ROW.format(
                name=html.escape(MODEL_PREFIX + model["slug"]),
                display=html.escape(model["display_name"]),
                checked=" checked" if not chosen or model["slug"] in chosen else "",
            )
            for model in sign_in.discovered
        )
        body = _APPLY.format(base=base, detail=html.escape(" · ".join(detail)), rows=rows)
    welcome = "" if registration.get("welcomed") else _WELCOME.format(base=base)
    return (
        head
        + '<span class="chip on">connected</span></header>\n'
        + body
        + _USAGE.format(url=USAGE_URL)
        + _DISCONNECT.format(base=base, provider=PROVIDER)
        + welcome
        + "</section>"
    )


_CONNECT = """
<p class="muted">Complete eligible AI requests of this proxy with usage included in your ChatGPT plan
or credits balance, through OpenAI&rsquo;s own sign-in for open-source apps.</p>
<ol class="steps">
  <li>
    <form method="post" action="{base}/siwc/connect" data-connect="{provider}">
      <button class="primary">Continue with ChatGPT</button>
    </form>
    <span class="muted">sign in on the window that opens</span>
  </li>
  <li>
    <p class="muted">The window will show <em>&laquo;can&rsquo;t reach this page&raquo;</em>,
    as expected. Copy the address from its address bar and paste it here:</p>
    <form method="post" action="{base}/siwc/paste" class="paste">
      <input name="pasted" placeholder="http://127.0.0.1:1455/auth/callback?code=…" autocomplete="off">
      <button>Finish</button>
    </form>
  </li>
</ol>
"""

_DISCOVER = """
<p class="muted">{detail}</p>
<form method="post" action="{base}/siwc/discover">
  <button class="primary">See models</button></form>
"""

_APPLY = """
<p class="muted">{detail}</p>
<form method="post" action="{base}/siwc/apply">
  <table>{rows}</table>
  <div class="actions">
    <button class="primary">Apply</button>
    <button formaction="{base}/siwc/discover" formnovalidate>Rediscover</button>
  </div>
</form>
"""

_ROW = """<tr>
  <td><label><input type="checkbox" name="chosen" value="{name}"{checked}>
    <span>{name}</span></label></td>
  <td class="wire">{display}</td><td class="mark"></td>
</tr>"""

_USAGE = """
<p class="muted">The use of your plan and the limits of this app stand in ChatGPT:
<a href="{url}" target="_blank" rel="noopener">Manage usage</a></p>
"""

_DISCONNECT = """
<details class="alt danger">
  <summary>Sign out of ChatGPT</summary>
  <p class="muted">Ends the session at OpenAI, deletes the tokens from this proxy and removes
  from the Router the models it served. Coming back needs a new sign-in.</p>
  <form method="post" action="{base}/siwc/disconnect"
        onsubmit="return confirm('Sign out of ChatGPT? Coming back needs a new sign-in.')">
    <input type="hidden" name="confirm" value="{provider}">
    <button class="danger">Sign out</button>
  </form>
</details>
"""

_WELCOME = """
<dialog id="siwc-welcome">
  <h3>Your ChatGPT plan is connected</h3>
  <p class="muted">Choose &lsquo;See models&rsquo;, select the models to make available on this proxy, then
  choose &lsquo;Apply&rsquo;. You can manage your plan usage in the ChatGPT settings.</p>
  <form method="post" action="{base}/siwc/welcomed"><button class="primary">Got it</button></form>
</dialog>
<script>
 (function () {{
   var d = document.getElementById("siwc-welcome");
   if (d && d.showModal && !d.open) d.showModal();
 }})();
</script>
"""

#: The error of a step sent with the key of the box. The page then arrives by `fetch` and
#: `document.write`, its own script reads the address before the handler of litellm-mysubs
#: sets the one of the answer, and the `?error=` of that answer stayed unseen; this runs
#: after the handler and shows it where the page shows every error.
_ERROR_AFTER_FETCH = """
<script>
 setTimeout(function () {
   var box = document.getElementById("error");
   var text = new URLSearchParams(location.search).get("error");
   if (!box || !text || box.firstChild) return;
   var div = document.createElement("div");
   div.className = "error";
   div.textContent = text;
   box.appendChild(div);
 }, 0);
</script>
"""


# -- installation ------------------------------------------------------------------


def _wrap(owner: Any, name: str, make: Callable[[Any], Any]) -> None:
    original = getattr(owner, name)
    if getattr(original, "_siwc_wrapped", False):
        return
    wrapped = make(original)
    wrapped._siwc_wrapped = True
    setattr(owner, name, wrapped)


class WorkaroundError(RuntimeError):
    """A workaround of this module no longer finds what it changes in litellm-mysubs."""


def _not_by_name(original: Callable[..., bool]) -> Callable[..., bool]:
    """A name heuristic of litellm-mysubs that never claims a `siwc/` name: such a name
    is answered by this module or refused, never by another subscription."""

    @functools.wraps(original)
    def heuristic(model: Any, *args: Any, **kwargs: Any) -> bool:
        if str(model).lower().startswith(MODEL_PREFIX):
            return False
        return original(model, *args, **kwargs)

    return heuristic


def install(*, allowed: bool, refusal: str, directory: pathlib.Path, settings: Settings) -> SignIn | None:
    """Puts the card on the subscription page, its steps under the page's administrator
    check, the provider `siwc` into LiteLLM, its models into the Router and its renewal
    into the start of the proxy. Without `allowed`, every step answers 403 with `refusal`."""
    import litellm
    from fastapi import APIRouter, Form, HTTPException
    from fastapi.responses import JSONResponse, RedirectResponse, Response
    from litellm.utils import custom_llm_setup
    from litellm_mysubs import plugin
    from litellm_mysubs import routes as mysubs_routes
    from litellm_mysubs.credentials import oauth
    from litellm_mysubs.ui import app, service
    from litellm_mysubs.wire import anthropic, codex

    # litellm-mysubs answers a model without a deployment by its name: a name with
    # «gpt-» goes to the Codex login (`codex.is_codex_model`), so `siwc/gpt-5.5` after
    # «Sign out» would be answered by another subscription
    _wrap(codex, "is_codex_model", _not_by_name)
    _wrap(mysubs_routes, "is_gemini_model", _not_by_name)
    _wrap(plugin, "is_gemini_model", _not_by_name)
    _wrap(anthropic, "is_anthropic_model", _not_by_name)

    sign_in = SignIn(Store(directory / "siwc.json", settings.lock_timeout_s), settings) if allowed else None
    if sign_in is not None:
        litellm.custom_provider_map = [
            item for item in litellm.custom_provider_map if item.get("provider") != CUSTOM_PROVIDER
        ] + [{"provider": CUSTOM_PROVIDER, "custom_handler": custom_handler(sign_in)}]
        custom_llm_setup()

    def page_with_card(original: Callable[..., str]) -> Callable[..., str]:
        @functools.wraps(original)
        def _page(cards: Any, mysubs: Any, *, pairing: Any = None) -> str:
            banner = "" if pairing is None else app._pairing_panel(*pairing)
            body = "\n".join(app._card(card, mysubs) for card in cards)
            if sign_in is not None:
                body += "\n" + _card(sign_in, app.MOUNT_PATH, app.PROVIDER_LOGO["openai-codex"])
            return app._shell(banner + body)

        return _page

    # WORKAROUND: litellm-mysubs 0.1.19, ui/app.py, _SHELL. With the key of the box the
    # page writes the answer of every step over itself (`document.write`), and the four
    # top-level `const` of its script, declared a second time in the same window, stop
    # that script, so no step after the first carries the key; as `var` they may be
    # declared again. Fixed when _SHELL no longer declares them with `const`. Removal:
    # then a replacement finds nothing, WorkaroundError stops the start, and this block
    # goes. Since 2026-11-30.
    shell = app._SHELL
    for name in ("q", "esc", "clean", "e"):
        declared = f"\n const {name} = "
        if declared not in shell:
            raise WorkaroundError(
                f"litellm-mysubs no longer declares `const {name}` in ui/app.py _SHELL; the workaround "
                "of files/siwc.py for the key box is obsolete and has to be removed"
            )
        shell = shell.replace(declared, f"\n var {name} = ")

    def shell_with_callback(original: Callable[[str], str]) -> Callable[[str], str]:
        @functools.wraps(original)
        def _shell(body: str) -> str:
            endpoints = {provider: oauth.callback_origin(provider) for provider in app.PROVIDER_IDS}
            if sign_in is not None:
                endpoints[PROVIDER] = CALLBACK_ORIGIN
            return shell.format(body=body + _ERROR_AFTER_FETCH, endpoints=json.dumps(endpoints))

        return _shell

    _wrap(app, "_page", page_with_card)
    _wrap(app, "_shell", shell_with_callback)

    def required() -> SignIn:
        if sign_in is None:
            raise HTTPException(status_code=403, detail=refusal)
        return sign_in

    def back(error: Exception) -> RedirectResponse:
        """The page with the error above the cards. `app._back` puts the message into the
        address HTML-escaped and unencoded, so an apostrophe or `&` in it cut it short."""
        message = urllib.parse.quote(f"{PROVIDER}: {error}", safe="")
        return RedirectResponse(f"{app.MOUNT_PATH}/?error={message}&card={PROVIDER}#{PROVIDER}", status_code=303)

    def routes(guard: Any) -> APIRouter:
        dependencies = [] if guard is None else [app._resolve_guard(guard)]
        router = APIRouter(dependencies=[d for d in dependencies if d is not None])

        @router.post("/siwc/connect")
        async def connect(url: str = "") -> Response:
            current = required()
            try:
                target = await current.begin()
            except SignInError as error:
                if url:
                    return JSONResponse({"detail": f"{PROVIDER}: {error}"}, status_code=503)
                return back(error)
            if url:
                return JSONResponse({"url": target, "local": False})
            return RedirectResponse(target, status_code=303)

        @router.post("/siwc/paste")
        async def paste(pasted: str = Form(default="")) -> RedirectResponse:
            current = required()
            try:
                await current.complete(pasted)
            except Exception as error:
                return back(error)
            return app._to_card(PROVIDER)

        @router.post("/siwc/welcomed")
        async def welcomed() -> RedirectResponse:
            current = required()
            try:
                await current.welcomed()
            except SignInError as error:
                return back(error)
            return app._to_card(PROVIDER)

        @router.post("/siwc/discover")
        async def discover() -> RedirectResponse:
            current = required()
            try:
                await current.discover()
            except Exception as error:
                return back(error)
            return app._to_card(PROVIDER)

        @router.post("/siwc/apply")
        async def apply(chosen: list[str] = Form(default=[])) -> RedirectResponse:
            current = required()
            try:
                added, removed = await current.apply(chosen)
            except Exception as error:
                return back(error)
            extra = f"applied={PROVIDER}"
            if added:
                extra += "&added=" + urllib.parse.quote(",".join(added))
            if removed:
                extra += "&removed=" + urllib.parse.quote(",".join(removed))
            return app._to_card(PROVIDER, extra)

        @router.post("/siwc/disconnect")
        async def disconnect(confirm: str = Form(default="")) -> RedirectResponse:
            current = required()
            if confirm != PROVIDER:
                return back(SignInError("confirmation does not match; nothing was deleted"))
            try:
                confirmed = await current.disconnect()
            except Exception as error:
                return back(error)
            if not confirmed:
                return back(
                    SignInError(
                        "signed out on this proxy; OpenAI did not confirm the end of the session, "
                        "disconnect the app in the ChatGPT settings"
                    )
                )
            return RedirectResponse(app.MOUNT_PATH + "/", status_code=303)

        @router.get("/siwc/api/state")
        async def state() -> JSONResponse:
            current = required()
            try:
                return JSONResponse(current.state())
            except SignInError as error:
                return JSONResponse({"detail": f"{PROVIDER}: {error}"}, status_code=500)

        return router

    def build_with_routes(original: Callable[..., Any]) -> Callable[..., Any]:
        @functools.wraps(original)
        def build_app(mysubs: Any, *, guard: Any = app._UNSET) -> Any:
            sub = original(mysubs, guard=guard)
            sub.include_router(routes(guard))
            return sub

        return build_app

    _wrap(app, "build_app", build_with_routes)

    if sign_in is not None:

        def reapplied(original: Callable[..., int]) -> Callable[..., int]:
            @functools.wraps(original)
            def reapply(self: Any) -> int:
                count = original(self)
                return count + sign_in.reapply()

            return reapply

        def started(original: Callable[..., None]) -> Callable[..., None]:
            @functools.wraps(original)
            def start_refresher(self: Any) -> None:
                original(self)
                sign_in.start()

            return start_refresher

        def stopped(original: Callable[..., Any]) -> Callable[..., Any]:
            @functools.wraps(original)
            async def stop_refresher(self: Any) -> None:
                await sign_in.stop()
                await original(self)

            return stop_refresher

        _wrap(service.MySubsService, "reapply", reapplied)
        _wrap(service.MySubsService, "start_refresher", started)
        _wrap(service.MySubsService, "stop_refresher", stopped)
    return sign_in


__all__ = ["PROVIDER", "SignIn", "install", "is_model"]
