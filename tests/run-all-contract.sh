#!/usr/bin/env bash
# Contract of tests/run-all.sh, through its command line with a fake `npm`
# first in PATH that records the groups it is asked to run: the groups and
# their order, --list, the inclusive range of --from and --to, the run going on
# after a red group, the failing status at the end, and an option without its
# group, which stops with status 2. Every call has a time limit, so a runner
# that loops fails the case instead of holding the suite.
#
# Usage: tests/run-all-contract.sh

set -uo pipefail
ROOT="$(dirname "$(dirname "$(realpath "$0")")")"
GROUPS_EXPECTED="docs compose run-all ownership audit image e2e"
# far above the fraction of a second a call takes, far below a hang
LIMIT=20

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

WORK=$(mktemp -d)
trap 'rm -rf "${WORK}"' EXIT
mkdir "${WORK}/bin"
cat > "${WORK}/bin/npm" << 'FAKE'
#!/usr/bin/env bash
group="${*: -1}"
echo "${group#test:}" >> "${FAKE_NPM_LOG}"
[[ " ${FAKE_NPM_RED:-} " == *" ${group#test:} "* ]] && exit 1
exit 0
FAKE
chmod +x "${WORK}/bin/npm"
export PATH="${WORK}/bin:${PATH}"
export FAKE_NPM_LOG="${WORK}/npm.log"

# _run_all <red groups> <argument>...: runs tests/run-all.sh; sets STATUS,
# OUTPUT and RAN, the groups the fake npm ran, in their order
_run_all() {
    : > "${FAKE_NPM_LOG}"
    OUTPUT=$(FAKE_NPM_RED="$1" timeout "${LIMIT}" bash "${ROOT}/tests/run-all.sh" "${@:2}" 2>&1)
    STATUS=$?
    RAN=$(paste -sd ' ' "${FAKE_NPM_LOG}")
}

echo "==> Contract: tests/run-all.sh"

# an option as the last argument, without its group, stops with status 2 and
# runs no group; 124 is the status of timeout for a runner that loops
for arguments in "--from" "--to" "--from docs --to" "--to e2e --from"; do
    read -r -a list <<< "${arguments}"
    _run_all "" "${list[@]}"
    option="${list[-1]}"
    name="option_${option#--}_without_group_after_${arguments// /_}"
    if [[ ${STATUS} -eq 2 && -z "${RAN}" && "${OUTPUT}" == *"${option} needs a group"* ]]; then
        _pass "${name}"
    else
        _fail "${name}" "exit ${STATUS}, groups run «${RAN}»: $(tail -c 300 <<< "${OUTPUT}")"
    fi
done

_run_all "" --list
if [[ ${STATUS} -eq 0 && "$(paste -sd ' ' <<< "${OUTPUT}")" == "${GROUPS_EXPECTED}" && -z "${RAN}" ]]; then
    _pass "list_prints_the_groups_in_their_order"
else
    _fail "list_prints_the_groups_in_their_order" "exit ${STATUS}: ${OUTPUT}"
fi

_run_all ""
if [[ ${STATUS} -eq 0 && "${RAN}" == "${GROUPS_EXPECTED}" ]]; then
    _pass "every_group_runs_in_its_order"
else
    _fail "every_group_runs_in_its_order" "exit ${STATUS}, groups run «${RAN}»"
fi

_run_all "" --from compose --to image
if [[ ${STATUS} -eq 0 && "${RAN}" == "compose run-all ownership audit image" ]]; then
    _pass "from_and_to_run_the_range_with_both_ends"
else
    _fail "from_and_to_run_the_range_with_both_ends" "exit ${STATUS}, groups run «${RAN}»"
fi

_run_all "compose e2e" --from docs
if [[ ${STATUS} -eq 1 && "${RAN}" == "${GROUPS_EXPECTED}" && "${OUTPUT}" == *"red: test:compose test:e2e"* ]]; then
    _pass "red_groups_do_not_stop_the_run_and_fail_it_at_the_end"
else
    _fail "red_groups_do_not_stop_the_run_and_fail_it_at_the_end" "exit ${STATUS}, groups run «${RAN}»: $(tail -c 300 <<< "${OUTPUT}")"
fi

for arguments in "--from nope" "--from e2e --to docs" "--unknown"; do
    read -r -a list <<< "${arguments}"
    _run_all "" "${list[@]}"
    if [[ ${STATUS} -eq 2 && -z "${RAN}" ]]; then
        _pass "refused_${arguments// /_}"
    else
        _fail "refused_${arguments// /_}" "exit ${STATUS}, groups run «${RAN}»: $(tail -c 300 <<< "${OUTPUT}")"
    fi
done

echo ""
echo "==> Contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
