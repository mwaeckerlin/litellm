#!/usr/bin/env bash
# End to end: the built image with litellm-mysubs, the provider allowlist and
# the Prometheus callback, against the simulated OpenAI endpoints of
# tests/e2e/simulator, which answer with recorded real responses.
#
# The checks stand in groups, run in this order:
#
#   page       F1      the plugin is loaded, /mysubs answers 401 without an
#                      admin key and 200 with the master key, and the sign-in
#                      to the UI is refused without a database
#   allowlist  F2      a provider MYSUBS_PROVIDERS leaves out cannot be
#                      connected, its credential and model on the volume are
#                      neither shown nor served
#   recreate   F3, F8  the stored models and credentials survive a recreate
#   metrics    F4      a refused token answers 401, the refused refresh
#                      disconnects, /metrics shows and counts it, a wrong key
#                      of the proxy is not counted
#   siwc       F8      «Sign in with ChatGPT»: renewal, the plan route, tools,
#                      images, refusals, the end of a sign-in, its metrics
#   signin     F8      every refused sign-in shows its reason and stores nothing
#   outage     F8      a failing or silent OpenAI during the renewal, the
#                      request and the sign-out, and a signed-out model name
#   prefix     F7      the page under SERVER_ROOT_PATH behind the reverse proxy
#                      keeps every address under the prefix, and the sign-in
#                      to the UI takes UI_USERNAME and UI_PASSWORD
#   files      F3      the files on the volume stay 0600 and belong to nonroot
#   browser    F1, F2, F7, F8  tests/e2e/browser in Chromium, then in Firefox
#
# A group that needs the seeded Codex or «Sign in with ChatGPT» login gets it:
# where a group before it used that login up, the stack is reset first (the
# seed written again, the simulator reset by SIGHUP, the proxy restarted).
# Every check is recorded in build/test-results/e2e.jsonl, every group with
# its start and its result.
#
# Usage: tests/run-e2e.sh [--list] [--from <group>] [--to <group>] [--only <group>[,<group>…]]
#                         [--resume] [--browser-tests "<pytest node id> …"]
#                         [--reuse] [--sync] [--sync-from <directory>] [--keep] [--down]
#   --list           prints the groups and what they need
#   --from, --to     runs the groups from one to another, both included
#   --only           runs the named groups, in the order above
#   --resume         runs the groups of the last recorded run that did not pass
#   --browser-tests  runs only these tests of tests/e2e/browser
#   --reuse          uses the running stack of an earlier --keep
#   --sync           copies files/*.py into the running proxies first and
#                    restarts the proxies whose copy changed
#   --sync-from      the same with the *.py of another directory, such as the
#                    original of a defect for its regression proof
#   --keep           leaves the stack running at the end
#   --down           stops and removes the stack, and nothing else
#
# Builds the image under test itself, under the tag of this checkout.

set -uo pipefail
# npm runs the script in the project directory; results and pictures go below it
PROJECT_DIR="${PWD}"
TESTS_DIR="$(dirname "$(realpath "${BASH_SOURCE[0]}")")"
DESIGN_OUT="${PROJECT_DIR}/build/design"
RESULTS="${PROJECT_DIR}/build/test-results"
JOURNAL="${RESULTS}/e2e.jsonl"
USED_UP="${RESULTS}/e2e-used-up"
cd "$(dirname "$0")/e2e"
mkdir -p "${RESULTS}"

# the compose project, the image under test and the owner label of this checkout:
# a stack of another checkout keeps its own, and is never changed from here
source "${TESTS_DIR}/stack.sh"
PROJECT="litellm-e2e-${E2E_OWNER}"
export LITELLM_E2E_MASTER_KEY="sk-e2e-master-key-of-the-test-stack"
export LITELLM_E2E_DATABASE_PASSWORD="e2e-database-password-of-the-test-stack"
export LITELLM_E2E_DATABASE_URL="postgresql://litellm:${LITELLM_E2E_DATABASE_PASSWORD}@postgres:5432/litellm"
export LITELLM_E2E_UI_PASSWORD="e2e-ui-password-of-the-test-stack"
COMPOSE=(docker compose -p "${PROJECT}" -f docker-compose.yml)
PROXY="http://litellm:4000"
PREFIX_PROXY="http://litellm-prefix:4000"
# the reverse proxy in front of litellm-prefix, under the host name of its route
REVERSE_PROXY="http://swarm-01:8080"
MODEL="mysubs/codex/gpt-5.5"
REFUSED_MODEL="mysubs/claudecode/claude-sonnet-4-6"
DATA_PATH="/home/nonroot/.litellm/mysubs"
CODE_PATH="/usr/local/lib/mwaeckerlin"
SIMULATOR_CA="/test-ca/ca-bundle.pem"
ENGINES=(chromium firefox)

GROUPS_IN_ORDER=(page allowlist recreate metrics siwc signin outage prefix files browser)
# the seeded logins a group needs fresh, and the ones it uses up
declare -A NEEDS=([recreate]="codex siwc" [metrics]="codex" [siwc]="siwc")
declare -A USES_UP=([metrics]="codex" [siwc]="siwc" [signin]="siwc" [outage]="siwc" [browser]="codex siwc")
# the proxies a group talks to
declare -A PROXIES=([signin]="litellm litellm-prefix" [prefix]="litellm-prefix" [browser]="litellm litellm-prefix")

usage() {
    echo "usage: tests/run-e2e.sh [--list] [--from <group>] [--to <group>] [--only <group>[,<group>…]] [--resume] [--browser-tests \"<ids>\"] [--reuse] [--sync] [--sync-from <directory>] [--keep] [--down]" >&2
    exit 2
}
# value <option> <number of arguments left>: an option without its value stops the run
value() {
    if [[ $2 -lt 2 ]]; then
        echo "tests/run-e2e.sh: $1 needs a value" >&2
        usage
    fi
}

FROM="${GROUPS_IN_ORDER[0]}"
TO="${GROUPS_IN_ORDER[-1]}"
ONLY=""
RESUME=""
BROWSER_TESTS=""
REUSE=""
SYNC=""
SYNC_FROM="${PROJECT_DIR}/files"
KEEP=""
DOWN=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --list)
            for group in "${GROUPS_IN_ORDER[@]}"; do
                echo "${group}  needs: ${NEEDS[${group}]:-nothing}  uses up: ${USES_UP[${group}]:-nothing}  proxies: ${PROXIES[${group}]:-litellm}"
            done
            exit 0 ;;
        --from) value "$1" $#; FROM="$2"; shift 2 ;;
        --to) value "$1" $#; TO="$2"; shift 2 ;;
        --only) value "$1" $#; ONLY="$2"; shift 2 ;;
        --resume) RESUME=yes; shift ;;
        --browser-tests) value "$1" $#; BROWSER_TESTS="$2"; shift 2 ;;
        --reuse) REUSE=yes; shift ;;
        --sync) SYNC=yes; shift ;;
        --sync-from) value "$1" $#; SYNC=yes; SYNC_FROM="$(cd "${PROJECT_DIR}" && cd "$2" && pwd)" || usage; shift 2 ;;
        --keep) KEEP=yes; shift ;;
        --down) DOWN=yes; shift ;;
        *) usage ;;
    esac
done

index() {
    local i
    for i in "${!GROUPS_IN_ORDER[@]}"; do
        [[ "${GROUPS_IN_ORDER[$i]}" == "$1" ]] && { echo "$i"; return 0; }
    done
    echo "tests/run-e2e.sh: unknown group «$1», the groups are: ${GROUPS_IN_ORDER[*]}" >&2
    return 1
}

# one command of the stack of this checkout runs at a time, also --reuse and --down
stack_use litellm-e2e docker-compose.yml
# the end of a run: the stack and its images go, a failed removal fails the run
# (a run that was green exits non-zero, a red one keeps its status)
finish() {
    local status=$?
    rm -f "${USED_UP}"
    stack_finish "${status}"
}
if [[ -n "${DOWN}" ]]; then
    stack_down || exit 1
    rm -f "${USED_UP}"
    exit 0
