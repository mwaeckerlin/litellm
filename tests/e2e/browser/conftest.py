"""Shared settings of the browser suite of tests/run-e2e.sh: the addresses of
the proxies, the master key, the browsers, and the sign-in to the LiteLLM UI.

The suite runs on the networks of the proxies and of the simulated OpenAI:
http://litellm:4000 is the proxy as an administrator opens it, and
http://swarm-01:8080/litellm the same image under the path prefix /litellm
behind Traefik with the route of the README."""
import http.server
import os
import pathlib
import re
import socket
import threading
import time
from urllib.parse import parse_qs, urlparse

import pytest
import requests
from playwright.sync_api import Error as PlaywrightError
from playwright.sync_api import Page, expect, sync_playwright

LITELLM_URL = os.environ.get("LITELLM_URL", "http://litellm:4000").rstrip("/")
PREFIX_URL = os.environ.get("LITELLM_PREFIX_URL", "http://swarm-01:8080/litellm").rstrip("/")
PREFIX_API_URL = os.environ.get("LITELLM_PREFIX_API_URL", "http://litellm-prefix:4000").rstrip("/")
MASTER_KEY = os.environ["LITELLM_E2E_MASTER_KEY"]
# UI_USERNAME and UI_PASSWORD of the proxy under the prefix
UI_USERNAME = os.environ["LITELLM_E2E_UI_USERNAME"]
UI_PASSWORD = os.environ["LITELLM_E2E_UI_PASSWORD"]
# the certificate authority of the simulated OpenAI
SIMULATOR_CA = os.environ.get("SIMULATOR_CA", "/test-ca/ca-bundle.pem")
CARD = "section.card#openai-codex"
# the authorize endpoint of the Codex login and its public client (litellm-mysubs, credentials/oauth.py)
CODEX_AUTHORIZE = "https://auth.openai.com/oauth/authorize"
CODEX_CLIENT = "app_EMoamEEZ73f0CkXaXp7hrann"
MODEL = "mysubs/codex/gpt-5.5"
# the answer of the simulated Codex backend (fixtures/codex-responses-completed.sse)
ANSWER = "Hello from the simulated ChatGPT subscription."
# the address OpenAI sends the browser back to after the sign-in, registered for
# the client of the Codex CLI; on the administrator's machine nothing of the
# proxy listens there (see loopback_port)
CALLBACK = "http://localhost:1455/"
# a page of LiteLLM that loads: the UI answers within seconds on an idle
# machine and is given two minutes on a loaded one
LOAD_MS = 120_000
expect.set_options(timeout=LOAD_MS)


#: the viewports of mwaeckerlin/webdesign-scanner (src/viewports.ts), one per
#: distinct size, with the half widths of the desktops and the thirds of 21:9
VIEWPORTS = [
    ("phone-small", 360, 640),
    ("phone-medium", 390, 844),
    ("phone-large", 430, 932),
    ("phone-landscape", 844, 390),
    ("half-desktop-4-3", 512, 768),
    ("half-hd", 640, 720),
    ("half-desktop-16-10", 720, 900),
    ("tablet-portrait", 768, 1024),
    ("half-desktop-16-9", 800, 900),
    ("half-full-hd", 960, 1080),
    ("desktop-4-3", 1024, 768),
    ("third-desktop-21-9", 1146, 1440),
    ("hd", 1280, 720),
    ("desktop-16-10", 1440, 900),
    ("desktop-16-9", 1600, 900),
    ("half-desktop-21-9", 1720, 1440),
    ("full-hd", 1920, 1080),
    ("two-thirds-desktop-21-9", 2293, 1440),
    ("desktop-21-9-fhd", 2560, 1080),
    ("desktop-21-9", 3440, 1440),
    ("uhd", 3840, 2160),
]
#: where the pictures of `capture_layout` go; tests/run-e2e.sh empties it before
#: the group browser and copies it to build/design after it
DESIGN = pathlib.Path.home() / "design"


