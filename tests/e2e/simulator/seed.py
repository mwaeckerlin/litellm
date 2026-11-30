"""Writes the state a connected subscription leaves on the volume, before the
proxy under test starts: credentials.json and models.json of litellm-mysubs,
mode 0600, in the shape its FileCredentialStore and SelectionStore write.

- openai-codex: an access token valid for one hour and a refresh token, with
  the model mysubs/codex/gpt-5.5 applied; the allowlist permits this
  subscription, and the simulator refuses it with the recorded answers;
- anthropic: a credential and the model mysubs/claudecode/claude-sonnet-4-6,
  as if written by hand, which the allowlist must neither use nor serve;
- openai-siwc: siwc.json with the host ID, a «Sign in with ChatGPT»
  registration whose access token expired a minute ago and whose refresh token
  the simulator accepts once (fixtures/siwc-seed.json), and the model
  siwc/gpt-5.5 applied.

The tokens are values of this test stack only.
"""

from __future__ import annotations

import base64
import json
import os
import pathlib
import tempfile
import time

DIRECTORY = pathlib.Path.home() / ".litellm" / "mysubs"


def _segment(value: dict) -> str:
    raw = json.dumps(value, separators=(",", ":")).encode()
    return base64.urlsafe_b64encode(raw).decode().rstrip("=")


def _write(name: str, payload: dict) -> None:
    fd, temporary = tempfile.mkstemp(dir=DIRECTORY, prefix=f".{name}-")
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, indent=2, sort_keys=True)
    os.replace(temporary, DIRECTORY / name)


def main() -> None:
    expires = time.time() + 3600
    access = ".".join(
        (
            _segment({"alg": "none", "typ": "JWT"}),
            _segment(
                {
                    "exp": int(expires),
                    "https://api.openai.com/auth": {"chatgpt_account_id": "e2e-account-of-the-test-stack"},
                }
            ),
            "e2e-signature",
        )
    )
    _write(
        "credentials.json",
        {
            "openai-codex": {
                "access_token": access,
                "refresh_token": "e2e-codex-refresh-token-of-the-test-stack",
                "expires_at": expires,
                "project_id": "",
            },
            "anthropic": {
                "access_token": "e2e-anthropic-access-token-of-the-test-stack",
                "refresh_token": "e2e-anthropic-refresh-token-of-the-test-stack",
                "expires_at": expires,
                "project_id": "",
            },
        },
    )
    _write(
        "models.json",
        {
            "version": 1,
            "providers": {
                "openai-codex": [
                    {
                        "model_name": "mysubs/codex/gpt-5.5",
                        "litellm_params": {"model": "openai/gpt-5.5", "custom_llm_provider": "openai"},
                        "model_info": {"mysubs_provider": "openai-codex", "mysubs_verified": True},
                    }
                ],
                "anthropic": [
                    {
                        "model_name": "mysubs/claudecode/claude-sonnet-4-6",
                        "litellm_params": {
                            "model": "anthropic/claude-sonnet-4-6",
                            "custom_llm_provider": "anthropic",
                        },
                        "model_info": {"mysubs_provider": "anthropic", "mysubs_verified": True},
                    }
                ],
            },
        },
    )
    seeded = json.loads((pathlib.Path(__file__).parent / "fixtures" / "siwc-seed.json").read_text())
    _write(
        "siwc.json",
        {
            "host_id": seeded["host_id"],
            "registration": {
                "email": seeded["email"],
                "issuer": "https://auth.openai.com",
                "subject": seeded["subject"],
                "client_id": seeded["client_id"],
                "ext_agent_host_id": seeded["host_id"],
                "id_token": seeded["id_token"],
                "access_token": seeded["access_token"],
                "refresh_token": seeded["refresh_token"],
                "token_type": "Bearer",
                "expires_in": 3600,
                "expires_at": time.time() - 60,
                "scopes": sorted("openid profile email offline_access resource.invoke chatgpt.tokens.use.direct".split()),
                "saved_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 3660)),
                "welcomed": True,
            },
            "models": ["gpt-5.5"],
        },
    )
    print(f"seed: credentials.json, models.json and siwc.json written to {DIRECTORY}", flush=True)


if __name__ == "__main__":
    main()
