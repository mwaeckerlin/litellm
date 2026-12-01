"""«Sign in with ChatGPT» on the subscription page, in the browser of an
administrator: on the proxy without a database through the box of the master
key, and under the path prefix /litellm through the sign-in to the LiteLLM UI.

Continue with ChatGPT opens OpenAI's sign-in with the parameters OpenAI
documents for open-source apps; the address the window lands on, pasted into
the card, connects the plan; the first sign-in of a proxy confirms the use of
the plan once; See models lists the models the account shows, Rediscover reads
them again, Apply serves them as siwc/<slug>, a client gets its answer from the
plan, and Sign out ends the session at OpenAI and stops serving them."""
import re
import time
from urllib.parse import parse_qs, urlparse

import requests
from playwright.sync_api import Page, expect

from conftest import (
    LITELLM_URL,
    LOAD_MS,
    MASTER_KEY,
    PREFIX_API_URL,
    PREFIX_URL,
    capture_layout,
    connect_choose_and_apply,
    open_page,
    sign_in,
    sign_in_with_key,
    simulator_requests,
)

CARD = "section.card#openai-siwc"
MODEL = "siwc/gpt-5.5"
# the answer of the simulated plan route (fixtures/siwc-responses-completed.sse),
# another than the one of the Codex login
ANSWER = "Hello from the plan of the simulated ChatGPT account."
AUTHORIZE = "https://auth.openai.com/api/accounts/authorize"
CALLBACK = "http://127.0.0.1:1455/"
SCOPES = {"openid", "profile", "email", "offline_access", "resource.invoke", "chatgpt.tokens.use.direct"}
LISTED = "REQUEST GET /v1/models host=api.openai.com"


def state(page_url: str) -> dict:
    """the state of the card, as <page>/siwc/api/state reports it to the master key; the
    page answers at the address the browser uses, under the prefix where there is one"""
    response = requests.get(
        page_url + "siwc/api/state",
        headers={"Authorization": "Bearer " + MASTER_KEY, "Accept": "application/json"},
        timeout=60,
    )
    assert response.status_code == 200, response.text
    return response.json()


def ask(api: str):
    return requests.post(
        api + "/v1/chat/completions",
        headers={"Authorization": "Bearer " + MASTER_KEY},
        json={"model": MODEL, "messages": [{"role": "user", "content": "hello"}]},
        timeout=120,
    )


