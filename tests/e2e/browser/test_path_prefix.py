"""The image under the path prefix /litellm (SERVER_ROOT_PATH) with a
database, behind Traefik with the route of the README, which forwards
http://swarm-01:8080/litellm/… unchanged: the administrator signs in to the
LiteLLM UI and walks the subscription page under the prefix with the session
of the UI, and every address the page sends the browser to stays under it; the
clients of the proxy keep calling /v1 of the container without the prefix."""
from urllib.parse import urlparse

from playwright.sync_api import Page, expect

from conftest import ANSWER, CARD, PREFIX_API_URL, PREFIX_URL, ask, connect_choose_and_apply, open_page, sign_in

PREFIX = urlparse(PREFIX_URL).path
PAGE = PREFIX_URL + "/mysubs/"


def test_the_prefixed_page_refuses_a_browser_without_sign_in(page: Page):
    response = open_page(page, PAGE)
    assert response.status == 401, response.status
    expect(page.locator("section.card[id]")).to_have_count(0)


def test_the_session_cookie_of_the_ui_opens_the_page_and_nothing_else_does(page: Page):
    sign_in(page, PREFIX_URL)
    assert "token" in [cookie["name"] for cookie in page.context.cookies()]
    assert open_page(page, PAGE).status == 200
    page.context.clear_cookies()
    response = open_page(page, PAGE)
    assert response.status == 401, response.status
    expect(page.locator("section.card[id]")).to_have_count(0)


def test_every_address_of_the_prefixed_page_stays_under_the_prefix(page: Page):
    sign_in(page, PREFIX_URL)
    response = open_page(page, PAGE)
    assert response.status == 200, response.status
    # the cards of the Codex login and of «Sign in with ChatGPT»
    expect(page.locator("section.card[id]")).to_have_count(2)
    assert page.locator("section.card[id]").evaluate_all("cards => cards.map(card => card.id)") == ["openai-codex", "openai-siwc"]
    addresses = page.locator("form[action], img[src]").evaluate_all(
        "nodes => nodes.map(node => node.getAttribute('action') || node.getAttribute('src'))")
    assert addresses, "the page carries no form and no image"
    outside = [address for address in addresses if not address.startswith(PREFIX + "/")]
    assert not outside, outside
    # the logo of the card loads from the UI under the prefix
    logo = page.locator(CARD + " img.logo").get_attribute("src")
    assert page.request.get(urlparse(PREFIX_URL)._replace(path=logo).geturl()).status == 200, logo


def test_connecting_under_the_prefix_serves_the_model_without_the_prefix(page: Page):
    sign_in(page, PREFIX_URL)
    connect_choose_and_apply(page, PAGE)
    # every navigation of the walk stayed under the prefix
    assert urlparse(page.url).path.startswith(PREFIX + "/mysubs/"), page.url
    answer = ask(PREFIX_API_URL)
    assert answer.status_code == 200, answer.text
    assert answer.json()["choices"][0]["message"]["content"] == ANSWER
