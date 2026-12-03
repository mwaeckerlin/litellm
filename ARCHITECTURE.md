# Architecture of the LiteLLM Subscription Image

| Entry | Value |
| --- | --- |
| Reader | Operators who deploy the image, developers who change it |
| Subject | The image `mwaeckerlin/litellm`, its allowlist, its volume and its test stack |
| Basis | `Dockerfile`, `docker-compose.yml`, `files/`, `tests/`, [README.md](README.md), [FEATURES.md](FEATURES.md), [TESTS.md](TESTS.md) |
| Date | 2026-12-01 |

Every external product is named by its function and mapped to its supplier in section 12.2.

## 1. Introduction and Goals

The image runs the [model proxy](#model-proxy) with the [subscription plugin](#subscription-plugin), so that the clients of the proxy reach a paid plan of the [subscription provider](#subscription-provider) as ordinary models, and only providers that permit the login in a third-party tool can be connected.

### 1.1 Requirements Overview

The operator starts the image with a master key, behind a reverse proxy with the path prefix of `SERVER_ROOT_PATH` where he wants one. A proxy administrator opens the subscription page with the master key in its box, or, on a proxy with a database, after the sign-in to the UI of the [model proxy](#model-proxy) at `/ui`, connects the subscription (`openai-codex`) through the login of the [identity service](#identity-service), pastes the return address, chooses the models and applies them; the clients call them as `mysubs/codex/<model>`. On the same page the card «Use your ChatGPT plan» connects the same plan through «Sign in with ChatGPT» (`openai-siwc`), the sign-in the [identity service](#identity-service) documents for open-source apps; its models are called as `siwc/<model>` and answered by the [plan route](#plan-route). When a login dies, the clients receive 401, and the [metrics collector](#metrics-collector) reads the subscription as not connected and counts the failures. The keys reach the container as files. Every feature is described in [FEATURES.md](FEATURES.md) (F1 to F9).

![litellm user story](doc/litellm-user-story.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml litellm-user-story
hide empty description
[*] --> Running : operator starts the image with a master key
Running --> Denied : administrator opens /mysubs
Denied --> Page : master key in the box, or the session of /ui
Page --> Login : Connect on the ChatGPT card,\nor Continue with ChatGPT
Login --> Page : paste the return address
Page --> Served : See models, Apply
Served --> Served : clients call mysubs/codex/<model>\nor siwc/<model>
Served --> Page : login refused for good, or Sign out,\ncard not connected
Page --> Refused : Connect on another provider
Refused --> Page : 403 naming MYSUBS_PROVIDERS
@enduml
```

</details>

### 1.2 Quality Goals

| Goal | What it means | Feature |
| --- | --- | --- |
| Permitted providers only | a provider outside `MYSUBS_PROVIDERS` cannot be connected, renewed or served | F2 |
| Persistence | credentials and applied models survive a recreate, owner only | F3 |
| Visible failure | an invalid login answers 401 and is counted per model | F4 |
| Local by default | the port is published on `127.0.0.1` only | F6 |
| Behind a path prefix | the UI and the page work under `SERVER_ROOT_PATH`, the clients call `/v1` without it | F7 |
| Documented plan use | [Sign in with ChatGPT](#sign-in-with-chatgpt) follows the documentation of the [identity service](#identity-service) step by step, its requests stay within the limits of the [plan route](#plan-route), and every documented error and outage of the [identity service](#identity-service) and the [plan route](#plan-route) ends in a defined state with its reason | F8 |
| Secret files | the master key, the database address and the passwords come from files; Docker's container configuration holds their paths | F9 |

### 1.3 Stakeholders

| Role | Expectation |
| --- | --- |
| Operator | starts the image with environment variables, never edits a file in the volume |
| Proxy administrator | connects and renews the subscription on the page |
| Client | calls the subscription models like any model of the proxy |
| Developer | changes the image and its tests, and finds every test in [TESTS.md](TESTS.md) |

## 2. Architecture Constraints

- The image builds on the official image of the [model proxy](#model-proxy), `ghcr.io/berriai/litellm:main-latest`, which ships no `mwaeckerlin/…` equivalent.
- The [subscription plugin](#subscription-plugin) comes from the [package index](#package-index) in one pinned version with its hashes, and is not changed.
- The container runs as the unprivileged user `nonroot` of the base image; data lives on a named volume.
- Every setting is an environment variable with a default.

## 3. Context and Scope

### 3.1 Business Context

![litellm context](doc/litellm-context.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml litellm-context
left to right direction
actor "Proxy administrator" as admin
actor "Client" as client
rectangle "mwaeckerlin/litellm" as image
cloud "[[#identity-service Identity service]]" as identity
cloud "[[#subscription-provider Subscription provider]]" as provider
cloud "[[#plan-route Plan route]]" as plan
cloud "[[#metrics-collector Metrics collector]]" as metrics
admin --> image : subscription page
client --> image : model requests
image --> identity : authorize, token
image --> provider : subscription requests
image --> plan : requests of Sign in with ChatGPT
metrics --> image : /metrics
@enduml
```

</details>

### 3.2 Technical Context

| Partner | Interface | Direction |
| --- | --- | --- |
| Proxy administrator | HTTP on port 4000, under `SERVER_ROOT_PATH` where set: the page at `MYSUBS_PATH` with the master key, which the page sends in the `Authorization` header, or with the session cookie `token` of the UI after the sign-in at `/ui` with a password or with OpenID Connect through the [identity provider](#identity-provider), which needs the [database](#database) | in |
| Operator | the environment of the container and the secret files `<name>_FILE` under `/run/secrets` | in |
| [Identity provider](#identity-provider) | OpenID Connect of LiteLLM's generic SSO for the sign-in at `/ui`, optional; at most five users without the enterprise licence of the [model proxy](#model-proxy) | out |
| [Database](#database) | `DATABASE_URL` of the [model proxy](#model-proxy), optional; the sign-in at `/ui` needs it | out |
| Client | the OpenAI-compatible API of the [model proxy](#model-proxy) on port 4000, `/v1` without the prefix | in |
| [Identity service](#identity-service) | HTTPS `auth.openai.com/oauth/authorize` in the browser, `auth.openai.com/oauth/token` from the proxy; for «Sign in with ChatGPT» `auth.openai.com/api/accounts/authorize` in the browser, and from the proxy the discovery document, the JWKS, `auth.openai.com/api/accounts/oauth/token` and the revocation endpoint | out |
| [Subscription provider](#subscription-provider) | HTTPS `chatgpt.com/backend-api/codex/responses` and `chatgpt.com/backend-api/codex/models` | out |
| [Plan route](#plan-route) | HTTPS `api.openai.com/v1/responses` (`store: false`, `stream: true`) and `api.openai.com/v1/models` with the access token of «Sign in with ChatGPT» | out |
| [Metrics collector](#metrics-collector) | HTTP `/metrics/` with the master key (`/metrics` redirects there), with `litellm_mysubs_connected` and `litellm_mysubs_failed_requests_total` | in |

## 4. Solution Strategy

- The [subscription plugin](#subscription-plugin) is loaded through `files/mysubs_allowlist.py`, which wraps every place where the plugin handles a provider, so the allowlist holds at the routes, the login flow, the credential store, the cards and the stored models alike.
- The entrypoint reads the keys of `<name>_FILE` into the environment of the [model proxy](#model-proxy) alone, and refuses a configuration that names the plugin directly, the one way to load it past the allowlist.
- «Sign in with ChatGPT» is a module of the image, `files/siwc.py`, beside the plugin: its card and its steps join the page of the plugin, its models are a custom provider of the [model proxy](#model-proxy), it obeys the same allowlist, and the name heuristics of the plugin never claim its model names.
- Every flow of «Sign in with ChatGPT» with the [identity service](#identity-service) and the [plan route](#plan-route) bounds each call in time and maps each documented answer to a state: stored, refused with its reason and nothing stored, kept and tried again, or ended.
- Under `SERVER_ROOT_PATH`, `files/mysubs_allowlist.py` hands the plugin the prefixed address for the links of its page and mounts the page where the [model proxy](#model-proxy) routes it after removing the prefix.
- The test stack replaces the [identity service](#identity-service) and the [subscription provider](#subscription-provider) by a simulator under their real host names, with a certificate authority of its own, on a network without a route out, answering with recorded real responses and, on demand, with every documented error, a failure, a broken connection or silence; the prefixed proxy stands behind the [reverse proxy](#reverse-proxy) with the route of the README.

## 5. Building Block View

### 5.1 Whitebox Image

![litellm building blocks](doc/litellm-building-blocks.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml litellm-building-blocks
package "mwaeckerlin" {
  component "mysubs-entrypoint" as entry
  component "mysubs_allowlist" as allow
  component "siwc" as siwc
  storage "volume mysubs" as volume
}
package "BerriAI" {
  component "[[#model-proxy Model proxy]]" as proxy
}
package "litellm-mysubs" {
  component "[[#subscription-plugin Subscription plugin]]" as plugin
}
entry --> proxy : starts
proxy --> allow : loads the callback
allow --> plugin : loads, limits the providers
allow --> siwc : installs
siwc --> plugin : card and steps on its page
proxy --> siwc : siwc/<model>
plugin --> volume : credentials.json, models.json
siwc --> volume : siwc.json
@enduml
```

</details>

### 5.2 Files of the Image

| File | Task |
| --- | --- |
| `/usr/local/bin/mysubs-entrypoint` | reads the keys of `<name>_FILE`, refuses a configuration that names `litellm_mysubs` directly, then starts the entrypoint of the base image |
| `/usr/local/lib/mwaeckerlin/mysubs_allowlist.py` | validates `MYSUBS_PATH`, `MYSUBS_PROVIDERS`, `SERVER_ROOT_PATH` and the `SIWC_*` settings, loads the plugin, limits it to the allowed providers and registers the two metrics of the subscriptions |
| `/usr/local/lib/mwaeckerlin/siwc.py` | «Sign in with ChatGPT»: the card and its steps on the page, the sign-in, the renewal, the custom provider `siwc` of the [model proxy](#model-proxy), and the wraps that keep the plugin's name heuristics off its model names |
| `/etc/litellm/config.yaml` | the configuration without arguments: the allowlist callback alone |
| `/home/nonroot/.litellm/mysubs` | the volume with `credentials.json`, `models.json` and `siwc.json` |

## 6. Runtime View

### 6.1 Invalid Login

![Invalid subscription login](doc/litellm-dead-login.svg)

<details>
<summary>PlantUML source</summary>

```plantuml
@startuml litellm-dead-login
actor Client as client
participant "[[#model-proxy Model proxy]]" as proxy
participant "[[#subscription-plugin Subscription plugin]]" as plugin
participant "[[#subscription-provider Subscription provider]]" as provider
participant "[[#identity-service Identity service]]" as identity
client -> proxy : mysubs/codex/gpt-5.5
proxy -> plugin : dispatch
plugin -> provider : responses
provider --> plugin : 401 token_expired
plugin -> identity : refresh_token
identity --> plugin : 401 refresh_token_reused
plugin -> plugin : remove the credential
plugin --> proxy : AuthenticationError 401
proxy --> client : 401, failure counted
@enduml
```

</details>

### 6.2 Start

The entrypoint reads the files of `LITELLM_MASTER_KEY_FILE`, `DATABASE_URL_FILE`, `UI_PASSWORD_FILE` and `GENERIC_CLIENT_SECRET_FILE` into their variables and stops on a file it cannot read, an empty one, or a variable set twice; it reads the configuration path from `--config`, `CONFIG_FILE_PATH` or `LITELLM_CONFIG` and stops when a line outside a comment names `litellm_mysubs`. The [model proxy](#model-proxy) then loads `mysubs_allowlist`, which stops the start on an invalid `MYSUBS_PATH`, `SERVER_ROOT_PATH` or `SIWC_*` setting or an unknown provider in `MYSUBS_PROVIDERS` before the plugin is loaded, loads the plugin switched off, applies the allowlist, mounts the page and logs the allowed providers. The plugin reloads the stored models of the allowed providers into the Router and starts its renewal sweep, which runs at once and then every 60 seconds; `siwc` reloads its models with it and starts its own sweep the same way.

## 7. Deployment View

### 7.1 Single Host

`npm start` runs the service `litellm` with the [container engine](#container-engine) as user `65532`, no capability, a read-only root file system with memory file systems on `/tmp`, `/var/lib/litellm` and `/home/nonroot/.cache`, the volume `mysubs`, the port 4000 on `LITELLM_BIND_ADDRESS` (default `127.0.0.1`), and the values `LITELLM_MASTER_KEY`, `DATABASE_URL` and `UI_PASSWORD` of `.env` as the secret files `litellm_master_key`, `database_url` and `ui_password`.

### 7.2 Reverse Proxy

Behind a [reverse proxy](#reverse-proxy) the container carries `SERVER_ROOT_PATH`, such as `/litellm`, and the reverse proxy forwards that prefix unchanged to port 4000; the browser of the proxy administrator reaches the UI and the page there, the clients and the [metrics collector](#metrics-collector) reach the container on its own network without the prefix (README, «Reverse proxy», with the routes). The test stack runs that route in the [reverse proxy](#reverse-proxy) in front of `litellm-prefix`.

### 7.3 Images

The shared workflow of `mwaeckerlin/scratch` builds the image on every push to `master` and in its hourly check, natively for amd64 and arm64, runs `npm test`, and publishes it under `latest`, `YYYYMMDD`, `<version>` and `<version>-YYYYMMDD` on the [image registry](#image-registry).

## 8. Cross-cutting Concepts

### 8.1 Secrets

The master key, the database address with its password, the UI password and its OpenID Connect client secret can come from secret files (`<name>_FILE`). The entrypoint exports their contents for the [model proxy](#model-proxy); `docker inspect` shows the configured paths. The subscription tokens live in `credentials.json` on the volume with mode `0600`; the [subscription plugin](#subscription-plugin) refuses to read it with looser permissions. [Sign in with ChatGPT](#sign-in-with-chatgpt) uses `siwc.json` beside it under the same permission rules. The plugin's file lock serializes each change, including token renewal. Each sign-in API call has a deadline; waiting for the file lock has a separate deadline.

### 8.2 Configuration

`MYSUBS_PATH` and `MYSUBS_PROVIDERS` carry their defaults in the image, the `SIWC_*` settings of the renewal and of the time limits in `files/siwc.py`; every other setting is a variable of the [model proxy](#model-proxy), among them `SERVER_ROOT_PATH`, `UI_USERNAME`, `UI_PASSWORD` and the `GENERIC_*` variables of its OpenID Connect.

### 8.3 Tests

`npm test` runs `docs`, `compose`, `run-all`, `ownership`, `audit`, `image` and `e2e` in order, continuing after a failure. The runner contract checks that order and its CLI ranges; ownership contracts exercise the real helpers with controlled Docker responses. [TESTS.md](TESTS.md) maps the product tests to their features and lists the runner contracts separately.

`tests/with-image.sh` builds a private check image and holds the checkout's check lock through the image contract or audit and cleanup. Containers carry owner and per-run labels, so removal addresses that run's containers by ID. The E2E stack uses its own project, private image and lock. Cleanup discovers volumes and networks by project label and exact name prefix as well as checking containers. Failed observations, foreign owners and missing labels prevent removal. Image lookup and Docker removal failures propagate, while a pre-existing failing status stays intact. Cleanup ignores further INT and TERM signals while it completes; the lock remains held until that cleanup ends.

## 9. Architecture Decisions

### 9.1 Allowlist by Wrapping

The [subscription plugin](#subscription-plugin) has no setting to limit its providers. Wrapping its provider check, login flow, stores, cards and stored models at load time keeps the installed package unchanged, so a new version is a change of `requirements.txt`, and the image test proves that the version in the image is the pinned one. After the wraps the start checks that every concrete credential store class has a wrapped `get` and `set` and stops otherwise, so a store class a newer version adds cannot hand out a credential of a refused provider unnoticed. The one wrap of `admin_dependency`, which litellm-mysubs and the module for «Sign in with ChatGPT» both put on every route, adds the refusal of a cross-site request that only the session cookie authenticates (README, «Security»).

### 9.2 Metrics of the Image

The [model proxy](#model-proxy) counts a failed call in `litellm_deployment_failure_responses` only from the failure handler of a call it made to the deployment itself, and drops a 401 as an invalid key of the caller; the [subscription plugin](#subscription-plugin) answers the call in place of the Router, so that metric stays empty for every subscription model (README, «Metrics», with file and line). The image therefore registers `litellm_mysubs_connected`, read from the credential store at every scrape, and `litellm_mysubs_failed_requests_total`, counted in the failure hook the proxy awaits for every failed request, both in the registry the proxy renders at `/metrics/`. The counter leaves out every request that did not pass the authentication of the proxy and every refusal of the proxy itself, so a wrong client key does not appear as an invalid subscription.

### 9.3 Page Under the Path Prefix

The [subscription plugin](#subscription-plugin) writes every address of its page from `MYSUBS_PATH` and mounts the page there, while the [model proxy](#model-proxy) routes a request only after removing `SERVER_ROOT_PATH`; with both left as they are, the forms of the page would point outside the prefix, where neither the reverse proxy nor the session cookie of the UI reaches. The image hands the plugin the prefixed address for its links and mounts the page at `MYSUBS_PATH` inside the proxy, a wrap of the plugin's `mount` like the wraps of 9.1, so the plugin stays unchanged (README, «Path prefix»).

### 9.4 Sign in with ChatGPT

The [identity service](#identity-service) documents [Sign in with ChatGPT](#sign-in-with-chatgpt) for open-source apps, including their run on a server of the user, and this image is one; the README, section «Sign in with ChatGPT», gives the sources. The [subscription plugin](#subscription-plugin) knows its providers from a closed set, so the flow is a module of the image, `siwc`, and not a provider inside the plugin: it joins the page of the plugin through three wraps like those of 9.1 (`build_app`, `_page`, `_shell`), serves its models as a custom provider of the [model proxy](#model-proxy), and reaches the [plan route](#plan-route) directly. The plan route refuses system messages and the sampling fields of a chat request, so the module builds the Responses request itself instead of passing the chat request on.

## 10. Quality Requirements

### 10.1 Quality Scenarios

| Scenario | Expected result | Test |
| --- | --- | --- |
| An administrator connects a forbidden provider | 403 naming `MYSUBS_PROVIDERS`, nothing stored | `tests/run-e2e.sh` |
| A credential of a forbidden provider lies on the volume | not shown, not renewed, its model not served | `tests/run-e2e.sh` |
| The provider refuses token and refresh token | 401 to the client, subscription disconnected, `litellm_mysubs_connected` from 1 to 0, both failed requests counted | `tests/run-e2e.sh` |
| A client calls a subscription model with a wrong key of the proxy | refused by the proxy (401 «Invalid proxy server token passed» without a database, 401 with one), not counted as a failure of the subscription | `tests/run-e2e.sh` |
| An administrator opens the page in a browser without a key or session | 401 with a box for an administrator key, no card | `tests/e2e/browser` |
| An administrator gives the page the master key, connects ChatGPT and applies a model | the model answers the clients | `tests/e2e/browser` |
| The same under `SERVER_ROOT_PATH=/litellm` with a database, after the sign-in at `/litellm/ui` | every address of the page stays under `/litellm`, the clients call `/v1` without it | `tests/e2e/browser` |
| The container is recreated | models and credential are there again | `tests/run-e2e.sh` |
| An administrator signs in with ChatGPT, first and again, with the key of the box and under the prefix | the plan's models answer the clients, the first sign-in confirms the plan once, Sign out stops serving them | `tests/e2e/browser` |
| A client sends a system message, sampling fields, tools and an image to a plan model | the request reaches the plan route without the refused fields, tool calls and results pass both ways | `tests/run-e2e.sh` |
| The plan is exhausted, or the user is not eligible | 429 with the link to the usage settings, 403 with the code of the plan route | `tests/run-e2e.sh` |
| A `siwc.json` from an older backup | 401 to the client, sign-in ended, `litellm_mysubs_connected{provider="openai-siwc"}` 0, failures counted | `tests/run-e2e.sh` |
| A sign-in is rejected (declined, a foreign ID token, another client or account, an old or incomplete address) | the reason above the cards, existing registration unchanged | `tests/run-e2e.sh` |
| OpenAI grants no plan scope | registration saved without a usable token pair, request to sign in again and grant plan access | `tests/run-e2e.sh` |
| The [identity service](#identity-service) fails, breaks the connection or stays silent during a renewal or the sign-out, or the [plan route](#plan-route) during a request | 503 with the reason and the sign-in kept, or the sign-out done with a notice; the next renewal succeeds | `tests/run-e2e.sh` |
| A client asks for a plan model after «Sign out» while the Codex login is connected | 400 «Invalid model name», no other subscription answers | `tests/e2e/browser`, `tests/run-e2e.sh` |
| A secret file is missing, empty or set beside its variable | the start stops with the variable and the path, without the value | `tests/image-contract.sh` |
| The same image behind Traefik with the route of the README | the UI, its sign-in with `UI_USERNAME` and `UI_PASSWORD`, and the page work under the prefix, Traefik routes nothing else | `tests/e2e/browser`, `tests/run-e2e.sh` |

## 11. Risks and Technical Debt

### 11.1 Risks

- The allowlist wraps internal functions of the [subscription plugin](#subscription-plugin); a new version that renames them stops the wrap, which leaves the plugin switched off, and the end-to-end test of the refused providers detects it.
- The [subscription plugin](#subscription-plugin) signs in with the public client of the command-line coding agent of the [subscription provider](#subscription-provider) (`app_EMoamEEZ73f0CkXaXp7hrann`); whether the [subscription provider](#subscription-provider) accepts that in a proxy is its decision.
- With `store_model_in_db: true`, the [model proxy](#model-proxy) removes the subscription models within 30 seconds.
- The metrics read internal names of the [model proxy](#model-proxy) (`_PROXY_ONLY_LLM_API_ERRORS`, the key `proxy_server_request`) and of the [subscription plugin](#subscription-plugin) (`provider_of_deployment`); a release that renames them stops the start or the count, and the end-to-end test of the metrics detects it.
- With `PROMETHEUS_MULTIPROC_DIR`, the [model proxy](#model-proxy) renders `/metrics` from a registry of its own, which carries the counter and not the gauge.
- [Sign in with ChatGPT](#sign-in-with-chatgpt) is a preview of the [identity service](#identity-service): its limits on the [plan route](#plan-route) may change, and a field the module leaves in a request may be refused one day, which the client then receives as 400 with the name of the field.
- The module wraps three internal functions of the page of the [subscription plugin](#subscription-plugin) and its four name heuristics; a release that renames them stops the start, and the browser test of the card detects a changed markup. The script of the page is changed by a workaround that stops the start once the plugin no longer needs it (README, «Workarounds»).
- The OpenID Connect sign-in of the UI admits at most five users without the enterprise licence of the [model proxy](#model-proxy); beyond them a forward authentication in front of the UI is the fallback. No test of the stack signs in through an [identity provider](#identity-provider).
- The sign-in page of the [identity service](#identity-service) runs behind a browser check, so no test reaches it; the test stack checks every documented parameter in its simulator instead.

### 11.2 Technical Debt

- The image builds on an image outside `mwaeckerlin/…`, the official image of the [model proxy](#model-proxy).
- The end-to-end stack runs `litellm` without a database and `litellm-prefix` with the [database](#database); the start with `DATABASE_URL` as `nonroot` is covered only under the path prefix.

## 12. Glossary

### 12.1 Terms

| Term | Meaning |
| --- | --- |
| Subscription | a paid plan of the [subscription provider](#subscription-provider), used through its OAuth login instead of an API key |
| Allowlist | the providers of `MYSUBS_PROVIDERS` |
| Subscription page | the page of the plugin at `MYSUBS_PATH` |
| <a id="sign-in-with-chatgpt"></a>Sign in with ChatGPT | the sign-in the [identity service](#identity-service) documents for open-source apps that spend a plan, provider `openai-siwc` of the allowlist, models `siwc/<model>` |

### 12.2 Logical Designations

<table>
<thead><tr><th>Logical designation</th><th>Description</th><th>Company</th></tr></thead>
<tbody>
<tr><td><a id="model-proxy"></a>Model proxy</td><td>the OpenAI-compatible proxy in front of several model providers, from the image <code>ghcr.io/berriai/litellm</code></td><td>BerriAI (LiteLLM)</td></tr>
<tr><td><a id="subscription-plugin"></a>Subscription plugin</td><td>the plugin of the model proxy that serves a subscription as models</td><td>litellm-mysubs, open-source project</td></tr>
<tr><td><a id="subscription-provider"></a>Subscription provider</td><td>the service that answers the requests of the subscription</td><td>OpenAI (ChatGPT)</td></tr>
<tr><td><a id="plan-route"></a>Plan route</td><td>the Responses API that answers the requests of Sign in with ChatGPT from the plan</td><td>OpenAI (OpenAI API)</td></tr>
<tr><td><a id="identity-service"></a>Identity service</td><td>the OAuth login and token endpoint of the subscription provider</td><td>OpenAI</td></tr>
<tr><td><a id="identity-provider"></a>Identity provider</td><td>the OpenID Connect provider of the operator for the sign-in at the UI, and its forward authentication</td><td>Authentik Security (authentik)</td></tr>
<tr><td><a id="reverse-proxy"></a>Reverse proxy</td><td>the HTTP router in front of the UI that forwards the path prefix</td><td>Traefik Labs (Traefik)</td></tr>
<tr><td><a id="metrics-collector"></a>Metrics collector</td><td>the service that reads <code>/metrics</code> and raises the alert</td><td>Prometheus, Grafana Labs</td></tr>
<tr><td><a id="database"></a>Database</td><td>the relational database the model proxy keeps its users and keys in</td><td>PostgreSQL Global Development Group (PostgreSQL)</td></tr>
<tr><td><a id="package-index"></a>Package index</td><td>the registry of Python packages the plugin is installed from</td><td>Python Software Foundation (PyPI)</td></tr>
<tr><td><a id="image-registry"></a>Image registry</td><td>the registry that serves the published image</td><td>Docker, Inc.</td></tr>
<tr><td><a id="container-engine"></a>Container engine</td><td>Docker Engine with Compose, which runs the image and its test stack</td><td>Docker, Inc.</td></tr>
</tbody>
</table>
