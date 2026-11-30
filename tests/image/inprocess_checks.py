"""Checks of the allowlist and of the storage of «Sign in with ChatGPT» in one
process of the image, without a proxy: tests/image-contract.sh pipes this
script into `python -` of a throwaway container without network.

The allowlist is installed by the import of mysubs_allowlist, as the proxy
does it at its start. A line `PASS <name>` or `FAIL <name>: <reason>` is
printed per check, and the exit code is 1 after a FAIL.
"""
import json
import os
import pathlib
import sys
import tempfile

import mysubs_allowlist as allowlist
import siwc
from litellm_mysubs.credentials import env_store, file_store, secret_store, store
from litellm_mysubs.ui import app as ui_app
from litellm_mysubs.ui import service as ui_service
from starlette.testclient import TestClient

FAILED = 0


def report(name, ok, detail=""):
    global FAILED
    FAILED += 0 if ok else 1
    print(f"PASS {name}" if ok else f"FAIL {name}: {detail}", flush=True)


def refused(function, *arguments):
    """The PermissionError message of a call, or None where it did not raise one."""
    try:
        function(*arguments)
    except PermissionError as error:
        return str(error)
    return None


WORK = pathlib.Path(tempfile.mkdtemp())
GRANT = {"access_token": "access-of-the-test", "refresh_token": "refresh-of-the-test", "expires_at": 0, "project_id": ""}
CREDENTIAL = store.Credential(provider="anthropic", access_token="access-of-the-test", refresh_token="refresh-of-the-test")

# a credential of a refused provider, in every store a proxy may use
environment = env_store.EnvCredentialStore(
    {"ANTHROPIC_OAUTH_TOKEN": "access-of-the-test", "OPENAI_CODEX_OAUTH_TOKEN": "access-of-the-test"}
)
report("env store hands out the credential of an allowed provider", environment.get("openai-codex") is not None)
report("env store hands out no credential of a refused provider", environment.get("anthropic") is None)

path = WORK / "credentials.json"
path.write_text(json.dumps({"anthropic": GRANT, "openai-codex": GRANT}), encoding="utf-8")
path.chmod(0o600)
files = file_store.FileCredentialStore(path)
report("file store hands out the credential of an allowed provider", files.get("openai-codex") is not None)
report("file store hands out no credential of a refused provider", files.get("anthropic") is None)
message = refused(files.set, "anthropic", CREDENTIAL)
report("file store stores no credential of a refused provider", message is not None and "MYSUBS_PROVIDERS" in message, message)
report("file store keeps its file unchanged", json.loads(path.read_text(encoding="utf-8")).keys() == {"anthropic", "openai-codex"})


class Vault:
    """The two calls of LiteLLM's secret manager the store uses."""

    def sync_read_secret(self, name):
        return json.dumps(GRANT)


vault = secret_store.SecretManagerCredentialStore(client=Vault())
report("secret store hands out the credential of an allowed provider", vault.get("openai-codex") is not None)
report("secret store hands out no credential of a refused provider", vault.get("anthropic") is None)
message = refused(vault.set, "anthropic", CREDENTIAL)
report("secret store stores no credential of a refused provider", message is not None and "MYSUBS_PROVIDERS" in message, message)

# the start refuses to go on with a store class the allowlist did not wrap
classes = allowlist._store_classes(store.CredentialStore)
names = sorted(cls.__name__ for cls in classes)
report(
    "every credential store class is known",
    names == ["EnvCredentialStore", "FileCredentialStore", "SecretManagerCredentialStore"],
    ", ".join(names),
)
loose = [
    f"{cls.__name__}.{name}"
    for cls in classes
    for name in ("get", "set")
    if name in vars(cls) and not getattr(vars(cls)[name], allowlist._MARK, False)
]
report("every get and set of a credential store is wrapped", not loose, ", ".join(loose))


class Unwrapped(store.CredentialStore):
    """A store class the allowlist does not know, as a later litellm-mysubs may add one."""

    def get(self, provider):
        return None

    def set(self, provider, credential):
        return None

    def delete(self, provider):
        return None

    def reload(self):
        return False


try:
    allowlist.assert_stores_wrapped(allowlist._store_classes(store.CredentialStore))
    report("an unwrapped credential store class stops the start", False, "no error")
except allowlist.AllowlistError as error:
    report("an unwrapped credential store class stops the start", "Unwrapped" in str(error), str(error))
finally:
    del Unwrapped

# the routes of the page for a refused provider, and the deposit of a pairing code
service = ui_service.MySubsService(
    store=file_store.FileCredentialStore(WORK / "deposit.json"), router_source=lambda: None
)
client = TestClient(ui_app.build_app(service, guard=None), follow_redirects=False)
for route in ("connect", "paste", "refresh", "discover", "apply", "disconnect", "pair"):
    answer = client.post(f"/{route}/anthropic", data={"pasted": "x", "confirm": "anthropic"})
    report(
        f"POST {route}/anthropic is refused with the variable named",
        answer.status_code == 403 and "MYSUBS_PROVIDERS" in answer.text,
        f"{answer.status_code} {answer.text[:120]}",
    )
code = service.pairings.issue("anthropic").code
answer = client.post("/api/deposit", json={"pairing_code": code, "credential": GRANT})
report(
    "a deposit for a refused provider is 403 and names the variable",
    answer.status_code == 403 and "MYSUBS_PROVIDERS" in answer.text,
    f"{answer.status_code} {answer.text[:160]}",
)
report("that deposit stores nothing", service.store.get("anthropic") is None)
code = service.pairings.issue("openai-codex").code
answer = client.post("/api/deposit", json={"pairing_code": code, "credential": GRANT})
report("a deposit for an allowed provider is 200", answer.status_code == 200, f"{answer.status_code} {answer.text[:160]}")

# siwc.json is written to disk before it replaces the old file, and an empty one is an error
sign_in = siwc.Store(WORK / "siwc.json", 5)
calls = []
real_fsync, real_replace = os.fsync, os.replace
siwc.os.fsync = lambda descriptor: (calls.append("fsync"), real_fsync(descriptor))[1]
siwc.os.replace = lambda source, target: (calls.append("replace"), real_replace(source, target))[1]
try:
    sign_in._write({"host_id": "urn:uuid:test"})
finally:
    siwc.os.fsync, siwc.os.replace = real_fsync, real_replace
report("siwc.json is flushed to disk before it replaces the old file", calls == ["fsync", "replace"], str(calls))
report("a stored siwc.json reads back", sign_in.read() == {"host_id": "urn:uuid:test"})
(WORK / "siwc.json").write_text("", encoding="utf-8")
(WORK / "siwc.json").chmod(0o600)
try:
    sign_in.read()
    report("an empty siwc.json is an error", False, "read as {}")
except siwc.SignInError as error:
    report("an empty siwc.json is an error", "empty" in str(error), str(error))

sys.exit(1 if FAILED else 0)