fi

# the groups of this run
FIRST=$(index "${FROM}") || exit 2
LAST=$(index "${TO}") || exit 2
SELECTED=()
for group in "${GROUPS_IN_ORDER[@]:${FIRST}:$((LAST - FIRST + 1))}"; do
    if [[ -n "${ONLY}" && ",${ONLY}," != *",${group},"* ]]; then
        continue
    fi
    SELECTED+=("${group}")
done
if [[ -n "${ONLY}" ]]; then
    for group in ${ONLY//,/ }; do
        index "${group}" > /dev/null || exit 2
    done
fi
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
if [[ -n "${RESUME}" && -s "${JOURNAL}" ]]; then
    RUN_ID=$(tail -n 1 "${JOURNAL}" | sed -E 's/.*"run":"([^"]*)".*/\1/')
    REMAINING=()
    for group in "${SELECTED[@]}"; do
        grep -qF "{\"run\":\"${RUN_ID}\",\"group\":\"${group}\",\"check\":\"(group)\",\"status\":\"pass\"" "${JOURNAL}" || REMAINING+=("${group}")
    done
    SELECTED=("${REMAINING[@]}")
    echo "==> resuming run ${RUN_ID} with: ${SELECTED[*]:-nothing}"
fi
if [[ ${#SELECTED[@]} -eq 0 ]]; then
    echo "==> no group selected"
    exit 0
fi

PASS=0
FAIL=0
declare -a FAILED_NAMES
CURRENT_GROUP="(start)"
journal() {
    printf '{"run":"%s","group":"%s","check":"%s","status":"%s","at":"%s"}\n' \
        "${RUN_ID}" "${CURRENT_GROUP}" "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "${JOURNAL}"
}
_pass() { PASS=$((PASS + 1)); journal "$1" pass; echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); journal "$1" fail; echo "  FAIL  $1: $2"; }

# request: <request.py arguments…> — prints `STATUS <code>`, for an answer that
# is not followed `LOCATION <address>` and `ERROR <text>` of the page, then the
# body; it runs in the client container, which stays up for the whole run, and
# a failed connection is reported by request.py itself as STATUS 0
request() { "${COMPOSE[@]}" exec -T client python -I /simulator/request.py "$@"; }
# status_of: <output of request> — the status code alone
status_of() { head -n 1 <<< "$1" | cut -d' ' -f2; }
# error_of: <output of request> — the error the page shows after the step
error_of() { sed -n 's/^ERROR //p' <<< "$1" | head -n 1; }
# metrics: /metrics with the master key, following its redirect to /metrics/
# as a Prometheus scrape does
metrics() { request --key --follow GET "${PROXY}/metrics"; }
# upstream: what the simulator logged since its last reset
upstream() { "${COMPOSE[@]}" logs --no-log-prefix openai-simulator 2>&1 | awk '/^SIMULATOR RESET$/ { kept = ""; next } { kept = kept $0 "\n" } END { printf "%s", kept }'; }
# simulator: <request.py arguments…> — a request inside the simulator to its own names
simulator() { "${COMPOSE[@]}" exec -T openai-simulator python -I /simulator/request.py --ca "${SIMULATOR_CA}" "$@"; }
# fault: <JSON> — sets or clears faults of the simulator (simulator.py, FAULTS)
fault() {
    local out
    out=$(simulator --data "$1" POST https://auth.openai.com/e2e/faults)
    [[ "$(status_of "${out}")" == "200" ]] || { echo "        fault $1 not set: ${out}"; return 1; }
}
CHAT="{\"model\":\"${MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}"
FAILED_SERIES="^litellm_mysubs_failed_requests_total\{.*requested_model=\"${MODEL}\""
# «Sign in with ChatGPT»: the model the seed applied, the refresh token it stored
SIWC_MODEL="siwc/gpt-5.5"
SIWC_SEEDED_CLIENT="oaiapp_e2e-seeded"
SIWC_SEEDED_REFRESH="e2e-siwc-seeded-refresh-token-of-the-test-stack"
SIWC_FAILED_SERIES="^litellm_mysubs_failed_requests_total\{.*requested_model=\"${SIWC_MODEL}\""
# a client request with what the plan route refuses: a system message,
# temperature, max_tokens and user
SIWC_CHAT='{"model":"siwc/gpt-5.5","messages":[{"role":"system","content":"Answer briefly."},{"role":"developer","content":"Use English."},{"role":"user","content":"hello"}],"temperature":0.2,"max_tokens":50,"user":"e2e"}'
SIWC_IMAGE='{"model":"siwc/gpt-5.5","messages":[{"role":"user","content":[{"type":"text","text":"What is on this picture?"},{"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAwS2OUAAAAABJRU5ErkJggg=="}}]}]}'
SIWC_EXHAUSTED='{"model":"siwc/gpt-5.5","messages":[{"role":"user","content":"e2e: exhaust the plan"}]}'
SIWC_NOT_ELIGIBLE='{"model":"siwc/gpt-5.5","messages":[{"role":"user","content":"e2e: not eligible"}]}'
SIWC_UNAVAILABLE='{"model":"siwc/gpt-5.5","messages":[{"role":"user","content":"e2e: usage unavailable"}]}'
SIWC_UNSUPPORTED='{"model":"siwc/gpt-5.5","messages":[{"role":"user","content":"e2e: unsupported capability"}]}'
SIWC_STREAM='{"model":"siwc/gpt-5.5","stream":true,"messages":[{"role":"system","content":"Answer briefly."},{"role":"user","content":"hello"}],"temperature":0.2}'
SIWC_TOOLS='"tools":[{"type":"function","function":{"name":"get_weather","description":"Current weather of a city","parameters":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}}]'
SIWC_CALL='{"model":"siwc/gpt-5.5","messages":[{"role":"user","content":"Weather in Winterthur?"}],'"${SIWC_TOOLS}"'}'
SIWC_RESULT='{"model":"siwc/gpt-5.5","messages":[{"role":"user","content":"Weather in Winterthur?"},{"role":"assistant","content":null,"tool_calls":[{"id":"call_e2e_weather","type":"function","function":{"name":"get_weather","arguments":"{\"city\":\"Winterthur\"}"}}]},{"role":"tool","tool_call_id":"call_e2e_weather","content":"12 degrees, cloudy"}],'"${SIWC_TOOLS}"'}'
SIWC_ANSWER="Hello from the plan of the simulated ChatGPT account."
SIWC_PAGE="${PROXY}/mysubs"
SIWC_PREFIX_PAGE="${PREFIX_PROXY}/litellm/mysubs"

# alive: <service> — the proxy answers its liveliness probe
alive() {
    local out
    out=$(request --wait 300 --until 200 GET "http://$1:4000/health/liveliness")
    [[ "$(status_of "${out}")" == "200" ]] || { echo "${out}"; "${COMPOSE[@]}" logs --tail 60 "$1"; return 1; }
}
# loaded: the proxy has loaded the stored model of the volume
loaded() {
    local out
    out=$(request --wait 300 --until 200 --contains "\"${MODEL}\"" --key GET "${PROXY}/v1/models")
    [[ "$(status_of "${out}")" == "200" && "${out}" == *"\"${MODEL}\""* ]] || { echo "${out}"; "${COMPOSE[@]}" logs --tail 60 litellm; return 1; }
}

# siwc_change: <service> <python statements on `data`> — changes siwc.json on
# the volume under the lock of the proxy, as a state only time or a restored
# backup produces
siwc_change() {
    "${COMPOSE[@]}" exec -T "$1" python -c '
import fcntl, json, os, sys, tempfile, time
path = sys.argv[1]
with open(path + ".lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
    exec(sys.argv[2])
    fd, temporary = tempfile.mkstemp(dir=os.path.dirname(path))
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(data, handle)
    os.replace(temporary, path)' "${DATA_PATH}/siwc.json" "$2"
}
# siwc_registration: <service> — the stored registration, as compact JSON
siwc_registration() {
    "${COMPOSE[@]}" exec -T "$1" python -c 'import json, os, sys
path = sys.argv[1]
print(json.dumps(json.load(open(path)).get("registration") if os.path.exists(path) else None, sort_keys=True))' "${DATA_PATH}/siwc.json"
}
# siwc_window: <page> — «Continue with ChatGPT» and the sign-in at OpenAI: the
# address the window lands on
siwc_window() {
    local out url
    out=$(request --key --json POST "$1/siwc/connect?url=1")
    url=$(sed -n 's/.*"url":"\([^"]*\)".*/\1/p' <<< "${out}")
    [[ -n "${url}" ]] || { echo "connect: ${out}" >&2; return 1; }
    out=$(simulator GET "${url}")
    sed -n 's/^LOCATION //p' <<< "${out}"
}
# siwc_paste: <page> <address> — the address pasted with «Finish»
siwc_paste() { request --key --form "pasted=$2" POST "$1/siwc/paste"; }
# siwc_sign_in: a sign-in of the registered proxy litellm that succeeds
siwc_sign_in() {
    local window out
    window=$(siwc_window "${SIWC_PAGE}") || return 1
    out=$(siwc_paste "${SIWC_PAGE}" "${window}")
    [[ "$(status_of "${out}")" == "303" && -z "$(error_of "${out}")" ]] || { echo "sign-in: ${out}" >&2; return 1; }
}

# the logins used up since the last reset, kept beside the journal so a
# --reuse knows them
used_up() { [[ -f "${USED_UP}" ]] && cat "${USED_UP}"; }
mark_used_up() { local item; for item in $1; do grep -qx "${item}" "${USED_UP}" 2> /dev/null || echo "${item}" >> "${USED_UP}"; done; }

# changed_code: <service> — copies the *.py of SYNC_FROM into the service and
# says whether its copy differed; the proxy runs the new code after its restart
changed_code() {
    local file local_sum remote_sum changed=""
    for file in mysubs_allowlist.py siwc.py; do
        # a hash counts only from a measurement that succeeded and printed one
        if ! local_sum=$(sha256sum "${SYNC_FROM}/${file}" | cut -d' ' -f1) || [[ ! "${local_sum}" =~ ^[0-9a-f]{64}$ ]]; then
            echo "        ${SYNC_FROM}/${file} could not be hashed" >&2
            return 2
        fi
        if ! remote_sum=$("${COMPOSE[@]}" exec -T "$1" python -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "${CODE_PATH}/${file}") \
            || [[ ! "${remote_sum}" =~ ^[0-9a-f]{64}$ ]]; then
            echo "        ${CODE_PATH}/${file} in $1 could not be hashed: ${remote_sum}" >&2
            return 2
        fi
        if [[ "${local_sum}" != "${remote_sum}" ]]; then
            "${COMPOSE[@]}" cp "${SYNC_FROM}/${file}" "$1:${CODE_PATH}/${file}" > /dev/null || return 2
            changed=yes
        fi
    done
    [[ -n "${changed}" ]]
}

# sync_code: <service> — copies the *.py of SYNC_FROM into the service and
# restarts it where its copy changed; a copy or a restart that fails is the
# result, since the process may still run the old code
sync_code() {
    local output
    changed_code "$1"
    case $? in
        0) if ! output=$("${COMPOSE[@]}" restart "$1" 2>&1); then
               echo "        $1: the restart after the copy of ${SYNC_FROM}/*.py failed: ${output}"
               return 1
           fi ;;
        1) ;;
        *) echo "        $1: ${SYNC_FROM}/*.py could not be compared with its code or copied into it"
           return 1 ;;
    esac
}

# step: <what> <command…> — runs a docker command of a reset or a fresh volume;
# a failure prints the command's output and is the result
step() {
    local what="$1" output
    shift
    if ! output=$("$@" 2>&1); then
        echo "        ${what} failed: ${output}"
        return 1
    fi
}

# reset: the seeded logins again, for a group that needs one another group used up
reset_logins() {
    echo "        reset: the seed written again, the simulator reset, the proxy restarted"
    step "the stop of litellm" "${COMPOSE[@]}" stop litellm || return 1
    step "the reset of the simulator" "${COMPOSE[@]}" kill -s HUP openai-simulator || return 1
    step "the seed" "${COMPOSE[@]}" run --rm -T seed || return 1
    step "the start of litellm" "${COMPOSE[@]}" start litellm || return 1
    rm -f "${USED_UP}"
}

# fresh_prefix: litellm-prefix on an empty volume, so the browser of each
# engine makes the first registration of that proxy; the volume is removed
# only after a listing showed it is this checkout's
fresh_prefix() {
    local volume="${PROJECT}_mysubs-prefix" listing line
    step "the removal of litellm-prefix" "${COMPOSE[@]}" rm -sf litellm-prefix || return 1
    if ! listing=$(docker volume ls --filter "name=${volume}" --format '{{.Name}} {{.Label "litellm.e2e-owner"}}'); then
        echo "        the volume ${volume} could not be looked up"
        return 1
    fi
    while IFS= read -r line; do
        [[ "${line%% *}" == "${volume}" ]] || continue
        if [[ "${line#* }" != "${E2E_OWNER}" || "${line}" != *" "* ]]; then
            echo "        the volume ${volume} is not this checkout's, so it stays"
            return 1
        fi
        step "the removal of the volume ${volume}" docker volume rm "${volume}" || return 1
    done <<< "${listing}"
    step "the start of litellm-prefix" "${COMPOSE[@]}" up -d --no-deps litellm-prefix || return 1
    if [[ -n "${SYNC}" ]]; then
        sync_code litellm-prefix || return 1
    fi
    alive litellm-prefix
}

echo "==> LiteLLM end to end, project ${PROJECT}, run ${RUN_ID}: ${SELECTED[*]}"
if [[ -n "${REUSE}" ]]; then
    # only a stack whose every container carries this checkout's owner
    stack_owned || exit 1
    if [[ -z "$("${COMPOSE[@]}" ps -q litellm 2> /dev/null)" ]]; then
        _fail "stack_running" "--reuse needs the stack of an earlier --keep"
        exit 1
    fi
else
    # nothing starts after a cleanup that failed
    stack_down || exit 1
    rm -f "${USED_UP}"
fi
if [[ -z "${KEEP}" ]]; then
    trap finish EXIT
fi
if [[ -z "${REUSE}" ]]; then
    # the image under test is built here, under the tag of this checkout alone
    "${COMPOSE[@]}" build litellm openai-simulator browser proxy || exit 1
    "${COMPOSE[@]}" up -d openai-simulator seed postgres litellm litellm-prefix proxy client browser || exit 1
fi

# the proxies the selected groups talk to
NEEDED_PROXIES=()
for group in "${SELECTED[@]}"; do
    for service in ${PROXIES[${group}]:-litellm}; do
        [[ " ${NEEDED_PROXIES[*]:-} " == *" ${service} "* ]] || NEEDED_PROXIES+=("${service}")
    done
done
if [[ -n "${SYNC}" ]]; then
    # where the first group resets the logins, that reset starts litellm with the new code
    FIRST_RESETS=""
    for need in ${NEEDS[${SELECTED[0]}]:-}; do
        used_up | grep -qx "${need}" && FIRST_RESETS=yes
    done
    SYNCED=yes
    for service in "${NEEDED_PROXIES[@]}"; do
        changed_code "${service}"
        case $? in
            0) if [[ "${service}" == litellm && -n "${FIRST_RESETS}" ]]; then
                   echo "        ${service}: ${SYNC_FROM}/*.py copied, the reset of group ${SELECTED[0]} restarts it"
               elif OUTPUT=$("${COMPOSE[@]}" restart "${service}" 2>&1); then
                   echo "        ${service}: ${SYNC_FROM}/*.py copied, restarted"
               else
                   _fail "code_synced" "${service} could not be restarted after the copy of ${SYNC_FROM}/*.py: ${OUTPUT}"
                   SYNCED=""
               fi ;;
            1) ;;
            *) _fail "code_synced" "${SYNC_FROM}/*.py could not be compared with the code of ${service} or copied into it"
               SYNCED="" ;;
        esac
    done
    # no group runs where a proxy may still run the old code
    [[ -n "${SYNCED}" ]] || exit 1
