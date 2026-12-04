#!/usr/bin/env bash
# Ownership contract of tests/stack.sh and of tests/run-e2e.sh, with a fake
# `docker` first in PATH: the stack is changed only when its containers were
# listed and every one carries this checkout's owner label (an empty label is
# none), only while the lock of the stack is free, --reuse takes only such a
# stack, a failed removal fails the run (a green one exits non-zero, a red one
# keeps its status), and the runner starts nothing after a cleanup that failed.
# An image counts as absent only after a listing that succeeded. test:image and
# test:audit check a build of this checkout under its own tag, under a lock, and
# remove it. The runner runs in a copy of the files it needs, so its journal stays apart.
# The fake docker records its calls; no stack is started.
#
# Usage: tests/stack-ownership.sh

set -uo pipefail
SOURCE="$(dirname "$(dirname "$(realpath "$0")")")"
STACK="litellm-e2e"

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
# the checkout of the test: the runner, its helper and a compose file
ROOT="${WORK}/checkout"
mkdir -p "${ROOT}/tests/e2e" "${ROOT}/tests/image" "${ROOT}/files" "${WORK}/bin"
cp "${SOURCE}/tests/run-e2e.sh" "${SOURCE}/tests/stack.sh" "${SOURCE}/tests/with-image.sh" "${SOURCE}/tests/audit.sh" "${SOURCE}/tests/image-contract.sh" "${ROOT}/tests/"
cp "${SOURCE}/tests/e2e/docker-compose.yml" "${ROOT}/tests/e2e/"
cp "${SOURCE}/tests/image/"*.py "${ROOT}/tests/image/"
cp "${SOURCE}/files/entrypoint.sh" "${ROOT}/files/"
cp "${SOURCE}/package.json" "${SOURCE}/requirements.txt" "${ROOT}/"
ROOT="$(realpath "${ROOT}")"
OWNER="$(printf '%s' "${ROOT}" | sha256sum | cut -c1-8)"
REAL_DOCKER="$(command -v docker)"
cat > "${WORK}/bin/docker" << 'FAKE'
#!/usr/bin/env bash
echo "$* [project=${COMPOSE_PROJECT_NAME:-}]" >> "${FAKE_DOCKER_LOG}"
# FAKE_HANG=<words>: the first call whose arguments hold the words waits
# FAKE_HANG_SECONDS (8), the work during which a first signal arrives;
# FAKE_SLOW_CLEANUP=<dir>: the first removal of an image, a container or a stack
# after it takes FAKE_SLOW_SECONDS (10) and leaves the times it started and
# ended in <dir>, so a second signal meets it
if [[ -n "${FAKE_HANG:-}" && " $* " == *" ${FAKE_HANG} "* && ! -e "${FAKE_SLOW_CLEANUP}/hanging" ]]; then
    : > "${FAKE_SLOW_CLEANUP}/hanging"
    sleep "${FAKE_HANG_SECONDS:-8}"
    exit 0
fi
if [[ -n "${FAKE_SLOW_CLEANUP:-}" && -e "${FAKE_SLOW_CLEANUP}/hanging" && ! -e "${FAKE_SLOW_CLEANUP}/started" ]] \
    && [[ "$1 $2" == "image rm" || "$1 $2" == "rm -fv" || ( "$1" == compose && " $* " == *" down "* ) ]]; then
    date +%s%N > "${FAKE_SLOW_CLEANUP}/started"
    sleep "${FAKE_SLOW_SECONDS:-10}"
    date +%s%N > "${FAKE_SLOW_CLEANUP}/ended"
fi
# the containers of one run of tests/with-image.sh
if [[ "$1" == ps && " $* " == *"label=litellm.check-run="* ]]; then
    case "${FAKE_CHECK_LEFTOVER:-}" in
        fail) exit 1 ;;
        one) printf '%064d\n' 4 ;;
        short) echo "0123456789ab" ;;
    esac
    exit 0
fi
# the volumes and networks of the stack, as listed by project label or by name;
# FAKE_VIA=label or name answers only that query, the other one lists nothing;
# substring is a volume or network of another owner that the name filter finds
# because docker matches it anywhere in a name
if [[ "$1 $2" == "volume ls" || "$1 $2" == "network ls" ]]; then
    if [[ "$1" == volume ]]; then mode="${FAKE_VOLUMES:-}" name="${COMPOSE_PROJECT_NAME:-x}_mysubs-prefix"; else mode="${FAKE_NETWORKS:-}" name="${COMPOSE_PROJECT_NAME:-x}_client"; fi
    # the lookup of the volume of litellm-prefix alone, before group browser removes it
    [[ " $* " == *" name=${COMPOSE_PROJECT_NAME:-x}_mysubs-prefix "* ]] && mode="${FAKE_PREFIX_VOLUME:-${mode}}"
    if [[ " $* " == *" label=com.docker.compose.project="* ]]; then query=label; else query=name; fi
    [[ -n "${FAKE_VIA:-}" && "${FAKE_VIA}" != "${query}" ]] && exit 0
    case "${mode}" in
        fail) exit 1 ;;
        own) echo "${name} ${FAKE_OWNER}" ;;
        foreign) echo "${name} ffffffff" ;;
        unlabelled) echo "${name} " ;;
        mixed) echo "${name} ${FAKE_OWNER}"; echo "${name}2 " ;;
        substring) [[ "${query}" == name ]] && echo "backup_${name} ffffffff" ;;
    esac
    exit 0
fi
if [[ "$1 $2" == "volume rm" ]]; then
    [[ "${FAKE_VOLUME_RM:-}" == fail ]] && exit 1
    exit 0
fi
# compose commands that fail where a case names their verb; restart2 fails from the second restart on
if [[ "$1" == compose ]]; then
    for verb in ${FAKE_COMPOSE_FAILS:-}; do
        if [[ "${verb}" == restart2 ]]; then
            [[ " $* " == *" restart "* && $(grep -c -E '^compose .* restart ' "${FAKE_DOCKER_LOG}") -ge 2 ]] && { echo "Error response from daemon: restart failed"; exit 1; }
        elif [[ " $* " == *" ${verb} "* ]]; then
            echo "Error response from daemon: ${verb} failed"
            exit 1
        fi
    done
fi
# the hash of a file of the code in a proxy: a fixed one, the one a case sets, or a failure without output
if [[ "$1" == compose && "$*" == *"hashlib.sha256"* ]]; then
    case "${FAKE_REMOTE_SUM:-}" in
        fail) exit 1 ;;
        "") printf '%064d\n' 1 ;;
        fail-after-restart) grep -q -E '^compose .* restart ' "${FAKE_DOCKER_LOG}" && exit 1; printf '%064d\n' 1 ;;
        *) echo "${FAKE_REMOTE_SUM}" ;;
    esac
    exit 0
fi
# the browser container runs the Python of group browser on a directory of the test as its home
if [[ "$1" == compose && " $* " == *" exec -T browser python -c "* && -n "${FAKE_BROWSER_HOME:-}" ]]; then
    previous=""
    for argument in "$@"; do
        [[ "${previous}" == -c ]] && code="${argument}"
        previous="${argument}"
    done
    HOME="${FAKE_BROWSER_HOME}" python3 -c "${code}"
    exit $?
fi
# the client of the stack answers the requests group recreate makes
if [[ "$1" == compose && " $* " == *" exec -T client python -I /simulator/request.py "* ]]; then
    case "$*" in
        *"/health/liveliness"*) echo "STATUS 200" ;;
        *"/v1/models"*) printf 'STATUS 200\n{"data":[{"id":"mysubs/codex/gpt-5.5"},{"id":"siwc/gpt-5.5"}]}\n' ;;
        *"/mysubs/siwc/api/state"*) printf 'STATUS 200\n{"provider":"openai-siwc","connected":true}\n' ;;
        *"/mysubs/api/state"*) printf 'STATUS 200\n{"providers":[{"provider":"openai-codex","label":"e2e","connected":true}]}\n' ;;
    esac
    exit 0
fi
# a build that is still running when the case interrupts tests/with-image.sh
if [[ "$1" == build && "${FAKE_BUILD:-}" == hang ]]; then
    sleep 60
    exit 0
fi
if [[ "$1" == ps ]]; then
    case "${FAKE_PS:-own}" in
        fail) exit 1 ;;
        empty) ;;
        own) echo "c1 ${FAKE_OWNER}" ;;
        foreign) echo "c1 ffffffff" ;;
        unlabelled) echo "c1 " ;;
        own_then_unlabelled) echo "c1 ${FAKE_OWNER}"; echo "c2 " ;;
    esac
fi
if [[ "${FAKE_DOWN:-}" == fail && " $* " == *" down "* ]]; then
    exit 1
fi
# late: only after the start of the stack or the check, at the cleanup of the end
started() { grep -q -E '^(compose .* (up|build) |run |build )' "${FAKE_DOCKER_LOG}"; }
if [[ "$1 $2" == "image ls" ]]; then
    case "${FAKE_LS:-}" in
        fail) exit 1 ;;
        late) started && exit 1 ;;
        absent) exit 0 ;;
    esac
    echo "0123456789ab"
fi
if [[ "$1 $2" == "image rm" ]]; then
    [[ "${FAKE_RM:-}" == fail ]] && exit 1
    [[ "${FAKE_RM:-}" == late ]] && started && exit 1
