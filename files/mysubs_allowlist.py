"""litellm-mysubs with only the subscription providers MYSUBS_PROVIDERS names.

LiteLLM loads it as the one callback of the plugin::

    litellm_settings:
      callbacks: ["mysubs_allowlist.proxy_handler_instance"]

`proxy_handler_instance` is the instance litellm-mysubs creates itself, so the
proxy runs the plugin exactly as it would without this module. Before LiteLLM
serves the first request, every place where litellm-mysubs handles a provider
refuses the ones the allowlist leaves out:

- every page route that names a provider (connect, paste, pair, refresh,
  discover, apply, disconnect) answers 403 with a message naming the variable;
- the OAuth flow refuses to begin, complete or refresh for such a provider;
- the credential store neither hands out nor stores its credential, so a
  credential written into the file by hand is never used;
- the stored model selection of such a provider is not loaded into the Router;
- the page shows only the cards of allowed providers.

`openai-siwc`, OpenAI's «Sign in with ChatGPT», is a provider of this image
beside those of litellm-mysubs (`siwc.py`): its card stands on the same page,
under the same administrator check, and it obeys the same allowlist.

It also registers two metrics in the default registry of prometheus_client,
which LiteLLM's `/metrics` renders when the `prometheus` callback is loaded:

- `litellm_mysubs_connected{provider}` is 1 while a credential of an allowed
  provider is stored, the `connected` of `/mysubs/api/state`, and 0 otherwise;
- `litellm_mysubs_failed_requests_total{provider,requested_model,exception_status}`
  counts every failed request to a subscription model that passed the proxy's
  own checks.

Under LiteLLM's SERVER_ROOT_PATH the page stays at MYSUBS_PATH inside the
proxy, as every route of LiteLLM does, and its own links, forms and logos
carry the prefix, so a browser behind a reverse proxy that forwards only the
prefix reaches every step of the page.

A value of MYSUBS_PROVIDERS, MYSUBS_PATH, SERVER_ROOT_PATH or a SIWC_* setting
that is not valid stops the proxy at its start with a message naming the
variable, before litellm-mysubs is loaded.
The plugin is loaded with MYSUBS_DISABLE set and mounts its page only after
every wrap is in place, so a wrap that fails leaves it switched off.
"""

from __future__ import annotations

import functools
import importlib.util
import inspect
import os
import pathlib
import re
import sys
from collections.abc import Callable, Iterator, Mapping
from typing import Any, Final
from urllib.parse import urlsplit

PROVIDERS_ENV: Final = "MYSUBS_PROVIDERS"
PATH_ENV: Final = "MYSUBS_PATH"
ROOT_ENV: Final = "SERVER_ROOT_PATH"
DEFAULT_PROVIDERS: Final = "openai-codex,openai-siwc"
DEFAULT_PATH: Final = "/mysubs"

CONNECTED_METRIC: Final = "litellm_mysubs_connected"
FAILED_METRIC: Final = "litellm_mysubs_failed_requests"

#: one or more path segments of unreserved URL characters, no trailing slash
_PATH: Final = re.compile(r"(?:/[A-Za-z0-9._~-]+)+")

_MARK: Final = "_mysubs_allowlist_wrapped"

#: the icon of the `experimental` menu item of the LiteLLM UI, with the names its bundle declares
_MENU_ICON: Final = re.compile(r"icon:(\(0,[\w$]+\.jsx\)\([\w$.]+,\{\.\.\.[\w$]+\}\)),")


class AllowlistError(ValueError):
    """A setting of the allowlist that is not valid."""


def validated_path(environ: Mapping[str, str]) -> str:
    """The mount path of the page, refused where it is not one clean path."""
    raw = environ.get(PATH_ENV, DEFAULT_PATH)
    segments = raw.split("/")[1:]
    if not _PATH.fullmatch(raw) or any(segment in (".", "..") for segment in segments):
        raise AllowlistError(
            f"{PATH_ENV}={raw!r} is not a valid mount path: it starts with '/', has no "
            f"trailing '/', and each segment consists of letters, digits, '.', '_', '~' or "
            f"'-' (default {DEFAULT_PATH})"
        )
    return raw