fi
for service in "${NEEDED_PROXIES[@]}"; do
    if alive "${service}"; then
        _pass "proxy_alive ${service}"
    else
        _fail "proxy_alive ${service}" "${service} does not answer its liveliness probe"
    fi
done

# -- the groups ------------------------------------------------------------------

group_page() {
    local log out id environment
    log=$("${COMPOSE[@]}" logs litellm 2>&1)
    if grep -q "mysubs_allowlist: providers allowed by MYSUBS_PROVIDERS: openai-codex,openai-siwc; page at /mysubs" <<< "${log}"; then
        _pass "plugin_loaded_with_allowlist"
    else
        _fail "plugin_loaded_with_allowlist" "$(tail -n 20 <<< "${log}")"
    fi
    if ! id=$(stack_container litellm 2>&1); then
        _fail "master_key_not_in_the_environment" "${id}"
    elif ! environment=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "${id}"); then
        _fail "master_key_not_in_the_environment" "docker inspect of the container ${id} failed"
    elif grep -qF "${LITELLM_E2E_MASTER_KEY}" <<< "${environment}"; then
        _fail "master_key_not_in_the_environment" "docker inspect shows the master key"
    else
        _pass "master_key_not_in_the_environment"
    fi
    out=$(request --json GET "${PROXY}/mysubs/api/state")
    [[ "$(status_of "${out}")" == "401" ]] && _pass "mysubs_refuses_without_admin_key" || _fail "mysubs_refuses_without_admin_key" "${out}"
    out=$(request --key --json GET "${PROXY}/mysubs/api/state")
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *'"providers"'* ]]; then
        _pass "mysubs_answers_the_master_key"
    else
        _fail "mysubs_answers_the_master_key" "${out}"
    fi
    out=$(request --key GET "${PROXY}/mysubs/")
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *"<title>MySubs</title>"* ]]; then
        _pass "mysubs_page_served"
    else
        _fail "mysubs_page_served" "$(head -n 5 <<< "${out}")"
    fi
    # the sign-in form of the UI posts here; without a database LiteLLM refuses
    # the administrator with the master key, and a wrong password before that
    out=$(request --data "{\"username\":\"admin\",\"password\":\"${LITELLM_E2E_MASTER_KEY}\"}" POST "${PROXY}/v2/login")
    if [[ "$(status_of "${out}")" == "400" && "${out}" == *"Not connected to DB!"* ]]; then
        _pass "ui_sign_in_refused_without_database"
    else
        _fail "ui_sign_in_refused_without_database" "$(head -c 400 <<< "${out}")"
    fi
    out=$(request --data '{"username":"admin","password":"not-the-master-key"}' POST "${PROXY}/v2/login")
    case "$(status_of "${out}")" in
        401 | 403) _pass "ui_sign_in_refuses_a_wrong_password" ;;
        *) _fail "ui_sign_in_refuses_a_wrong_password" "$(head -c 400 <<< "${out}")" ;;
    esac
}