fi
# the containers of the image contract: a new 64-digit id per create, a name in
# use, an output without an id, and a removal that fails
if [[ "$1" == create || "$1 $2" == "run -d" ]]; then
    case "${FAKE_CREATE:-}" in
        taken) echo "Conflict. The container name is already in use" >&2; exit 125 ;;
        noid) echo "WARNING: the container was created"; exit 0 ;;
    esac
    printf '%064d\n' "$(grep -c -E '^(create|run -d) ' "${FAKE_DOCKER_LOG}")"
    exit 0
fi
if [[ "$1" == rm && "${FAKE_CONTAINER_RM:-}" == fail ]]; then
    echo "removal in progress" >&2
    exit 1
fi
# a container of the stack that does not start
if [[ "$1" == compose && " $* " == *" up -d "* && "${FAKE_COMPOSE_FAIL:-}" == up ]]; then
    echo "Error response from daemon: the container litellm could not be started"
    exit 1
fi
# the containers compose lists for a service of the stack
if [[ "$1" == compose && " $* " == *" ps -q litellm "* ]]; then
    case "${FAKE_IDS:-}" in
        one) printf '%064d\n' 7 ;;
        two) printf '%064d\n' 7 8 ;;
        short) echo "0123456789ab" ;;
    esac
    exit 0
fi
if [[ "$1" == build || ( "$1" == compose && " $* " == *" build "* ) ]]; then
    [[ "${FAKE_BUILD:-}" == fail ]] && exit 1
    # the build of tests/audit/Dockerfile fails where pip-audit reports a vulnerability
    [[ "${FAKE_AUDIT:-}" == fail && " $* " == *" tests/audit/Dockerfile "* ]] && exit 1
fi
exit 0
FAKE
chmod +x "${WORK}/bin/docker"
export PATH="${WORK}/bin:${PATH}"
export FAKE_DOCKER_LOG="${WORK}/docker.log"
export FAKE_OWNER="${OWNER}"
export E2E_LOCK_DIR="${WORK}/locks"
unset FAKE_PS FAKE_DOWN FAKE_LS FAKE_RM FAKE_BUILD FAKE_AUDIT FAKE_CREATE FAKE_CONTAINER_RM FAKE_IDS FAKE_COMPOSE_FAIL \
    FAKE_CHECK_LEFTOVER FAKE_VOLUMES FAKE_NETWORKS FAKE_VOLUME_RM FAKE_COMPOSE_FAILS FAKE_INSPECT FAKE_LOGS FAKE_PREFIX_VOLUME FAKE_VIA \
    FAKE_REMOTE_SUM FAKE_BROWSER_HOME FAKE_HOST_FAIL
# far above the seconds a run with the fake docker takes, far below a hang
LIMIT=120
# the four images the stack builds, all of this checkout
STACK_TAGS=("mwaeckerlin/litellm:e2e-${OWNER}" "litellm-e2e-simulator-${OWNER}" "litellm-e2e-proxy-${OWNER}" "litellm-e2e-browser-${OWNER}")
CHECK_TAG="litellm:check-${OWNER}"
_log() { tail -n 30 "${FAKE_DOCKER_LOG}"; }
_end() { tail -c 300 <<< "$1"; }

# a command of the fake log that changes a stack or an image
_changed() { grep -q -E '^(compose .* (down|up|run|build|rm|kill|start|restart|exec|stop|cp)|image rm)' "${FAKE_DOCKER_LOG}"; }
# a command of the fake log that starts or builds something
_started() { grep -q -E '^(compose .* (up|run|build|rm|kill|start|restart|exec|stop|cp))' "${FAKE_DOCKER_LOG}"; }

# _runner <listing> <down> <argument…>: runs the runner with the fake listing, and
# with a failing compose down when <down> is fail
_runner() {
    local listing="$1" down="$2"
    shift 2
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && FAKE_PS="${listing}" FAKE_DOWN="${down}" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" "$@" 2>&1)
    STATUS=$?
}

# _helper <listing> <down> <commands>: the commands after the helper of the checkout was sourced
_helper() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(FAKE_PS="$1" FAKE_DOWN="$2" bash -c 'source "$1/tests/stack.sh"; stack_use "$2" x.yml; eval "$3"' _ "${ROOT}" "${STACK}" "$3" 2>&1)
    STATUS=$?
}

# _npm <script>: the command of an npm script of the copy, as npm runs it in the checkout
_npm() {
    : > "${FAKE_DOCKER_LOG}"
    local command
    command=$(node -e 'process.stdout.write(require(process.argv[1]).scripts[process.argv[2]])' "${ROOT}/package.json" "$1")
    OUTPUT=$(cd "${ROOT}" && timeout "${LIMIT}" bash -c "${command}" 2>&1)
    STATUS=$?
}

# _check <check script>: tests/with-image.sh with a check script of the case
_check() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && timeout "${LIMIT}" bash "${ROOT}/tests/with-image.sh" "$1" 2>&1)
    STATUS=$?
}

echo "==> Ownership contract: tests/stack.sh and tests/run-e2e.sh"

# the compose file: every service, volume and network carries the owner label
# and the label of the machine queue, in the configuration compose renders
# _labels <rendered JSON>: prints what breaks the label contract and fails; a
# jq that fails is no measurement, whatever it printed
_labels() {
    local unlabelled counts
    if ! unlabelled=$(jq -r '["services", "volumes", "networks"][] as $kind | .[$kind] // {} | to_entries[]
        | select(.value.labels["litellm.e2e-owner"] != "probe-owner" or .value.labels["claude.machine-run"] != "probe-run") | "\($kind)/\(.key)"' <<< "$1"); then
        echo "the labels could not be measured, jq failed"
        return 1
    fi
    if ! counts=$(jq -r '[(.services | length), (.volumes | length), (.networks | length)] | join(" ")' <<< "$1"); then
        echo "the services, volumes and networks could not be counted, jq failed"
        return 1
    fi
    if [[ -z "${unlabelled}" && "${counts}" == "8 3 3" ]]; then
        return 0
    fi
    echo "${counts} services, volumes, networks; without both labels: $(paste -sd ' ' <<< "${unlabelled}")"
    return 1
}
if ! LABELS_RENDERED=$(env E2E_OWNER=probe-owner E2E_IMAGE=litellm-probe:e2e-probe PACTA_LOCK_HOLDER_MACHINE=probe-run "${REAL_DOCKER}" compose -f "${SOURCE}/tests/e2e/docker-compose.yml" config --format json 2> /dev/null); then
    _fail "every_service_volume_and_network_carries_the_owner_and_machine_labels" "docker compose config failed"
elif FINDINGS=$(_labels "${LABELS_RENDERED}"); then
    _pass "every_service_volume_and_network_carries_the_owner_and_machine_labels"
else
    _fail "every_service_volume_and_network_carries_the_owner_and_machine_labels" "${FINDINGS}"
fi
# a jq that fails after printing what a passing measurement prints: no
# unlabelled resource, or the counts "8 3 3"; the measurement is red
mkdir -p "${WORK}/failing-jq"
cat > "${WORK}/failing-jq/jq" << 'JQ'
#!/usr/bin/env bash
case "${FAKE_JQ_FAIL}:$*" in
    unlabelled:*'select('*) exit 5 ;;
    counts:*'join('*) echo "8 3 3"; exit 5 ;;
esac
exec "${REAL_JQ}" "$@"
JQ
chmod +x "${WORK}/failing-jq/jq"
for producer in unlabelled counts; do
    if [[ -z "${LABELS_RENDERED:-}" ]]; then
        _fail "labels_contract_fails_when_the_${producer}_jq_fails" "docker compose config failed"
    elif FINDINGS=$(REAL_JQ="$(command -v jq)" FAKE_JQ_FAIL="${producer}" PATH="${WORK}/failing-jq:${PATH}" _labels "${LABELS_RENDERED}"); then
        _fail "labels_contract_fails_when_the_${producer}_jq_fails" "the contract passed"
    elif [[ "${FINDINGS}" == *"jq failed"* ]]; then
        _pass "labels_contract_fails_when_the_${producer}_jq_fails"
    else
        _fail "labels_contract_fails_when_the_${producer}_jq_fails" "${FINDINGS}"
    fi
