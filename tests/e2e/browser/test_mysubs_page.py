"""The subscription page in the browser of an administrator, on a proxy
without a database, as `npm start` runs it: the sign-in to the LiteLLM UI
needs a database there, so the administrator gives the page the master key in
its box; the page then shows the ChatGPT card alone, and connecting the
subscription through it, choosing a model and applying it serves that model.
Without the key the page is refused."""
from playwright.sync_api import Page, expect

from conftest import ANSWER, CARD, LITELLM_URL, ask, connect_choose_and_apply, open_page, sign_in_with_key

PAGE = LITELLM_URL + "/mysubs/"


def test_the_page_refuses_a_browser_without_sign_in(page: Page):
    response = open_page(page, PAGE)
    assert response.status == 401, response.status
    expect(page.locator("h2")).to_have_text(["No access"])
    expect(page.locator(".chip.warn")).to_have_text("HTTP 401")
    expect(page.locator("input#k")).to_be_visible()
    expect(page.locator("section.card[id]")).to_have_count(0)


def test_the_master_key_opens_the_page_with_the_chatgpt_cards_alone(page: Page):
    sign_in_with_key(page, PAGE)
    expect(page).to_have_title("MySubs")
    # the cards of MYSUBS_PROVIDERS=openai-codex,openai-siwc, and none of the
    # Anthropic credential on the volume
    expect(page.locator("section.card[id]")).to_have_count(2)
    assert page.locator("section.card[id]").evaluate_all("cards => cards.map(card => card.id)") == ["openai-codex", "openai-siwc"]
    expect(page.locator(CARD + " h2")).to_have_text("OpenAI Codex Subscription")


def test_connecting_choosing_and_applying_serves_the_model(page: Page):
    sign_in_with_key(page, PAGE)
    connect_choose_and_apply(page, PAGE)
    answer = ask(LITELLM_URL)
    assert answer.status_code == 200, answer.text
    assert answer.json()["choices"][0]["message"]["content"] == ANSWER