group_allowlist() {
    local step out state models
    loaded || { _fail "proxy_ready" "the proxy did not load ${MODEL}"; return; }
    _pass "proxy_ready"
    # the providers the allowlist leaves out are refused at every step that
    # would connect them, with the variable in the answer
    for step in "connect/anthropic?url=1" "connect/google-antigravity?url=1" "pair/anthropic" "pair/google-antigravity"; do
        out=$(request --key --json POST "${PROXY}/mysubs/${step}")
        if [[ "$(status_of "${out}")" == "403" && "${out}" == *"MYSUBS_PROVIDERS=openai-codex"* ]]; then
            _pass "refused ${step}"
        else
            _fail "refused ${step}" "${out}"
        fi
    done
    out=$(request --key --json POST "${PROXY}/mysubs/connect/openai-codex?url=1")
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *'"url":"https://auth.openai.com/oauth/authorize?'* ]]; then
        _pass "allowed_provider_starts_its_login"
    else
        _fail "allowed_provider_starts_its_login" "${out}"
    fi
    # the credential and the model of anthropic, written to the volume, are
    # neither shown nor served
    state=$(request --key --json GET "${PROXY}/mysubs/api/state")
    if [[ "${state}" == *'"provider":"openai-codex"'* && "${state}" != *'"provider":"anthropic"'* && "${state}" != *'"provider":"google-antigravity"'* ]]; then
        _pass "only_allowed_providers_shown"
    else
        _fail "only_allowed_providers_shown" "${state}"
    fi
    models=$(request --key GET "${PROXY}/v1/models")
    if [[ "${models}" == *"\"${MODEL}\""* && "${models}" != *"\"${REFUSED_MODEL}\""* ]]; then
        _pass "stored_model_of_refused_provider_not_loaded"
    else
        _fail "stored_model_of_refused_provider_not_loaded" "${models}"
    fi
    out=$(request --key --data "{\"model\":\"${REFUSED_MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}" POST "${PROXY}/v1/chat/completions")
    case "$(status_of "${out}")" in
        400 | 404) _pass "model_of_refused_provider_not_served" ;;
        *) _fail "model_of_refused_provider_not_served" "${out}" ;;
    esac
}