done
# the image under test: built by litellm under the tag of the checkout alone, run
# by both proxies, and no service names or builds the published mwaeckerlin/litellm
if RENDERED=$(env E2E_OWNER=probe E2E_IMAGE=litellm-probe:e2e-probe "${REAL_DOCKER}" compose -f "${SOURCE}/tests/e2e/docker-compose.yml" config --format json 2> /dev/null) \
    && jq -e '.services.litellm.image == "litellm-probe:e2e-probe" and .services["litellm-prefix"].image == "litellm-probe:e2e-probe"
        and (.services.litellm.build.tags // [] | length == 0)
        and ([.services[] | (.image // ""), (.build.tags // [])[]] | all(. != "mwaeckerlin/litellm" and . != "mwaeckerlin/litellm:latest"))' <<< "${RENDERED}" > /dev/null; then
    _pass "image_under_test_has_the_tag_of_the_checkout_alone_and_no_service_names_the_published_tag"
else
    _fail "image_under_test_has_the_tag_of_the_checkout_alone_and_no_service_names_the_published_tag" "$(jq -c '[.services[] | {image, tags: .build.tags}]' <<< "${RENDERED:-{\}}" 2>&1)"
fi

# the helper itself: the own stack is removed under the project of the checkout
_helper own "" 'stack_down'
REMOVED=yes
for tag in "${STACK_TAGS[@]}"; do
    grep -q -F "image ls --quiet --filter reference=${tag} " "${FAKE_DOCKER_LOG}" && grep -q -F "image rm ${tag} " "${FAKE_DOCKER_LOG}" || REMOVED=""
done
if [[ ${STATUS} -eq 0 && -n "${REMOVED}" ]] && grep -q "^compose -f x.yml down --volumes --remove-orphans \[project=${STACK}-${OWNER}\]" "${FAKE_DOCKER_LOG}"; then
    _pass "own_stack_is_removed_under_the_project_of_the_checkout"
else
    _fail "own_stack_is_removed_under_the_project_of_the_checkout" "${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# the images of the stack: a failed removal or listing fails the cleanup, an
# absent image needs no removal, after a listing that succeeded
for setting in FAKE_RM FAKE_LS; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(env "${setting}=fail" FAKE_PS=own bash -c 'source "$1/tests/stack.sh"; stack_use "$2" x.yml; stack_down' _ "${ROOT}" "${STACK}" 2>&1)
    if [[ $? -ne 0 ]]; then
        _pass "stack_down_fails_when_${setting#FAKE_}_of_an_image_fails"
    else
        _fail "stack_down_fails_when_${setting#FAKE_}_of_an_image_fails" "${OUTPUT}; $(_log)"
    fi
done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(FAKE_LS=absent FAKE_PS=own bash -c 'source "$1/tests/stack.sh"; stack_use "$2" x.yml; stack_finish 0' _ "${ROOT}" "${STACK}" 2>&1)
if [[ $? -eq 0 ]] && grep -q -F "image ls --quiet --filter reference=${STACK_TAGS[0]} " "${FAKE_DOCKER_LOG}" && ! grep -q '^image rm ' "${FAKE_DOCKER_LOG}"; then
    _pass "absent_images_leave_a_green_run_green"
else
    _fail "absent_images_leave_a_green_run_green" "${OUTPUT}; $(_log)"
fi
for setting in FAKE_RM FAKE_LS; do
    for status in 0 3; do
        OUTPUT=$(env "${setting}=fail" FAKE_PS=own bash -c 'source "$1/tests/stack.sh"; stack_use "$2" x.yml; stack_finish "$3"' _ "${ROOT}" "${STACK}" "${status}" 2>&1)
        RESULT=$?
        expected=$([[ ${status} -eq 0 ]] && echo 1 || echo "${status}")
        if [[ ${RESULT} -eq ${expected} && "${OUTPUT}" == *"could not be removed"* ]]; then
            _pass "run_with_status_${status}_and_failed_${setting#FAKE_}_of_an_image_exits_${expected}"
        else
            _fail "run_with_status_${status}_and_failed_${setting#FAKE_}_of_an_image_exits_${expected}" "exit ${RESULT}: ${OUTPUT}"
        fi
    done
done

# through the runner: --down fails when an image of the stack cannot be removed,
# and nothing starts after such a cleanup at the start; a red run stays red
# when the removal of an image fails at its end
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_RM=fail timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --down 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && grep -q '^image rm ' "${FAKE_DOCKER_LOG}"; then
    _pass "down_fails_when_an_image_cannot_be_removed"
else
    _fail "down_fails_when_an_image_cannot_be_removed" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_RM=fail timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 ]] && ! _started; then
    _pass "runner_starts_nothing_when_an_image_cannot_be_removed"
else
    _fail "runner_starts_nothing_when_an_image_cannot_be_removed" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_BUILD=fail FAKE_RM=late timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 1 && "${OUTPUT}" == *"could not be removed"* ]]; then
    _pass "red_runner_stays_red_when_an_image_cannot_be_removed"
else
    _fail "red_runner_stays_red_when_an_image_cannot_be_removed" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi

# an option of the runner without its value stops it with status 2, before it touches anything
for option in --from --to --only --browser-tests --sync-from; do
    _runner own "" "${option}"
    if [[ ${STATUS} -eq 2 && ! -s "${FAKE_DOCKER_LOG}" && "${OUTPUT}" == *"${option} needs a value"* ]]; then
        _pass "runner_option_${option#--}_without_value_stops"
    else
        _fail "runner_option_${option#--}_without_value_stops" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
    fi
done

# a stack without containers is removed when the listing succeeded
_helper empty "" 'stack_down'
if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f x.yml down" "${FAKE_DOCKER_LOG}"; then
    _pass "stack_without_containers_is_removed_after_a_successful_listing"
else
    _fail "stack_without_containers_is_removed_after_a_successful_listing" "${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# a failed compose down is the result of the helper, and no image is removed
_helper own fail 'stack_down'
if [[ ${STATUS} -ne 0 ]] && ! grep -q "^image rm" "${FAKE_DOCKER_LOG}"; then
    _pass "failed_compose_down_fails_the_cleanup"
else
    _fail "failed_compose_down_fails_the_cleanup" "${OUTPUT}; $(cat "${FAKE_DOCKER_LOG}")"
fi

# the end of a run: a green run with a failed removal exits non-zero, a red one keeps its status
_helper own fail 'stack_finish 0'
if [[ ${STATUS} -eq 1 ]]; then
    _pass "green_run_with_failed_cleanup_exits_non_zero"
else
    _fail "green_run_with_failed_cleanup_exits_non_zero" "exit ${STATUS}: ${OUTPUT}"
fi
_helper own fail 'stack_finish 3'
if [[ ${STATUS} -eq 3 ]]; then
    _pass "red_run_with_failed_cleanup_keeps_its_status"
else
    _fail "red_run_with_failed_cleanup_keeps_its_status" "exit ${STATUS}: ${OUTPUT}"
fi
_helper own "" 'stack_finish 0'
if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f x.yml down" "${FAKE_DOCKER_LOG}"; then
    _pass "green_run_removes_its_stack_and_exits_zero"
else
    _fail "green_run_removes_its_stack_and_exits_zero" "exit ${STATUS}: ${OUTPUT}"
fi

# the runner, the helper and --reuse keep a stack they cannot list, one with a
# container of another owner, one with an unlabelled container, and one whose last
# container has no label
for listing in fail foreign unlabelled own_then_unlabelled; do
    for mode in "" "--reuse" "--down"; do
        _runner "${listing}" "" ${mode}
        name="runner${mode:+_${mode#--}}_keeps_the_stack_on_a_${listing}_listing"
        if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner, or of none"* ]]; then
            _pass "${name}"
        else
            _fail "${name}" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(cat "${FAKE_DOCKER_LOG}")"
        fi
    done
done

# --reuse takes the stack of this checkout only when it runs
_runner empty "" --reuse
if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"--reuse needs the stack of an earlier --keep"* ]]; then
    _pass "reuse_needs_a_running_stack_of_this_checkout"
else
    _fail "reuse_needs_a_running_stack_of_this_checkout" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(cat "${FAKE_DOCKER_LOG}")"
fi

# --down removes the own stack, and nothing else
_runner own "" --down
if [[ ${STATUS} -eq 0 ]] && grep -q "^compose -f docker-compose.yml down --volumes --remove-orphans \[project=${STACK}-${OWNER}\]" "${FAKE_DOCKER_LOG}" && ! _started; then
    _pass "down_removes_the_own_stack_and_nothing_else"
else
    _fail "down_removes_the_own_stack_and_nothing_else" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(cat "${FAKE_DOCKER_LOG}")"
fi

# the cleanup at the start fails: the runner starts nothing
_runner own fail
if [[ ${STATUS} -ne 0 ]] && ! _started; then
    _pass "runner_starts_nothing_after_a_failed_cleanup"
else
    _fail "runner_starts_nothing_after_a_failed_cleanup" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(cat "${FAKE_DOCKER_LOG}")"
fi

# test:image and test:audit build the image of this checkout under its own tag,
# check that tag alone, and remove it; neither builds nor reads mwaeckerlin/litellm
for script in test:image test:audit; do
    _npm "${script}"
    name="${script#test:}"
    if grep -q -F "build --pull --quiet --tag ${CHECK_TAG} . " "${FAKE_DOCKER_LOG}" && grep -q -F "image inspect ${CHECK_TAG} " "${FAKE_DOCKER_LOG}" \
        && grep -q -F "image rm ${CHECK_TAG} " "${FAKE_DOCKER_LOG}" && ! grep -q -F "mwaeckerlin/litellm" "${FAKE_DOCKER_LOG}" \
        && ! grep -q -E '^compose ' "${FAKE_DOCKER_LOG}"; then
        _pass "${name}_checks_and_removes_a_private_build_and_never_the_product_tag"
    else
        _fail "${name}_checks_and_removes_a_private_build_and_never_the_product_tag" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
    fi
done
# the audit, green with the fake docker, removes its audit image as well; a
# removal or listing that fails turns it red, a red audit stays red, and an
# absent audit image needs no removal
_npm test:audit
if [[ ${STATUS} -eq 0 ]] && grep -q -F "image rm litellm-audit-${OWNER} " "${FAKE_DOCKER_LOG}"; then
    _pass "audit_green_run_removes_its_images"
