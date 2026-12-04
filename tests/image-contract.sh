#!/usr/bin/env bash
# Image contract: the built image runs the LiteLLM release it ships, with
# litellm-mysubs and the provider allowlist.
#
#   - the image builds on the layers of the official LiteLLM image the build
#     pulled, and that LiteLLM is 1.83 or newer
#   - litellm-mysubs is installed, and semver is at least the lower bound of
#     requirements.txt
#   - the image runs as nonroot, the credentials directory belongs to it
#     alone, and MYSUBS_PATH and MYSUBS_PROVIDERS carry their defaults
#   - a configuration that names litellm_mysubs directly, an unknown provider
#     in MYSUBS_PROVIDERS, an invalid MYSUBS_PATH, SERVER_ROOT_PATH or SIWC_*
#     setting, and a secret file that is missing, empty or set beside its
#     variable each stop the start with a message that names what to change
#   - the master key from LITELLM_MASTER_KEY_FILE opens the page and stays out
#     of the environment of the container and of its log
#   - MYSUBS_PATH moves the page, and several workers keep the path prefix
#
# The containers run without network. The image comes from tests/with-image.sh:
# `npm run test:image`.
# Usage: tests/image-contract.sh <image>

set -uo pipefail
cd "$(dirname "$0")/.."
source tests/stack.sh

IMAGE="${1:?usage: tests/image-contract.sh <image>, run through npm run test:image}"
# the base the build pulls; `pull: true` in docker-compose.yml keeps it current
BASE_IMAGE="ghcr.io/berriai/litellm:main-latest"
MINIMUM_LITELLM="1.83.0"
DATA_PATH="/home/nonroot/.litellm/mysubs"
KEY="image-test-master-key"
# the containers of the contract, each the 64-digit id that the command which
# created it printed: a container of another owner is never addressed, and a
# failed create removes nothing
DIRECT=""
MOVED=""
WORKERS=""
AUTH=""
DISABLED=""
HARDENED=""
AUTH_OFF=""
CONFIG_DIR="$(mktemp -d)"
PASS=0
FAIL=0
declare -a FAILED_NAMES
declare -a CONTAINERS=()
# the labels of every container: the run of the machine queue, the owner, and
# the run of tests/with-image.sh, whose cleanup finds them also after an interruption
LABELS=(--label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}" --label "litellm.e2e-owner=${E2E_OWNER}"
    --label "litellm.check-run=${E2E_CHECK_RUN:-}")

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

# the EXIT trap: removes every container of the contract by its id; a removal
# that fails turns a green contract red, a red one keeps its status
cleanup() {
    local status=$? id output
    # an INT or TERM does not end the removal of the containers
    trap - EXIT
    trap '' INT TERM
    for id in "${CONTAINERS[@]}"; do
        if ! output=$(docker rm -fv "${id}" 2>&1); then
            echo "  FAIL  container_removed: the container ${id} could not be removed: ${output}"
            [[ ${status} -ne 0 ]] || status=1
        fi
    done
    rm -rf "${CONFIG_DIR}"
    exit "${status}"
}
trap cleanup EXIT

# new_container <variable> <docker create or docker run -d arguments…> — runs the
# command, and sets the variable to the id on the last line of its output and
# records it for the removal; any other output is no id, and nothing is recorded
new_container() {
    local variable="$1" output last
    shift
    printf -v "${variable}" '%s' ""
    output=$(docker "$@") || return 1
    last="${output##*$'\n'}"
    if [[ ! "${last}" =~ ^[0-9a-f]{64}$ ]]; then
        echo "docker $1 printed no container id: ${output}" >&2
        return 1
    fi
    CONTAINERS+=("${last}")
    printf -v "${variable}" '%s' "${last}"
}

# created: <variable> <file content or -> <docker create options…> — a container
# of the image, not started, with the content as /tmp/secret, readable by
# nonroot; the variable holds its id
created() {
    local variable="$1" content="$2" id
    shift 2
    new_container "${variable}" create "${LABELS[@]}" --network none "$@" "${IMAGE}" || return 1
    id="${!variable}"
    if [[ "${content}" != "-" ]]; then
        printf '%s' "${content}" > "${CONFIG_DIR}/${id}"
        chmod 644 "${CONFIG_DIR}/${id}"
        docker cp "${CONFIG_DIR}/${id}" "${id}:/tmp/secret" >/dev/null || return 1
    fi
}