def root_path(environ: Mapping[str, str]) -> str:
    """LiteLLM's SERVER_ROOT_PATH without its root form: '' when unset or '/'.

    LiteLLM strips the prefix only where it is followed by '/' (Starlette,
    `get_route_path`), so a value with a trailing '/' would route nothing.
    """
    raw = environ.get(ROOT_ENV, "")
    if raw in ("", "/"):
        return ""
    segments = raw.split("/")[1:]
    if not _PATH.fullmatch(raw) or any(segment in (".", "..") for segment in segments):
        raise AllowlistError(
            f"{ROOT_ENV}={raw!r} is not a valid path prefix: it starts with '/', has no "
            f"trailing '/', and each segment consists of letters, digits, '.', '_', '~' or "
            f"'-' (default: none)"
        )
    return raw


def allowed_providers(environ: Mapping[str, str], known: tuple[str, ...]) -> frozenset[str]:
    """The providers MYSUBS_PROVIDERS allows; an unknown name is refused."""
    raw = environ.get(PROVIDERS_ENV, DEFAULT_PROVIDERS)
    names = [name.strip() for name in raw.split(",") if name.strip()]
    unknown = [name for name in names if name not in known]
    if unknown:
        raise AllowlistError(
            f"{PROVIDERS_ENV}={raw!r} names unknown providers: {', '.join(unknown)}; "
            f"the image knows {', '.join(known)} (default {DEFAULT_PROVIDERS})"
        )
    return frozenset(names)


def refusal(provider: str, allowed: frozenset[str]) -> str:
    """The message a refused provider gets, naming the variable that decides."""
    names = ",".join(sorted(allowed)) or "(none)"
    return (
        f"{provider} is not allowed on this proxy: {PROVIDERS_ENV}={names}. A provider "
        f"belongs into {PROVIDERS_ENV} only where its terms permit the subscription login "
        f"in third-party tools."
    )


def _wrap(owner: Any, name: str, make: Callable[[Any], Any]) -> None:
    """Replaces `owner.name` by `make(original)`, once."""
    original = getattr(owner, name)
    if getattr(original, _MARK, False):
        return
    wrapped = make(original)
    setattr(wrapped, _MARK, True)
    setattr(owner, name, wrapped)


def _store_classes(base: type) -> list[type]:
    """Every concrete credential store, at any depth below the base class."""
    found: list[type] = []
    pending = list(base.__subclasses__())
    while pending:
        cls = pending.pop()
        pending.extend(cls.__subclasses__())
        if "get" in vars(cls) or "set" in vars(cls):
            found.append(cls)
    return found


def assert_stores_wrapped(classes: list[type]) -> None:
    """Stops the start when a concrete credential store has a `get` or `set` the
    allowlist did not wrap, so a credential of a refused provider can never be
    handed out or stored through a store class of a newer litellm-mysubs."""
    if not classes:
        raise AllowlistError("litellm-mysubs has no credential store class; the allowlist cannot limit its credentials")
    loose = sorted(
        f"{cls.__name__}.{name}"
        for cls in classes
        for name in ("get", "set")
        if name in vars(cls) and not getattr(vars(cls)[name], _MARK, False)
    )
    if loose:
        raise AllowlistError(
            f"the allowlist did not wrap {', '.join(loose)}; a credential of a provider outside "
            f"{PROVIDERS_ENV} could be used through it"
        )


_SAFE_METHODS: Final = frozenset({"GET", "HEAD", "OPTIONS"})


def refuse_cross_site(request: Any) -> None:
    """Refuses a state-changing request that only the session cookie of the UI
    authenticates and that does not come from this page.

    The cookie `token` is `SameSite=Lax` (LiteLLM, `set_session_token_cookie`), which keeps
    a browser from sending it with a cross-site POST, but a site of the same registrable
    domain and an older browser still send it. A browser marks such a request with
    `Origin` and `Sec-Fetch-Site`; a request with the administrator key in the
    `Authorization` header is no cookie request, and a client without those headers
    (curl, a script) is no browser.
    """
    from fastapi import HTTPException

    if request.method in _SAFE_METHODS or request.headers.get("authorization"):
        return
    site = request.headers.get("sec-fetch-site")
    origin = request.headers.get("origin")
    hosts = {request.headers.get("host"), request.headers.get("x-forwarded-host")} - {None}
    foreign = site is not None and site != "same-origin"
    if origin is not None and urlsplit(origin).netloc not in hosts:
        foreign = True
    if foreign:
        raise HTTPException(
            status_code=403,
            detail=(
                "cross-site request refused: a request that only the session cookie of the LiteLLM UI "
                "authenticates has to come from this page; send the administrator key in the "
                "Authorization header instead"
            ),
        )


