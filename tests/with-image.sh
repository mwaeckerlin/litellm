#!/usr/bin/env bash
# Runs a check script against an image built for this checkout alone.
#
# The image contract and the audit inspect and run the image they get. The
# product tag mwaeckerlin/litellm is shared by every checkout and every build on
# this machine, so another build could replace it between the build and the
# check. This script builds the Dockerfile of the checkout under the tag
# litellm:check-<owner> (tests/stack.sh), hands that tag to the check script as
# its argument, and removes it afterwards, together with every container of this
# run: the check scripts label their containers with the owner and with
# litellm.check-run, the id of this run. The cleanup is registered before the
# build and also runs on INT and TERM; a cleanup that fails turns a passed check
# red, a failed or interrupted check keeps its status. One check of a checkout
# runs at a time, under the lock litellm-check, from the build to the end of the
# cleanup. The build for publication (`npm run build`) is not touched.
#
# Usage: tests/with-image.sh <check script>

set -uo pipefail
cd "$(dirname "$0")/.."
SCRIPT="${1:?usage: tests/with-image.sh <check script>}"
source tests/stack.sh
TAG="litellm:check-${E2E_OWNER}"
export E2E_CHECK_RUN="${E2E_OWNER}-$$-$(date +%s%N)"

# finish <status>: removes the containers of this run and the image, and exits;
# a cleanup that fails turns status 0 into 1
finish() {
    local status="$1"
    # no second run of finish, and a further INT or TERM neither ends the
    # cleanup nor frees the lock before it ended
    trap - EXIT
    trap '' INT TERM
    if ! check_run_down "${E2E_CHECK_RUN}"; then
        echo "FAIL  the containers of the check run ${E2E_CHECK_RUN} could not be removed" >&2
        [[ ${status} -ne 0 ]] || status=1
    fi
    if ! images_down "${TAG}"; then
        echo "FAIL  the image ${TAG} could not be removed" >&2
        [[ ${status} -ne 0 ]] || status=1
    fi
    exit "${status}"
}

stack_lock litellm-check
trap 'finish $?' EXIT
trap 'finish 130' INT
trap 'finish 143' TERM
# the build pulls the current base, as docker-compose.yml does with `pull: true`
if ! docker build --pull --quiet --tag "${TAG}" . > /dev/null; then
    echo "FAIL  the image ${TAG} of this checkout could not be built"
    exit 1
fi
bash "${SCRIPT}" "${TAG}"
exit $?