# ready: <container> — the proxy answers its liveliness probe; the bound covers
# a start of LiteLLM on a loaded machine
ready() {
    local _
    for _ in $(seq 1 150); do
        docker exec "$1" python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness', timeout=5)" 2>/dev/null && return 0
        [[ "$(docker inspect --format '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]] || return 1
        sleep 2
    done
    return 1
}

# secret_refused: <name> <file content or -> <expected text> <docker create
# options…> — the proxy has to stop by itself with the text in its log, and
# without the value of a secret
secret_refused() {
    local name="$1" content="$2" expected="$3" output status secret=""
    shift 3
    created secret "${content}" "$@" || { _fail "${name}" "the container could not be created"; return; }
    output=$(timeout 300 docker start -a "${secret}" 2>&1)
    # the exit code counts only from a lookup that succeeded and printed a number
    if ! status=$(docker inspect --format '{{.State.ExitCode}}' "${secret}"); then
        _fail "${name}" "the exit code of the container ${secret} could not be read"
        return
    fi
    if [[ "${status}" =~ ^[0-9]+$ && "${status}" != "0" && "${output}" == *"${expected}"* && "${output}" != *"image-test-secret-value"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit ${status}: $(tail -n 10 <<< "${output}")"
    fi
}

# in_image: <command…> — runs a command in the image, without network
in_image() {
    docker run --rm "${LABELS[@]}" --network none --entrypoint "$1" "${IMAGE}" "${@:2}" 2>&1
}

# auth_checks: <container> <name> <path prefix> <mount path> — tests/image/auth_checks.py
# in a running proxy; every FAIL line of it fails the test, a PASS line is counted
auth_checks() {
    local container="$1" name="$2" output status failures passed
    docker cp tests/image/auth_checks.py "${container}:/tmp/auth_checks.py" >/dev/null || { _fail "${name}" "the script could not be copied"; return; }
    output=$(docker exec "${container}" python /tmp/auth_checks.py "$3" "$4" "${KEY}" 2>&1)
    status=$?
    failures=$(grep -c '^FAIL ' <<< "${output}")
    passed=$(grep -c '^PASS ' <<< "${output}")
    # a script that stopped on an error has a status and no FAIL line
    if [[ "${status}" == "0" && "${failures}" == "0" && "${passed}" -gt 0 ]]; then
        _pass "${name} (${passed} checks)"
    else
        _fail "${name}" "$(grep -v '^PASS ' <<< "${output}" | tail -n 25)"
    fi
}

# start_refused: <name> <variable> <value> <expected text> — the proxy started
# with this value has to stop by itself, with the text in its log. The bound
# covers a start of LiteLLM on a loaded machine (about 20 seconds on an idle
# one); a proxy that keeps running fails the test.
start_refused() {
    local name="$1" variable="$2" value="$3" expected="$4" status output refused=""
    new_container refused run -d "${LABELS[@]}" --network none -e "LITELLM_MASTER_KEY=${KEY}" -e "${variable}=${value}" "${IMAGE}" \
        || { _fail "${name}_stops_the_start" "the container could not be started"; return; }
    status=$(timeout 300 docker wait "${refused}")
    output=$(docker logs "${refused}" 2>&1)
    if [[ -n "${status}" && "${status}" != "0" && "${output}" == *"${expected}"* ]]; then
        _pass "${name}_stops_the_start"
    else
        _fail "${name}_stops_the_start" "exit '${status}' (empty: still running after 300s); $(tail -n 15 <<< "${output}")"
    fi
}

echo "==> Image contract: ${IMAGE}"

if ! docker image inspect "${IMAGE}" >/dev/null 2>&1; then
    _fail "image_present" "${IMAGE} is not built; run the contract through npm run test:image"
else
    _pass "image_present"

    # the layers of the official image must open the layer list of the image;
    # BuildKit keeps the base it pulled in its own cache, so it is pulled here
    # for the comparison
    docker pull --quiet "${BASE_IMAGE}" >/dev/null
    BASE_LAYERS=$(docker image inspect --format '{{join .RootFS.Layers " "}}' "${BASE_IMAGE}" 2>/dev/null)
    IMAGE_LAYERS=$(docker image inspect --format '{{join .RootFS.Layers " "}}' "${IMAGE}")
    if [[ -n "${BASE_LAYERS}" && "${IMAGE_LAYERS}" == "${BASE_LAYERS}"* ]]; then
        _pass "official_litellm_base"
    else
        _fail "official_litellm_base" "${IMAGE} is not built on the layers of ${BASE_IMAGE}"
    fi

    VERSIONS=$(in_image python -c 'import importlib.metadata as m; print(m.version("litellm"), m.version("litellm-mysubs"), m.version("semver"))')
    read -r LITELLM_VERSION MYSUBS_VERSION SEMVER_VERSION <<< "${VERSIONS}"
    echo "        LiteLLM in the image: ${LITELLM_VERSION}, litellm-mysubs: ${MYSUBS_VERSION}, semver: ${SEMVER_VERSION}"
    if [[ "${LITELLM_VERSION}" =~ ^[0-9]+\.[0-9]+ ]] \
        && [[ "$(printf '%s\n%s\n' "${MINIMUM_LITELLM}" "${LITELLM_VERSION}" | sort -V | head -n 1)" == "${MINIMUM_LITELLM}" ]]; then
        _pass "litellm_version_at_least_1_83"
    else
        _fail "litellm_version_at_least_1_83" "LiteLLM ${VERSIONS} is older than ${MINIMUM_LITELLM}"
    fi

    if [[ "${MYSUBS_VERSION}" =~ ^[0-9]+\.[0-9]+ ]]; then
        _pass "mysubs_installed"
    else
        _fail "mysubs_installed" "litellm-mysubs in the image: '${MYSUBS_VERSION}'"
    fi

    # the lower bound of the security workaround (README, «Security workarounds»)
    MINIMUM_SEMVER=$(grep -oE '^semver>=[0-9][^ ]*' requirements.txt | cut -d= -f2)
    if [[ -n "${MINIMUM_SEMVER}" && "${SEMVER_VERSION}" =~ ^[0-9]+\.[0-9]+ ]] \
        && [[ "$(printf '%s\n%s\n' "${MINIMUM_SEMVER}" "${SEMVER_VERSION}" | sort -V | head -n 1)" == "${MINIMUM_SEMVER}" ]]; then
        _pass "semver_at_least_required"
    else
        _fail "semver_at_least_required" "semver in the image: '${SEMVER_VERSION}', requirements.txt requires '>=${MINIMUM_SEMVER}'"
    fi

    USER_NAME=$(docker image inspect --format '{{.Config.User}}' "${IMAGE}")
    USER_ID=$(in_image python -c 'import os; print(os.getuid())')
    if [[ "${USER_NAME}" == "nonroot" && "${USER_ID}" == "65532" ]]; then
        _pass "runs_as_nonroot"
    else
        _fail "runs_as_nonroot" "user '${USER_NAME}', uid '${USER_ID}'"
    fi

    MODE=$(in_image python -c 'import os, pwd, sys; s = os.stat(sys.argv[1]); print(format(s.st_mode & 0o777, "o"), pwd.getpwuid(s.st_uid).pw_name)' "${DATA_PATH}")
    if [[ "${MODE}" == "700 nonroot" ]]; then
        _pass "mysubs_directory_private"
    else
        _fail "mysubs_directory_private" "${DATA_PATH}: ${MODE}"
    fi

    ENVIRONMENT=$(docker image inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${IMAGE}")
    if grep -qx 'MYSUBS_PATH=/mysubs' <<< "${ENVIRONMENT}" && grep -qx 'MYSUBS_PROVIDERS=openai-codex,openai-siwc' <<< "${ENVIRONMENT}"; then
        _pass "defaults_in_image"
    else
        _fail "defaults_in_image" "$(grep MYSUBS <<< "${ENVIRONMENT}")"
    fi

    # a configuration that loads litellm-mysubs past the allowlist is refused
    # before LiteLLM starts
    printf 'litellm_settings:\n  callbacks: ["litellm_mysubs.proxy_handler_instance"]\n' > "${CONFIG_DIR}/direct.yaml"
    new_container DIRECT create "${LABELS[@]}" --network none "${IMAGE}" --config /tmp/direct.yaml --port 4000 \
        && docker cp "${CONFIG_DIR}/direct.yaml" "${DIRECT}:/tmp/direct.yaml" >/dev/null
    OUTPUT=$(timeout 60 docker start -a "${DIRECT}" 2>&1)
    STATUS=$(docker inspect --format '{{.State.ExitCode}}' "${DIRECT}")
    if [[ "${STATUS}" == "1" && "${OUTPUT}" == *"mysubs_allowlist.proxy_handler_instance"* && "${OUTPUT}" == *MYSUBS_PROVIDERS* ]]; then
        _pass "direct_mysubs_callback_refused"
    else
        _fail "direct_mysubs_callback_refused" "exit ${STATUS}: ${OUTPUT}"
    fi

    # the module named anywhere outside a comment, here with a name the
    # allowlist does not wrap
    printf '# litellm_mysubs stands in this comment only\nlitellm_settings:\n  callbacks: ["litellm_mysubs.plugin.proxy_handler_instance"]\n' > "${CONFIG_DIR}/module.yaml"
    chmod 644 "${CONFIG_DIR}/module.yaml"
    MODULE=""
    new_container MODULE create "${LABELS[@]}" --network none "${IMAGE}" --config /tmp/module.yaml --port 4000 \
        && docker cp "${CONFIG_DIR}/module.yaml" "${MODULE}:/tmp/module.yaml" >/dev/null
    OUTPUT=$(timeout 60 docker start -a "${MODULE}" 2>&1)
    STATUS=$(docker inspect --format '{{.State.ExitCode}}' "${MODULE}")
    if [[ "${STATUS}" == "1" && "${OUTPUT}" == *"names litellm_mysubs in litellm_settings.callbacks"* ]]; then
        _pass "mysubs_module_refused_by_any_name"
    else
        _fail "mysubs_module_refused_by_any_name" "exit ${STATUS}: ${OUTPUT}"
    fi

    start_refused unknown_provider MYSUBS_PROVIDERS "openai-codex,claude-free" "MYSUBS_PROVIDERS='openai-codex,claude-free' names unknown providers: claude-free"
    start_refused invalid_path MYSUBS_PATH "/my subs" "MYSUBS_PATH='/my subs' is not a valid mount path"
    # with a trailing '/' LiteLLM would strip the prefix from no path
    start_refused invalid_root_path SERVER_ROOT_PATH "/litellm/" "SERVER_ROOT_PATH='/litellm/' is not a valid path prefix"
    start_refused invalid_siwc_setting SIWC_HTTP_TIMEOUT_S "soon" "SIWC_HTTP_TIMEOUT_S='soon' is not a number of seconds greater than 0 (default 30)"

    # a secret from a file: missing, empty, or set twice stops the start
    secret_refused secret_file_missing_stops_the_start - \
        "LITELLM_MASTER_KEY_FILE names /run/secrets/litellm_master_key, which cannot be read" \
        -e LITELLM_MASTER_KEY_FILE=/run/secrets/litellm_master_key
    secret_refused secret_file_empty_stops_the_start "" \
        "DATABASE_URL_FILE names /tmp/secret, which is empty" \
        -e "LITELLM_MASTER_KEY=${KEY}" -e DATABASE_URL_FILE=/tmp/secret
    secret_refused secret_set_twice_stops_the_start "image-test-secret-value" \
        "UI_PASSWORD and UI_PASSWORD_FILE are both set; set one of them" \
        -e "LITELLM_MASTER_KEY=${KEY}" -e UI_PASSWORD=image-test-secret-value -e UI_PASSWORD_FILE=/tmp/secret

    # MYSUBS_PATH moves the page; the default path then serves nothing. The
    # same proxy allows ChatGPT through the Codex login alone, so every step of
    # «Sign in with ChatGPT» is refused there. Its master key comes from a file.
    READY=""
    if created MOVED "${KEY}" -e LITELLM_MASTER_KEY_FILE=/tmp/secret -e MYSUBS_PATH=/subscriptions -e MYSUBS_PROVIDERS=openai-codex \
        && docker start "${MOVED}" >/dev/null && ready "${MOVED}"; then
        READY=yes
    fi
    # status: <path> — the status of GET <path>/api/state with the master key
    status() {
        docker exec "${MOVED}" python -c "
import sys, urllib.error, urllib.request
request = urllib.request.Request('http://127.0.0.1:4000' + sys.argv[1] + '/api/state', headers={'Authorization': 'Bearer ${KEY}', 'Accept': 'application/json'})
try:
    print(urllib.request.urlopen(request, timeout=30).status)
except urllib.error.HTTPError as error:
    print(error.code)" "$1" 2>&1
    }
    if [[ -n "${READY}" && "$(status /subscriptions)" == "200" && "$(status /mysubs)" == "404" ]]; then
        _pass "mysubs_path_moves_the_page"
    else
        _fail "mysubs_path_moves_the_page" "ready '${READY}'; $(docker logs --tail 20 "${MOVED}" 2>&1)"
    fi
    # refused: <method> <step> — the status and message of a step of «Sign in with ChatGPT»
    refused() {
        docker exec "${MOVED}" python -c "
import sys, urllib.error, urllib.request
request = urllib.request.Request('http://127.0.0.1:4000/subscriptions/siwc/' + sys.argv[2], method=sys.argv[1], headers={'Authorization': 'Bearer ${KEY}', 'Accept': 'application/json'})
try:
    print(urllib.request.urlopen(request, timeout=30).status)
except urllib.error.HTTPError as error:
    print(error.code, error.read().decode())" "$1" "$2" 2>&1
    }
    SIWC_REFUSED=yes
    for step in "POST connect" "POST paste" "POST discover" "POST apply" "POST disconnect" "GET api/state"; do
        OUT=$(refused ${step})
        [[ "${OUT}" == "403 "*"openai-siwc is not allowed on this proxy: MYSUBS_PROVIDERS=openai-codex"* ]] || { SIWC_REFUSED="${step}: ${OUT}"; break; }
    done
    PAGE=$(docker exec "${MOVED}" python -c "
import urllib.request
print(urllib.request.urlopen(urllib.request.Request('http://127.0.0.1:4000/subscriptions/', headers={'Authorization': 'Bearer ${KEY}'}), timeout=30).read().decode())" 2>&1)
    if [[ -n "${READY}" && "${SIWC_REFUSED}" == "yes" && "${PAGE}" == *'id="openai-codex"'* && "${PAGE}" != *'id="openai-siwc"'* ]]; then
        _pass "siwc_refused_outside_the_allowlist"
    else
        _fail "siwc_refused_outside_the_allowlist" "${SIWC_REFUSED}; $(grep -o 'id="openai-[a-z]*"' <<< "${PAGE}")"
    fi
    # the key of the file opened the page above, and docker inspect and the log
    # carry the name of the file and not the key
    # the absence of the key counts only in a log that could be read
    LOGGED=yes
    ENVIRONMENT=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${MOVED}") || LOGGED=""
    LOG=$(docker logs "${MOVED}" 2>&1) || LOGGED=""
    if [[ -n "${READY}" && -n "${LOGGED}" && "${ENVIRONMENT}" == *"LITELLM_MASTER_KEY_FILE=/tmp/secret"* && "${ENVIRONMENT}" != *"${KEY}"* && "${LOG}" != *"${KEY}"* ]]; then
        _pass "master_key_from_file"
    else
        _fail "master_key_from_file" "ready '${READY}'; environment and log read: '${LOGGED}'; environment: $(grep MASTER <<< "${ENVIRONMENT}")"
    fi

    # several workers under a path prefix: each serves the page at the prefix
    # once, at its address inside the proxy
    READY=""
    if created WORKERS - -e "LITELLM_MASTER_KEY=${KEY}" -e NUM_WORKERS=2 -e SERVER_ROOT_PATH=/litellm \
        && docker start "${WORKERS}" >/dev/null && ready "${WORKERS}"; then
        READY=yes
    fi
    ANSWERS=$(docker exec "${WORKERS}" python -c "
import urllib.error, urllib.request
for _ in range(12):
    request = urllib.request.Request('http://127.0.0.1:4000/litellm/mysubs/api/state', headers={'Authorization': 'Bearer ${KEY}', 'Accept': 'application/json'})
    try:
        print(urllib.request.urlopen(request, timeout=30).status, end=' ')
    except urllib.error.HTTPError as error:
        print(error.code, end=' ')" 2>&1)
    LOG=$(docker logs "${WORKERS}" 2>&1)
    echo "        installs of the allowlist with two workers: $(grep -c 'mysubs_allowlist: ' <<< "${LOG}")"
    if [[ -n "${READY}" && "${ANSWERS}" == "200 200 200 200 200 200 200 200 200 200 200 200 " ]] \
        && grep -q 'mysubs_allowlist: .*; page at /litellm/mysubs$' <<< "${LOG}" \
        && ! grep -q '/litellm/litellm' <<< "${LOG}"; then
        _pass "workers_keep_the_prefix"
    else
        _fail "workers_keep_the_prefix" "ready '${READY}'; answers: ${ANSWERS}; $(grep 'mysubs_allowlist:' <<< "${LOG}")"
    fi

    # access to every route of the page, with a wrong key and forged session
    # cookies, directly and under the path prefix, and the refusal of a
    # cross-site request that only the cookie authenticates
    if [[ -n "${READY}" ]]; then
        auth_checks "${WORKERS}" "auth_checks_under_the_prefix" /litellm /mysubs
    else
        _fail "auth_checks_under_the_prefix" "the proxy under the prefix did not start"
    fi
    READY=""
    if created AUTH - -e "LITELLM_MASTER_KEY=${KEY}" && docker start "${AUTH}" >/dev/null && ready "${AUTH}"; then
        READY=yes
    fi
    if [[ -n "${READY}" ]]; then
        auth_checks "${AUTH}" "auth_checks_direct" "" /mysubs
        # a plain name of Claude or Gemini without a deployment is answered by no subscription
        for model in claude-sonnet-4-6 gemini-3-pro; do
            ANSWER=$(docker exec "${AUTH}" python -c "
import json, sys, urllib.error, urllib.request
request = urllib.request.Request('http://127.0.0.1:4000/v1/chat/completions', method='POST', data=json.dumps({'model': sys.argv[1], 'messages': [{'role': 'user', 'content': 'hello'}]}).encode(), headers={'Authorization': 'Bearer ${KEY}', 'Content-Type': 'application/json'})
try:
    print(urllib.request.urlopen(request, timeout=60).status)
except urllib.error.HTTPError as error:
    print(error.code, error.read().decode()[:300])" "${model}" 2>&1)
            if [[ "${ANSWER}" =~ ^4[0-9][0-9]\  ]]; then
                _pass "plain_${model%%-*}_name_without_deployment_refused"
            else
                _fail "plain_${model%%-*}_name_without_deployment_refused" "${ANSWER}"
            fi
        done
    else
        _fail "auth_checks_direct" "the proxy did not start"
    fi

    # MYSUBS_DISABLE switches the page off, also through the allowlist
    READY=""
    if created DISABLED - -e "LITELLM_MASTER_KEY=${KEY}" -e MYSUBS_DISABLE=1 && docker start "${DISABLED}" >/dev/null && ready "${DISABLED}"; then
        READY=yes
    fi
    DISABLED_STATUS=$(docker exec "${DISABLED}" python -c "
import urllib.error, urllib.request
request = urllib.request.Request('http://127.0.0.1:4000/mysubs/api/state', headers={'Authorization': 'Bearer ${KEY}', 'Accept': 'application/json'})
try:
    print(urllib.request.urlopen(request, timeout=30).status)
except urllib.error.HTTPError as error:
    print(error.code)" 2>&1)
    if [[ -n "${READY}" && "${DISABLED_STATUS}" == "404" ]]; then
        _pass "mysubs_disable_mounts_no_page"
    else
        _fail "mysubs_disable_mounts_no_page" "ready '${READY}'; status ${DISABLED_STATUS}"
    fi

    # MYSUBS_DISABLE_AUTH opens the page to every client: the start warns, and the
    # routes answer without a credential
    READY=""
    if created AUTH_OFF - -e "LITELLM_MASTER_KEY=${KEY}" -e MYSUBS_DISABLE_AUTH=1 && docker start "${AUTH_OFF}" >/dev/null && ready "${AUTH_OFF}"; then
        READY=yes
    fi
    OPEN_STATUS=$(docker exec "${AUTH_OFF}" python -c "
import urllib.error, urllib.request
request = urllib.request.Request('http://127.0.0.1:4000/mysubs/api/state', headers={'Accept': 'application/json'})
try:
    print(urllib.request.urlopen(request, timeout=30).status)
except urllib.error.HTTPError as error:
    print(error.code)" 2>&1)
    LOG=$(docker logs "${AUTH_OFF}" 2>&1)
    if [[ -n "${READY}" && "${OPEN_STATUS}" == "200" \
        && "${LOG}" == *"mysubs_allowlist: WARNING: MYSUBS_DISABLE_AUTH is set: the subscription page and all its routes are open to every client"* ]]; then
        _pass "disabled_auth_warns_and_opens_the_page"
    else
        _fail "disabled_auth_warns_and_opens_the_page" "ready '${READY}'; status ${OPEN_STATUS}; $(grep -c 'MYSUBS_DISABLE_AUTH is set' <<< "${LOG}") warnings"
    fi

    # the entrypoint looks for the entrypoint of the official image at the place of
    # its current release first, and at the place of the earlier ones second; the
    # copy of files/entrypoint.sh names two places of a throwaway container instead
    sed -e 's#/app/docker-entrypoint.sh#/tmp/upstream-new#g' -e 's#/app/docker/prod_entrypoint.sh#/tmp/upstream-old#g' files/entrypoint.sh > "${CONFIG_DIR}/entrypoint-copy.sh"
    printf '#!/bin/sh\necho "upstream entrypoint reached: $*"\n' > "${CONFIG_DIR}/upstream-stub.sh"
    chmod 755 "${CONFIG_DIR}/entrypoint-copy.sh" "${CONFIG_DIR}/upstream-stub.sh"
    # entrypoint_fallback: <name> <stub place or -> <expected text> — the copy runs with
    # the stub in place of the entrypoint of the image, or with none
    entrypoint_fallback() {
        local name="$1" place="$2" expected="$3" output
        local fallback=""
        new_container fallback create "${LABELS[@]}" --network none --entrypoint sh "${IMAGE}" /tmp/entrypoint-copy.sh --config /etc/litellm/config.yaml \
            || { _fail "${name}" "the container could not be created"; return; }
        docker cp "${CONFIG_DIR}/entrypoint-copy.sh" "${fallback}:/tmp/entrypoint-copy.sh" >/dev/null
        [[ "${place}" == "-" ]] || docker cp "${CONFIG_DIR}/upstream-stub.sh" "${fallback}:${place}" >/dev/null
        output=$(timeout 60 docker start -a "${fallback}" 2>&1)
        if [[ "${output}" == *"${expected}"* ]]; then
            _pass "${name}"
        else
            _fail "${name}" "${output}"
        fi
    }
    entrypoint_fallback entrypoint_of_the_current_release /tmp/upstream-new "upstream entrypoint reached: --config /etc/litellm/config.yaml"
    entrypoint_fallback entrypoint_of_the_earlier_releases /tmp/upstream-old "upstream entrypoint reached: --config /etc/litellm/config.yaml"
    entrypoint_fallback entrypoint_missing_refused - "the base image has none of /tmp/upstream-new and /tmp/upstream-old"

    # the settings docker-compose.yml gives the service: a read-only root file
    # system, no capability, and writable memory file systems where LiteLLM and
    # the allowlist write
    READY=""
    if created HARDENED - -e "LITELLM_MASTER_KEY=${KEY}" --read-only --cap-drop ALL --security-opt no-new-privileges:true \
        --tmpfs /tmp --tmpfs /var/lib/litellm:uid=65532,gid=65532 --tmpfs /home/nonroot/.cache:uid=65532,gid=65532 \
        --tmpfs "${DATA_PATH}:uid=65532,gid=65532,mode=700" \
        && docker start "${HARDENED}" >/dev/null && ready "${HARDENED}"; then
        READY=yes
    fi
    if [[ -n "${READY}" ]]; then
        _pass "starts_read_only_without_capabilities"
    else
        _fail "starts_read_only_without_capabilities" "$(docker logs --tail 20 "${HARDENED}" 2>&1)"
    fi

    # the allowlist and the storage in one process, without a proxy
    OUTPUT=$(docker run --rm -i "${LABELS[@]}" --network none --entrypoint python "${IMAGE}" - < tests/image/inprocess_checks.py 2>&1)
    STATUS=$?
    FAILURES=$(grep -c '^FAIL ' <<< "${OUTPUT}")
    if [[ "${STATUS}" == "0" && "${FAILURES}" == "0" && "$(grep -c '^PASS ' <<< "${OUTPUT}")" -gt 0 ]]; then
        _pass "allowlist_and_storage_checks ($(grep -c '^PASS ' <<< "${OUTPUT}") checks)"
    else
        _fail "allowlist_and_storage_checks" "$(grep -v '^PASS ' <<< "${OUTPUT}" | tail -n 25)"
    fi
fi

echo ""
echo "==> Image contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
