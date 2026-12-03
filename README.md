# LiteLLM subscription proxy

Use a ChatGPT subscription from clients that speak the OpenAI API.

The Docker image `mwaeckerlin/litellm` adds subscription login and automatic token renewal to the official [LiteLLM](https://docs.litellm.ai/) proxy. OpenCode, Hermes, OpenClaw and other clients call the selected models through one API; the proxy keeps the subscription credentials and renews them. By default, the subscription page offers the Codex login from [litellm-mysubs](https://github.com/eduardopessin/litellm-mysubs) and OpenAI's own **Sign in with ChatGPT** for open-source applications.

![Subscription model selection](doc/screenshots/models.png)

The native Firefox capture shows the subscription page in the isolated end-to-end stack, with a simulated ChatGPT account and model list.

The feature register is in [FEATURES.md](FEATURES.md), the test register in [TESTS.md](TESTS.md), fixed defects in [BUGS.md](BUGS.md) and the architecture in [ARCHITECTURE.md](ARCHITECTURE.md).

## Usage

### Model access

A client uses the proxy's OpenAI-compatible API at `http://localhost:4000/v1`, or the address supplied by the operator, with the master key or a LiteLLM key. The administrator first connects a subscription and applies its models. The Codex card serves them as `mysubs/codex/<model>`; **Use your ChatGPT plan** serves them as `siwc/<model>`. The available names come from the account's model list.

For `siwc/<model>`, chat completions support streaming, function tools and image input. The proxy translates system and developer messages to instructions. Sampling fields, output-token limits, user metadata, audio input and tools other than functions have no supported mapping and are omitted; the [request details](#requests) describe this boundary.

### Connection failures

A permanently refused login produces HTTP 401 until the administrator connects the subscription again. With **Sign in with ChatGPT**, an exhausted plan produces HTTP 429 with a link to **Manage usage**. A temporary OpenAI or network failure produces HTTP 503 and keeps that sign-in for a later renewal. The [subscription page](#subscription-logins) shows the connection state; [Metrics](#metrics) provides the operator with signals for alerts.

## Administration

### Installation

The repository commands require Docker Engine with Compose and npm. A browser completes the subscription login.

1. Copy the sample settings and put a master key of your own into `LITELLM_MASTER_KEY` of `.env`, a long random value that starts with `sk-`, such as `sk-` followed by the output of `pwgen 40 1`:

    ```bash
    cp .env.sample .env
    ```

2. Start the proxy; it listens on `http://localhost:4000`:

    ```bash
    npm start
    ```

3. Sign in as proxy administrator. With a database (`DATABASE_URL` in `.env`), open `http://localhost:4000/ui` and sign in as `admin` with the master key as password, or with `UI_USERNAME` and `UI_PASSWORD` where `.env` sets them; the UI keeps the session in the cookie `token`. Without a database, as `npm start` runs by default, the sign-in at `/ui` answers «Not connected to DB!»: open `http://localhost:4000/mysubs`, which answers «No access» with a box for an administrator key, paste the master key there and press **Sign in**; the page keeps the key in this browser tab.

### Subscription logins

The cards connect independently and serve different public model names. Each connection requires model selection and **Apply** before clients can use it.

1. Open `http://localhost:4000/mysubs`. On the card **OpenAI Codex Subscription** press **Connect**, sign in with OpenAI in the window that opens, and paste the address that window lands on (`http://localhost:1455/auth/callback?code=…`, a page that cannot load) into the box of the card; **Finish** connects it. Then **See models**, tick the models and **Apply**: they are served as `mysubs/codex/<model>`.
2. The card **Use your ChatGPT plan** below connects the same plan through OpenAI's «Sign in with ChatGPT»: **Continue with ChatGPT**, sign in and allow the use of the plan, paste the address the window lands on (`http://127.0.0.1:1455/auth/callback?code=…`) and press **Finish**; then **See models**, tick and **Apply**: the models are served as `siwc/<model>`, such as `siwc/gpt-5.5`.

### Sign in with ChatGPT

OpenAI documents ChatGPT-plan access for open-source applications and selected private clients. Its guide directs paid or remotely hosted applications to an interest form ([Overview](https://developers.openai.com/siwc/token-sharing-open-source)) and also covers open-source applications on the user's own virtual machine ([Self-hosted VMs](https://developers.openai.com/siwc/token-sharing-open-source/self-hosted-vms)). This MIT-licensed image runs on its operator's machine with his ChatGPT account; its clients use that account's plan. OpenAI directs applications hosted for others to the interest form.

#### Use

On the subscription page, the card **Use your ChatGPT plan** carries **Continue with ChatGPT**. The first sign-in registers the proxy at OpenAI under the app name «LiteLLM», with a host ID the proxy creates once and keeps in `siwc.json`; OpenAI shows the user the name and the requested permissions, and he may rename the app there. The browser then lands on `http://127.0.0.1:1455/auth/callback?code=…`, a page that cannot load: OpenAI only allows a loopback address for this flow («Use an HTTP loopback callback on `127.0.0.1`», [Registration and sign-in](https://developers.openai.com/siwc/token-sharing-open-source/sign-in)), and that address reaches the administrator's machine, not the proxy. Paste that address into the card and choose **Finish**. The proxy exchanges the code and stores the tokens under its own host ID. After the first sign-in the dialog «Your ChatGPT plan is connected» appears once. **See models** lists the models OpenAI offers the account (`GET https://api.openai.com/v1/models`, the entries with `visibility: "list"`), **Rediscover** asks OpenAI again, **Apply** serves the ticked ones as `siwc/<slug>`. **Manage usage** opens [ChatGPT Settings → Usage](https://chatgpt.com/settings/usage), where the account owner sees the use of each app and sets its limits. **Sign out of ChatGPT** revokes the session at OpenAI (`revocation_endpoint` of the [discovery document](https://auth.openai.com/.well-known/openid-configuration)), deletes the tokens and stops serving the models; the registration stays, so the next sign-in is a returning one. Where OpenAI does not confirm the end of the session (no answer, a broken connection, a failure of OpenAI, each tried again after the delays of `SIWC_REVOKE_RETRIES_S`), the tokens go all the same and the page says «signed out on this proxy; OpenAI did not confirm the end of the session, disconnect the app in the ChatGPT settings».

A rejected sign-in leaves the existing registration unchanged and shows its reason above the cards after `openai-siwc:`: a pasted address of no sign-in of the page or older than ten minutes, an address without a code, the use of the plan declined at OpenAI, a registration that returned no client ID, a returning sign-in that returned another client ID, a code OpenAI refuses, an ID token whose signature matches no key OpenAI publishes, issued by another issuer, for another client, expired or with another nonce, and another ChatGPT account than the registered one. If OpenAI grants no `chatgpt.tokens.use.direct` permission or returns no refresh token, the proxy saves the registration without a usable access/refresh-token pair and asks to sign in again.

#### Card states

The disconnected card shows **not connected**, explains the use of the plan or credits, and presents **Continue with ChatGPT** followed by the callback-address field and **Finish**. After the first connection, **Your ChatGPT plan is connected** directs the administrator to choose **See models**, select models and choose **Apply**. **Got it** dismisses that dialog permanently for this proxy.

The connected card shows **connected**, the account's email address, the token's remaining lifetime, the number of applied models and **renews automatically**. **Manage usage** opens `https://chatgpt.com/settings/usage` in a new window. Expand **Sign out of ChatGPT** to reach **Sign out**; the confirmation explains that returning requires another sign-in.

**See models** lists models in OpenAI's order, with a checkbox, the public name `siwc/<slug>` and OpenAI's display name. Applied models are selected; if none has been applied, every row is selected initially. **Rediscover** refreshes the list. **Apply** opens **Models applied**, lists added and removed names and saves the selection across restarts.

#### Requests

A chat completion to `siwc/<slug>` is sent to `POST https://api.openai.com/v1/responses` with `store: false` and `stream: true`, which the route requires ([Preview limitations](https://developers.openai.com/siwc/token-sharing-open-source/preview-limitations)); a client that asks without streaming gets the whole answer once the stream reached `response.completed`. System and developer messages become `instructions`, because the route refuses system messages. The fields the route refuses are left out of the request: `temperature`, `top_p`, `max_tokens` and `max_completion_tokens` (the route refuses `max_output_tokens`), `user`, `metadata` and every other field of a chat request without a counterpart there. Function tools pass, with their tool calls and tool results in both directions; image parts pass as `input_image`, and `reasoning_effort` becomes `reasoning.effort`. Audio parts and tools other than functions are left out.

Only an applied model is served: a name `siwc/<slug>` that is not applied, also every name after **Sign out**, answers 400 «Invalid model name passed in model=siwc/<slug>» from LiteLLM, like every unknown model name, and no other subscription answers it. The image removes the name of an unapplied model from the `deployment_names` of the Router, which only ever adds to that list; with the name in it LiteLLM 1.113 answered 429 «No deployments available for selected model».

| Answer of OpenAI | Status for the client |
| --- | --- |
| `subscription_sharing_usage_limit_exceeded`, also after the stream began | 429, with «Manage usage: https://chatgpt.com/settings/usage» |
| `subscription_sharing_usage_unavailable`, `subscription_sharing_user_unavailable` | 503 |
| `subscription_sharing_user_not_eligible`, `subscription_sharing_route_not_supported`, `chatpass_v2_scope_not_authorized`, `chatpass_v2_invalid_authorization_context` | 403 |
| `subscription_sharing_unsupported_capability`, with the field it names | 400 |
| `subscription_sharing_invalid_user`, a refused access token after one renewal | 401 |
| any other status | the same status |
| no connection, a broken one, no answer within `SIWC_HTTP_TIMEOUT_S` to connect or `SIWC_RESPONSE_TIMEOUT_S` between two parts of the answer | 503 |

The codes and their meaning are those of [Errors and recovery](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery); every answer carries OpenAI's message.

#### Token renewal

OpenAI documents one-hour access tokens and 30-day refresh tokens. Each successful renewal returns a replacement refresh token with a fresh 30 days ([Token reference](https://developers.openai.com/siwc/token-sharing-open-source/token-reference)). The proxy checks every minute (`SIWC_RENEW_INTERVAL_S`) and renews five minutes before expiry (`SIWC_RENEW_BEFORE_S`), including while idle. A request renews a token that expires within one minute (`SIWC_REQUEST_RENEW_BEFORE_S`); if OpenAI refuses the access token, it renews once and repeats the request.

The lock beside `siwc.json` serializes renewals across workers, as OpenAI requires ([Accounts and sessions](https://developers.openai.com/siwc/token-sharing-open-source/profiles-and-sessions)). Each renewal call has a `SIWC_HTTP_TIMEOUT_S` deadline. A step waiting more than three times that timeout for the lock reports the held file and asks to try again. After a week without power, the first renewal uses the week-old refresh token within its 30-day lifetime.

A network failure, a silent or a failing OpenAI (5xx) during a renewal keeps the tokens: the request that needed the renewal answers 503 with the reason and «the sign-in is kept and its renewal tried again within 60 s», and the next request or the next check renews again.

A new sign-in is needed when OpenAI refuses the refresh token with one of the codes of «Refresh errors» (`invalid_grant`, `invalid_refresh_token`, `token_expired`, `refresh_token_expired`, `refresh_token_invalidated`, `refresh_token_reused`) or with 401: after a `siwc.json` restored from an older backup, after a second installation renewed the same tokens, after 30 days without a renewal, and after the user disconnected the app in the ChatGPT settings, which OpenAI does not announce to the app. The proxy then removes the tokens, logs «siwc: OpenAI refused the refresh token (…), credential removed; connect the subscription again», the card shows «not connected», `litellm_mysubs_connected{provider="openai-siwc"}` falls to `0`, the request answers 401 with «OpenAI ended the sign-in (…)», and every later one 401 «No API key for provider: openai-siwc».

A `siwc.json` the proxy cannot use, such as one that others can read, is named with its reason on the card, in `/mysubs/siwc/api/state` (500) and in the answer to a client (500).

#### Limitations

- The per-host attribution and revocation of the plan in the ChatGPT settings: OpenAI does not yet offer host-specific attribution and revocation for transferred sessions ([Self-hosted VMs](https://developers.openai.com/siwc/token-sharing-open-source/self-hosted-vms)); this proxy exchanges the code itself and transfers no session, so it is the host its ID names.
- Several ChatGPT accounts on one proxy: the card holds one registration.
- The sign-in page of OpenAI runs behind a browser check of Cloudflare: a request of a script to `https://auth.openai.com/api/accounts/authorize` answered 403 «Just a moment...», so only a browser signs in, and no test reaches the real page.

### Codex login

This section describes the Codex login of litellm-mysubs; for «Sign in with ChatGPT» see [Token renewal](#token-renewal).

litellm-mysubs signs in with the public OAuth client of the Codex CLI (`app_EMoamEEZ73f0CkXaXp7hrann`) and stores the access token, the refresh token and the expiry the token endpoint reports (`expires_in`).

#### Renewal

A background sweep runs at the start of the proxy and then every 60 seconds and renews an access token five minutes before it expires; a request renews a token within one minute of its expiry, and a request the provider answers with 401 renews once and repeats. Every renewal returns a new refresh token, which replaces the old one; the old one is spent.

#### Token lifetime

For its own flow «Sign in with ChatGPT», OpenAI documents access tokens valid for one hour (`expires_in: 3600`) and refresh tokens valid for 30 days, each renewal returning a replacement with a fresh 30 days ([Token reference](https://developers.openai.com/siwc/token-sharing-open-source/token-reference)). For the Codex CLI client OpenAI documents no lifetime: the Codex CLI renews once its last renewal is about 8 days old, and the flow «does not guarantee the same session lasts forever» ([Codex, CI/CD auth](https://learn.chatgpt.com/docs/auth/ci-cd-auth)).

#### Restart after downtime

At the next start the sweep runs at once, finds the access token expired and renews it with the refresh token. Under the 30 days OpenAI documents for «Sign in with ChatGPT» a week passes; for the Codex CLI client no limit is documented, and its own CLI waits about 8 days between renewals. A network failure during a renewal keeps the credential, and the sweep tries again every minute.

#### Reconnection

A new login is needed when the provider refuses the refresh token for good (`invalid_grant`, `invalid_token`, `unauthorized_client`, revoked, expired, or a bare 401 such as `refresh_token_reused`): litellm-mysubs then removes the credential. That happens after a restored older `credentials.json`, after a second installation renewed the same login, and after the user disconnected the app in the ChatGPT settings, which OpenAI does not announce to the tool ([Errors and recovery](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery)).

#### Failure signals

The request that meets the refused token answers HTTP 401 with the provider's message («Provided authentication token is expired. Please try signing in again.»), every later request HTTP 401 «No API key for provider: openai-codex», until the subscription is connected again. The subscription page shows the card as not connected, `GET /mysubs/api/state` returns `"connected": false`, litellm-mysubs logs the warning «credential removed — connect the subscription again», `litellm_mysubs_connected{provider="openai-codex"}` falls to `0`, and `litellm_mysubs_failed_requests_total` counts the failures with `exception_status="401"` (see [Metrics](#metrics)). The image itself notifies nobody; a user learns it from the error message of the client or from an alert on these metrics.

### Provider terms

litellm-mysubs also supports Claude and Google Antigravity subscriptions. Anthropic prohibits third-party applications from offering Claude.ai login or using those plan credentials for their users ([Claude Code, Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance)), and the Gemini CLI maintainers describe third-party reuse of its OAuth authentication as a terms violation associated with Antigravity account bans ([gemini-cli discussion #20632](https://github.com/google-gemini/gemini-cli/discussions/20632)).

The image permits only the providers named in `MYSUBS_PROVIDERS`, which defaults to the two ChatGPT logins. Changing that list changes which providers can be connected.

### Configuration

The image reads its settings from environment variables. `.env.sample` lists those forwarded by `docker-compose.yml`; other settings require an environment entry in the deployment.

| Variable | Default | Description |
| --- | --- | --- |
| `LITELLM_MASTER_KEY` | none | Master key of LiteLLM; the subscription page and `/metrics` accept it as administrator key |
| `MYSUBS_PROVIDERS` | `openai-codex,openai-siwc` | Comma separated subscription providers that may be connected: `openai-codex` (ChatGPT through the Codex login of litellm-mysubs), `openai-siwc` (ChatGPT through «Sign in with ChatGPT»), `anthropic`, `google-antigravity`. Empty: none. An unknown name stops the start with a message naming the variable |
| `MYSUBS_PATH` | `/mysubs` | Mount path of the subscription page, one or more segments of letters, digits, `.`, `_`, `~`, `-`, without a trailing `/`; another value stops the start with a message naming the variable |
| `SERVER_ROOT_PATH` | none | Path prefix of LiteLLM under which a reverse proxy forwards the browser, such as `/litellm` (see [Reverse proxy](#reverse-proxy)); the same form as `MYSUBS_PATH`, another value stops the start with a message naming the variable |
| `DATABASE_URL` | none | Database of LiteLLM (PostgreSQL); the sign-in at `/ui` needs it |
| `UI_USERNAME` | `admin` | User of the sign-in at `/ui` |
| `UI_PASSWORD` | the master key | Password of the sign-in at `/ui`; once it is set, the master key is no password there |
| `LITELLM_MASTER_KEY_FILE`, `DATABASE_URL_FILE`, `UI_PASSWORD_FILE`, `GENERIC_CLIENT_SECRET_FILE` | none | A file whose content becomes the variable without `_FILE` (see [Keys from files](#keys-from-files)) |
| `SIWC_RENEW_INTERVAL_S` | `60` | Seconds between two checks of the «Sign in with ChatGPT» renewal |
| `SIWC_RENEW_BEFORE_S` | `300` | The check renews an access token that expires within these seconds |
| `SIWC_REQUEST_RENEW_BEFORE_S` | `60` | A request renews an access token that expires within these seconds |
| `SIWC_HTTP_TIMEOUT_S` | `30` | Seconds a call to the sign-in, token, revocation and model endpoints of OpenAI may take, and to connect to the Responses route; a step waits three times as long for `siwc.json` |
| `SIWC_RESPONSE_TIMEOUT_S` | `600` | Seconds the Responses route may stay silent between two parts of an answer, as long as a reasoning model thinks |
| `SIWC_REVOKE_RETRIES_S` | `0,1,3` | Comma separated delays in seconds before each attempt to revoke the session at **Sign out**; a failure of OpenAI or of the connection tries the next one |
| `LITELLM_BIND_ADDRESS` | `127.0.0.1` | Host address the port is published on (`docker-compose.yml`) |
| `LITELLM_PORT` | `4000` | Published host port (`docker-compose.yml`) |

A `SIWC_*` value that is not a number of seconds greater than 0 (for `SIWC_REVOKE_RETRIES_S` a list of 0 or more) stops the start with a message naming the variable. Every other variable of LiteLLM applies as documented there.

#### Keys from files

A key in the environment of a container is readable by everyone who can run `docker inspect`. For `LITELLM_MASTER_KEY`, `DATABASE_URL` (it holds the password of the database), `UI_PASSWORD` and `GENERIC_CLIENT_SECRET` the image therefore also takes `<name>_FILE`, the path of a Docker secret: the start reads the file, without leading and trailing white space, into `<name>` for LiteLLM and removes `<name>_FILE`. A file that cannot be read, an empty file, and a variable set together with its `_FILE` stop the start with a message naming the variable and the path, never the value. `docker-compose.yml` hands the three values of `.env` to the container this way, as the secrets `litellm_master_key`, `database_url` and `ui_password`; `.env` has to name all three, and an empty `DATABASE_URL` or `UI_PASSWORD` leaves that setting off. In a Docker Swarm:

```yaml
services:
  litellm:
    image: mwaeckerlin/litellm
    environment:
      LITELLM_MASTER_KEY_FILE: /run/secrets/litellm_master_key
      DATABASE_URL_FILE: /run/secrets/litellm_database_url
    secrets:
      - litellm_master_key
      - litellm_database_url
secrets:
  litellm_master_key:
    external: true
  litellm_database_url:
    external: true
```

#### Custom configuration

Without arguments the image starts with `/etc/litellm/config.yaml`, which loads the plugin and nothing else. A deployment that passes its own `config.yaml` loads the plugin through the allowlist with this line, and adds `prometheus` for the metrics:

```yaml
litellm_settings:
  callbacks: ["mysubs_allowlist.proxy_handler_instance", "prometheus"]
```

`mysubs_allowlist.proxy_handler_instance` is the instance of litellm-mysubs itself, with the allowlist applied. A configuration that names `litellm_mysubs` anywhere outside a comment would load the plugin past the allowlist, so the image refuses to start with it and names the line to write instead.

With `general_settings.store_model_in_db: true`, LiteLLM removes the subscription models from its Router within 30 seconds; litellm-mysubs documents this conflict in its README («Known incompatibility»).

#### Reverse proxy

A reverse proxy that serves the browser LiteLLM at `https://<host>/litellm/…` forwards that prefix unchanged, without stripping it, to port 4000 of the container, and the container carries `SERVER_ROOT_PATH=/litellm`. The UI is then at `https://<host>/litellm/ui`, the subscription page at `https://<host>/litellm/mysubs`, and every form, link and logo of the page stays under `/litellm`. The clients of the proxy keep calling it at its own name without the prefix, `http://litellm:4000/v1`: LiteLLM removes the prefix only where a path starts with it.

| What reaches the container | Route of the reverse proxy |
| --- | --- |
| UI, its sign-in and the subscription page | `PathPrefix(/litellm)`, forwarded unchanged to port 4000 |
| Clients of the proxy (`/v1/…`) | none: the clients reach the container on its network as `http://litellm:4000/v1` |
| `/metrics/` | none: the metrics collector reaches the container on its network |

With Traefik on a Docker Swarm, as labels of the service:

```yaml
deploy:
  labels:
    traefik.enable: "true"
    traefik.http.routers.litellm.rule: Host(`swarm-01`) && PathPrefix(`/litellm`)
    traefik.http.services.litellm.loadbalancer.server.port: "4000"
```

The pairing helper of litellm-mysubs, `mysubs-login`, posts to `<proxy address>/mysubs/api/deposit`, so it reaches the page only with the default `MYSUBS_PATH=/mysubs`, and behind a forward authentication only where that route lets it through.

#### UI sign-in

The subscription page accepts a LiteLLM UI session with the role `proxy_admin` or the master key in its sign-in box. OpenID Connect uses LiteLLM's generic SSO and requires a database, the master key, `GENERIC_CLIENT_ID`, `GENERIC_CLIENT_SECRET` (or `GENERIC_CLIENT_SECRET_FILE`), `GENERIC_AUTHORIZATION_ENDPOINT`, `GENERIC_TOKEN_ENDPOINT`, `GENERIC_USERINFO_ENDPOINT` and `PROXY_BASE_URL`. Set `GENERIC_CLIENT_USE_PKCE=true` for the authorization code flow with PKCE.

An identity-provider user becomes `proxy_admin` through `PROXY_ADMIN_ID` matching his user ID, a `proxy_admin` role claim or `GENERIC_ROLE_MAPPINGS_ROLES`. `GENERIC_USER_ID_ATTRIBUTE` chooses the ID claim, default `preferred_username`; `GENERIC_USER_ROLE_ATTRIBUTE` chooses the role claim, default `role`. The subscription page refuses other roles.

Without `LITELLM_LICENSE`, SSO permits new users only while LiteLLM has fewer than five active users. The count includes the password-login user `admin` and excludes SCIM-deactivated users. At capacity, a new SSO user receives HTTP 403; existing users can still sign in. A forward authentication such as an Authentik outpost can protect the UI route for more users, with LiteLLM's own administrator sign-in behind it. API clients continue to reach the container directly. [Internals](#ui-openid-connect) identifies the source of these checks.

#### Volume

litellm-mysubs keeps `credentials.json` (the access and refresh tokens) and `models.json` (the applied models) in `/home/nonroot/.litellm/mysubs`, the volume `mysubs` of `docker-compose.yml`; «Sign in with ChatGPT» keeps `siwc.json` there, with the host ID of the proxy, its registration (issued client ID, account, ID token, access and refresh token, granted scopes, expiry) and its applied models. Every file is written with mode `0600`, and the proxy refuses to read a `credentials.json` or a `siwc.json` that others can read. The refresh token rotates on every renewal, so a `credentials.json` restored from an older backup holds a token the provider has already spent, and the subscription has to be connected again.

#### Metrics

With the `prometheus` callback, `/metrics` (with the master key, as LiteLLM requires by default) carries two metrics of the image for the subscriptions. LiteLLM mounts its metrics at `/metrics/` and answers `/metrics` with a redirect there (307); a Prometheus scrape follows it, `metrics_path: /metrics/` saves the round trip.

| Metric | Type | Labels | Value |
| --- | --- | --- | --- |
| `litellm_mysubs_connected` | gauge | `provider` | `1` while a credential of the provider is stored, the `connected` of `/mysubs/api/state`; `0` once it is missing or litellm-mysubs removed it after a refused renewal |
| `litellm_mysubs_failed_requests_total` | counter | `provider`, `requested_model`, `exception_status` | failed requests to a subscription model |

- `provider` is a provider of `MYSUBS_PROVIDERS`, the name `/mysubs/api/state` and `/mysubs/siwc/api/state` use: `openai-codex` and `openai-siwc` by default. The gauge has one series per allowed provider.
- `requested_model` is the public name of the model, as the client requests it: `mysubs/codex/gpt-5.5`, `siwc/gpt-5.5`.
- `exception_status` is the HTTP status the client receives: `401` for a refused or missing login, `429` for an exhausted plan, `5xx` for a failure of the provider.

An invalid ChatGPT login appears as:

```text
litellm_mysubs_connected{provider="openai-codex"} 0.0
litellm_mysubs_failed_requests_total{provider="openai-codex",requested_model="mysubs/codex/gpt-5.5",exception_status="401"} 2.0
```

A request counts when its model is a subscription model of an allowed provider, the request passed the authentication of the proxy, and the error is none of the proxy's own refusals (rate limit, budget, guardrail); a request with a wrong key of the proxy is therefore not counted. The names follow the Prometheus conventions: the prefix `litellm_mysubs_` names the plugin beside LiteLLM's own `litellm_` metrics, the counter ends in `_total`, the gauge is `0` or `1` like `up`, and `requested_model` and `exception_status` mean what they mean in LiteLLM's metrics. `provider` carries the provider of the subscription where LiteLLM's `api_provider` would carry `openai` for every OpenAI model.

LiteLLM's own `litellm_deployment_failure_responses_total` stays empty for subscription models, and its `litellm_proxy_failed_requests_metric_total` counts the request with the same labels as a request the proxy refused for a wrong key ([Internals](#subscription-metrics) gives the reason); `npm run test:e2e` prints the series of both metrics of LiteLLM next to the two of the image.

Limitation: with `PROMETHEUS_MULTIPROC_DIR`, LiteLLM renders `/metrics` from the files of its worker processes in a registry of its own, which carries the counter and not the gauge.

### Security

- **Subscription tokens in the proxy.** Whoever holds the master key or an administrator session can connect, disconnect and use the subscription, and `credentials.json` and `siwc.json` on the volume hold refresh tokens that work without a password. The port is published on `127.0.0.1` by default; set `LITELLM_BIND_ADDRESS` only behind a TLS reverse proxy. `docker-compose.yml` runs the service without any capability (`cap_drop: [ALL]`), with `no-new-privileges` and with a read-only root file system; only the volume `mysubs` and memory file systems on `/tmp`, `/var/lib/litellm` and `/home/nonroot/.cache` are writable, so a deployment of its own needs the same writable places.
- **The master key in the browser tab.** On a proxy without a database the page takes the master key in its box and keeps it in the `sessionStorage` of that tab, which every script of the page's origin can read, until the tab is closed. Where a database and the sign-in at `/ui` are available, the session cookie of the UI replaces it.
- **The session cookie of the UI.** LiteLLM sets the cookie `token` with `SameSite=Lax`, without `HttpOnly` (the dashboard reads it with `document.cookie`) and with `Secure` when the request came over HTTPS (`set_session_token_cookie` in `litellm/proxy/management_endpoints/ui_sso.py`). litellm-mysubs accepts it when it decodes as an HS256 JWT signed with the master key (`jwt.decode(…, algorithms=["HS256"])` in `ui/auth.py`, so an unsigned token or one signed with another key is no session) and its claim `user_role` is `proxy_admin`; a session of another role answers 403, every other cookie is no credential and answers 401. A script of the page's own origin can read the cookie, and a request from a site of the same registrable domain carries it despite `SameSite=Lax`. The image therefore refuses with 403 «cross-site request refused» a state-changing request (not GET, HEAD or OPTIONS) that only the cookie authenticates and whose `Origin` is not the host of the request or whose `Sec-Fetch-Site` is not `same-origin`. A request with the key in the `Authorization` header and a client that sends neither header, such as curl, pass. Residual risk: a request that carries the cookie but neither `Origin` nor `Sec-Fetch-Site` passes, because it cannot be told from a script; a browser that is old enough to send neither on a cross-site POST, and a site of the same registrable domain, are not stopped by this check beyond `SameSite=Lax`. Behind a reverse proxy that replaces the `Host` header, the proxy has to send `X-Forwarded-Host` with the host of the browser, and with exactly one host: a chain of proxies that produces a comma-separated `X-Forwarded-Host` such as `a.example, b.example` matches no `Origin` and answers 403.
- **Keys in the environment.** `LITELLM_MASTER_KEY`, `DATABASE_URL`, `UI_PASSWORD` and `GENERIC_CLIENT_SECRET` set directly are readable by `docker inspect`; their `_FILE` variants keep them in a Docker secret (see [Keys from files](#keys-from-files)).
- **`MYSUBS_DISABLE_AUTH=1`** switches off the administrator check of the subscription page (litellm-mysubs, `ui/auth.py`). The image never sets it, and with it set the start prints a warning to stderr. The consequence: the page and all its routes, those of «Sign in with ChatGPT» included, are open to every client that reaches the port, so each of them can connect, use and disconnect the subscription, and the cross-site check of the previous bullet is off. Set it only where no network but the administrator's reaches the proxy.
- **`MYSUBS_PROVIDERS`** with `anthropic` or `google-antigravity` connects subscriptions whose providers forbid their login in third-party tools (see [Provider terms](#provider-terms)).

#### Security workarounds

This section is the register of the workarounds. Each one has a `SECURITY-WORKAROUND:` marker in [requirements.txt](requirements.txt) with its advisory, the fixed version, the condition of its removal and its review date. `npm run test:audit` audits every package of the built image and turns red on an advisory that no workaround fixes. The image installs `requirements.txt` with `--require-hashes`, which accepts only exact versions, so a workaround pins its fixed version with the hashes of PyPI and is raised by hand when a newer release is wanted.

| Package | Advisory | In the image | Until |
| --- | --- | --- | --- |
| semver | CVE-2026-140095 (GHSA-3qgw-g8j9-rcg4) | 3.1.3, fixed; the LiteLLM base image carries 3.1.0, and LiteLLM does not call the affected `bump_build()` | the base image carries semver 3.1.3 or newer |

All markers carry the review date 2026-12-29.

## Development

```bash
npm run build
npm test
```

`npm test` runs seven groups in order: `docs`, `compose`, `run-all`, `ownership`, `audit`, `image` and `e2e`. A failed group leaves the later groups running and makes the final result fail. `tests/run-all.sh --list` prints the order; `--from` and `--to` select an inclusive range. Audit and image checks build through `tests/with-image.sh`; the E2E runner builds its own stack. All three use checkout-specific image references. The publication build keeps its normal image name.

`npm run test:e2e -- --only <group>`, `--keep`, `--reuse`, `--sync`, `--sync-from` and `--resume` select or continue work on the test stack, as [TESTS.md](TESTS.md) explains. A checkout lock serializes commands for that stack, including reuse and removal. Cleanup checks container, volume and network owners before removing resources. A failed listing or a foreign or missing owner preserves the stack. Docker removal failures turn a successful run into a failure and preserve an earlier failure status.

The suite checks the feature and test registers, Compose wiring, the test runner, resource ownership, Python dependencies and packages from the built image. The image contract checks the official base layers, LiteLLM 1.83 or newer, pinned plugin, unprivileged user, refused settings, secret files, mount path and multiple workers. E2E checks use the image directly and behind Traefik, with simulated OpenAI responses under the real hostnames on networks without an external route. [TESTS.md](TESTS.md) records the individual checks and their limits.

`npm run test:audit` lists every package the built image carries from its metadata and audits that list, the browser requirements and `requirements.txt` with pip-audit in a throwaway container; a reported vulnerability fails it. The audit covers the packages of the official base image, so it turns red on a vulnerability of a package of the base image, and stays red until the base moves to a release that fixes it; the image builds on `main-latest`, so a new build takes the newest base. Limits: the list holds exact versions without hashes, so pip-audit warns about the missing hashes, and a package of the base image that PyPI does not publish, such as `litellm-admin-mcp`, is named by pip-audit as not audited.

litellm-mysubs is pinned in [requirements.txt](requirements.txt), version 0.1.19 with the SHA-256 hashes PyPI publishes for its wheel and source archive; a new version is a change of that file. The base image stays `ghcr.io/berriai/litellm:main-latest`, so every build takes the current LiteLLM.

GitHub Actions ([.github/workflows/docker.yml](.github/workflows/docker.yml)) builds the image for amd64 and arm64 on every push to `master` and in its hourly check, runs `npm test`, and publishes it on Docker Hub with the reusable workflow of [mwaeckerlin/scratch](https://github.com/mwaeckerlin/scratch), as `latest`, `YYYYMMDD`, `<version>` and `<version>-YYYYMMDD`, the version taken from `package.json`.

## Internals

### Allowlist

litellm-mysubs knows its providers from one tuple, `PROVIDER_IDS` in `credentials/store.py`, and offers no setting to limit it. `files/mysubs_allowlist.py` loads the plugin and then, before LiteLLM serves a request, wraps the places that handle a provider: the provider check of every page route (`ui/app.py`, `_provider_or_404`, which then answers 403 naming `MYSUBS_PROVIDERS`), the OAuth flow (`oauth.begin`, `complete`, `refresh`), the credential stores (`get` and `set`), the cards of the page (`MySubsService.cards`) and the stored model selection (`SelectionStore.all`). It validates `MYSUBS_PATH`, `MYSUBS_PROVIDERS` and the `SIWC_*` settings before the plugin is loaded, loads the plugin with `MYSUBS_DISABLE` set, and mounts the page only after every wrap is in place, so a wrap that fails on a renamed internal leaves the plugin switched off. The installed package itself stays unchanged. The entrypoint `files/entrypoint.sh` refuses a configuration whose lines outside comments name `litellm_mysubs` as a word.

The page of litellm-mysubs takes the administrator session from the cookie `token`, an HS256 JWT signed with the master key, and requires its claim `user_role` to be `proxy_admin` (`ui/auth.py`, `session_user`, `require_admin`), else an administrator key in the `Authorization` header. The sign-in at `/ui` without a database fails because LiteLLM records the administrator as a user first (`litellm/proxy/auth/login_utils.py`, `user_update`, which raises «Not connected to DB!» as 400). The box of the refused page keeps the pasted key in `sessionStorage` and sends it as `Authorization` header with every step (litellm-mysubs, `ui/app.py`, `_DENIED` and the script of `_SHELL`).

### UI OpenID Connect

In the official LiteLLM source: the routes `/sso/key/generate` and `/sso/callback` of `litellm/proxy/management_endpoints/ui_sso.py` carry no licence check; the limit of five users is `free_sso_user_creation` (`litellm/repositories/user_repository.py`, `_count_billable_users(...) >= 5`, excluding SCIM-deactivated users and applied with `enabled=premium_user is not True` in `ui_sso.py`), and its refusal is raised in `litellm/proxy/utils.py`. `/sso/key/generate` answers a form naming `DATABASE_URL` or `LITELLM_MASTER_KEY` when one is missing (`show_missing_vars_in_env`). The callback writes the session into the cookie `token` with `encode_ui_session_jwt` (`litellm/proxy/auth/login_utils.py`), the cookie the page of litellm-mysubs reads. LiteLLM reads `GENERIC_CLIENT_SECRET` only with `os.getenv`, so the image adds `GENERIC_CLIENT_SECRET_FILE`.

### Subscription metrics

`files/mysubs_allowlist.py` registers both metrics in the default registry of prometheus_client, which LiteLLM renders at `/metrics/` (`litellm/integrations/prometheus.py`, `app.mount("/metrics", …)`). The gauge reads the credential store of litellm-mysubs at every scrape, as the cards of the page do (`ui/service.py`, `MySubsService.cards`). The counter wraps `async_post_call_failure_hook` of the plugin's instance, which the proxy awaits for every failed request before it answers (`litellm/proxy/utils.py`). A request passed the authentication when it carries `proxy_server_request`, which LiteLLM adds only after it (`litellm/proxy/litellm_pre_call_utils.py`, `litellm/proxy/auth/auth_exception_handler.py`); the proxy's own refusals are the classes LiteLLM lists in `_PROXY_ONLY_LLM_API_ERRORS` (`litellm/proxy/utils.py`); a subscription model is a model the Router carries with the mark of litellm-mysubs (`plugin.py`, `provider_of_deployment`).

LiteLLM counts `litellm_deployment_failure_responses_total` from the failure handler of a request's logging object (`set_llm_deployment_failure_metrics`, called from `async_log_failure_event`, `litellm/integrations/prometheus.py`) and drops a 401 as an invalid key of the caller (`_should_skip_metrics_for_invalid_key`, `_is_invalid_api_key_request`), unless the error came from a call LiteLLM made to the deployment, which it recognises by the time stamp `api_call_start_time` (`_is_deployment_failure`). litellm-mysubs replaces `Router.acompletion` and answers the request itself (`plugin.py`, `_wrapped_router_acompletion`), so LiteLLM never calls a provider client and never sets `api_call_start_time` (`Logging.pre_call`, `litellm/litellm_core_utils/litellm_logging.py`), and the proxy calls the failure handler only for refusals of its own (`ProxyLogging.post_call_failure_hook`, `litellm/proxy/utils.py`). LiteLLM's `litellm_proxy_failed_requests_metric_total` counts the request (`async_post_call_failure_hook`, `prometheus.py`). With `PROMETHEUS_MULTIPROC_DIR` LiteLLM renders `/metrics` from a registry of its own (`prometheus.py`).

### Path prefix

`SERVER_ROOT_PATH` sets the root path of LiteLLM's FastAPI application (`litellm/proxy/proxy_server.py`), and Starlette strips it in `get_route_path` (`starlette/_utils.py`) only from a path that starts with it. litellm-mysubs writes every address of its page from `MYSUBS_PATH` alone: the forms (`action="{base}/connect/{provider}"` and the others, `ui/app.py`, `_CONNECT`, `_DISCOVER`, `_APPLY`, `_DISCONNECT`), the redirects after each step (`_to_card`, `_back`) and the logos (`PROVIDER_LOGO`, `/ui/assets/logos/…`), and it mounts the page at that same path (`mount`). Under `SERVER_ROOT_PATH=/litellm` these addresses would leave the prefix: the reverse proxy does not route them, and the cookie `token`, which the UI sets for the path of the prefix, does not reach them. `files/mysubs_allowlist.py` therefore hands litellm-mysubs `SERVER_ROOT_PATH` plus `MYSUBS_PATH` as the address of the page while it loads the plugin, mounts the page at `MYSUBS_PATH` inside the proxy, where LiteLLM routes it after removing the prefix, puts the prefix in front of the logos, and then gives `MYSUBS_PATH` back its own value, so a process that inherits the environment adds the prefix once. The pairing helper posts to `DEPOSIT_PATH` of `login_cli.py`.

### Sign-in module

litellm-mysubs knows its providers from one closed tuple (`PROVIDER_IDS` in `credentials/store.py`, a client record per provider in `credentials/oauth.py`, a protocol module per provider in `wire/`), so «Sign in with ChatGPT» is a module of the image beside it, `files/siwc.py`, which `files/mysubs_allowlist.py` installs before the page is mounted:

- **Page:** it wraps `build_app` of litellm-mysubs (`ui/app.py`) and adds its steps under `<MYSUBS_PATH>/siwc/` to the same sub-application, behind the same administrator dependency and error pages, so the box of the master key, the session of the UI and the path prefix work for it as for the other cards. It wraps `_page` to put its card after the cards of litellm-mysubs, in the markup and the stylesheet of that page, and `_shell` to give the script of the page the loopback address of its card. A provider `MYSUBS_PROVIDERS` leaves out gets no card, and every step answers 403. The error of a step goes into the address of the page URL-encoded; `_back` of litellm-mysubs puts it there HTML-escaped and unencoded, which cuts a message at an apostrophe or `&`.
- **Sign-in:** a host ID `urn:uuid:<UUIDv4>`, created once in `siwc.json` at the first «Continue with ChatGPT»; per attempt a fresh `state`, `nonce` and PKCE verifier, kept in `siwc.json` for ten minutes, so the paste may reach another worker; the authorize request of «Registration and sign-in» with `client_id=dynamic_agent_client` and `agent_name_hint=LiteLLM` for the first registration, the issued client ID with `id_token_hint` and `login_hint` for a returning one; the code exchange with the issued client ID, the verifier, the redirect address and the resource; the ID token verified against the JWKS of the discovery document (RS256, issuer `https://auth.openai.com`, audience the client ID, expiry, nonce); the granted scopes checked for `chatgpt.tokens.use.direct`.
- **Storage:** `siwc.json`, mode `0600`, replaced atomically; every change reads, decides and writes under `async_file_lock` of litellm-mysubs (`credentials/lock.py`) on `siwc.json.lock`, so a renewal and a step of the page of two workers never write over each other. Each sign-in API call has a `SIWC_HTTP_TIMEOUT_S` deadline (`asyncio.wait_for`); a step waiting for the file lock gives up after three times that timeout.
- **Models:** LiteLLM's custom provider `siwc` (`litellm.custom_provider_map`, a `CustomLLM`) serves `siwc/<slug>` deployments with `api_base: https://api.openai.com/v1`. The address makes litellm-mysubs treat them as operator deployments (`plugin.py`, `is_operator_deployment`). The module excludes `siwc/` names from the plugin's Codex, Gemini and Anthropic name heuristics, so an unconfigured plan model cannot use another subscription. Its inference handler also checks that the slug is applied. Applying a selection replaces only deployments with `model_info.managed_by: siwc`, keeps other entries and removes stale backend names from `deployment_names` unless another deployment still uses them. LiteLLM then rejects an unapplied name as unknown. `MySubsService.reapply`, `start_refresher` and `stop_refresher` restore the saved selection and manage renewal.
- **Metrics:** the gauge of [Metrics](#metrics) reads the registration of `siwc.json`, and the counter recognises a deployment of the module by its mark.

### Workarounds

| Marker | Place | Removal |
| --- | --- | --- |
| `WORKAROUND:` litellm-mysubs 0.1.19, `ui/app.py`, `_SHELL`: the four top-level `const` of the page script stop it when the key box writes a step's answer over the page, so the image declares them with `var`; since 2026-11-30 | `files/siwc.py`, `install` | when a pinned version declares them otherwise, the start stops with `WorkaroundError`, and the block goes |