def capture_layout(page: Page, state: str):
    """the page in every viewport: nothing reaches beyond the width of the window,
    and the whole page is kept as a picture for the design review"""
    engine = page.context.browser.browser_type.name
    original = page.viewport_size
    try:
        for name, width, height in VIEWPORTS:
            page.set_viewport_size({"width": width, "height": height})
            # the layout of the new width stands after the next two frames
            page.evaluate("() => new Promise(done => requestAnimationFrame(() => requestAnimationFrame(done)))")
            # the width the content may use is the window without its scroll bar
            beyond = page.evaluate("() => document.documentElement.scrollWidth - document.documentElement.clientWidth")
            assert beyond <= 0, f"{state} at {name}: the page is {beyond}px wider than the window"
            outside = page.evaluate(
                """() => { const width = document.documentElement.clientWidth;
                    return [...document.querySelectorAll('section.card *, dialog[open] *')]
                    .filter(node => !node.checkVisibility || node.checkVisibility())
                    .filter(node => { const box = node.getBoundingClientRect();
                        return box.width > 0 && (box.left < 0 || box.right > width + 0.5); })
                    .map(node => { const box = node.getBoundingClientRect();
                        return `${node.tagName.toLowerCase()}${node.className ? '.' + node.className : ''}`
                            + ` from ${Math.round(box.left)} to ${Math.round(box.right)} of ${width}:`
                            + ` «${(node.textContent || '').trim().slice(0, 60)}»`; }); }"""
            )
            assert not outside, f"{state} at {name}: beyond the window: {outside[:5]}"
            target = DESIGN / engine / state / f"{width:04d}x{height}-{name}.png"
            target.parent.mkdir(parents=True, exist_ok=True)
            page.screenshot(path=str(target), full_page=True)
    finally:
        if original:
            page.set_viewport_size(original)


def simulator_requests():
    """the requests the simulated OpenAI received since its last reset"""
    response = requests.get("https://api.openai.com/e2e/requests", verify=SIMULATOR_CA, timeout=30)
    assert response.status_code == 200, response.text
    return response.json()


def wait_for(url, timeout=300):
    """until GET url answers 200; the proxies announce no readiness event, so the
    address is asked again every two seconds"""
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            response = requests.get(url, timeout=5)
            if response.ok:
                return
            last = f"status {response.status_code}: {response.text[:200]}"
        except requests.RequestException as error:
            last = error
        time.sleep(2)
    raise TimeoutError(f"{url} was not ready within {timeout}s: {last}")


class _Unreachable(http.server.BaseHTTPRequestHandler):
    """the loopback port 1455 of the browser's machine, where the sign-in of OpenAI
    sends the browser: a page that shows nothing useful, and 404 for the probe of
    the subscription page, which looks for a receiver of litellm-mysubs there"""

    def do_GET(self):
        if self.path.startswith("/mysubs-status"):
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        body = b"<title>127.0.0.1</title><p>This site can't be reached</p>"
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        return


class _Loopback(http.server.ThreadingHTTPServer):
    daemon_threads = True


class _LoopbackV6(_Loopback):
    address_family = socket.AF_INET6


@pytest.fixture(scope="session", autouse=True)
def loopback_port():
    """port 1455 on 127.0.0.1 and ::1, for localhost and 127.0.0.1 alike. A route of
    Playwright would not do: it sees the first request of a redirect only, and the
    browser reaches this port through the redirect of the sign-in."""
    servers = [_Loopback(("127.0.0.1", 1455), _Unreachable)]
    try:
        servers.append(_LoopbackV6(("::1", 1455), _Unreachable))
    except OSError:
        # a container without IPv6 loopback resolves localhost to 127.0.0.1 alone
        pass
    for server in servers:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    yield
    for server in servers:
        server.shutdown()
        server.server_close()


def open_page(page: Page, url: str):
    """page.goto, again when a navigation of the page itself interrupted it: after
    the sign-in the LiteLLM UI moves on by itself, and no event tells when it is
    done; three attempts, each waiting for the interrupting navigation to load"""
    for attempt in range(3):
        try:
            return page.goto(url)
        except PlaywrightError as error:
            interrupted = any(text in str(error) for text in ("NS_BINDING_ABORTED", "ERR_ABORTED", "interrupted by another navigation"))
            if attempt == 2 or not interrupted:
                raise
            page.wait_for_load_state()


@pytest.fixture(scope="session", autouse=True)
def proxies_ready():
    wait_for(LITELLM_URL + "/health/liveliness")
    wait_for(PREFIX_API_URL + "/health/liveliness")


# every test that opens a page runs once in each engine: a layout can differ
# between them
ENGINES = ["chromium", "firefox"]


@pytest.fixture(scope="session")
def playwright_driver():
    with sync_playwright() as driver:
        yield driver


@pytest.fixture(scope="session", params=ENGINES)
def browser(request, playwright_driver):
    engine = getattr(playwright_driver, request.param).launch()
    yield engine
    engine.close()


@pytest.fixture
def context(browser):
    # the simulated sign-in page of OpenAI carries a certificate of the test
    # authority, which the browsers do not know
    fresh = browser.new_context(ignore_https_errors=True)
    yield fresh
    fresh.close()


@pytest.fixture
def page(context):
    fresh = context.new_page()
    fresh.set_default_timeout(LOAD_MS)
    return fresh


def sign_in_with_key(page: Page, page_url: str):
    """the box of the refused subscription page with the master key, the way in
    without a database: the page keeps the key in the tab and sends it as
    Authorization header"""
    open_page(page, page_url)
    page.locator("input#k").fill(MASTER_KEY)
    page.locator("form.paste button.primary", has_text="Sign in").click()
    expect(page.locator("section.card[id]").first).to_be_visible()