def known_providers() -> tuple[str, ...]:
    """`PROVIDER_IDS` of litellm-mysubs, read without loading the plugin.

    `credentials/store.py` imports the standard library alone; importing it
    through the package would run the package, which creates the plugin
    instance and mounts the page.
    """
    spec = importlib.util.find_spec("litellm_mysubs")
    if spec is None or not spec.submodule_search_locations:
        raise AllowlistError("litellm-mysubs is not installed")
    path = os.path.join(list(spec.submodule_search_locations)[0], "credentials", "store.py")
    probe = importlib.util.spec_from_file_location("_mysubs_allowlist_store", path)
    if probe is None or probe.loader is None:
        raise AllowlistError(f"litellm-mysubs has no {path}")
    module = importlib.util.module_from_spec(probe)
    sys.modules[probe.name] = module
    try:
        probe.loader.exec_module(module)
    finally:
        del sys.modules[probe.name]
    return tuple(module.PROVIDER_IDS)


class ConnectedCollector:
    """`litellm_mysubs_connected`, read from the credential store at every scrape.

    `describe` keeps the registry from calling `collect` when the collector is
    registered: the plugin chooses its store on first use, and the proxy fills
    in the vault it chooses from only after the callbacks are loaded.
    """

    def __init__(
        self, providers: frozenset[str], handler: Any, readers: Mapping[str, Callable[[], bool]]
    ) -> None:
        self._providers = tuple(sorted(providers))
        self._handler = handler
        self._readers = readers

    def _family(self) -> Any:
        from prometheus_client.core import GaugeMetricFamily

        return GaugeMetricFamily(
            CONNECTED_METRIC,
            "1 while a credential of the subscription provider is stored (connected in "
            "/mysubs/api/state), 0 once it is missing or was removed",
            labels=["provider"],
        )

    def _connected(self, provider: str) -> bool:
        # the same reading as the cards of the page: an unreadable credential is not connected
        try:
            if provider in self._readers:
                return self._readers[provider]()
            return self._handler.store.get(provider) is not None
        except Exception:
            return False

    def describe(self) -> Iterator[Any]:
        yield self._family()

    def collect(self) -> Iterator[Any]:
        family = self._family()
        for provider in self._providers:
            family.add_metric([provider], 1.0 if self._connected(provider) else 0.0)
        yield family


def install_metrics(
    handler: Any,
    allowed: frozenset[str],
    readers: Mapping[str, Callable[[], bool]],
    providers_of: Callable[[str], str | None],
) -> None:
    """Registers both metrics and counts the failed requests of subscription models.

    `readers` tells, per provider outside litellm-mysubs, whether it is connected,
    and `providers_of` names the provider of a model litellm-mysubs does not mark.

    The count hooks into `async_post_call_failure_hook` of the plugin's own
    instance, which the proxy awaits for every failed request before it answers.
    A request counts when its model is a subscription model of an allowed
    provider, the request passed the authentication of the proxy (only then does
    the proxy add `proxy_server_request` to it), and the error is none of the
    proxy's own refusals (`_PROXY_ONLY_LLM_API_ERRORS`: rate limits, budgets,
    guardrails).
    """
    from litellm._logging import verbose_proxy_logger
    from litellm.proxy.utils import _PROXY_ONLY_LLM_API_ERRORS
    from litellm_mysubs.plugin import provider_of_deployment
    from prometheus_client import REGISTRY, Counter

    REGISTRY.register(ConnectedCollector(allowed, handler, readers))
    failed = Counter(
        FAILED_METRIC,
        "Failed requests to a subscription model, by subscription provider, requested "
        "model and HTTP status of the answer",
        ["provider", "requested_model", "exception_status"],
    )

    def count(request_data: Any, error: Any) -> None:
        if not isinstance(request_data, Mapping) or "proxy_server_request" not in request_data:
            return
        if isinstance(error, _PROXY_ONLY_LLM_API_ERRORS):
            return
        model = request_data.get("model")
        if not isinstance(model, str):
            return
        from litellm.proxy import proxy_server

        provider = provider_of_deployment(getattr(proxy_server, "llm_router", None), model) or providers_of(model)
        if provider not in allowed:
            return
        status = getattr(error, "status_code", None)
        failed.labels(
            provider=provider,
            requested_model=model,
            exception_status="" if status is None else str(status),
        ).inc()

    original = handler.async_post_call_failure_hook
    signature = inspect.signature(original)

    @functools.wraps(original)
    async def counted(*args: Any, **kwargs: Any) -> Any:
        try:
            arguments = signature.bind(*args, **kwargs).arguments
            count(arguments.get("request_data"), arguments.get("original_exception"))
        except Exception:
            # the answer to the client stays the proxy's; the log names the lost count
            verbose_proxy_logger.exception("mysubs_allowlist: a failed request was not counted")
        return await original(*args, **kwargs)

    handler.async_post_call_failure_hook = counted