else
    _fail "audit_green_run_removes_its_images" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi
for setting in FAKE_RM FAKE_LS; do
    export "${setting}=late"
    _npm test:audit
    unset "${setting}"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"no vulnerability reported"* && "${OUTPUT}" == *"could not be removed"* ]]; then
        _pass "audit_green_run_fails_when_${setting#FAKE_}_of_its_image_fails"
    else
        _fail "audit_green_run_fails_when_${setting#FAKE_}_of_its_image_fails" "exit ${STATUS}: $(_end "${OUTPUT}")"
    fi
done
FAKE_AUDIT=fail FAKE_RM=late _npm test:audit
if [[ ${STATUS} -eq 1 && "${OUTPUT}" == *"pip-audit reported a vulnerability"* && "${OUTPUT}" == *"could not be removed"* ]]; then
    _pass "red_audit_stays_red_when_its_image_cannot_be_removed"
else
    _fail "red_audit_stays_red_when_its_image_cannot_be_removed" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi
FAKE_LS=absent _npm test:audit
if [[ ${STATUS} -eq 0 ]] && grep -q -F "image ls --quiet --filter reference=${CHECK_TAG} " "${FAKE_DOCKER_LOG}" && ! grep -q '^image rm ' "${FAKE_DOCKER_LOG}"; then
    _pass "audit_removes_no_image_that_is_absent"
else
    _fail "audit_removes_no_image_that_is_absent" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi

# tests/with-image.sh hands its tag to the check and keeps the status of a red
# check; a failed build runs no check, and a failed removal turns green red
mkdir -p "${WORK}/checks"
printf '#!/usr/bin/env bash\necho "checked $1" > "%s/checked"\n' "${WORK}" > "${WORK}/checks/green.sh"
printf '#!/usr/bin/env bash\necho "checked $1" > "%s/checked"\nexit 7\n' "${WORK}" > "${WORK}/checks/red.sh"
rm -f "${WORK}/checked"
_check "${WORK}/checks/green.sh"
if [[ ${STATUS} -eq 0 && "$(cat "${WORK}/checked" 2> /dev/null)" == "checked ${CHECK_TAG}" ]]; then
    _pass "with_image_hands_the_private_tag_to_the_check"
else
    _fail "with_image_hands_the_private_tag_to_the_check" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi
for entry in green:0:1 red:7:7; do
    IFS=: read -r check _ expected <<< "${entry}"
    FAKE_RM=fail _check "${WORK}/checks/${check}.sh"
    if [[ ${STATUS} -eq ${expected} && "${OUTPUT}" == *"could not be removed"* ]]; then
        _pass "with_image_${check}_check_and_failed_removal_exits_${expected}"
    else
        _fail "with_image_${check}_check_and_failed_removal_exits_${expected}" "exit ${STATUS}: $(_end "${OUTPUT}")"
    fi
done
rm -f "${WORK}/checked"
FAKE_BUILD=fail _check "${WORK}/checks/green.sh"
if [[ ${STATUS} -ne 0 && ! -e "${WORK}/checked" ]]; then
    _pass "with_image_runs_no_check_after_a_failed_build"
else
    _fail "with_image_runs_no_check_after_a_failed_build" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi

# tests/image-contract.sh creates its containers with both labels and without a
# name, and uses and removes each by the id its create printed; a create that
# fails or prints no id removes nothing, and a removal that fails is a failure
_contract() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && timeout "${LIMIT}" bash "${ROOT}/tests/image-contract.sh" probe-image 2>&1)
    STATUS=$?
}
_contract
CREATES=$(grep -c -E '^(create|run -d) ' "${FAKE_DOCKER_LOG}")
LABELLED=$(grep -E '^(create|run -d) ' "${FAKE_DOCKER_LOG}" | grep -c -F -e "--label claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-} --label litellm.e2e-owner=${OWNER} ")
REMOVED=$(grep -c -E '^rm -fv [0-9]{64} ' "${FAKE_DOCKER_LOG}")
EXPECTED_IDS=$(for ((i = 1; i <= CREATES; i++)); do printf 'rm -fv %064d\n' "${i}"; done)
if [[ ${CREATES} -gt 0 && ${LABELLED} -eq ${CREATES} && ${REMOVED} -eq ${CREATES} ]] \
    && [[ "$(grep -E '^rm ' "${FAKE_DOCKER_LOG}" | cut -d' ' -f1-3 | sort)" == "$(sort <<< "${EXPECTED_IDS}")" ]] \
    && ! grep -q -E '^(create|run) .*--name ' "${FAKE_DOCKER_LOG}" \
    && ! grep -q -E '^(exec|cp|start|logs|wait|inspect) .*litellm-image-test' "${FAKE_DOCKER_LOG}"; then
    _pass "image_contract_addresses_its_containers_by_the_id_it_created"
else
    _fail "image_contract_addresses_its_containers_by_the_id_it_created" "${CREATES} creates, ${LABELLED} labelled, ${REMOVED} removed by id; $(grep -E '^(create|run -d|rm) ' "${FAKE_DOCKER_LOG}" | head -n 6)"
fi
for mode in taken noid; do
    FAKE_CREATE="${mode}" _contract
    if [[ ${STATUS} -ne 0 ]] && ! grep -q -E '^rm ' "${FAKE_DOCKER_LOG}" && [[ "${OUTPUT}" == *"could not be created"* ]]; then
        _pass "image_contract_removes_nothing_after_a_${mode}_create"
    else
        _fail "image_contract_removes_nothing_after_a_${mode}_create" "exit ${STATUS}: $(_end "${OUTPUT}"); $(grep -E '^rm ' "${FAKE_DOCKER_LOG}" | head -n 3)"
    fi
done
FAKE_CONTAINER_RM=fail _contract
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  container_removed: the container $(printf '%064d' 1) could not be removed"* ]]; then
    _pass "image_contract_fails_when_a_container_cannot_be_removed"
else
    _fail "image_contract_fails_when_a_container_cannot_be_removed" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi

# the runner reads the environment of litellm by the one 64-digit id compose
# lists for it, and fails the check with a message for anything else
for ids in one two short; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS="${ids}" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only page 2>&1)
    INSPECTED=$(grep -c -E '^inspect --format \{\{range \.Config\.Env\}\}' "${FAKE_DOCKER_LOG}")
    if [[ "${ids}" == one ]]; then
        if [[ "${OUTPUT}" == *"PASS  master_key_not_in_the_environment"* ]] && grep -q -E "^inspect --format \{\{range \.Config\.Env\}\}.* $(printf '%064d' 7) " "${FAKE_DOCKER_LOG}"; then
            _pass "runner_inspects_litellm_by_its_one_container_id"
        else
            _fail "runner_inspects_litellm_by_its_one_container_id" "$(grep master_key <<< "${OUTPUT}"); $(grep '^inspect' "${FAKE_DOCKER_LOG}" | head -n 2)"
        fi
    elif [[ "${OUTPUT}" == *"FAIL  master_key_not_in_the_environment: the service litellm has not exactly one container"* && ${INSPECTED} -eq 0 ]]; then
        _pass "runner_inspects_nothing_for_${ids}_container_ids_of_litellm"
    else
        _fail "runner_inspects_nothing_for_${ids}_container_ids_of_litellm" "$(grep master_key <<< "${OUTPUT}"); ${INSPECTED} inspects"
    fi
done
# a litellm that the group recreate cannot recreate runs no test: the message
# and the output of compose, and no run, exec or logs after it
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_COMPOSE_FAIL=up timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL: litellm could not be recreated, so no test runs"* && "${OUTPUT}" == *"the container litellm could not be started"* ]] \
    && grep -q -E '^compose .* up -d --no-deps --force-recreate litellm ' "${FAKE_DOCKER_LOG}" \
    && ! sed -n '/ up -d --no-deps --force-recreate litellm /,$p' "${FAKE_DOCKER_LOG}" | grep -q -E '^compose .* (run|exec|logs) '; then
    _pass "recreate_runs_no_test_when_litellm_does_not_start"
else
    _fail "recreate_runs_no_test_when_litellm_does_not_start" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi

_helper own "" 'stack_container litellm'
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"has not exactly one container"* ]]; then
    _pass "stack_container_fails_without_a_container"
else
    _fail "stack_container_fails_without_a_container" "exit ${STATUS}: ${OUTPUT}"
fi

# tests/with-image.sh interrupted by TERM, during the build or during the check
# (timeout sends it to the process group of the wrapper): the containers of the
# run are looked up by owner and run label, the private tag is removed, and the
# status of the interruption stays; 10 s is far above the time the wrapper needs
# to reach its build or its check, and far below the 60 s they hang
mkdir -p "${WORK}/checks"
printf '#!/usr/bin/env bash\nsleep 60\n' > "${WORK}/checks/hang.sh"
for entry in "FAKE_BUILD=hang:${WORK}/checks/green.sh:build" "FAKE_BUILD=:${WORK}/checks/hang.sh:check"; do
    IFS=: read -r setting check where <<< "${entry}"
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && env "${setting}" timeout --preserve-status -s TERM 10 bash "${ROOT}/tests/with-image.sh" "${check}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 ]] && grep -q -E "^ps -a --no-trunc --quiet --filter label=litellm.e2e-owner=${OWNER} --filter label=litellm.check-run=${OWNER}-" "${FAKE_DOCKER_LOG}" \
        && grep -q -F "image rm ${CHECK_TAG} " "${FAKE_DOCKER_LOG}"; then
        _pass "with_image_interrupted_during_the_${where}_removes_its_run_and_exits_${STATUS}"
    else
        _fail "with_image_interrupted_during_the_${where}_removes_its_run" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
    fi