group_recreate() {
    local state models siwc_state output
    # a recreated container finds the stored models and credentials on the
    # volume; it runs the code of the image, so a --sync copies it again
    if ! output=$("${COMPOSE[@]}" up -d --no-deps --force-recreate litellm 2>&1); then
        echo "FAIL: litellm could not be recreated, so no test runs"
        echo "${output}"
        exit 1
    fi
    if [[ -n "${SYNC}" ]] && ! sync_code litellm; then
        _fail "volume_survives_recreate" "the recreated proxy did not get the code of ${SYNC_FROM}"
        return
    fi
    if ! loaded; then
        _fail "volume_survives_recreate" "the recreated proxy did not load ${MODEL}"
        return
    fi
    state=$(request --key --json GET "${PROXY}/mysubs/api/state")
    if [[ "${state}" == *'"provider":"openai-codex","label":'*'"connected":true'* ]]; then
        _pass "volume_survives_recreate"
    else
        _fail "volume_survives_recreate" "${state}"
    fi
    models=$(request --key GET "${PROXY}/v1/models")
    siwc_state=$(request --key --json GET "${PROXY}/mysubs/siwc/api/state")
    if [[ "${models}" == *"\"${SIWC_MODEL}\""* && "${siwc_state}" == *'"connected":true'* ]]; then
        _pass "siwc_survives_recreate"
    else
        _fail "siwc_survives_recreate" "${siwc_state} $(grep -o '"id":"[^"]*"' <<< "${models}")"
    fi
}

group_metrics() {
    local metrics_out out logged state series
    loaded || { _fail "proxy_ready" "the proxy did not load ${MODEL}"; return; }
    # while the credential is stored the subscription counts as connected, and
    # a request the proxy refuses for a wrong key of its own is no failure of
    # the subscription
    metrics_out=$(metrics)
    if [[ "$(status_of "${metrics_out}")" == "200" ]] && grep -qxF 'litellm_mysubs_connected{provider="openai-codex"} 1.0' <<< "${metrics_out}"; then
        _pass "connected_gauge_1_while_connected"
    else
        _fail "connected_gauge_1_while_connected" "$(head -n 1 <<< "${metrics_out}") $(grep '^litellm_mysubs_connected' <<< "${metrics_out}")"
    fi
    # the test stack has no database, so LiteLLM refuses a key other than the
    # master key with 401 «Invalid proxy server token passed. The key does not
    # match the master key, and no database is configured to look up virtual keys»
    # (LiteLLM 1.113; 1.109.0 answered 400 «No connected db.»)
    out=$(request --token "sk-not-a-key-of-this-proxy" --data "${CHAT}" POST "${PROXY}/v1/chat/completions")
    metrics_out=$(metrics)
    if [[ "$(status_of "${out}")" == "401" && "${out}" == *"Invalid proxy server token passed"* && "$(status_of "${metrics_out}")" == "200" ]] && ! grep -qE "${FAILED_SERIES}" <<< "${metrics_out}"; then
        _pass "wrong_proxy_key_not_counted"
    else
        _fail "wrong_proxy_key_not_counted" "$(head -n 1 <<< "${out}"); $(grep '^litellm_mysubs_failed_requests_total' <<< "${metrics_out}")"
    fi
    # the upstream refuses the token with its recorded answer, the refresh is
    # refused for good, and the failure is counted for the model
    out=$(request --key --data "${CHAT}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "401" && "${out}" == *"Provided authentication token is expired"* ]]; then
        _pass "refused_token_answers_401"
    else
        _fail "refused_token_answers_401" "${out}"
    fi
    logged=$(upstream)
    if grep -q "REQUEST POST /backend-api/codex/responses host=chatgpt.com" <<< "${logged}" \
        && [[ "$(grep -c 'REQUEST POST /oauth/token host=auth.openai.com grant_type=refresh_token' <<< "${logged}")" == "1" ]]; then
        _pass "refresh_tried_once"
    else
        _fail "refresh_tried_once" "$(grep REQUEST <<< "${logged}")"
    fi
    state=$(request --key --json GET "${PROXY}/mysubs/api/state")
    if [[ "${state}" == *'"provider":"openai-codex","label":'*'"connected":false'* ]]; then
        _pass "refused_refresh_disconnects"
    else
        _fail "refused_refresh_disconnects" "${state}"
    fi
    out=$(request --key --data "${CHAT}" POST "${PROXY}/v1/chat/completions")
    logged=$(upstream)
    if [[ "$(status_of "${out}")" == "401" && "${out}" == *"No API key for provider: openai-codex"* ]] \
        && [[ "$(grep -c 'REQUEST POST /oauth/token' <<< "${logged}")" == "1" ]]; then
        _pass "disconnected_model_answers_401"
    else
        _fail "disconnected_model_answers_401" "${out}"
    fi
    out=$(request GET "${PROXY}/metrics")
    [[ "$(status_of "${out}")" == "401" ]] && _pass "metrics_refuse_without_key" || _fail "metrics_refuse_without_key" "$(head -n 3 <<< "${out}")"
    metrics_out=$(metrics)
    echo "        series of the subscription:"
    grep -E '^litellm_mysubs_(connected|failed_requests_total)' <<< "${metrics_out}" | sed 's/^/          /'
    echo "        series of LiteLLM for ${MODEL}:"
    grep -E "^litellm_(deployment_failure_responses|proxy_failed_requests_metric)_total\{.*\"${MODEL}\"" <<< "${metrics_out}" | sed 's/^/          /'
    if [[ "$(status_of "${metrics_out}")" == "200" ]] && grep -qxF 'litellm_mysubs_connected{provider="openai-codex"} 0.0' <<< "${metrics_out}"; then
        _pass "connected_gauge_0_after_disconnect"
    else
        _fail "connected_gauge_0_after_disconnect" "$(head -n 1 <<< "${metrics_out}") $(grep '^litellm_mysubs_connected' <<< "${metrics_out}")"
    fi
    # the refused token and the request after the disconnect, and not the
    # request with the wrong key of the proxy: two
    series=$(grep -E "${FAILED_SERIES}" <<< "${metrics_out}")
    if [[ "$(grep -c . <<< "${series}")" == "1" ]] && grep -qF 'provider="openai-codex"' <<< "${series}" \
        && grep -qF 'exception_status="401"' <<< "${series}" && grep -qE '\} 2\.0$' <<< "${series}"; then
        _pass "subscription_failures_counted"
    else
        _fail "subscription_failures_counted" "$(grep '^litellm_mysubs_failed_requests_total' <<< "${metrics_out}")"
    fi
}

group_siwc() {
    local logged siwc_state metrics_out out series
    # the seeded registration, whose access token had expired, was renewed at
    # the start with its issued client ID and the resource; the renewal runs in
    # the background, so the state is asked until it is connected
    siwc_state=$(request --wait 120 --until 200 --contains '"connected":true' --key --json GET "${PROXY}/mysubs/siwc/api/state")
    logged=$(upstream)
    if grep -q "REQUEST POST /api/accounts/oauth/token host=auth.openai.com grant_type=refresh_token client_id=${SIWC_SEEDED_CLIENT}" <<< "${logged}" \
        && [[ "${siwc_state}" == *'"connected":true'* && "${siwc_state}" == *'"account":"admin@example.org"'* ]]; then
        _pass "siwc_expired_token_renewed"
    else
        _fail "siwc_expired_token_renewed" "${siwc_state}; $(grep 'REQUEST .*/api/accounts' <<< "${logged}")"
    fi
    metrics_out=$(metrics)
    if grep -qxF 'litellm_mysubs_connected{provider="openai-siwc"} 1.0' <<< "${metrics_out}"; then
        _pass "siwc_connected_gauge_1"
    else
        _fail "siwc_connected_gauge_1" "$(grep '^litellm_mysubs_connected' <<< "${metrics_out}")"
    fi
    # a chat request reaches the Responses route of the plan with store false,
    # stream true and the system message as instructions, without the fields
    # the route refuses (the simulator answers 400 to any of them)
    out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
    logged=$(upstream)
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *"${SIWC_ANSWER}"* ]] \
        && grep -q "REQUEST POST /v1/responses host=api.openai.com model=gpt-5.5 fields=input,instructions,model,store,stream$" <<< "${logged}"; then
        _pass "siwc_request_answered_from_the_plan"
    else
        _fail "siwc_request_answered_from_the_plan" "$(head -n 3 <<< "${out}"); $(grep 'REQUEST POST /v1/responses' <<< "${logged}")"
    fi
    out=$(request --key --data "${SIWC_STREAM}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *'"content":"Hello from the plan of "'* && "${out}" == *'"content":"the simulated ChatGPT account."'* && "${out}" == *"data: [DONE]"* ]]; then
        _pass "siwc_stream_answered"
    else
        _fail "siwc_stream_answered" "$(head -c 600 <<< "${out}")"
    fi
    out=$(request --key --data "${SIWC_CALL}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *'"finish_reason":"tool_calls"'* && "${out}" == *'"name":"get_weather"'* && "${out}" == *'"id":"call_e2e_weather"'* && "${out}" == *'Winterthur'* ]]; then
        _pass "siwc_tool_call_answered"
    else
        _fail "siwc_tool_call_answered" "$(head -c 600 <<< "${out}")"
    fi
    out=$(request --key --data "${SIWC_RESULT}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *"${SIWC_ANSWER}"* && "${out}" == *'"finish_reason":"stop"'* ]]; then
        _pass "siwc_tool_result_answered"
    else
        _fail "siwc_tool_result_answered" "$(head -c 600 <<< "${out}")"
    fi
    out=$(request --key --data "${SIWC_IMAGE}" POST "${PROXY}/v1/chat/completions")
    logged=$(upstream)
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *"${SIWC_ANSWER}"* ]] && grep -q "REQUEST POST /v1/responses host=api.openai.com model=gpt-5.5 fields=input,model,store,stream parts=input_text,input_image$" <<< "${logged}"; then
        _pass "siwc_image_part_passed"
    else
        _fail "siwc_image_part_passed" "$(head -c 400 <<< "${out}"); $(grep 'parts=' <<< "${logged}")"
    fi
    # the plan's refusals keep their status: the usage limit, which arrives
    # after the stream began, with the link to the usage settings
    out=$(request --key --data "${SIWC_EXHAUSTED}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "429" && "${out}" == *"subscription_sharing_usage_limit_exceeded"* && "${out}" == *"Manage usage: https://chatgpt.com/settings/usage"* ]]; then
        _pass "siwc_exhausted_plan_answers_429"
    else
        _fail "siwc_exhausted_plan_answers_429" "$(head -c 600 <<< "${out}")"
    fi
    out=$(request --key --data "${SIWC_NOT_ELIGIBLE}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "403" && "${out}" == *"subscription_sharing_user_not_eligible"* ]]; then
        _pass "siwc_refusal_keeps_its_status"
    else
        _fail "siwc_refusal_keeps_its_status" "$(head -c 600 <<< "${out}")"
    fi
    out=$(request --key --data "${SIWC_UNAVAILABLE}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "503" && "${out}" == *"subscription_sharing_usage_unavailable"* ]]; then
        _pass "siwc_unavailable_usage_answers_503"
    else
        _fail "siwc_unavailable_usage_answers_503" "$(head -c 600 <<< "${out}")"
    fi
    out=$(request --key --data "${SIWC_UNSUPPORTED}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "400" && "${out}" == *"subscription_sharing_unsupported_capability"* && "${out}" == *"'reasoning'"* ]]; then
        _pass "siwc_unsupported_capability_answers_400"
    else
        _fail "siwc_unsupported_capability_answers_400" "$(head -c 600 <<< "${out}")"
    fi
    # a credential restored from an older backup: OpenAI refuses its access
    # token, the renewal spends a refresh token that was already rotated, and
    # the sign-in ends
    siwc_change litellm "data['registration'].update(access_token='e2e-siwc-access-never-issued', refresh_token='${SIWC_SEEDED_REFRESH}', expires_at=time.time() + 3600)"
    out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "401" && "${out}" == *"refresh_token_reused"* && "${out}" == *"Incorrect API key provided"* ]]; then
        _pass "siwc_refused_token_answers_401"
    else
        _fail "siwc_refused_token_answers_401" "$(head -c 600 <<< "${out}")"
    fi
    siwc_state=$(request --key --json GET "${PROXY}/mysubs/siwc/api/state")
    out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
    if [[ "${siwc_state}" == *'"connected":false'* && "${siwc_state}" == *'"registered":true'* && "$(status_of "${out}")" == "401" && "${out}" == *"No API key for provider: openai-siwc"* ]]; then
        _pass "siwc_refused_refresh_disconnects"
    else
        _fail "siwc_refused_refresh_disconnects" "${siwc_state}; $(head -c 400 <<< "${out}")"
    fi
    # the two refused requests with 401, the exhausted plan with 429, the
    # refused user with 403, the unchecked usage with 503 and the unsupported
    # capability with 400, each in the series of its status
    metrics_out=$(metrics)
    series=$(grep -E "${SIWC_FAILED_SERIES}" <<< "${metrics_out}")
    if grep -qxF 'litellm_mysubs_connected{provider="openai-siwc"} 0.0' <<< "${metrics_out}" \
        && [[ "$(grep -c 'provider="openai-siwc"' <<< "${series}")" == "5" ]] \
        && grep -E 'exception_status="401"' <<< "${series}" | grep -qE '\} 2\.0$' \
        && grep -E 'exception_status="429"' <<< "${series}" | grep -qE '\} 1\.0$' \
        && grep -E 'exception_status="403"' <<< "${series}" | grep -qE '\} 1\.0$' \
        && grep -E 'exception_status="503"' <<< "${series}" | grep -qE '\} 1\.0$' \
        && grep -E 'exception_status="400"' <<< "${series}" | grep -qE '\} 1\.0$'; then
        _pass "siwc_failures_counted"
    else
        _fail "siwc_failures_counted" "$(grep -E '^litellm_mysubs_(connected|failed_requests_total)' <<< "${metrics_out}")"
    fi
}

# signin_refused: <name> <page> <fault JSON or ""> <expected text> [<address
# change>] — a sign-in that goes wrong in one way: the error above the cards
# names the reason, and the stored registration stays as it was
signin_refused() {
    local name="$1" page="$2" setting="$3" expected="$4" edit="${5:-}" service="litellm" before after window out
    [[ "${page}" == "${SIWC_PREFIX_PAGE}" ]] && service="litellm-prefix"
    before=$(siwc_registration "${service}")
    if [[ -n "${setting}" ]]; then
        fault "${setting}" || { _fail "${name}" "the simulator took no fault ${setting}"; return; }
    fi
    window=$(siwc_window "${page}") || { _fail "${name}" "no sign-in window"; return; }
    case "${edit}" in
        no_code) window=$(sed -E 's/([?&])code=[^&]*&?/\1/' <<< "${window}") ;;
        aged) siwc_change "${service}" "[attempt.update(created=attempt['created'] - 601) for attempt in data.get('pending', {}).values()]" ;;
    esac
    out=$(siwc_paste "${page}" "${window}")
    after=$(siwc_registration "${service}")
    if [[ "$(status_of "${out}")" == "303" && "$(error_of "${out}")" == "openai-siwc: ${expected}"* && "${after}" == "${before}" ]]; then
        _pass "${name}"
    else
        _fail "${name}" "$(head -n 3 <<< "${out}"); stored before: ${before}; after: ${after}"
    fi
}

group_signin() {
    local out state page window held
    # the returning sign-in of the registered proxy litellm, refused at each
    # documented point; the address the window lands on is pasted with «Finish»
    signin_refused siwc_signin_declined "${SIWC_PAGE}" '{"signin":"access_denied"}' \
        "the use of the ChatGPT plan was declined at OpenAI; nothing was stored"
    signin_refused siwc_signin_without_code "${SIWC_PAGE}" "" \
        "the pasted address carries no code; paste the whole address of the window" no_code
    signin_refused siwc_signin_older_than_ten_minutes "${SIWC_PAGE}" "" \
        "the pasted address belongs to no sign-in of this page, or it is older than ten minutes" aged
    signin_refused siwc_signin_other_client_id "${SIWC_PAGE}" '{"signin":"other_client_id"}' \
        "OpenAI returned the client ID oaiapp_e2e-another-client, this proxy is registered as ${SIWC_SEEDED_CLIENT}; nothing was replaced"
    signin_refused siwc_signin_code_refused "${SIWC_PAGE}" '{"signin":"invalid_grant"}' \
        "OpenAI refused the code (invalid_grant); press «Continue with ChatGPT» again"
    signin_refused siwc_signin_bad_signature "${SIWC_PAGE}" '{"signin":"bad_signature"}' \
        "the signature of the ID token of OpenAI matches no key OpenAI publishes; nothing was stored"
    signin_refused siwc_signin_other_issuer "${SIWC_PAGE}" '{"signin":"other_issuer"}' \
        "the ID token was issued by 'https://auth.example.org', not by https://auth.openai.com; nothing was stored"
    signin_refused siwc_signin_other_audience "${SIWC_PAGE}" '{"signin":"other_audience"}' \
        "the ID token was issued for 'oaiapp_e2e-someone-else', not for the client ${SIWC_SEEDED_CLIENT} of this proxy; nothing was stored"
    signin_refused siwc_signin_expired_id_token "${SIWC_PAGE}" '{"signin":"expired"}' \
        "the ID token of OpenAI has expired; nothing was stored"
    signin_refused siwc_signin_other_nonce "${SIWC_PAGE}" '{"signin":"other_nonce"}' \
        "the ID token of OpenAI carries another nonce than this sign-in; nothing was stored"
    signin_refused siwc_signin_other_account "${SIWC_PAGE}" '{"signin":"other_account"}' \
        "OpenAI signed in another ChatGPT account than the one this proxy is registered for; nothing was replaced"
    # the first registration of litellm-prefix, without an issued client ID
    signin_refused siwc_signin_registration_without_client_id "${SIWC_PREFIX_PAGE}" '{"signin":"no_client_id"}' \
        "OpenAI returned no issued client ID, so the registration is incomplete; nothing was stored"
    state=$(request --key --json GET "${SIWC_PREFIX_PAGE}/siwc/api/state")
    [[ "${state}" == *'"registered":false'* ]] || _fail "siwc_signin_registration_without_client_id" "registered after all: ${state}"
    # a sign-in without the permission to use the plan keeps the registration,
    # without tokens, and asks to allow it
    fault '{"signin":"no_plan_scope"}'
    window=$(siwc_window "${SIWC_PAGE}")
    out=$(siwc_paste "${SIWC_PAGE}" "${window}")
    state=$(request --key --json GET "${SIWC_PAGE}/siwc/api/state")
    if [[ "$(error_of "${out}")" == "openai-siwc: you signed in, but OpenAI did not grant the use of the ChatGPT plan (chatgpt.tokens.use.direct); press «Continue with ChatGPT» again and allow it" \
        && "${state}" == *'"connected":false'* && "${state}" == *'"registered":true'* ]]; then
        _pass "siwc_signin_without_plan_scope"
    else
        _fail "siwc_signin_without_plan_scope" "$(head -n 3 <<< "${out}"); ${state}"
    fi
    # a siwc.json that others can read is named on the card, in the state and
    # in the answer to a client, and read again once it is 0600
    "${COMPOSE[@]}" exec -T litellm python -c 'import os, sys; os.chmod(sys.argv[1], 0o644)' "${DATA_PATH}/siwc.json"
    page=$(request --key GET "${SIWC_PAGE}/")
    state=$(request --key --json GET "${SIWC_PAGE}/siwc/api/state")
    out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
    "${COMPOSE[@]}" exec -T litellm python -c 'import os, sys; os.chmod(sys.argv[1], 0o600)' "${DATA_PATH}/siwc.json"
    if [[ "${page}" == *'not readable'*"siwc.json can be read by others (mode 644)"* \
        && "$(status_of "${state}")" == "500" && "${state}" == *"mode 644"* \
        && "$(status_of "${out}")" == "500" && "${out}" == *"mode 644"* ]]; then
        _pass "siwc_unreadable_file_named"
    else
        _fail "siwc_unreadable_file_named" "$(grep -o 'not readable.\{0,200\}' <<< "${page}"); $(head -n 2 <<< "${state}"); $(head -c 300 <<< "${out}")"
    fi
    # another worker holds siwc.json longer than the steps wait (3 x SIWC_HTTP_TIMEOUT_S);
    # the holder marks the moment it has the lock
    "${COMPOSE[@]}" exec -T litellm python -c 'import fcntl, os, sys, time
lock = open(sys.argv[1] + ".lock", "a")
fcntl.flock(lock, fcntl.LOCK_EX)
open(sys.argv[1] + ".held", "w").close()
time.sleep(25)
os.unlink(sys.argv[1] + ".held")' "${DATA_PATH}/siwc.json" &
    held=$!
    # no event reaches this script from the other container: asked every second, at most 30 times
    for _ in $(seq 1 30); do
        "${COMPOSE[@]}" exec -T litellm python -c 'import os, sys; sys.exit(0 if os.path.exists(sys.argv[1]) else 1)' "${DATA_PATH}/siwc.json.held" && break
        sleep 1
    done
    out=$(request --key --json POST "${SIWC_PAGE}/siwc/connect?url=1")
    wait "${held}"
    if [[ "$(status_of "${out}")" == "503" && "${out}" == *"another worker of the proxy has held"*"for more than 15 s; try again"* ]]; then
        _pass "siwc_busy_file_named"
    else
        _fail "siwc_busy_file_named" "$(head -c 400 <<< "${out}")"
    fi
}

group_outage() {
    local setting out state expected
    siwc_sign_in && _pass "siwc_signed_in_again" || { _fail "siwc_signed_in_again" "see above"; return; }
    # the renewal meets a failing OpenAI: the request answers 503, the sign-in
    # stays, and the renewal succeeds once OpenAI answers again; the fault comes
    # first, so the renewal sweep of the proxy meets it too
    for setting in status_503 broken silent:8; do
        fault "{\"token\":\"${setting}\"}"
        siwc_change litellm "data['registration']['expires_at'] = time.time() - 60"
        out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
        state=$(request --key --json GET "${SIWC_PAGE}/siwc/api/state")
        case "${setting}" in
            status_503) expected="OpenAI could not renew the sign-in (HTTP 503" ;;
            broken) expected="OpenAI could not be reached at https://auth.openai.com/api/accounts/oauth/token" ;;
            *) expected="OpenAI did not answer POST https://auth.openai.com/api/accounts/oauth/token within 5 s" ;;
        esac
        if [[ "$(status_of "${out}")" == "503" && "${out}" == *"${expected}"*"the sign-in is kept and its renewal tried again within 60 s"* && "${state}" == *'"connected":true'* ]]; then
            _pass "siwc_renewal_${setting%%:*}_keeps_the_sign_in"
        else
            _fail "siwc_renewal_${setting%%:*}_keeps_the_sign_in" "$(head -c 500 <<< "${out}"); ${state}"
        fi
    done
    fault '{"token":""}'
    out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *"${SIWC_ANSWER}"* ]]; then
        _pass "siwc_renewal_after_the_outage"
    else
        _fail "siwc_renewal_after_the_outage" "$(head -c 500 <<< "${out}")"
    fi
    # the Responses route fails: a status of OpenAI stays the status, a broken
    # or silent connection answers 503
    for setting in status_502 broken delay:8; do
        fault "{\"responses\":\"${setting}\"}"
        out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
        case "${setting}" in
            status_502) expected="502 simulated failure with HTTP 502" ;;
            broken) expected="503 the connection to OpenAI failed (RemoteProtocolError" ;;
            *) expected="503 OpenAI did not answer in time (ReadTimeout" ;;
        esac
        if [[ "$(status_of "${out}")" == "${expected%% *}" && "${out}" == *"${expected#* }"* ]]; then
            _pass "siwc_responses_${setting%%:*}_answered"
        else
            _fail "siwc_responses_${setting%%:*}_answered" "$(head -c 500 <<< "${out}")"
        fi
    done
    fault '{"responses":""}'
    # «Sign out» while OpenAI does not confirm the end of the session: the
    # tokens go all the same, and the page says so
    for setting in status_503 broken silent:8; do
        siwc_sign_in || { _fail "siwc_revoke_${setting%%:*}_noticed" "no sign-in"; continue; }
        fault "{\"revoke\":\"${setting}\"}"
        out=$(request --key --form confirm=openai-siwc POST "${SIWC_PAGE}/siwc/disconnect")
        state=$(request --key --json GET "${SIWC_PAGE}/siwc/api/state")
        if [[ "$(error_of "${out}")" == "openai-siwc: signed out on this proxy; OpenAI did not confirm the end of the session, disconnect the app in the ChatGPT settings" \
            && "${state}" == *'"connected":false'* && "${state}" == *'"applied":[]'* ]]; then
            _pass "siwc_revoke_${setting%%:*}_noticed"
        else
            _fail "siwc_revoke_${setting%%:*}_noticed" "$(head -n 3 <<< "${out}"); ${state}"
        fi
    done
    fault '{"revoke":""}'
    # after «Sign out» the name of a model of the plan is refused, by no other
    # subscription answered
    out=$(request --key --data "${SIWC_CHAT}" POST "${PROXY}/v1/chat/completions")
    if [[ "$(status_of "${out}")" == "400" && "${out}" == *"Invalid model name passed in model=siwc/gpt-5.5"* ]]; then
        _pass "siwc_signed_out_model_refused"
    else
        _fail "siwc_signed_out_model_refused" "$(head -c 500 <<< "${out}")"
    fi
}