def connect_choose_apply_and_sign_out(page: Page, page_url: str, api: str, *, first: bool, layout: bool = False):
    """the whole walk of the card, the first sign-in of the proxy or a returning one;
    with `layout`, every state of the card is also laid out in every viewport
    (conftest, capture_layout)"""
    context = page.context

    def states(name: str):
        if layout:
            capture_layout(page, name)

    before = state(page_url)
    assert before["registered"] is not first, before
    authorizations: list[str] = []
    context.on("request", lambda request: authorizations.append(request.url) if request.url.startswith(AUTHORIZE) else None)
    # the window lands on the loopback port of the browser's machine (conftest, loopback_port)
    open_page(page, page_url)
    card = page.locator(CARD)
    expect(card.locator("h2")).to_have_text("Use your ChatGPT plan")
    if card.locator(".chip.on").count():
        page.once("dialog", lambda dialog: dialog.accept())
        card.locator("details.danger summary").click()
        card.locator("button.danger").click()
    expect(card.locator(".chip.off")).to_have_text("not connected")

    # an address that belongs to no sign-in of this page is refused with the reason
    card.locator("input[name=pasted]").fill(CALLBACK + "auth/callback?code=e2e-unknown&state=not-of-this-page")
    card.locator("form.paste button").click()
    expect(page.locator("#error .error")).to_have_text(
        "openai-siwc: the pasted address belongs to no sign-in of this page, or it is older than ten minutes; "
        "press «Continue with ChatGPT» again and paste the address the new window lands on"
    )
    states("1-not-connected-with-error")

    # Continue with ChatGPT opens OpenAI's sign-in in a new window
    with context.expect_page() as opened:
        card.locator("form[data-connect] button", has_text="Continue with ChatGPT").click()
    login = opened.value
    # the address is what the administrator copies; a page that cannot load fires no load event
    login.wait_for_url(CALLBACK + "auth/callback?**", wait_until="commit", timeout=LOAD_MS)
    assert re.fullmatch(r"http://127\.0\.0\.1:1455/auth/callback\?code=[^&]+&scope=[^&]+&state=[^&]+(&client_id=oaiapp_[^&]+)?", login.url), login.url
    callback_url = login.url
    login.close()

    assert authorizations, "the window did not open the sign-in of OpenAI"
    query = {key: values[0] for key, values in parse_qs(urlparse(authorizations[-1]).query).items()}
    assert query["response_type"] == "code"
    assert query["redirect_uri"] == "http://127.0.0.1:1455/auth/callback"
    assert set(query["scope"].split()) == SCOPES
    assert query["resource"] == "https://api.openai.com/v1"
    assert query["code_challenge_method"] == "S256" and query["code_challenge"]
    assert query["state"] and query["nonce"]
    assert query["ext_agent_host_id"].startswith("urn:uuid:")
    if first:
        assert query["client_id"] == "dynamic_agent_client", query
        assert query["agent_name_hint"] == "LiteLLM", query
    else:
        # a returning sign-in reuses the issued client ID and leaves the app name out
        assert query["client_id"].startswith("oaiapp_"), query
        assert "agent_name_hint" not in query, query

    card.locator("input[name=pasted]").fill(callback_url)
    card.locator("form.paste button").click()
    expect(card.locator(".chip.on")).to_have_text("connected")
    expect(card.locator("a", has_text="Manage usage")).to_have_attribute("href", "https://chatgpt.com/settings/usage")

    welcome = page.locator("dialog#siwc-welcome")
    if first:
        # the first sign-in of this proxy confirms the use of the plan, once
        expect(welcome).to_be_visible()
        expect(welcome.locator("h3")).to_have_text("Your ChatGPT plan is connected")
        expect(welcome.locator("p")).to_have_text(
            "Choose ‘See models’, select the models to make available on this proxy, "
            "then choose ‘Apply’. You can manage your plan usage in the ChatGPT settings.")
        states("2-first-sign-in")
        welcome.locator("button", has_text="Got it").click()
        expect(page.locator(CARD + " .chip.on")).to_have_text("connected")
        expect(page.locator("dialog#siwc-welcome")).to_have_count(0)
    else:
        expect(welcome).to_have_count(0)
    assert state(page_url)["registered"]
    states("2-connected")

    # See models lists what the account shows, Rediscover asks OpenAI again,
    # Apply serves the ticked ones
    page.locator(CARD + " button.primary", has_text="See models").click()
    rows = page.locator(CARD + " table tr")
    expect(rows).to_have_count(1)
    expect(rows.first).to_contain_text(MODEL)
    expect(rows.first.locator("input[type=checkbox]")).to_be_checked()
    listed = simulator_requests().count(LISTED)
    page.locator(CARD + " button", has_text="Rediscover").click()
    expect(page.locator(CARD + " table tr")).to_have_count(1)
    expect(page.locator(CARD + " table tr").first.locator("input[type=checkbox]")).to_be_checked()
    # the rows of the first list are already on the page when the click is made, so the
    # request to OpenAI is waited for
    deadline = time.time() + 60
    while simulator_requests().count(LISTED) < listed + 1 and time.time() < deadline:
        time.sleep(0.5)
    assert simulator_requests().count(LISTED) == listed + 1
    states("3-models")
    page.locator(CARD + " button.primary", has_text="Apply").click()
    expect(page.locator("dialog#done")).to_be_visible()
    expect(page.locator("dialog#done h3")).to_have_text("Models applied")
    states("4-applied")
    page.locator("dialog#done button", has_text="Close").click()

    answer = ask(api)
    assert answer.status_code == 200, answer.text
    assert answer.json()["choices"][0]["message"]["content"] == ANSWER
    assert MODEL in state(page_url)["applied"]

    # Sign out ends the session, confirmed by OpenAI, and stops serving the plan's models
    page.once("dialog", lambda dialog: dialog.accept())
    page.locator(CARD + " details.danger summary").click()
    page.locator(CARD + " button.danger", has_text="Sign out").click()
    expect(page.locator(CARD + " .chip.off")).to_have_text("not connected")
    expect(page.locator("#error .error")).to_have_count(0)
    after = state(page_url)
    assert not after["connected"] and after["registered"] and after["applied"] == [], after
    models = requests.get(api + "/v1/models", headers={"Authorization": "Bearer " + MASTER_KEY}, timeout=60).json()
    assert MODEL not in [model["id"] for model in models["data"]], models
    # the name of the plan's model is refused like a name never applied, and no other
    # subscription answers it
    refused = ask(api)
    assert refused.status_code == 400, refused.text
    assert "Invalid model name passed in model=siwc/gpt-5.5" in refused.json()["error"]["message"], refused.text


def test_sign_in_with_chatgpt_through_the_key_box(page: Page):
    # the Codex login connected beside it: a name with «gpt-» is what that login answers
    sign_in_with_key(page, LITELLM_URL + "/mysubs/")
    connect_choose_and_apply(page, LITELLM_URL + "/mysubs/")
    connect_choose_apply_and_sign_out(page, LITELLM_URL + "/mysubs/", LITELLM_URL, first=False)


def test_sign_in_with_chatgpt_under_the_prefix(page: Page):
    # tests/run-e2e.sh starts litellm-prefix on an empty volume for each engine
    sign_in(page, PREFIX_URL)
    connect_choose_apply_and_sign_out(page, PREFIX_URL + "/mysubs/", PREFIX_API_URL, first=True, layout=True)
    # every address of the card stayed under the prefix
    assert urlparse(page.url).path.startswith(urlparse(PREFIX_URL).path + "/mysubs/"), page.url