done
# the containers of the run that a check left are removed by id; a listing that
# fails, a line that is no id or a removal that fails turns a green check red
FAKE_CHECK_LEFTOVER=one _check "${WORK}/checks/green.sh"
if [[ ${STATUS} -eq 0 ]] && grep -q -E "^rm -fv $(printf '%064d' 4) " "${FAKE_DOCKER_LOG}"; then
    _pass "with_image_removes_the_containers_of_its_run_by_id"
else
    _fail "with_image_removes_the_containers_of_its_run_by_id" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi
for setting in FAKE_CHECK_LEFTOVER=fail FAKE_CHECK_LEFTOVER=short "FAKE_CHECK_LEFTOVER=one FAKE_CONTAINER_RM=fail"; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && env ${setting} timeout "${LIMIT}" bash "${ROOT}/tests/with-image.sh" "${WORK}/checks/green.sh" 2>&1)
    STATUS=$?
    name="with_image_green_check_fails_when_${setting// /_}"
    name="${name//[^A-Za-z0-9_]/_}"
    if [[ ${STATUS} -eq 1 && "${OUTPUT}" == *"containers of the check run"*"could not be removed"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit ${STATUS}: $(_end "${OUTPUT}")"
    fi
done

# a stack without containers whose volume or network belongs to another owner,
# to none, to both, or cannot be listed, is kept: nothing is removed and the run
# refuses; found by the project label alone or by the name alone
for kind in VOLUMES NETWORKS; do
    for via in label name; do
        for mode in foreign unlabelled mixed fail; do
            for arguments in "" "--down"; do
                : > "${FAKE_DOCKER_LOG}"
                OUTPUT=$(cd "${ROOT}" && env FAKE_PS=empty "FAKE_${kind}=${mode}" FAKE_VIA="${via}" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" ${arguments} 2>&1)
                STATUS=$?
                name="runner${arguments:+_${arguments#--}}_keeps_a_stack_with_a_${mode}_${kind,,}"
                name="${name%s}_by_${via}"
                if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"could not be listed"* || "${OUTPUT}" == *"another owner, or of none"* ]]; then
                    _pass "${name}"
                else
                    _fail "${name}" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
                fi
            done
        done
    done
done
# the name filter of docker also finds backup_<project>_… of another owner,
# which is no part of the stack: --down removes the stack
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=empty FAKE_VOLUMES=substring FAKE_NETWORKS=substring timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --down 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 0 ]] && grep -q -E '^compose .* down --volumes ' "${FAKE_DOCKER_LOG}"; then
    _pass "down_ignores_volumes_and_networks_that_only_contain_the_project_name"
else
    _fail "down_ignores_volumes_and_networks_that_only_contain_the_project_name" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=empty FAKE_VOLUMES=own FAKE_NETWORKS=own timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --down 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 0 ]] && grep -q -E '^compose .* down --volumes ' "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^volume ls --filter label=com.docker.compose.project=${STACK}-${OWNER} " "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^network ls --filter name=${STACK}-${OWNER}_ " "${FAKE_DOCKER_LOG}"; then
    _pass "down_removes_an_owned_stack_of_volumes_and_networks"
else
    _fail "down_removes_an_owned_stack_of_volumes_and_networks" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi

# a reset of the seeded logins that fails is a failure of its group: the group
# does not run, it is journalled as failed, and --resume runs it again
JOURNAL="${ROOT}/build/test-results/e2e.jsonl"
for verb in stop kill; do
    mkdir -p "${ROOT}/build/test-results"
    rm -f "${JOURNAL}"
    printf 'codex\nsiwc\n' > "${ROOT}/build/test-results/e2e-used-up"
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_COMPOSE_FAILS="${verb}" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate 2>&1)
    STATUS=$?
    RECORDED=$(grep -c '"group":"recreate","check":"(group)","status":"fail"' "${JOURNAL}" 2> /dev/null)
    RAN=$(grep -c -E '^compose .* up -d --no-deps --force-recreate litellm ' "${FAKE_DOCKER_LOG}")
    RESUMED=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --resume --only recreate 2>&1)
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"${verb} failed"* && "${RECORDED}" == 1 && "${RAN}" == 0 && "${RESUMED}" == *"resuming run "*" with: recreate"* ]]; then
        _pass "failed_${verb}_of_the_reset_fails_the_group_runs_none_of_it_and_resume_repeats_it"
    else
        _fail "failed_${verb}_of_the_reset_fails_the_group_runs_none_of_it_and_resume_repeats_it" "exit ${STATUS}, journalled fail ${RECORDED}: $(_end "${OUTPUT}"); resume: $(head -n 3 <<< "${RESUMED}")"
    fi
done
rm -f "${ROOT}/build/test-results/e2e-used-up"
# control: with every step of the fake answering, group recreate passes
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *"PASS  volume_survives_recreate"* && "${OUTPUT}" == *"PASS  siwc_survives_recreate"* ]]; then
    _pass "recreate_passes_on_an_answering_stack"
else
    _fail "recreate_passes_on_an_answering_stack" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi

# --sync: a copy or a restart that fails at the start runs no group, since a
# proxy may still run the old code; one that fails in group recreate fails it
SOURCE_PY="${WORK}/sync-from"
mkdir -p "${SOURCE_PY}"
printf '# new\n' > "${SOURCE_PY}/mysubs_allowlist.py"
printf '# new\n' > "${SOURCE_PY}/siwc.py"
for verb in restart cp; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_COMPOSE_FAILS="${verb}" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate --sync-from "${SOURCE_PY}" 2>&1)
    STATUS=$?
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  code_synced"* && "${OUTPUT}" != *"==> group recreate"* ]]; then
        _pass "sync_with_a_failed_${verb}_runs_no_group"
    else
        _fail "sync_with_a_failed_${verb}_runs_no_group" "exit ${STATUS}: $(_end "${OUTPUT}")"
    fi
done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_COMPOSE_FAILS=restart2 timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate --sync-from "${SOURCE_PY}" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  volume_survives_recreate: the recreated proxy did not get the code of"* && "${OUTPUT}" != *"PASS  volume_survives_recreate"* ]]; then
    _pass "recreate_with_a_failed_restart_after_the_sync_fails_its_group"
else
    _fail "recreate_with_a_failed_restart_after_the_sync_fails_its_group" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi

# --sync compares hashes only from measurements that succeeded: where the local
# and the remote hash both fail without output, the start fails and no group
# runs; where the remote one fails in group recreate, the group fails; where
# both hashes match, nothing is copied or restarted
mkdir -p "${WORK}/sync-empty"
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_REMOTE_SUM=fail timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate --sync-from "${WORK}/sync-empty" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  code_synced: "*"could not be compared"* && "${OUTPUT}" != *"==> group recreate"* ]] \
    && ! grep -q -E '^compose .* (cp|restart) ' "${FAKE_DOCKER_LOG}"; then
    _pass "sync_with_unmeasurable_hashes_fails_and_runs_no_group"
else
    _fail "sync_with_unmeasurable_hashes_fails_and_runs_no_group" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_REMOTE_SUM=fail-after-restart timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate --sync-from "${SOURCE_PY}" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  volume_survives_recreate: the recreated proxy did not get the code of"* && "${OUTPUT}" != *"PASS  volume_survives_recreate"* ]]; then
    _pass "recreate_with_an_unmeasurable_hash_after_the_sync_fails_its_group"
else
    _fail "recreate_with_an_unmeasurable_hash_after_the_sync_fails_its_group" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_REMOTE_SUM="$(sha256sum "${SOURCE_PY}/siwc.py" | cut -d' ' -f1)" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only recreate --sync-from "${SOURCE_PY}" 2>&1)
STATUS=$?
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *"PASS  volume_survives_recreate"* ]] && ! grep -q -E '^compose .* (cp|restart) ' "${FAKE_DOCKER_LOG}"; then
    _pass "sync_with_matching_hashes_copies_and_restarts_nothing"
else
    _fail "sync_with_matching_hashes_copies_and_restarts_nothing" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
fi

# group browser removes the pictures of an earlier run with the real Python of
# the group, here on a home directory of the test: a directory it cannot remove
# fails the group and no picture is copied; an absent one needs no removal, and
# a removable one goes before the pictures are copied
_browser_home() {
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_BROWSER_HOME="$1" timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only browser --browser-tests "test_x.py::t[chromium]" 2>&1)
    STATUS=$?
    COPIED=$(grep -c -E '^compose .* cp browser:/home/tester/design ' "${FAKE_DOCKER_LOG}")
}
mkdir -p "${WORK}/home-locked/design" "${WORK}/home-absent" "${WORK}/home-removable/design"
echo old > "${WORK}/home-locked/design/old.png"
echo old > "${WORK}/home-removable/design/old.png"
# the directory of the old pictures cannot be written, so its file cannot be unlinked
chmod 555 "${WORK}/home-locked/design"
trap 'chmod -R u+w "${WORK}" 2> /dev/null; rm -rf "${WORK}"' EXIT
_browser_home "${WORK}/home-locked"
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  browser design_pictures: the pictures of an earlier run could not be removed"*"PermissionError"* && ${COPIED} -eq 0 && -f "${WORK}/home-locked/design/old.png" ]]; then
    _pass "pictures_that_cannot_be_removed_fail_the_group_and_none_is_copied"
