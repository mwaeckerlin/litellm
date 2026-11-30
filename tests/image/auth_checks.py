"""Access checks of the subscription page of a running proxy, run inside its
container by tests/image-contract.sh:

    auth_checks.py <prefix> <mount path> <master key>

Every route of the page and of «Sign in with ChatGPT» is called without a
credential, with a wrong key, and with session cookies of the LiteLLM UI that
are forged; each answer is named below. A cross-site request with a valid
cookie is refused. A line `PASS <name>` or `FAIL <name>: <reason>` is printed per
check, and the exit code is 1 after a FAIL.
"""
import base64
import http.client
import json
import sys
import time

import jwt

PREFIX, MOUNT, KEY = sys.argv[1], sys.argv[2], sys.argv[3]
HOST = "litellm.test"
FAILED = 0


def report(name, ok, detail=""):
    global FAILED
    FAILED += 0 if ok else 1
    print(f"PASS {name}" if ok else f"FAIL {name}: {detail}", flush=True)


def call(method, path, headers=None, body=None):
    """(status, text) of one request; a redirect is not followed."""
    connection = http.client.HTTPConnection("127.0.0.1", 4000, timeout=60)
    sent = {"Host": HOST, "Accept": "application/json"}
    sent.update(headers or {})
    if body is not None:
        sent["Content-Type"] = "application/x-www-form-urlencoded"
    connection.request(method, PREFIX + MOUNT + path, body=body, headers=sent)
    answer = connection.getresponse()
    text = answer.read().decode("utf-8", "replace")
    connection.close()
    return answer.status, text


def session(role, key):
    claims = {"user_role": role, "user_id": "forged", "user_email": "forged@example.org", "exp": int(time.time()) + 3600}
    return "token=" + jwt.encode(claims, key, algorithm="HS256")


def unsigned():
    def part(value):
        return base64.urlsafe_b64encode(json.dumps(value).encode()).rstrip(b"=").decode()

    claims = {"user_role": "proxy_admin", "user_id": "forged", "exp": int(time.time()) + 3600}
    return "token=" + part({"alg": "none", "typ": "JWT"}) + "." + part(claims) + "."


# method, route, form body of the routes that read one
ROUTES = [
    ("GET", "/", None),
    ("GET", "/api/state", None),
    ("POST", "/connect/openai-codex", None),
    ("POST", "/paste/openai-codex", "pasted=x"),
    ("POST", "/refresh/openai-codex", None),
    ("POST", "/discover/openai-codex", None),
    ("POST", "/apply/openai-codex", None),
    ("POST", "/disconnect/openai-codex", "confirm=openai-codex"),
    ("POST", "/pair/openai-codex", None),
    ("POST", "/siwc/connect", None),
    ("POST", "/siwc/paste", "pasted=x"),
    ("POST", "/siwc/welcomed", None),
    ("POST", "/siwc/discover", None),
    ("POST", "/siwc/apply", None),
    ("POST", "/siwc/disconnect", "confirm=openai-siwc"),
    ("GET", "/siwc/api/state", None),
]
CREDENTIALS = [
    ("no_credential", {}, 401),
    ("wrong_key", {"Authorization": "Bearer sk-not-the-key"}, 401),
    ("cookie_signed_with_another_key", {"Cookie": session("proxy_admin", "another-key-of-another-proxy")}, 401),
    ("cookie_without_signature", {"Cookie": unsigned()}, 401),
    ("cookie_that_is_no_token", {"Cookie": "token=not.a.jwt"}, 401),
    ("cookie_of_another_role", {"Cookie": session("internal_user", KEY)}, 403),
]

for method, route, body in ROUTES:
    for name, headers, expected in CREDENTIALS:
        status, text = call(method, route, headers, body)
        report(f"{method} {PREFIX}{MOUNT}{route} with {name} is {expected}", status == expected, f"{status} {text[:120]}")

# the same page opens for the key and for the session of an administrator
status, text = call("GET", "/api/state", {"Authorization": "Bearer " + KEY})
report("GET api/state with the master key is 200", status == 200, f"{status} {text[:120]}")
ADMIN = {"Cookie": session("proxy_admin", KEY)}
status, text = call("GET", "/api/state", ADMIN)
report("GET api/state with the cookie of an administrator is 200", status == 200, f"{status} {text[:120]}")

# a state-changing request that only the cookie authenticates has to come from the page itself
STEP = ("POST", "/siwc/disconnect", "confirm=wrong")
SECOND = ("POST", "/disconnect/openai-codex", "confirm=wrong")
for method, route, body in (STEP, SECOND):
    cases = [
        ("a foreign Origin", {**ADMIN, "Origin": "http://evil.example"}, 403),
        ("Origin null", {**ADMIN, "Origin": "null"}, 403),
        ("Sec-Fetch-Site cross-site", {**ADMIN, "Sec-Fetch-Site": "cross-site"}, 403),
        ("Sec-Fetch-Site same-site", {**ADMIN, "Sec-Fetch-Site": "same-site"}, 403),
        ("the own Origin", {**ADMIN, "Origin": "http://" + HOST, "Sec-Fetch-Site": "same-origin"}, 303),
        ("no header of a browser", ADMIN, 303),
        ("the master key and a foreign Origin", {"Authorization": "Bearer " + KEY, "Origin": "http://evil.example"}, 303),
    ]
    for name, headers, expected in cases:
        status, text = call(method, route, headers, body)
        refused = "cross-site" in text
        ok = status == expected and (refused if expected == 403 else not refused)
        report(f"{method} {route} with a valid cookie and {name} is {expected}", ok, f"{status} {text[:160]}")

sys.exit(1 if FAILED else 0)