def install(environ: Mapping[str, str]) -> frozenset[str]:
    """Loads litellm-mysubs and limits it to the allowed providers."""
    path = validated_path(environ)
    prefix = root_path(environ)
    public = prefix + path
    import siwc

    settings = siwc.Settings.from_environ(environ)
    mysubs_known = known_providers()
    allowed = allowed_providers(environ, (*mysubs_known, siwc.PROVIDER))

    operator_disabled = os.environ.get("MYSUBS_DISABLE")
    os.environ["MYSUBS_DISABLE"] = "1"
    # litellm-mysubs reads MYSUBS_PATH once, for its links and for the place it
    # mounts the page; the links get the address the browser calls. The value of
    # the operator comes back once the page is mounted, so a process that inherits
    # the environment and installs again adds the prefix once.
    operator_path = os.environ.get(PATH_ENV)
    os.environ[PATH_ENV] = public
    import litellm_mysubs  # creates the instance; MYSUBS_DISABLE keeps the page unmounted
    from fastapi import HTTPException
    from litellm_mysubs.catalog import selection
    from litellm_mysubs.credentials import oauth, store
    from litellm_mysubs.ui import app, auth, menu, service
    from litellm_mysubs.ui import install as ui_install

    if prefix:
        # LiteLLM removes SERVER_ROOT_PATH from the path before it routes, so the
        # page is mounted where every other route of the proxy lies
        def mounted_inside(original: Callable[..., Any]) -> Callable[..., Any]:
            @functools.wraps(original)
            def mount(target: Any, served: Any, **kwargs: Any) -> Any:
                return original(target, served, **{**kwargs, "path": path})

            return mount

        _wrap(ui_install, "mount", mounted_inside)
        for provider, logo in tuple(app.PROVIDER_LOGO.items()):
            app.PROVIDER_LOGO[provider] = prefix + logo

    for module in ("file_store", "env_store", "secret_store"):
        try:
            __import__(f"litellm_mysubs.credentials.{module}")
        except ImportError:
            pass

    if tuple(store.PROVIDER_IDS) != mysubs_known:
        raise AllowlistError("litellm-mysubs reports other providers than its credentials/store.py")

    def guarded_route(original: Callable[[str], str]) -> Callable[[str], str]:
        @functools.wraps(original)
        def guarded(raw: str) -> str:
            provider = original(raw)
            if provider not in allowed:
                raise HTTPException(status_code=403, detail=refusal(provider, allowed))
            return provider

        return guarded

    _wrap(app, "_provider_or_404", guarded_route)

    def checked_against_cross_site(original: Callable[[], Any]) -> Callable[[], Any]:
        # litellm-mysubs and `siwc.py` both put what `admin_dependency` returns on
        # every route of the page, so this one wrap covers all of them
        @functools.wraps(original)
        def admin_dependency() -> Any:
            dependency = original()
            if dependency is None:
                return None
            from fastapi import Depends, Request

            inner = dependency.dependency

            async def checked(request: Request) -> Any:
                refuse_cross_site(request)
                return await inner(request)

            # `from __future__ import annotations` makes the annotation a string FastAPI
            # cannot resolve in a nested function
            checked.__annotations__["request"] = Request
            return Depends(checked)

        return admin_dependency

    _wrap(app, "admin_dependency", checked_against_cross_site)

    def menu_entry_of_the_bundle(original: Callable[[str], Any]) -> Callable[[str], Any]:
        # litellm-mysubs writes its menu entry with the names `a.jsx` and `V.KeyRound`, which
        # only one build of the LiteLLM UI knows; in another build the first menu render
        # throws and the whole UI answers «This page couldn't load». The entry takes the icon
        # expression of the `experimental` item it stands in, whose names the bundle declares.
        @functools.wraps(original)
        def inject(source: str) -> Any:
            if '{key:"mysubs"' in source:
                return original(source)
            match = menu._ANCHOR.search(source)
            if match is None:
                return original(source)
            icon = _MENU_ICON.search(match.group(1))
            if icon is None:
                return menu.Injection(
                    ok=False,
                    reason=f"the icon of the experimental menu item was not found; the page is still at {menu.UI_PATH}/",
                )
            entry = f'{{key:"mysubs",page:"mysubs",label:"MySubs",icon:{icon.group(1)},external_url:"{menu.UI_PATH}/"}},'
            end = match.end(1)
            return menu.Injection(ok=True, chunk=source[:end] + entry + source[end:])

        return inject

    _wrap(menu, "inject", menu_entry_of_the_bundle)

    def guarded_flow(original: Callable[..., Any]) -> Callable[..., Any]:
        if inspect.iscoroutinefunction(original):

            @functools.wraps(original)
            async def guarded_async(first: Any, *args: Any, **kwargs: Any) -> Any:
                provider = getattr(first, "provider", first)
                if provider not in allowed:
                    raise oauth.OAuthError(str(provider), refusal(str(provider), allowed))
                return await original(first, *args, **kwargs)

            return guarded_async

        @functools.wraps(original)
        def guarded_sync(first: Any, *args: Any, **kwargs: Any) -> Any:
            provider = getattr(first, "provider", first)
            if provider not in allowed:
                raise oauth.OAuthError(str(provider), refusal(str(provider), allowed))
            return original(first, *args, **kwargs)

        return guarded_sync

    for name in ("begin", "complete", "refresh"):
        _wrap(oauth, name, guarded_flow)

    def guarded_get(original: Callable[..., Any]) -> Callable[..., Any]:
        @functools.wraps(original)
        def get(self: Any, provider: str) -> Any:
            return original(self, provider) if provider in allowed else None

        return get

    def guarded_set(original: Callable[..., Any]) -> Callable[..., Any]:
        @functools.wraps(original)
        def set_(self: Any, provider: str, credential: Any) -> Any:
            if provider not in allowed:
                raise PermissionError(refusal(provider, allowed))
            return original(self, provider, credential)

        return set_

    for cls in _store_classes(store.CredentialStore):
        if "get" in vars(cls):
            _wrap(cls, "get", guarded_get)
        if "set" in vars(cls):
            _wrap(cls, "set", guarded_set)
    assert_stores_wrapped(_store_classes(store.CredentialStore))

    def allowed_cards(original: Callable[..., Any]) -> Callable[..., Any]:
        @functools.wraps(original)
        def cards(self: Any, *args: Any, **kwargs: Any) -> Any:
            return [card for card in original(self, *args, **kwargs) if card.provider in allowed]

        return cards

    _wrap(service.MySubsService, "cards", allowed_cards)

    def allowed_selections(original: Callable[..., Any]) -> Callable[..., Any]:
        @functools.wraps(original)
        def all_(self: Any) -> Any:
            return [saved for saved in original(self) if saved.provider in allowed]

        return all_

    _wrap(selection.SelectionStore, "all", allowed_selections)

    sign_in = siwc.install(
        allowed=siwc.PROVIDER in allowed,
        refusal=refusal(siwc.PROVIDER, allowed),
        directory=pathlib.Path.home() / ".litellm" / "mysubs",
        settings=settings,
    )
    readers = {} if sign_in is None else {siwc.PROVIDER: sign_in.connected}

    def providers_of(model: str) -> str | None:
        return siwc.PROVIDER if sign_in is not None and siwc.is_model(model) else None

    install_metrics(litellm_mysubs.proxy_handler_instance, allowed, readers, providers_of)

    if operator_disabled is None:
        del os.environ["MYSUBS_DISABLE"]
    else:
        os.environ["MYSUBS_DISABLE"] = operator_disabled
    litellm_mysubs.proxy_handler_instance._mount_ui()
    if operator_path is None:
        del os.environ[PATH_ENV]
    else:
        os.environ[PATH_ENV] = operator_path

    if auth.auth_disabled():
        print(
            f"mysubs_allowlist: WARNING: {auth.OPT_OUT_ENV} is set: the subscription page and all its "
            "routes are open to every client that reaches the port, and the cross-site check is off",
            file=sys.stderr,
            flush=True,
        )
    print(
        f"mysubs_allowlist: providers allowed by {PROVIDERS_ENV}: "
        f"{','.join(sorted(allowed)) or '(none)'}; page at {public}",
        file=sys.stderr,
        flush=True,
    )
    return allowed


ALLOWED: Final = install(os.environ)

from litellm_mysubs import proxy_handler_instance  # noqa: E402

__all__ = ["ALLOWED", "proxy_handler_instance"]