#: the cookies of the first sign-in to the LiteLLM UI per browser and proxy; every
#: later test of the same browser starts with them instead of signing in again
_SESSIONS: dict[tuple[str, str], list] = {}


def sign_in(page: Page, base: str):
    """the sign-in page of the LiteLLM UI with UI_USERNAME and UI_PASSWORD,
    which needs the database of the proxy; the UI keeps the session in the
    cookie `token`, which the subscription page reads. The first test of a
    browser signs in through the form, the others reuse its cookies."""
    key = (page.context.browser.browser_type.name, base)
    if key in _SESSIONS:
        page.context.add_cookies(_SESSIONS[key])
        return
    open_page(page, base + "/ui/")
    password = page.locator("input[type=password]")
    expect(password).to_be_visible()
    page.locator("input:not([type=password]):not([type=hidden]):not([type=checkbox])").first.fill(UI_USERNAME)
    password.fill(UI_PASSWORD)
    password.press("Enter")
    page.wait_for_function("() => document.cookie.split('; ').some(c => c.startsWith('token='))")
    _SESSIONS[key] = page.context.cookies()


def disconnect_if_connected(page: Page):
    """the card as a new administrator finds it: the run of the other engine, or
    tests/run-e2e.sh, may have left it connected"""
    if page.locator(CARD + " form[data-connect]").count():
        return
    page.once("dialog", lambda dialog: dialog.accept())
    page.locator(CARD + " details.danger summary").click()
    page.locator(CARD + " button.danger").click()
    expect(page.locator(CARD + " form[data-connect]")).to_have_count(1)


def connect_choose_and_apply(page: Page, page_url: str):
    """on the subscription page: Connect, sign in at OpenAI, paste the address
    the browser lands on, See models, Apply; the window lands on the loopback
    port of the browser's machine (loopback_port)"""
    context = page.context
    open_page(page, page_url)
    # with the key of the box the page loads its cards by a second request
    expect(page.locator(CARD)).to_be_visible()
    disconnect_if_connected(page)
    expect(page.locator(CARD + " .chip.off")).to_have_text("not connected")

    # Connect opens the sign-in page of OpenAI in a new window
    authorizations: list[str] = []
    context.on("request", lambda request: authorizations.append(request.url) if request.url.startswith(CODEX_AUTHORIZE) else None)
    with context.expect_page() as opened:
        page.locator(CARD + " form[data-connect] button").click()
    login = opened.value
    # the address is what the administrator copies; a page that cannot load fires no load event
    login.wait_for_url(CALLBACK + "auth/callback?**", wait_until="commit", timeout=LOAD_MS)
    assert re.fullmatch(r"http://localhost:1455/auth/callback\?code=[^&]+&state=[^&]+", login.url), login.url
    callback_url = login.url
    login.close()
    # the window opened the authorize address of the Codex login, with its public
    # client, the loopback address, PKCE and the state the callback carries back
    assert authorizations, "the window did not open the sign-in of OpenAI"
    query = {key: values[0] for key, values in parse_qs(urlparse(authorizations[-1]).query).items()}
    assert query["client_id"] == CODEX_CLIENT, query
    assert query["response_type"] == "code", query
    assert query["redirect_uri"] == "http://localhost:1455/auth/callback", query
    assert query["code_challenge_method"] == "S256" and query["code_challenge"], query
    assert query["state"] == parse_qs(urlparse(callback_url).query)["state"][0], query

    # the address of the window that could not load goes into the box of the card
    page.locator(CARD + " input[name=pasted]").fill(callback_url)
    page.locator(CARD + " form.paste button").click()
    expect(page.locator(CARD + " .chip.on")).to_have_text("connected")

    # See models lists what the account serves, Apply puts the choice in the Router
    page.locator(CARD + " button.primary", has_text="See models").click()
    row = page.locator(CARD + " table tr", has_text="gpt-5.5")
    expect(row).to_have_count(1)
    expect(row.locator("input[type=checkbox]")).to_be_checked()
    expect(row.locator(".chip.on")).to_have_text("verified")
    page.locator(CARD + " button.primary", has_text="Apply").click()
    expect(page.locator("dialog#done")).to_be_visible()
    expect(page.locator("dialog#done h3")).to_have_text("Models applied")


def ask(api: str):
    """a client of the proxy asks the subscription model"""
    return requests.post(
        api + "/v1/chat/completions",
        headers={"Authorization": "Bearer " + MASTER_KEY},
        json={"model": MODEL, "messages": [{"role": "user", "content": "hello"}]},
        timeout=120,
    )