group_prefix() {
    local out outside state
    # the page under SERVER_ROOT_PATH=/litellm through the reverse proxy with
    # the route of the README: every form and image address stays under the prefix
    out=$(request --key GET "${REVERSE_PROXY}/litellm/mysubs/")
    outside=$(grep -oE '(action|src)="[^"]*"' <<< "${out}" | grep -vE '="/litellm/')
    if [[ "$(status_of "${out}")" == "200" && "${out}" == *'id="openai-codex"'* && "${out}" == *'id="openai-siwc"'* && -z "${outside}" ]]; then
        _pass "prefixed_page_addresses_under_the_prefix"
    else
        _fail "prefixed_page_addresses_under_the_prefix" "$(head -n 1 <<< "${out}"); outside: ${outside}"
    fi
    state=$(request --key --json GET "${REVERSE_PROXY}/litellm/mysubs/siwc/api/state")
    if [[ "$(status_of "${state}")" == "200" && "${state}" == *'"provider":"openai-siwc"'* ]]; then
        _pass "prefixed_siwc_state_answered"
    else
        _fail "prefixed_siwc_state_answered" "${state}"
    fi
    # the reverse proxy routes the prefix alone; the clients call the container
    out=$(request --key GET "${REVERSE_PROXY}/v1/models")
    state=$(request --key GET "${PREFIX_PROXY}/v1/models")
    if [[ "$(status_of "${out}")" == "404" && "$(status_of "${state}")" == "200" ]]; then
        _pass "clients_call_v1_without_the_prefix"
    else
        _fail "clients_call_v1_without_the_prefix" "through the reverse proxy: $(head -n 1 <<< "${out}"), at the container: $(head -n 1 <<< "${state}")"
    fi
    # the sign-in to the UI takes UI_USERNAME and UI_PASSWORD; the master key is
    # the password only where UI_PASSWORD is not set
    out=$(request --data "{\"username\":\"e2e-admin\",\"password\":\"${LITELLM_E2E_UI_PASSWORD}\"}" POST "${REVERSE_PROXY}/litellm/v2/login")
    if [[ "$(status_of "${out}")" == "200" ]]; then
        _pass "ui_sign_in_with_ui_password"
    else
        _fail "ui_sign_in_with_ui_password" "$(head -c 400 <<< "${out}")"
    fi
    out=$(request --data "{\"username\":\"admin\",\"password\":\"${LITELLM_E2E_MASTER_KEY}\"}" POST "${REVERSE_PROXY}/litellm/v2/login")
    case "$(status_of "${out}")" in
        401 | 403) _pass "ui_sign_in_master_key_refused_beside_ui_password" ;;
        *) _fail "ui_sign_in_master_key_refused_beside_ui_password" "$(head -c 400 <<< "${out}")" ;;
    esac
}