else
    _fail "pictures_that_cannot_be_removed_fail_the_group_and_none_is_copied" "exit ${STATUS}, ${COPIED} copies: $(grep design_pictures <<< "${OUTPUT}")"
fi
chmod 755 "${WORK}/home-locked/design"
_browser_home "${WORK}/home-absent"
if [[ "${OUTPUT}" != *"design_pictures"* && ${COPIED} -eq 1 ]]; then
    _pass "absent_pictures_need_no_removal_and_the_new_ones_are_copied"
else
    _fail "absent_pictures_need_no_removal_and_the_new_ones_are_copied" "${COPIED} copies: $(grep design_pictures <<< "${OUTPUT}")"
fi
_browser_home "${WORK}/home-removable"
if [[ "${OUTPUT}" != *"design_pictures"* && ${COPIED} -eq 1 && ! -e "${WORK}/home-removable/design" ]]; then
    _pass "pictures_of_an_earlier_run_are_removed_before_the_new_ones_are_copied"
else
    _fail "pictures_of_an_earlier_run_are_removed_before_the_new_ones_are_copied" "${COPIED} copies, design left: $(ls "${WORK}/home-removable" 2>&1)"
fi

# group browser on the host: the removal of the earlier pictures and the
# directory for the new ones are checked; a fake rm or mkdir in PATH fails only
# for the path of the pictures (FAKE_HOST_FAIL names the command), every other
# call of the runner goes to the real command
mkdir -p "${WORK}/host-bin"
export FAKE_REAL_RM="$(command -v rm)" FAKE_REAL_MKDIR="$(command -v mkdir)"
cat > "${WORK}/host-bin/rm" << 'FAKE'
#!/usr/bin/env bash
[[ "${FAKE_HOST_FAIL:-}" == rm && "${*: -1}" == "${FAKE_HOST_PATH}/build/design" ]] && { echo "rm: fake failure" >&2; exit 1; }
exec "${FAKE_REAL_RM}" "$@"
FAKE
cat > "${WORK}/host-bin/mkdir" << 'FAKE'
#!/usr/bin/env bash
[[ "${FAKE_HOST_FAIL:-}" == mkdir && "${*: -1}" == "${FAKE_HOST_PATH}/build" ]] && { echo "mkdir: fake failure" >&2; exit 1; }
exec "${FAKE_REAL_MKDIR}" "$@"
FAKE
chmod +x "${WORK}/host-bin/rm" "${WORK}/host-bin/mkdir"
export FAKE_HOST_PATH="${ROOT}"
for failing in rm mkdir; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && PATH="${WORK}/host-bin:${PATH}" FAKE_HOST_FAIL="${failing}" FAKE_PS=own FAKE_IDS=one timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only browser --browser-tests "test_x.py::t[chromium]" 2>&1)
    STATUS=$?
    COPIED=$(grep -c -E '^compose .* cp browser:/home/tester/design ' "${FAKE_DOCKER_LOG}")
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  browser design_pictures: "*"${failing}: fake failure"* && ${COPIED} -eq 0 ]]; then
        _pass "browser_capture_with_a_failed_host_${failing/rm/removal}_runs_no_capture"
    else
        _fail "browser_capture_with_a_failed_host_${failing/rm/removal}_runs_no_capture" "exit ${STATUS}, ${COPIED} copies: $(grep design_pictures <<< "${OUTPUT}")"
    fi
done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && PATH="${WORK}/host-bin:${PATH}" FAKE_HOST_FAIL=none FAKE_PS=own FAKE_IDS=one timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only browser --browser-tests "test_x.py::t[chromium]" 2>&1)
STATUS=$?
COPIED=$(grep -c -E '^compose .* cp browser:/home/tester/design ' "${FAKE_DOCKER_LOG}")
if [[ "${OUTPUT}" != *"design_pictures"* && ${COPIED} -eq 1 ]]; then
    _pass "browser_capture_with_a_working_host_removal_and_mkdir_runs_the_capture"
else
    _fail "browser_capture_with_a_working_host_removal_and_mkdir_runs_the_capture" "exit ${STATUS}, ${COPIED} copies: $(grep design_pictures <<< "${OUTPUT}")"
fi

# group browser: a fresh volume of litellm-prefix that cannot be made runs no
# browser test of that engine, and pictures that cannot be removed or copied
# fail the group
for setting in "FAKE_COMPOSE_FAILS=rm" "FAKE_PREFIX_VOLUME=own FAKE_VOLUME_RM=fail" "FAKE_PREFIX_VOLUME=foreign" "FAKE_PREFIX_VOLUME=unlabelled" "FAKE_PREFIX_VOLUME=fail" "FAKE_COMPOSE_FAILS=up"; do
    : > "${FAKE_DOCKER_LOG}"
    OUTPUT=$(cd "${ROOT}" && env FAKE_PS=own FAKE_IDS=one ${setting} timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only browser --browser-tests "test_x.py::t[chromium]" 2>&1)
    STATUS=$?
    name="browser_without_a_fresh_prefix_volume_${setting// /_}"
    name="${name//[^A-Za-z0-9_]/_}"
    if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  browser chromium fresh_prefix"* ]] && ! grep -q -E '^compose .* exec -T browser /opt/venv/bin/pytest ' "${FAKE_DOCKER_LOG}"; then
        _pass "${name}_runs_no_browser_test"
    else
        _fail "${name}_runs_no_browser_test" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
    fi
done
: > "${FAKE_DOCKER_LOG}"
OUTPUT=$(cd "${ROOT}" && FAKE_PS=own FAKE_IDS=one FAKE_COMPOSE_FAILS=cp timeout "${LIMIT}" bash "${ROOT}/tests/run-e2e.sh" --reuse --keep --only browser --browser-tests "test_x.py::t[chromium]" 2>&1)
STATUS=$?
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  browser design_pictures: the pictures of the layout could not be copied"* ]]; then
    _pass "browser_fails_when_the_pictures_cannot_be_copied"
else
    _fail "browser_fails_when_the_pictures_cannot_be_copied" "exit ${STATUS}: $(_end "${OUTPUT}")"
fi

