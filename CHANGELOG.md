- 2026-12-03 **1.0.9**
    - The image installs the latest litellm-mysubs and the latest semver, 3.1.3 or newer, in place of the exact versions with hashes; the image test checks that semver is at least 3.1.3.

- 2026-12-03 **1.0.8**
    - README: the security workaround for semver stands in a register with its advisory, the condition of its removal and its review date.

- 2026-12-03 **1.0.7**
    - The first published image with the changes of 1.0.6: the build of 1.0.6 stopped at its dependency audit and published no image.
    - Fix: the image carries semver 3.1.3 in place of the 3.1.0 of the LiteLLM base image, whose version bump a long version string could hold up (CVE-2026-140095); LiteLLM does not call that function.

- 2026-12-03 **1.0.6**
    - The "Use your ChatGPT plan" card explains how to sign in through the new window, paste the full callback address and manage ChatGPT plan usage.
    - `npm test` runs seven groups, including runner and ownership contracts, and reports failed groups after continuing through the selected range.
    - Image checks and audits build a checkout-private reference and keep its lock through cleanup. E2E uses a private product image and checks container, volume and network ownership before changing its stack.
    - Failed Docker observations and removal failures fail their checks. Synchronization requires successful checksum, copy and restart operations; browser capture rejects failed removal of earlier pictures, failed creation of its host output directory or failed copying.
    - A further INT or TERM cannot end cleanup early or release its lock. Four controlled second-TERM cases cover the image wrapper, audit, image contract and E2E runner.

- 2026-12-01 **1.0.5**
    - A push never cancels a run that a person started by hand

- 2026-12-01 **1.0.4**
    - A push cancels the running pipeline of an earlier commit of the same branch

- 2026-12-01 **1.0.3**
    - The dialog after the first «Sign in with ChatGPT» says what to do next: choose «See models», select the models to make available on this proxy, and choose «Apply»

- 2026-12-01 **1.0.2**
    - The LiteLLM UI renders again with the current official image: litellm-mysubs wrote its menu entry with names that only an earlier build of the UI declares, so every page of the UI, the sign-in included, answered «This page couldn’t load»; the entry now takes the icon of the menu item it stands in
    - After «Sign out» the models of the plan answer 400 «Invalid model name», as a name never applied does, where the current LiteLLM answered 429 «No deployments available»

- 2026-12-01 **1.0.1**
    - The image and the test stack build on the current official LiteLLM image, which now ends with an unprivileged user: the build steps that create directories and install the plugin run as root, and the image still starts as `nonroot`

- 2026-11-30 **1.0.0**
    - LiteLLM from the official image with the plugin litellm-mysubs 0.1.19: a proxy administrator opens the page `/mysubs` with the master key, or after the sign-in to the LiteLLM UI on a proxy with a database, connects a ChatGPT subscription there, and its models are served like any other model
    - Behind a reverse proxy under a path prefix such as `/litellm` (`SERVER_ROOT_PATH`), the UI and the subscription page work under the prefix, while the clients keep calling `/v1` without it
    - Only the subscription providers of `MYSUBS_PROVIDERS` can be connected, by default ChatGPT alone; Claude and Google Antigravity subscriptions are refused, because their providers forbid the login in third-party tools
    - The credentials and the applied models persist on the volume `mysubs`, readable by the proxy's user alone
    - A subscription whose login died answers 401 with the provider's message; the Prometheus metrics `litellm_mysubs_connected` (per provider, 1 or 0) and `litellm_mysubs_failed_requests_total` (per provider, model and HTTP status) show it for an alert, and a wrong key of the proxy is not counted as a failure of the subscription
    - «Sign in with ChatGPT», OpenAI's own sign-in for open-source apps, beside the Codex login: the card «Use your ChatGPT plan» connects a ChatGPT plan with «Continue with ChatGPT», its models are served as `siwc/<model>` with streaming, tools and images, its tokens renew by themselves, a usage limit answers 429 with the link to the usage settings, and «Sign out» ends the session at OpenAI
    - A sign-in that goes wrong names its reason and stores nothing; an OpenAI that fails or stays silent keeps the sign-in and answers 503 with the reason; after «Sign out» the plan's model names are refused, also while the Codex login is connected
    - The image starts on the current official LiteLLM image again: its entrypoint moved to `/app/docker-entrypoint.sh`, and the start looks there before the place of the earlier releases
    - Every route of the subscription page answers 401 without a credential, with a wrong key and with a forged session cookie, and 403 for a session of another role than `proxy_admin`; a state-changing request that only the session cookie authenticates and that does not come from the page itself answers 403 «cross-site request refused»
    - A credential of a provider outside `MYSUBS_PROVIDERS` is handed out and stored by no credential store of litellm-mysubs, a deposit for such a provider answers 403 naming `MYSUBS_PROVIDERS`, and a credential store class the allowlist does not limit stops the start
    - With `MYSUBS_DISABLE_AUTH=1` the start warns that the page and all its routes are open to every client that reaches the port; the README names the consequence and the residual risk of the cross-site check
    - The stack runs the service without any capability and with a read-only root file system
    - `siwc.json` is written to disk before it replaces the old file, and an empty one is an error naming the file
    - `npm run test:audit` audits the Python requirements of the image and of the browser tests and every package of the built image with pip-audit in a throwaway container; the e2e stack builds its images under local names of the checkout and removes the ones it built
    - The master key, the database address and the passwords can come from Docker secrets (`<name>_FILE`), and `npm start` hands them over that way