group_files() {
    local files
    # the files litellm-mysubs and «Sign in with ChatGPT» wrote stay owner only
    files=$("${COMPOSE[@]}" exec -T litellm python -c '
import os, pwd, sys
for name in sys.argv[1:]:
    s = os.stat(name)
    print(name.rsplit("/", 1)[-1], format(s.st_mode & 0o777, "o"), pwd.getpwuid(s.st_uid).pw_name)' "${DATA_PATH}/credentials.json" "${DATA_PATH}/models.json" "${DATA_PATH}/siwc.json" 2>&1)
    if [[ "${files}" == $'credentials.json 600 nonroot\nmodels.json 600 nonroot\nsiwc.json 600 nonroot' ]]; then
        _pass "files_owner_only"
    else
        _fail "files_owner_only" "${files}"
    fi
}

group_browser() {
    local engine selection output status test
    # one pytest per browser with the whole selection; the browser stays open
    # for all its tests, and the container stays up for the whole run
    local design="yes"
    # the pictures of an earlier run go first, so none of them counts as one of
    # this run; only a directory that is not there needs no removal
    if ! output=$("${COMPOSE[@]}" exec -T browser python -c '
import pathlib, shutil
try:
    shutil.rmtree(pathlib.Path.home() / "design")
except FileNotFoundError:
    pass' 2>&1); then
        _fail "browser design_pictures" "the pictures of an earlier run could not be removed: ${output}"
        design=""
    fi
    for engine in "${ENGINES[@]}"; do
        selection=()
        if [[ -n "${BROWSER_TESTS}" ]]; then
            for test in ${BROWSER_TESTS}; do
                [[ "${test}" == *"[${engine}]" || "${test}" != *"["* ]] && selection+=("${test}")
            done
            [[ ${#selection[@]} -eq 0 ]] && continue
        fi
        # each engine signs in to a proxy under the prefix that was never registered
        if ! fresh_prefix; then
            _fail "browser ${engine} fresh_prefix" "litellm-prefix did not start on a new volume, so no browser test of ${engine} runs"
            continue
        fi
        echo "        browser ${engine}: ${selection[*]:-every test}"
        output=$("${COMPOSE[@]}" exec -T browser /opt/venv/bin/pytest -v --tb=short -W error -p no:cacheprovider -k "${engine}" "${selection[@]}" 2>&1)
        status=$?
        echo "${output}"
        while read -r test; do
            _pass "browser ${test}"
        done < <(grep -oE '^[^ ]+\.py::[^ ]+ PASSED' <<< "${output}" | sed 's/ PASSED$//')
        while read -r test; do
            _fail "browser ${test}" "see the pytest output above"
        done < <(grep -oE '^[^ ]+\.py::[^ ]+ (FAILED|ERROR|SKIPPED|XFAIL|XPASS)' <<< "${output}" | sed -E 's/ (FAILED|ERROR|SKIPPED|XFAIL|XPASS)$//')
        if [[ ${status} -ne 0 ]] && ! grep -qE ' (FAILED|ERROR)( |$)' <<< "${output}"; then
            _fail "browser ${engine}" "pytest ended with ${status} before a test result"
        fi
        if ! grep -qE ' PASSED' <<< "${output}"; then
            _fail "browser ${engine}" "pytest passed no test"
        fi
    done
    # the pictures of every state of the card in every viewport, for the design review
    # a removal or a directory that fails ends the capture: no picture is copied
    # into a directory that still holds those of an earlier run
    if ! output=$(rm -rf "${DESIGN_OUT}" 2>&1); then
        _fail "browser design_pictures" "the pictures of an earlier run could not be removed from ${DESIGN_OUT}: ${output}"
        return
    fi
    if ! output=$(mkdir -p "$(dirname "${DESIGN_OUT}")" 2>&1); then
        _fail "browser design_pictures" "the directory for the pictures of the layout could not be made: ${output}"
        return
    fi
    if [[ -z "${design}" ]]; then
        return
    fi
    if output=$("${COMPOSE[@]}" cp browser:/home/tester/design "${DESIGN_OUT}" 2>&1); then
        echo "        pictures of the layout: ${DESIGN_OUT}"
    else
        _fail "browser design_pictures" "the pictures of the layout could not be copied: ${output}"
    fi
}

for group in "${SELECTED[@]}"; do
    CURRENT_GROUP="${group}"
    echo "==> group ${group}"
    journal "(group)" start
    # a reset that fails is a failure of the group, and the group does not run
    # on logins it cannot claim fresh; --resume then runs it again
    FAIL_BEFORE=${FAIL}
    READY=yes
    for need in ${NEEDS[${group}]:-}; do
        if used_up | grep -qx "${need}"; then
            if ! reset_logins; then
                _fail "reset" "the seeded logins could not be written again, so the group ${group} does not run"
                READY=""
            elif ! alive litellm; then
                _fail "proxy_alive litellm" "litellm does not answer after the reset, so the group ${group} does not run"
                READY=""
            fi
            break
        fi
    done
    if [[ -n "${READY}" ]]; then
        "group_${group}"
        mark_used_up "${USES_UP[${group}]:-}"
    fi
    if [[ ${FAIL} -eq ${FAIL_BEFORE} ]]; then
        journal "(group)" pass
    else
        journal "(group)" fail
    fi
done

echo ""
echo "==> LiteLLM end to end, run ${RUN_ID}: ${PASS} passed, ${FAIL} failed (journal ${JOURNAL})"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed: ${FAILED_NAMES[*]}"
    "${COMPOSE[@]}" logs --tail 60 litellm litellm-prefix openai-simulator proxy
    exit 1
fi
exit 0