# the image contract and tests/with-image.sh against a fake docker that answers
# every check as the image of this repository does, so the real contract runs
# green; each container keeps the arguments of its create in a state file
mkdir -p "${WORK}/contract-bin" "${WORK}/contract-state"
cat > "${WORK}/contract-bin/docker" << 'CONTRACT'
#!/usr/bin/env bash
echo "$*" >> "${FAKE_DOCKER_LOG}"
state="${FAKE_STATE}"
created() { cat "${state}/$1" 2> /dev/null; }
case "$1" in
    build) exit 0 ;;
    pull) exit 0 ;;
    ps)
        [[ "${FAKE_CHECK_LEFTOVER:-}" == fail ]] && exit 1
        exit 0 ;;
    image)
        case "$2" in
            ls) echo "0123456789ab" ;;
            rm) [[ "${FAKE_RM:-}" == fail ]] && exit 1 ;;
            inspect)
                case "$*" in
                    *".RootFS.Layers"*ghcr.io/berriai/litellm*) echo "sha256:a sha256:b" ;;
                    *".RootFS.Layers"*) echo "sha256:a sha256:b sha256:c" ;;
                    *".Config.User"*) echo "nonroot" ;;
                    *".Config.Env"*) printf 'MYSUBS_PATH=/mysubs\nMYSUBS_PROVIDERS=openai-codex,openai-siwc\n' ;;
                esac ;;
        esac
        exit 0 ;;
    create|run)
        if [[ "$1" == run && " $* " != *" -d "* ]]; then
            # a run of the image itself: the versions, the user, the data directory, the in-process checks
            case "$*" in
                *'m.version("litellm")'*) echo "1.84.0 0.1.19 ${FAKE_SEMVER_VERSION}" ;;
                *"os.getuid()"*) echo "65532" ;;
                *"os.stat"*) echo "700 nonroot" ;;
                *" - "*|*" -") cat > /dev/null; echo "PASS in_process" ;;
            esac
            exit 0
        fi
        id=$(printf '%064d' "$(( $(ls "${state}" | wc -l) + 1 ))")
        echo "$*" > "${state}/${id}"
        echo "${id}"
        exit 0 ;;
    cp)
        echo "cp ${3#*:}" >> "${state}/${3%%:*}"
        exit 0 ;;
    start)
        [[ "$2" == -a ]] || exit 0
        args=$(created "$3")
        case "${args}" in
            *"/tmp/direct.yaml"*) echo "load mysubs_allowlist.proxy_handler_instance, which honours MYSUBS_PROVIDERS"; exit 1 ;;
            *"/tmp/module.yaml"*) echo "the configuration names litellm_mysubs in litellm_settings.callbacks"; exit 1 ;;
            *"LITELLM_MASTER_KEY_FILE=/run/secrets/litellm_master_key"*) echo "LITELLM_MASTER_KEY_FILE names /run/secrets/litellm_master_key, which cannot be read"; exit 1 ;;
            *"DATABASE_URL_FILE=/tmp/secret"*) echo "DATABASE_URL_FILE names /tmp/secret, which is empty"; exit 1 ;;
            *"UI_PASSWORD_FILE=/tmp/secret"*) echo "UI_PASSWORD and UI_PASSWORD_FILE are both set; set one of them"; exit 1 ;;
            *"--entrypoint sh"*)
                if [[ "${args}" == *"cp /tmp/upstream-"* ]]; then
                    echo "upstream entrypoint reached: --config /etc/litellm/config.yaml"
                else
                    echo "the base image has none of /tmp/upstream-new and /tmp/upstream-old"
                fi
                exit 0 ;;
        esac
        exit 0 ;;
    inspect)
        case "$*" in
            *".State.ExitCode"*) [[ "${FAKE_INSPECT:-}" == fail ]] && exit 1; echo 1 ;;
            *".State.Running"*) echo true ;;
            *".Config.Env"*) [[ "$(created "${@: -1}")" == *"LITELLM_MASTER_KEY_FILE=/tmp/secret"* ]] && echo "LITELLM_MASTER_KEY_FILE=/tmp/secret" ;;
        esac
        exit 0 ;;
    wait) echo 1; exit 0 ;;
    logs)
        [[ "${FAKE_LOGS:-}" == fail ]] && exit 1
        args=$(created "${@: -1}")
        case "${args}" in
            *"MYSUBS_PROVIDERS=openai-codex,claude-free"*) echo "MYSUBS_PROVIDERS='openai-codex,claude-free' names unknown providers: claude-free" ;;
            *"MYSUBS_PATH=/my subs"*) echo "MYSUBS_PATH='/my subs' is not a valid mount path" ;;
            *"NUM_WORKERS=2"*) echo "mysubs_allowlist: providers allowed by MYSUBS_PROVIDERS: openai-codex,openai-siwc; page at /litellm/mysubs" ;;
            *"SERVER_ROOT_PATH=/litellm/"*) echo "SERVER_ROOT_PATH='/litellm/' is not a valid path prefix" ;;
            *"SIWC_HTTP_TIMEOUT_S=soon"*) echo "SIWC_HTTP_TIMEOUT_S='soon' is not a number of seconds greater than 0 (default 30)" ;;
            *"MYSUBS_DISABLE_AUTH=1"*) echo "mysubs_allowlist: WARNING: MYSUBS_DISABLE_AUTH is set: the subscription page and all its routes are open to every client" ;;
        esac
        exit 0 ;;
    exec)
        case "$*" in
            *"health/liveliness"*) exit 0 ;;
            *"/tmp/auth_checks.py"*) echo "PASS auth" ;;
            *"sys.argv[1] + '/api/state'"*) [[ "${@: -1}" == /subscriptions ]] && echo 200 || echo 404 ;;
            *"/subscriptions/siwc/"*) echo "403 openai-siwc is not allowed on this proxy: MYSUBS_PROVIDERS=openai-codex" ;;
            *"/subscriptions/'"*) echo '<section id="openai-codex"></section>' ;;
            *"range(12)"*) printf '200 %.0s' 1 2 3 4 5 6 7 8 9 10 11 12 ;;
            *"/v1/chat/completions"*) echo "404 no deployment" ;;
            *"/mysubs/api/state"*"Bearer"*) echo 404 ;;
            *"/mysubs/api/state"*) echo 200 ;;
        esac
        exit 0 ;;
    rm)
        [[ "${FAKE_CONTAINER_RM:-}" == fail ]] && { echo "removal in progress" >&2; exit 1; }
        exit 0 ;;
esac
exit 0
CONTRACT
chmod +x "${WORK}/contract-bin/docker"
export FAKE_SEMVER_VERSION="$(grep -oE '^semver>=[0-9][^ ]*' "${ROOT}/requirements.txt" | cut -d= -f2)"
# _contract_green [<script>]: the real image contract, or a copy of it, with the
# answering fake; through tests/with-image.sh when CONTRACT_WRAPPER is set
_contract_green() {
    rm -rf "${WORK}/contract-state"
    mkdir -p "${WORK}/contract-state"
    : > "${FAKE_DOCKER_LOG}"
    if [[ -n "${CONTRACT_WRAPPER:-}" ]]; then
        OUTPUT=$(cd "${ROOT}" && PATH="${WORK}/contract-bin:${PATH}" FAKE_STATE="${WORK}/contract-state" timeout "${LIMIT}" bash "${CONTRACT_WRAPPER}" "${1:-${ROOT}/tests/image-contract.sh}" 2>&1)
    else
        OUTPUT=$(cd "${ROOT}" && PATH="${WORK}/contract-bin:${PATH}" FAKE_STATE="${WORK}/contract-state" timeout "${LIMIT}" bash "${1:-${ROOT}/tests/image-contract.sh}" probe-image 2>&1)
    fi
    STATUS=$?
}
_contract_green
CREATES=$(grep -c -E '^(create|run -d) ' "${FAKE_DOCKER_LOG}")
LABELLED_RUNS=$(grep -E '^run --rm ' "${FAKE_DOCKER_LOG}" | grep -c -F -e "--label litellm.e2e-owner=${OWNER} --label litellm.check-run=")
RUNS=$(grep -c -E '^run --rm ' "${FAKE_DOCKER_LOG}")
if [[ ${STATUS} -eq 0 && "${OUTPUT}" == *"Image contract results: "*" passed, 0 failed"* && ${CREATES} -gt 0 && ${RUNS} -gt 0 && ${LABELLED_RUNS} -eq ${RUNS} ]]; then
    _pass "image_contract_runs_green_against_an_answering_docker_with_labelled_containers"
else
    _fail "image_contract_runs_green_against_an_answering_docker_with_labelled_containers" "exit ${STATUS}, ${RUNS} runs, ${LABELLED_RUNS} labelled: $(grep -E '^  FAIL' <<< "${OUTPUT}" | head -n 8)"
fi
# a failed lookup of the exit code and a log that cannot be read fail their checks
FAKE_INSPECT=fail _contract_green
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  secret_file_missing_stops_the_start: the exit code of the container"*"could not be read"* ]]; then
    _pass "image_contract_fails_a_secret_check_whose_exit_code_cannot_be_read"
else
    _fail "image_contract_fails_a_secret_check_whose_exit_code_cannot_be_read" "exit ${STATUS}: $(grep -E '^  FAIL' <<< "${OUTPUT}" | head -n 5)"
fi
FAKE_LOGS=fail _contract_green
if [[ ${STATUS} -ne 0 && "${OUTPUT}" == *"FAIL  master_key_from_file: "*"environment and log read: ''"* ]]; then
    _pass "image_contract_fails_the_master_key_check_when_the_log_cannot_be_read"
else
    _fail "image_contract_fails_the_master_key_check_when_the_log_cannot_be_read" "exit ${STATUS}: $(grep -E '^  FAIL  master' <<< "${OUTPUT}")"
fi
# a semver below the lower bound of requirements.txt fails its check, a newer
# release than the bound passes it
FAKE_SEMVER_VERSION=3.1.0 _contract_green
BELOW_STATUS=${STATUS}
BELOW_OUTPUT="${OUTPUT}"
FAKE_SEMVER_VERSION=3.10.0 _contract_green
if [[ ${BELOW_STATUS} -ne 0 && "${BELOW_OUTPUT}" == *"FAIL  semver_at_least_required: semver in the image: '3.1.0'"* \
    && ${STATUS} -eq 0 && "${OUTPUT}" == *"PASS  semver_at_least_required"* ]]; then
    _pass "image_contract_fails_a_semver_below_the_lower_bound_and_passes_a_newer_one"
else
    _fail "image_contract_fails_a_semver_below_the_lower_bound_and_passes_a_newer_one" "below: exit ${BELOW_STATUS}, $(grep -E '^  (PASS|FAIL)  semver' <<< "${BELOW_OUTPUT}"); newer: exit ${STATUS}, $(grep -E '^  (PASS|FAIL)  semver' <<< "${OUTPUT}")"
fi
# green plus a container that cannot be removed: red on the real contract, and
# green on a mutant that discards the status of its cleanup, so the case can tell them apart
sed 's/\[\[ \${status} -ne 0 \]\] || status=1/:/' "${ROOT}/tests/image-contract.sh" > "${ROOT}/tests/image-contract-mutant.sh"
FAKE_CONTAINER_RM=fail _contract_green
REAL_STATUS=${STATUS}
FAKE_CONTAINER_RM=fail _contract_green "${ROOT}/tests/image-contract-mutant.sh"
MUTATED=$(cmp -s "${ROOT}/tests/image-contract.sh" "${ROOT}/tests/image-contract-mutant.sh" || echo yes)
rm -f "${ROOT}/tests/image-contract-mutant.sh"
if [[ ${REAL_STATUS} -ne 0 && ${STATUS} -eq 0 && -n "${MUTATED}" ]]; then
    _pass "green_contract_with_a_failed_container_removal_is_red_and_the_mutant_is_not"
