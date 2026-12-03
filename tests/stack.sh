# Sourced by tests/run-e2e.sh and tests/with-image.sh: the compose stack of the runner belongs to the
# checkout. Its project name carries the hash of the path of the checkout, the
# image under test carries it as its tag (the build of tests/e2e/docker-compose.yml
# tags it with that tag alone), each container carries
# it as the label litellm.e2e-owner and the run of the machine queue as
# claude.machine-run, one command of the stack runs at a time under its flock,
# and the stack is changed or removed only after its containers, volumes and
# networks were listed and every one of them carries this checkout; a listing
# that fails keeps the stack.

LITELLM_ROOT="$(dirname "$(dirname "$(realpath "${BASH_SOURCE[0]}")")")"
E2E_OWNER="$(printf '%s' "${LITELLM_ROOT}" | sha256sum | cut -c1-8)"
export E2E_OWNER
# the image under test of tests/e2e/docker-compose.yml, one per checkout
export E2E_IMAGE="mwaeckerlin/litellm:e2e-${E2E_OWNER}"
# the images the stack builds, all of this checkout
STACK_IMAGES=("${E2E_IMAGE}" "litellm-e2e-simulator-${E2E_OWNER}" "litellm-e2e-proxy-${E2E_OWNER}" "litellm-e2e-browser-${E2E_OWNER}")

# stack_lock <name>: the lock of <name> of this checkout, held until the script ends
stack_lock() {
    local lock="${E2E_LOCK_DIR:-${TMPDIR:-/tmp}}/litellm-e2e-${E2E_OWNER}-$1.lock"
    mkdir -p "$(dirname "${lock}")"
    exec 9> "${lock}"
    if ! flock -n 9; then
        echo "FAIL  another command of the stack $1 of this checkout runs"
        exit 1
    fi
}

# stack_use <name> <compose file>: the project of the stack <name> of this
# checkout, under its lock, held until the runner ends
stack_use() {
    STACK_FILE="$2"
    export COMPOSE_PROJECT_NAME="$1-${E2E_OWNER}"
    stack_lock "$1"
}

# owned_rows <what> <listing>: every line of a listing of "<id or name> <owner
# label>" carries the owner of this checkout; an empty label is none
owned_rows() {
    local line
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        if [[ "${line}" != *" "* || "${line#* }" != "${E2E_OWNER}" ]]; then
            echo "the stack ${COMPOSE_PROJECT_NAME} holds a $1 of another owner, or of none (${line%% *}), and stays" >&2
            return 1
        fi
    done <<< "$2"
}

# stack_prefixed <listing>: the lines whose name starts with the project name
# and "_"; docker matches the filter name=<project>_ anywhere in a name, so
# backup_<project>_data is found as well and is no part of the stack
stack_prefixed() {
    local line
    while IFS= read -r line; do
        if [[ "${line}" == "${COMPOSE_PROJECT_NAME}_"* ]]; then
            printf '%s\n' "${line}"
        fi
    done <<< "$1"
}

# stack_owned: the containers, volumes and networks of the stack were listed,
# and each one carries the owner label of this checkout. Volumes and networks
# are listed by the project label of compose and by the name prefix of the
# project, so one compose would take as its own without that label counts too.
stack_owned() {
    local listing kind filter
    if ! listing=$(docker ps -a --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" --format '{{.ID}} {{.Label "litellm.e2e-owner"}}'); then
        echo "the containers of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so the stack stays" >&2
        return 1
    fi
    owned_rows container "${listing}" || return 1
    for kind in volume network; do
        for filter in "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" "name=${COMPOSE_PROJECT_NAME}_"; do
            if ! listing=$(docker "${kind}" ls --filter "${filter}" --format '{{.Name}} {{.Label "litellm.e2e-owner"}}'); then
                echo "the ${kind}s of the stack ${COMPOSE_PROJECT_NAME} could not be listed, so the stack stays" >&2
                return 1
            fi
            if [[ "${filter}" == name=* ]]; then
                listing=$(stack_prefixed "${listing}")
            fi
            owned_rows "${kind}" "${listing}" || return 1
        done
    done
}

# stack_finish <status>: the end of a runner, for its EXIT trap. The stack goes; a
# failed removal fails the run: a run that was green exits non-zero, a red one
# keeps its status.
stack_finish() {
    local status="${1:-0}"
    # a further INT or TERM neither ends the removal nor frees the lock before it ended
    trap - EXIT
    trap '' INT TERM
    if ! stack_down; then
        echo "FAIL  the stack ${COMPOSE_PROJECT_NAME} could not be removed" >&2
        [[ "${status}" -eq 0 ]] && status=1
    fi
    exit "${status}"
}

# stack_container <service>: prints the id of the one container of a service of
# the stack; anything but one 64-digit id fails with a message
stack_container() {
    local id
    if ! id=$(docker compose -f "${STACK_FILE}" ps -q "$1"); then
        echo "the containers of the service $1 could not be listed" >&2
        return 1
    fi
    if [[ ! "${id}" =~ ^[0-9a-f]{64}$ ]]; then
        echo "the service $1 has not exactly one container, compose printed «${id}»" >&2
        return 1
    fi
    echo "${id}"
}

# check_run_down <run>: removes the containers of one run of tests/with-image.sh,
# found by the owner and the label litellm.check-run of that run alone, by their
# ids; a listing that fails, a line that is no id, and a removal that fails all fail
check_run_down() {
    local ids id
    if ! ids=$(docker ps -a --no-trunc --quiet --filter "label=litellm.e2e-owner=${E2E_OWNER}" --filter "label=litellm.check-run=$1"); then
        echo "the containers of the check run $1 could not be listed" >&2
        return 1
    fi
    for id in ${ids}; do
        if [[ ! "${id}" =~ ^[0-9a-f]{64}$ ]]; then
            echo "the listing of the check run $1 printed «${id}», which is no container id" >&2
            return 1
        fi
        docker rm -fv "${id}" > /dev/null || return 1
    done
}

# images_down <tag>…: removes the images that exist; an image is absent only
# when the listing succeeded and printed nothing, so a failed listing and a
# failed removal both fail
images_down() {
    local image listing
    for image in "$@"; do
        if ! listing=$(docker image ls --quiet --filter "reference=${image}"); then
            echo "the image ${image} could not be looked up, so it stays" >&2
            return 1
        fi
        if [[ -n "${listing}" ]]; then
            docker image rm "${image}" > /dev/null || return 1
        fi
    done
    return 0
}

# stack_down: removes the stack of STACK_FILE with its volumes and then the
# images of this checkout, when the stack is this checkout's; a failed stack
# removal keeps the images, and a failed removal of the stack or of an image is
# the result
stack_down() {
    stack_owned || return 1
    docker compose -f "${STACK_FILE}" down --volumes --remove-orphans || return 1
    images_down "${STACK_IMAGES[@]}"
}
