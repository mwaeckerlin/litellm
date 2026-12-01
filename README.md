# LiteLLM with Subscription Logins

Docker image `mwaeckerlin/litellm`: the official [LiteLLM](https://docs.litellm.ai/) proxy with the plugin [litellm-mysubs](https://github.com/eduardopessin/litellm-mysubs), which serves a ChatGPT subscription as ordinary OpenAI-compatible models, beside it OpenAI's own «Sign in with ChatGPT» for open-source apps, limited to the subscription providers whose terms permit the login in a third-party tool.

## Why

A ChatGPT plan is not an API key: its tokens come from an OAuth login, they rotate and they expire. litellm-mysubs handles the login, the renewal and the protocol of the subscription inside LiteLLM, so every client of the proxy (OpenCode, Hermes, OpenClaw) reaches the subscription as a model such as `mysubs/codex/gpt-5.5`. The plugin also connects Claude and Google Antigravity subscriptions, and both providers forbid exactly that: Anthropic «does not permit third-party developers to offer Claude.ai login into their own applications, or to route requests through Free, Pro, Max, or Ultra plan credentials on behalf of their users» ([Claude Code, Legal and compliance](https://code.claude.com/docs/en/legal-and-compliance)), and the maintainers of Gemini CLI name «using third-party software, tools, or services to harvest or piggyback on Gemini CLI's OAuth authentication» as a violation of the terms, for which Antigravity accounts were banned ([gemini-cli discussion #20632](https://github.com/google-gemini/gemini-cli/discussions/20632)). This image therefore lets only the providers of `MYSUBS_PROVIDERS` connect, by default ChatGPT alone, through two logins: the login of the Codex CLI that litellm-mysubs uses, and «Sign in with ChatGPT», the flow OpenAI documents for open-source apps that use a ChatGPT plan (see [Sign in with ChatGPT](#sign-in-with-chatgpt)).

All features are listed in [FEATURES.md](FEATURES.md), all tests in [TESTS.md](TESTS.md), the fixed defects in [BUGS.md](BUGS.md), the architecture in [ARCHITECTURE.md](ARCHITECTURE.md).

## Quick Start

1. Copy the sample settings and put a master key of your own into `LITELLM_MASTER_KEY` of `.env`, a long random value that starts with `sk-`, such as `sk-` followed by the output of `pwgen 40 1`:

    ```bash
    cp .env.sample .env
    ```

2. Start the proxy; it listens on `http://localhost:4000`:

    ```bash
    npm start
    ```

3. Sign in as proxy administrator. With a database (`DATABASE_URL` in `.env`), open `http://localhost:4000/ui` and sign in as `admin` with the master key as password, or with `UI_USERNAME` and `UI_PASSWORD` where `.env` sets them; the UI keeps the session in the cookie `token`. Without a database, as `npm start` runs by default, the sign-in at `/ui` answers «Not connected to DB!»: open `http://localhost:4000/mysubs`, which answers «No access» with a box for an administrator key, paste the master key there and press **Sign in**; the page keeps the key in this browser tab.
4. Open `http://localhost:4000/mysubs`. On the card **OpenAI Codex Subscription** press **Connect**, sign in with OpenAI in the window that opens, and paste the address that window lands on (`http://localhost:1455/auth/callback?code=…`, a page that cannot load) into the box of the card; **Finish** connects it. Then **See models**, tick the models and **Apply**: they are served as `mysubs/codex/<model>`.
5. The card **Use your ChatGPT plan** below connects the same plan through OpenAI's «Sign in with ChatGPT»: **Continue with ChatGPT**, sign in and allow the use of the plan, paste the address the window lands on (`http://127.0.0.1:1455/auth/callback?code=…`) and press **Finish**; then **See models**, tick and **Apply**: the models are served as `siwc/<model>`, such as `siwc/gpt-5.5`.

A client calls the models at `http://localhost:4000/v1` with the master key or a key of LiteLLM, like every other model of the proxy.

## Sign in with ChatGPT

OpenAI documents a flow of its own for apps that let a user spend his ChatGPT plan: «ChatGPT plan usage is available to all open-source partners and selected private clients» ([Quickstart](https://developers.openai.com/siwc/quickstart)), the documentation covers «ChatGPT plan usage for open-source and locally hosted apps» and sends whoever wants to offer it «in a paid or remotely hosted app» to an interest form ([Overview](https://developers.openai.com/siwc/token-sharing-open-source)), and it describes the run of such an app on a server of the user: «Use this guide when you run an open-source app on a remote virtual machine (VM)» ([Self-hosted VMs](https://developers.openai.com/siwc/token-sharing-open-source/self-hosted-vms)). This image is open source (MIT, [LICENSE](LICENSE)) and runs on the machine of whoever deploys it, with his own ChatGPT account; its clients use that account's plan. A proxy that serves the plan of one account to other people is an app hosted for others, which OpenAI leaves to the interest form.

### Use

On the subscription page the card **Use your ChatGPT plan** carries **Continue with ChatGPT**. The first sign-in registers the proxy at OpenAI under the app name «LiteLLM», with a host ID the proxy creates once and keeps in `siwc.json`; OpenAI shows the user the name and the requested permissions, and he may rename the app there. The browser then lands on `http://127.0.0.1:1455/auth/callback?code=…`, a page that cannot load: OpenAI only allows a loopback address for this flow («Use an HTTP loopback callback on `127.0.0.1`», [Registration and sign-in](https://developers.openai.com/siwc/token-sharing-open-source/sign-in)), and that address reaches the administrator's machine, not the proxy. Pasted into the card, **Finish** exchanges the code on the proxy, so the proxy holds the tokens of its own host ID. After the first sign-in the dialog «Your ChatGPT plan is connected» appears once. **See models** lists the models OpenAI offers the account (`GET https://api.openai.com/v1/models`, the entries with `visibility: "list"`), **Rediscover** asks OpenAI again, **Apply** serves the ticked ones as `siwc/<slug>`. **Manage usage** opens [ChatGPT Settings → Usage](https://chatgpt.com/settings/usage), where the account owner sees the use of each app and sets its limits. **Sign out of ChatGPT** revokes the session at OpenAI (`revocation_endpoint` of the [discovery document](https://auth.openai.com/.well-known/openid-configuration)), deletes the tokens and stops serving the models; the registration stays, so the next sign-in is a returning one. Where OpenAI does not confirm the end of the session (no answer, a broken connection, a failure of OpenAI, each tried again after the delays of `SIWC_REVOKE_RETRIES_S`), the tokens go all the same and the page says «signed out on this proxy; OpenAI did not confirm the end of the session, disconnect the app in the ChatGPT settings».

A sign-in that goes wrong stores nothing and shows its reason above the cards, after `openai-siwc:`: a pasted address of no sign-in of the page or older than ten minutes, an address without a code, the use of the plan declined at OpenAI, a registration that returned no client ID, a returning sign-in that returned another client ID, a code OpenAI refuses, an ID token whose signature matches no key OpenAI publishes, issued by another issuer, for another client, expired or with another nonce, and another ChatGPT account than the registered one. A sign-in without the permission `chatgpt.tokens.use.direct` keeps the registration without tokens and asks to sign in again and allow it.

### The Card

Not connected, the card shows the chip «not connected», the sentence «Complete eligible AI requests of this proxy with usage included in your ChatGPT plan or credits balance, through OpenAI's own sign-in for open-source apps.» and two steps: 1. the button **Continue with ChatGPT**, which opens OpenAI's sign-in in a new window; 2. the field with the placeholder `http://127.0.0.1:1455/auth/callback?code=…` and the button **Finish**. Once per proxy, after the first connection, the dialog «Your ChatGPT plan is connected» says to choose **See models**, select the models to make available on this proxy and choose **Apply**, and that the plan usage is managed in the ChatGPT settings; **Got it** closes it for good. Connected, the card shows the chip «connected», the e-mail address of the account, the validity of the access token («expires in 42 min»), the number of applied models («1 in Router»), «renews automatically», **See models**, the link **Manage usage** to `https://chatgpt.com/settings/usage` in a new window, and the closed section «Sign out of ChatGPT» with its button, which asks «Sign out of ChatGPT? Coming back needs a new sign-in.». **See models** lists the models in the order OpenAI sends them, one row each with a checkbox, the name the clients use (`siwc/<slug>`) and the display name of OpenAI; the rows of the applied models are ticked, all rows when none is applied yet; **Apply** opens the dialog «Models applied» with the added and removed names, and the applied models survive a restart.

### Requests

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

### Renewal and End of a Sign-in

OpenAI documents access tokens valid for one hour and refresh tokens valid for 30 days, each renewal returning a replacement refresh token with a fresh 30 days ([Token reference](https://developers.openai.com/siwc/token-sharing-open-source/token-reference)). The proxy renews an access token five minutes before it expires (`SIWC_RENEW_BEFORE_S`), checked every minute also without traffic (`SIWC_RENEW_INTERVAL_S`), and a request renews a token that expires within a minute (`SIWC_REQUEST_RENEW_BEFORE_S`); a request whose token OpenAI refuses renews once and repeats. Every renewal runs under the lock file of litellm-mysubs beside `siwc.json`, so two workers never spend the same rotating refresh token, as OpenAI asks («serialize refreshes for the same session», [Accounts and sessions](https://developers.openai.com/siwc/token-sharing-open-source/profiles-and-sessions)); a renewal ends within `SIWC_HTTP_TIMEOUT_S`, and a step that waits for the lock longer than three times that answers «another worker of the proxy has held … for more than … s; try again». After a week without power the first renewal at the start uses a refresh token that is a week old, inside its 30 days.

A network failure, a silent or a failing OpenAI (5xx) during a renewal keeps the tokens: the request that needed the renewal answers 503 with the reason and «the sign-in is kept and its renewal tried again within 60 s», and the next request or the next check renews again.

A new sign-in is needed when OpenAI refuses the refresh token with one of the codes of «Refresh errors» (`invalid_grant`, `invalid_refresh_token`, `token_expired`, `refresh_token_expired`, `refresh_token_invalidated`, `refresh_token_reused`) or with 401: after a `siwc.json` restored from an older backup, after a second installation renewed the same tokens, after 30 days without a renewal, and after the user disconnected the app in the ChatGPT settings, which OpenAI does not announce to the app. The proxy then removes the tokens, logs «siwc: OpenAI refused the refresh token (…), credential removed; connect the subscription again», the card shows «not connected», `litellm_mysubs_connected{provider="openai-siwc"}` falls to `0`, the request answers 401 with «OpenAI ended the sign-in (…)», and every later one 401 «No API key for provider: openai-siwc».

A `siwc.json` the proxy cannot use, such as one that others can read, is named with its reason on the card, in `/mysubs/siwc/api/state` (500) and in the answer to a client (500).

### Not Covered

- The per-host attribution and revocation of the plan in the ChatGPT settings: «Host-specific usage attribution and revocation of ChatGPT plan access for transferred sessions are not yet available» ([Self-hosted VMs](https://developers.openai.com/siwc/token-sharing-open-source/self-hosted-vms)); this proxy exchanges the code itself and transfers no session, so it is the host its ID names.
- Several ChatGPT accounts on one proxy: the card holds one registration.
- The sign-in page of OpenAI runs behind a browser check of Cloudflare: a request of a script to `https://auth.openai.com/api/accounts/authorize` answered 403 «Just a moment...», so only a browser signs in, and no test reaches the real page.

## Login Lifetime

This section describes the Codex login of litellm-mysubs; for «Sign in with ChatGPT» see [Renewal and End of a Sign-in](#renewal-and-end-of-a-sign-in).

litellm-mysubs signs in with the public OAuth client of the Codex CLI (`app_EMoamEEZ73f0CkXaXp7hrann`) and stores the access token, the refresh token and the expiry the token endpoint reports (`expires_in`).

### Renewal

A background sweep runs at the start of the proxy and then every 60 seconds and renews an access token five minutes before it expires; a request renews a token within one minute of its expiry, and a request the provider answers with 401 renews once and repeats. Every renewal returns a new refresh token, which replaces the old one; the old one is spent.

### Token Lifetimes

For its own flow «Sign in with ChatGPT», OpenAI documents access tokens valid for one hour (`expires_in: 3600`) and refresh tokens valid for 30 days, each renewal returning a replacement with a fresh 30 days ([Token reference](https://developers.openai.com/siwc/token-sharing-open-source/token-reference)). For the Codex CLI client OpenAI documents no lifetime: the Codex CLI renews once its last renewal is about 8 days old, and the flow «does not guarantee the same session lasts forever» ([Codex, CI/CD auth](https://learn.chatgpt.com/docs/auth/ci-cd-auth)).

### A Week Without Power

At the next start the sweep runs at once, finds the access token expired and renews it with the refresh token. Under the 30 days OpenAI documents for «Sign in with ChatGPT» a week passes; for the Codex CLI client no limit is documented, and its own CLI waits about 8 days between renewals. A network failure during a renewal keeps the credential, and the sweep tries again every minute.

### New Login

A new login is needed when the provider refuses the refresh token for good (`invalid_grant`, `invalid_token`, `unauthorized_client`, revoked, expired, or a bare 401 such as `refresh_token_reused`): litellm-mysubs then removes the credential. That happens after a restored older `credentials.json`, after a second installation renewed the same login, and after the user disconnected the app in the ChatGPT settings, which OpenAI does not announce to the tool ([Errors and recovery](https://developers.openai.com/siwc/token-sharing-open-source/errors-and-recovery)).

### Notice to Clients and Users

The request that meets the refused token answers HTTP 401 with the provider's message («Provided authentication token is expired. Please try signing in again.»), every later request HTTP 401 «No API key for provider: openai-codex», until the subscription is connected again. The subscription page shows the card as not connected, `GET /mysubs/api/state` returns `"connected": false`, litellm-mysubs logs the warning «credential removed — connect the subscription again», `litellm_mysubs_connected{provider="openai-codex"}` falls to `0`, and `litellm_mysubs_failed_requests_total` counts the failures with `exception_status="401"` (see [Metrics](#metrics)). The image itself notifies nobody; a user learns it from the error message of the client or from an alert on these metrics.

## Configuration

Every setting is an environment variable with a default; `.env.sample` names those of `docker-compose.yml`.

| Variable | Default | Description |
| --- | --- | --- |
| `LITELLM_MASTER_KEY` | none | Master key of LiteLLM; the subscription page and `/metrics` accept it as administrator key |
| `MYSUBS_PROVIDERS` | `openai-codex,openai-siwc` | Comma separated subscription providers that may be connected: `openai-codex` (ChatGPT through the Codex login of litellm-mysubs), `openai-siwc` (ChatGPT through «Sign in with ChatGPT»), `anthropic`, `google-antigravity`. Empty: none. An unknown name stops the start with a message naming the variable |
| `MYSUBS_PATH` | `/mysubs` | Mount path of the subscription page, one or more segments of letters, digits, `.`, `_`, `~`, `-`, without a trailing `/`; another value stops the start with a message naming the variable |
| `SERVER_ROOT_PATH` | none | Path prefix of LiteLLM under which a reverse proxy forwards the browser, such as `/litellm` (see [Behind a Reverse Proxy](#behind-a-reverse-proxy)); the same form as `MYSUBS_PATH`, another value stops the start with a message naming the variable |
| `DATABASE_URL` | none | Database of LiteLLM (PostgreSQL); the sign-in at `/ui` needs it |
| `UI_USERNAME` | `admin` | User of the sign-in at `/ui` |
| `UI_PASSWORD` | the master key | Password of the sign-in at `/ui`; once it is set, the master key is no password there |
| `LITELLM_MASTER_KEY_FILE`, `DATABASE_URL_FILE`, `UI_PASSWORD_FILE`, `GENERIC_CLIENT_SECRET_FILE` | none | A file whose content becomes the variable without `_FILE` (see [Keys from Files](#keys-from-files)) |
| `SIWC_RENEW_INTERVAL_S` | `60` | Seconds between two checks of the «Sign in with ChatGPT» renewal |
| `SIWC_RENEW_BEFORE_S` | `300` | The check renews an access token that expires within these seconds |
| `SIWC_REQUEST_RENEW_BEFORE_S` | `60` | A request renews an access token that expires within these seconds |
| `SIWC_HTTP_TIMEOUT_S` | `30` | Seconds a call to the sign-in, token, revocation and model endpoints of OpenAI may take, and to connect to the Responses route; a step waits three times as long for `siwc.json` |
| `SIWC_RESPONSE_TIMEOUT_S` | `600` | Seconds the Responses route may stay silent between two parts of an answer, as long as a reasoning model thinks |
| `SIWC_REVOKE_RETRIES_S` | `0,1,3` | Comma separated delays in seconds before each attempt to revoke the session at **Sign out**; a failure of OpenAI or of the connection tries the next one |
| `LITELLM_BIND_ADDRESS` | `127.0.0.1` | Host address the port is published on (`docker-compose.yml`) |
| `LITELLM_PORT` | `4000` | Published host port (`docker-compose.yml`) |

A `SIWC_*` value that is not a number of seconds greater than 0 (for `SIWC_REVOKE_RETRIES_S` a list of 0 or more) stops the start with a message naming the variable. Every other variable of LiteLLM applies as documented there.

### Keys from Files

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

### Own Configuration

Without arguments the image starts with `/etc/litellm/config.yaml`, which loads the plugin and nothing else. A deployment that passes its own `config.yaml` loads the plugin through the allowlist with this line, and adds `prometheus` for the metrics:

```yaml
litellm_settings:
  callbacks: ["mysubs_allowlist.proxy_handler_instance", "prometheus"]
```

`mysubs_allowlist.proxy_handler_instance` is the instance of litellm-mysubs itself, with the allowlist applied. A configuration that names `litellm_mysubs` anywhere outside a comment would load the plugin past the allowlist, so the image refuses to start with it and names the line to write instead.

With `general_settings.store_model_in_db: true`, LiteLLM removes the subscription models from its Router within 30 seconds; litellm-mysubs documents this conflict in its README («Known incompatibility»).

### Behind a Reverse Proxy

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

### Sign-in at the UI

The page `/mysubs` accepts the session of the LiteLLM UI when its user has the role `proxy_admin`, and the box of the master key. The UI signs in with OpenID Connect through LiteLLM's generic SSO: `GENERIC_CLIENT_ID`, `GENERIC_CLIENT_SECRET` (or `GENERIC_CLIENT_SECRET_FILE`), `GENERIC_AUTHORIZATION_ENDPOINT`, `GENERIC_TOKEN_ENDPOINT`, `GENERIC_USERINFO_ENDPOINT`, `PROXY_BASE_URL`, and `GENERIC_CLIENT_USE_PKCE=true` for the authorization code flow with PKCE. It needs the database and the master key. A user of the identity provider becomes `proxy_admin` when `PROXY_ADMIN_ID` equals his user ID (the claim `GENERIC_USER_ID_ATTRIBUTE`, default `preferred_username`), when the claim `GENERIC_USER_ROLE_ATTRIBUTE` (default `role`) carries `proxy_admin`, or through `GENERIC_ROLE_MAPPINGS_ROLES`; every other user gets a role the page refuses. Without the enterprise licence of LiteLLM (`LITELLM_LICENSE`) the SSO admits at most five users, counted over every user of LiteLLM's user table, the `admin` of the password sign-in included; a sixth new user is refused with 403 «SSO for more than 5 users requires a LiteLLM Enterprise license. Existing users can still sign in.» Where more users have to pass the identity provider, a forward authentication in front of the route of the UI (an Authentik outpost) is the fallback; the sign-in of LiteLLM stays behind it, and the clients do not pass through it. [Internals](#oidc-of-the-ui) names the places of these rules in LiteLLM.

### Volume

litellm-mysubs keeps `credentials.json` (the access and refresh tokens) and `models.json` (the applied models) in `/home/nonroot/.litellm/mysubs`, the volume `mysubs` of `docker-compose.yml`; «Sign in with ChatGPT» keeps `siwc.json` there, with the host ID of the proxy, its registration (issued client ID, account, ID token, access and refresh token, granted scopes, expiry) and its applied models. Every file is written with mode `0600`, and the proxy refuses to read a `credentials.json` or a `siwc.json` that others can read. The refresh token rotates on every renewal, so a `credentials.json` restored from an older backup holds a token the provider has already spent, and the subscription has to be connected again.

### Metrics

With the `prometheus` callback, `/metrics` (with the master key, as LiteLLM requires by default) carries two metrics of the image for the subscriptions. LiteLLM mounts its metrics at `/metrics/` and answers `/metrics` with a redirect there (307); a Prometheus scrape follows it, `metrics_path: /metrics/` saves the round trip.

| Metric | Type | Labels | Value |
| --- | --- | --- | --- |
| `litellm_mysubs_connected` | gauge | `provider` | `1` while a credential of the provider is stored, the `connected` of `/mysubs/api/state`; `0` once it is missing or litellm-mysubs removed it after a refused renewal |
| `litellm_mysubs_failed_requests_total` | counter | `provider`, `requested_model`, `exception_status` | failed requests to a subscription model |

- `provider` is a provider of `MYSUBS_PROVIDERS`, the name `/mysubs/api/state` and `/mysubs/siwc/api/state` use: `openai-codex` and `openai-siwc` by default. The gauge has one series per allowed provider.
- `requested_model` is the public name of the model, as the client requests it: `mysubs/codex/gpt-5.5`, `siwc/gpt-5.5`.
- `exception_status` is the HTTP status the client receives: `401` for a refused or missing login, `429` for an exhausted plan, `5xx` for a failure of the provider.

A ChatGPT login that died shows as:

```text
litellm_mysubs_connected{provider="openai-codex"} 0.0
litellm_mysubs_failed_requests_total{provider="openai-codex",requested_model="mysubs/codex/gpt-5.5",exception_status="401"} 2.0
```

A request counts when its model is a subscription model of an allowed provider, the request passed the authentication of the proxy, and the error is none of the proxy's own refusals (rate limit, budget, guardrail); a request with a wrong key of the proxy is therefore not counted. The names follow the Prometheus conventions: the prefix `litellm_mysubs_` names the plugin beside LiteLLM's own `litellm_` metrics, the counter ends in `_total`, the gauge is `0` or `1` like `up`, and `requested_model` and `exception_status` mean what they mean in LiteLLM's metrics. `provider` carries the provider of the subscription where LiteLLM's `api_provider` would carry `openai` for every OpenAI model.

LiteLLM's own `litellm_deployment_failure_responses_total` stays empty for subscription models, and its `litellm_proxy_failed_requests_metric_total` counts the request with the same labels as a request the proxy refused for a wrong key ([Internals](#subscription-metrics) gives the reason); `npm run test:e2e` prints the series of both metrics of LiteLLM next to the two of the image.

Limitation: with `PROMETHEUS_MULTIPROC_DIR`, LiteLLM renders `/metrics` from the files of its worker processes in a registry of its own, which carries the counter and not the gauge.

## Security Trade-offs

- **Subscription tokens in the proxy.** Whoever holds the master key or an administrator session can connect, disconnect and use the subscription, and `credentials.json` and `siwc.json` on the volume hold refresh tokens that work without a password. The port is published on `127.0.0.1` by default; set `LITELLM_BIND_ADDRESS` only behind a TLS reverse proxy. `docker-compose.yml` runs the service without any capability (`cap_drop: [ALL]`), with `no-new-privileges` and with a read-only root file system; only the volume `mysubs` and memory file systems on `/tmp`, `/var/lib/litellm` and `/home/nonroot/.cache` are writable, so a deployment of its own needs the same writable places.
- **The master key in the browser tab.** On a proxy without a database the page takes the master key in its box and keeps it in the `sessionStorage` of that tab, which every script of the page's origin can read, until the tab is closed. Where a database and the sign-in at `/ui` are available, the session cookie of the UI replaces it.
- **The session cookie of the UI.** LiteLLM sets the cookie `token` with `SameSite=Lax`, without `HttpOnly` (the dashboard reads it with `document.cookie`) and with `Secure` when the request came over HTTPS (`set_session_token_cookie` in `litellm/proxy/management_endpoints/ui_sso.py`). litellm-mysubs accepts it when it decodes as an HS256 JWT signed with the master key (`jwt.decode(…, algorithms=["HS256"])` in `ui/auth.py`, so an unsigned token or one signed with another key is no session) and its claim `user_role` is `proxy_admin`; a session of another role answers 403, every other cookie is no credential and answers 401. A script of the page's own origin can read the cookie, and a request from a site of the same registrable domain carries it despite `SameSite=Lax`. The image therefore refuses with 403 «cross-site request refused» a state-changing request (not GET, HEAD or OPTIONS) that only the cookie authenticates and whose `Origin` is not the host of the request or whose `Sec-Fetch-Site` is not `same-origin`. A request with the key in the `Authorization` header and a client that sends neither header, such as curl, pass. Residual risk: a request that carries the cookie but neither `Origin` nor `Sec-Fetch-Site` passes, because it cannot be told from a script; a browser that is old enough to send neither on a cross-site POST, and a site of the same registrable domain, are not stopped by this check beyond `SameSite=Lax`. Behind a reverse proxy that replaces the `Host` header, the proxy has to send `X-Forwarded-Host` with the host of the browser, and with exactly one host: a chain of proxies that produces a comma-separated `X-Forwarded-Host` such as `a.example, b.example` matches no `Origin` and answers 403.
- **Keys in the environment.** `LITELLM_MASTER_KEY`, `DATABASE_URL`, `UI_PASSWORD` and `GENERIC_CLIENT_SECRET` set directly are readable by `docker inspect`; their `_FILE` variants keep them in a Docker secret (see [Keys from Files](#keys-from-files)).
- **`MYSUBS_DISABLE_AUTH=1`** switches off the administrator check of the subscription page (litellm-mysubs, `ui/auth.py`). The image never sets it, and with it set the start prints a warning to stderr. The consequence: the page and all its routes, those of «Sign in with ChatGPT» included, are open to every client that reaches the port, so each of them can connect, use and disconnect the subscription, and the cross-site check of the previous bullet is off. Set it only where no network but the administrator's reaches the proxy.
- **`MYSUBS_PROVIDERS`** with `anthropic` or `google-antigravity` connects subscriptions whose providers forbid their login in third-party tools (see [Why](#why)).

## Development

```bash
npm run build
npm test
```

`npm test` runs the groups `docs`, `compose`, `audit`, `image` and `e2e` one after the other, each one also after a red one (`tests/run-all.sh --list`, `--from`, `--to` for a range); `image` and `e2e` build the image first. The end-to-end groups start their stack once, under a compose project named after the checkout; `npm run test:e2e -- --only <group>`, `--keep`, `--reuse`, `--sync`, `--sync-from` and `--resume` run a part of them on a running stack, as [TESTS.md](TESTS.md) describes. They check the feature and test registers, the compose wiring, the Python requirements and every package of the built image with pip-audit in a throwaway container (`npm run test:audit`), the built image (official base layers, LiteLLM 1.83 or newer, the pinned litellm-mysubs, the unprivileged user, the refused settings and secret files, the mount path, several workers) and run the end-to-end stack of `tests/e2e`: the image behind Traefik and directly, against a simulated OpenAI that answers with recorded real responses and with every documented failure, under the real host names on a network without a route out. All tests are listed in [TESTS.md](TESTS.md).

`npm run test:audit` lists every package the built image carries from its metadata and audits that list, the browser requirements and `requirements.txt` with pip-audit in a throwaway container; a reported vulnerability fails it. The audit covers the packages of the official base image, so it turns red on a vulnerability of a package of the base image, and stays red until the base moves to a release that fixes it; the image builds on `main-latest`, so a new build takes the newest base. Limits: the list holds exact versions without hashes, so pip-audit warns about the missing hashes, and a package of the base image that PyPI does not publish, such as `litellm-admin-mcp`, is named by pip-audit as not audited.

litellm-mysubs is pinned in [requirements.txt](requirements.txt), version 0.1.19 with the SHA-256 hashes PyPI publishes for its wheel and source archive; a new version is a change of that file. The base image stays `ghcr.io/berriai/litellm:main-latest`, so every build takes the current LiteLLM.

GitHub Actions ([.github/workflows/docker.yml](.github/workflows/docker.yml)) builds the image for amd64 and arm64 on every push to `master` and in its hourly check, runs `npm test`, and publishes it on Docker Hub with the reusable workflow of [mwaeckerlin/scratch](https://github.com/mwaeckerlin/scratch), as `latest`, `YYYYMMDD`, `<version>` and `<version>-YYYYMMDD`, the version taken from `package.json`.

## Internals

### Allowlist

litellm-mysubs knows its providers from one tuple, `PROVIDER_IDS` in `credentials/store.py`, and offers no setting to limit it. `files/mysubs_allowlist.py` loads the plugin and then, before LiteLLM serves a request, wraps the places that handle a provider: the provider check of every page route (`ui/app.py`, `_provider_or_404`, which then answers 403 naming `MYSUBS_PROVIDERS`), the OAuth flow (`oauth.begin`, `complete`, `refresh`), the credential stores (`get` and `set`), the cards of the page (`MySubsService.cards`) and the stored model selection (`SelectionStore.all`). It validates `MYSUBS_PATH`, `MYSUBS_PROVIDERS` and the `SIWC_*` settings before the plugin is loaded, loads the plugin with `MYSUBS_DISABLE` set, and mounts the page only after every wrap is in place, so a wrap that fails on a renamed internal leaves the plugin switched off. The installed package itself stays unchanged. The entrypoint `files/entrypoint.sh` refuses a configuration whose lines outside comments name `litellm_mysubs` as a word.

The page of litellm-mysubs takes the administrator session from the cookie `token`, an HS256 JWT signed with the master key, and requires its claim `user_role` to be `proxy_admin` (`ui/auth.py`, `session_user`, `require_admin`), else an administrator key in the `Authorization` header. The sign-in at `/ui` without a database fails because LiteLLM records the administrator as a user first (`litellm/proxy/auth/login_utils.py`, `user_update`, which raises «Not connected to DB!» as 400). The box of the refused page keeps the pasted key in `sessionStorage` and sends it as `Authorization` header with every step (litellm-mysubs, `ui/app.py`, `_DENIED` and the script of `_SHELL`).

### OIDC of the UI

Measured in the source of LiteLLM v1.109.0-dev.2 of the official image: the routes `/sso/key/generate` and `/sso/callback` of `litellm/proxy/management_endpoints/ui_sso.py` carry no licence check; the limit of five users is `free_sso_user_creation` (`litellm/repositories/user_repository.py`, `_count_billable_users(...) >= 5`, applied with `enabled=premium_user is not True` in `ui_sso.py`), and its refusal is raised in `litellm/proxy/utils.py`. `/sso/key/generate` answers a form naming `DATABASE_URL` or `LITELLM_MASTER_KEY` when one is missing (`show_missing_vars_in_env`). The callback writes the session into the cookie `token` with `encode_ui_session_jwt` (`litellm/proxy/auth/login_utils.py`), the cookie the page of litellm-mysubs reads. LiteLLM reads `GENERIC_CLIENT_SECRET` only with `os.getenv`, so the image adds `GENERIC_CLIENT_SECRET_FILE`.

### Subscription Metrics

`files/mysubs_allowlist.py` registers both metrics in the default registry of prometheus_client, which LiteLLM renders at `/metrics/` (`litellm/integrations/prometheus.py`, `app.mount("/metrics", …)`). The gauge reads the credential store of litellm-mysubs at every scrape, as the cards of the page do (`ui/service.py`, `MySubsService.cards`). The counter wraps `async_post_call_failure_hook` of the plugin's instance, which the proxy awaits for every failed request before it answers (`litellm/proxy/utils.py`). A request passed the authentication when it carries `proxy_server_request`, which LiteLLM adds only after it (`litellm/proxy/litellm_pre_call_utils.py`, `litellm/proxy/auth/auth_exception_handler.py`); the proxy's own refusals are the classes LiteLLM lists in `_PROXY_ONLY_LLM_API_ERRORS` (`litellm/proxy/utils.py`); a subscription model is a model the Router carries with the mark of litellm-mysubs (`plugin.py`, `provider_of_deployment`).

LiteLLM counts `litellm_deployment_failure_responses_total` from the failure handler of a request's logging object (`set_llm_deployment_failure_metrics`, called from `async_log_failure_event`, `litellm/integrations/prometheus.py`) and drops a 401 as an invalid key of the caller (`_should_skip_metrics_for_invalid_key`, `_is_invalid_api_key_request`), unless the error came from a call LiteLLM made to the deployment, which it recognises by the time stamp `api_call_start_time` (`_is_deployment_failure`). litellm-mysubs replaces `Router.acompletion` and answers the request itself (`plugin.py`, `_wrapped_router_acompletion`), so LiteLLM never calls a provider client and never sets `api_call_start_time` (`Logging.pre_call`, `litellm/litellm_core_utils/litellm_logging.py`), and the proxy calls the failure handler only for refusals of its own (`ProxyLogging.post_call_failure_hook`, `litellm/proxy/utils.py`). LiteLLM's `litellm_proxy_failed_requests_metric_total` counts the request (`async_post_call_failure_hook`, `prometheus.py`). With `PROMETHEUS_MULTIPROC_DIR` LiteLLM renders `/metrics` from a registry of its own (`prometheus.py`).

### Path Prefix

`SERVER_ROOT_PATH` sets the root path of LiteLLM's FastAPI application (`litellm/proxy/proxy_server.py`), and Starlette strips it in `get_route_path` (`starlette/_utils.py`) only from a path that starts with it. litellm-mysubs writes every address of its page from `MYSUBS_PATH` alone: the forms (`action="{base}/connect/{provider}"` and the others, `ui/app.py`, `_CONNECT`, `_DISCOVER`, `_APPLY`, `_DISCONNECT`), the redirects after each step (`_to_card`, `_back`) and the logos (`PROVIDER_LOGO`, `/ui/assets/logos/…`), and it mounts the page at that same path (`mount`). Under `SERVER_ROOT_PATH=/litellm` these addresses would leave the prefix: the reverse proxy does not route them, and the cookie `token`, which the UI sets for the path of the prefix, does not reach them. `files/mysubs_allowlist.py` therefore hands litellm-mysubs `SERVER_ROOT_PATH` plus `MYSUBS_PATH` as the address of the page while it loads the plugin, mounts the page at `MYSUBS_PATH` inside the proxy, where LiteLLM routes it after removing the prefix, puts the prefix in front of the logos, and then gives `MYSUBS_PATH` back its own value, so a process that inherits the environment adds the prefix once. The pairing helper posts to `DEPOSIT_PATH` of `login_cli.py`.

### Sign-in Module

litellm-mysubs knows its providers from one closed tuple (`PROVIDER_IDS` in `credentials/store.py`, a client record per provider in `credentials/oauth.py`, a protocol module per provider in `wire/`), so «Sign in with ChatGPT» is a module of the image beside it, `files/siwc.py`, which `files/mysubs_allowlist.py` installs before the page is mounted:

- **Page:** it wraps `build_app` of litellm-mysubs (`ui/app.py`) and adds its steps under `<MYSUBS_PATH>/siwc/` to the same sub-application, behind the same administrator dependency and error pages, so the box of the master key, the session of the UI and the path prefix work for it as for the other cards. It wraps `_page` to put its card after the cards of litellm-mysubs, in the markup and the stylesheet of that page, and `_shell` to give the script of the page the loopback address of its card. A provider `MYSUBS_PROVIDERS` leaves out gets no card, and every step answers 403. The error of a step goes into the address of the page URL-encoded; `_back` of litellm-mysubs puts it there HTML-escaped and unencoded, which cuts a message at an apostrophe or `&`.
- **Sign-in:** a host ID `urn:uuid:<UUIDv4>`, created once in `siwc.json` at the first «Continue with ChatGPT»; per attempt a fresh `state`, `nonce` and PKCE verifier, kept in `siwc.json` for ten minutes, so the paste may reach another worker; the authorize request of «Registration and sign-in» with `client_id=dynamic_agent_client` and `agent_name_hint=LiteLLM` for the first registration, the issued client ID with `id_token_hint` and `login_hint` for a returning one; the code exchange with the issued client ID, the verifier, the redirect address and the resource; the ID token verified against the JWKS of the discovery document (RS256, issuer `https://auth.openai.com`, audience the client ID, expiry, nonce); the granted scopes checked for `chatgpt.tokens.use.direct`.
- **Storage:** `siwc.json`, mode `0600`, replaced atomically; every change reads, decides and writes under `async_file_lock` of litellm-mysubs (`credentials/lock.py`) on `siwc.json.lock`, so a renewal and a step of the page of two workers never write over each other. Every call to OpenAI ends within `SIWC_HTTP_TIMEOUT_S` (`asyncio.wait_for` around the whole call), so the lock is never held longer, and a waiting step gives up after three times that.
- **Models:** LiteLLM's custom provider `siwc` (`litellm.custom_provider_map`, a `CustomLLM`) serves the deployments `siwc/<slug>`, which carry `api_base: https://api.openai.com/v1`: litellm-mysubs answers by its own heuristics every unmarked deployment without an address of its own (`plugin.py`, `is_operator_deployment`). A model name without a deployment, such as `siwc/gpt-5.5` after «Sign out», reaches litellm-mysubs too (LiteLLM routes a name of a known provider to the Router), and its name heuristics (`wire/codex.py`, `is_codex_model`, any name with «gpt-»; `routes.py` and `plugin.py`, `is_gemini_model`; `wire/anthropic.py`, `is_anthropic_model`) would give it to another subscription; the module wraps the four so they never claim a `siwc/` name, and its handler refuses a slug that is not applied. The deployments carry `model_info.managed_by: siwc`; applying replaces those and keeps every other entry of the Router, and the start of litellm-mysubs (`MySubsService.reapply`, `start_refresher`, `stop_refresher`) reapplies them and runs the renewal.
- **Metrics:** the gauge of [Metrics](#metrics) reads the registration of `siwc.json`, and the counter recognises a deployment of the module by its mark.

### Workarounds

| Marker | Place | Removal |
| --- | --- | --- |
| `WORKAROUND:` litellm-mysubs 0.1.19, `ui/app.py`, `_SHELL`: the four top-level `const` of the page script stop it when the key box writes a step's answer over the page, so the image declares them with `var`; since 2026-11-30 | `files/siwc.py`, `install` | when a pinned version declares them otherwise, the start stops with `WorkaroundError`, and the block goes |