else
    _fail "green_contract_with_a_failed_container_removal_is_red_and_the_mutant_is_not" "real exit ${REAL_STATUS}, mutant exit ${STATUS}"
fi
# the same through tests/with-image.sh: green, and red when the image cannot be
# removed, while a mutant of the wrapper that discards its cleanup stays green
CONTRACT_WRAPPER="${ROOT}/tests/with-image.sh" _contract_green
if [[ ${STATUS} -eq 0 ]] && grep -q -F "image rm ${CHECK_TAG}" "${FAKE_DOCKER_LOG}" \
    && grep -q -E "^run --rm --label claude.machine-run=[^ ]* --label litellm.e2e-owner=${OWNER} --label litellm.check-run=${OWNER}-" "${FAKE_DOCKER_LOG}"; then
    _pass "with_image_runs_the_image_contract_green_and_removes_its_image"
else
    _fail "with_image_runs_the_image_contract_green_and_removes_its_image" "exit ${STATUS}: $(tail -c 400 <<< "${OUTPUT}")"
fi
sed 's/\[\[ \${status} -ne 0 \]\] || status=1/:/' "${ROOT}/tests/with-image.sh" > "${ROOT}/tests/with-image-mutant.sh"
FAKE_RM=fail CONTRACT_WRAPPER="${ROOT}/tests/with-image.sh" _contract_green
REAL_STATUS=${STATUS}
FAKE_RM=fail CONTRACT_WRAPPER="${ROOT}/tests/with-image-mutant.sh" _contract_green
rm -f "${ROOT}/tests/with-image-mutant.sh"
if [[ ${REAL_STATUS} -ne 0 && ${STATUS} -eq 0 ]]; then
    _pass "green_check_with_a_failed_image_removal_is_red_and_the_mutant_is_not"
else
    _fail "green_check_with_a_failed_image_removal_is_red_and_the_mutant_is_not" "real exit ${REAL_STATUS}, mutant exit ${STATUS}"
fi

# every service of the stack names its user, and none runs as root; the audit
# image ends with an unprivileged user, so pip-audit does not run as root
if FAKE_RENDER=$(env E2E_OWNER=probe E2E_IMAGE=probe:probe "${REAL_DOCKER}" compose -f "${SOURCE}/tests/e2e/docker-compose.yml" config --format json 2> /dev/null); then
    # a jq that fails is no measurement and never «no finding»
    if ! ROOT_USERS=$(jq -r '.services | to_entries[] | select((.value.user // "") as $u | $u == "" or $u == "root" or $u == "0" or ($u | startswith("0:")) or ($u | startswith("root:"))) | .key' <<< "${FAKE_RENDER}"); then
        _fail "every_service_of_the_stack_names_an_unprivileged_user" "the rendered configuration could not be measured"
    elif [[ -z "${ROOT_USERS}" ]]; then
        _pass "every_service_of_the_stack_names_an_unprivileged_user"
    else
        _fail "every_service_of_the_stack_names_an_unprivileged_user" "without user or as root: ${ROOT_USERS}"
    fi
else
    _fail "every_service_of_the_stack_names_an_unprivileged_user" "docker compose config failed on tests/e2e/docker-compose.yml"
fi
AUDIT_USER=$(grep -E '^\s*USER ' "${SOURCE}/tests/audit/Dockerfile" | tail -n 1 | awk '{print $2}')
if [[ -n "${AUDIT_USER}" && "${AUDIT_USER}" != root* && "${AUDIT_USER}" != 0 && "${AUDIT_USER}" != 0:* ]] \
    && [[ $(grep -n -E '^\s*USER ' "${SOURCE}/tests/audit/Dockerfile" | tail -n 1 | cut -d: -f1) -lt $(grep -n 'pip-audit --' "${SOURCE}/tests/audit/Dockerfile" | head -n 1 | cut -d: -f1) ]]; then
    _pass "audit_runs_pip_audit_unprivileged"
else
    _fail "audit_runs_pip_audit_unprivileged" "the last USER of tests/audit/Dockerfile is «${AUDIT_USER}»"
fi

# the lock of the stack is held: the runner touches nothing, also for --reuse and --down
mkdir -p "${E2E_LOCK_DIR}"
exec 8> "${E2E_LOCK_DIR}/litellm-e2e-${OWNER}-${STACK}.lock"
flock -n 8
for mode in "" "--reuse" "--down"; do
    _runner own "" ${mode}
    if [[ ${STATUS} -ne 0 ]] && ! _changed && [[ "${OUTPUT}" == *"another command of the stack ${STACK}"* ]] && ! grep -q "^ps " "${FAKE_DOCKER_LOG}"; then
        _pass "runner${mode:+_${mode#--}}_changes_nothing_while_the_lock_is_held"
    else
        _fail "runner${mode:+_${mode#--}}_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: $(tail -c 300 <<< "${OUTPUT}"); $(cat "${FAKE_DOCKER_LOG}")"
    fi
done
exec 8>&-
# the lock of the image checks is held: test:image and test:audit build, check and remove nothing
exec 8> "${E2E_LOCK_DIR}/litellm-e2e-${OWNER}-litellm-check.lock"
flock -n 8
for script in test:image test:audit; do
    _npm "${script}"
    if [[ ${STATUS} -ne 0 && ! -s "${FAKE_DOCKER_LOG}" && "${OUTPUT}" == *"another command of the stack litellm-check"* ]]; then
        _pass "${script#test:}_changes_nothing_while_the_lock_is_held"
    else
        _fail "${script#test:}_changes_nothing_while_the_lock_is_held" "exit ${STATUS}: $(_end "${OUTPUT}"); $(_log)"
    fi
done
exec 8>&-

# _second_signal <name> <hang words> [--no-lock] <command>…: TERM reaches the
# command at SIGNAL_FIRST (5 s) while the fake call with the hang words waits
# (FAKE_HANG_SECONDS, 8 s), and its whole process group at SIGNAL_SECOND (12 s)
# while the first removal after that call runs (FAKE_SLOW_SECONDS, 10 s);
# FAKE_HANG and FAKE_SLOW_CLEANUP of the fake. The inner timeout, with
# --foreground, sends the first TERM to the command alone; the outer one owns
# the group and sends the second, as a timeout that has signalled its group
# passes no further signal on. The margins cover a slow start of the command on
# a loaded machine. The case passes when the second TERM changed nothing: the
# removal ran when it came, the lock of the command is held during the removal
# (not checked with --no-lock, for a command without a lock), the removal ends,
# the command ends with 143 after it, and the lock is free afterwards
_second_signal() {
    local name="$1" hang="$2" marks="${WORK}/signal-$1" locks="${WORK}/signal-locks-$1" pid status lock held="" start ended=no
    local first="${SIGNAL_FIRST:-5}" second="${SIGNAL_SECOND:-12}" locking=yes
    shift 2
    if [[ "${1:-}" == --no-lock ]]; then
        locking=""
        shift
    fi
    mkdir -p "${marks}" "${locks}"
    : > "${FAKE_DOCKER_LOG}"
    start=$(date +%s%N)
    (cd "${ROOT}" && exec env FAKE_HANG="${hang}" FAKE_SLOW_CLEANUP="${marks}" E2E_LOCK_DIR="${locks}" \
        timeout --preserve-status -s TERM "${second}" timeout --foreground --preserve-status -s TERM "${first}" "$@") > "${marks}/output" 2>&1 &
    pid=$!
    for _ in $(seq 1 $(( second * 10 ))); do
        [[ -e "${marks}/started" ]] && break
        sleep 0.1
    done
    lock=$(printf '%s\n' "${locks}"/*.lock)
    if [[ -z "${locking}" ]]; then
        held=unchecked
    elif [[ -e "${marks}/started" && ! -e "${marks}/ended" ]] && ! flock -n "${lock}" true; then
        held=yes
    fi
    wait "${pid}"
    status=$?
    [[ -e "${marks}/ended" ]] && ended=yes
    if [[ -n "${held}" && "${ended}" == yes && ${status} -eq 143 ]] \
        && (( $(< "${marks}/started") - start < second * 1000000000 && $(< "${marks}/ended") - start > second * 1000000000 )) \
        && { [[ -z "${locking}" ]] || flock -n "${lock}" true; }; then
        _pass "${name}_ends_its_cleanup_and_keeps_the_lock_through_a_second_signal"
    else
        _fail "${name}_ends_its_cleanup_and_keeps_the_lock_through_a_second_signal" \
            "exit ${status}, lock held during the removal: ${held:-no}, removal ended: ${ended}; $(tail -c 300 "${marks}/output")"
    fi
}

# with-image.sh while it builds, the audit while its image is built, the image
# contract while it copies into its first container, and run-e2e.sh while its
# stack starts
_second_signal with-image "build --pull --quiet --tag" bash tests/with-image.sh tests/image-contract.sh
_second_signal audit "--no-cache --progress=plain" bash tests/with-image.sh tests/audit.sh
_second_signal image-contract "cp" bash tests/with-image.sh tests/image-contract.sh
_second_signal run-e2e "up -d openai-simulator" bash tests/run-e2e.sh

echo ""
echo "==> Ownership contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
