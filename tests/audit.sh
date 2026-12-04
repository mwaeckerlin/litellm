#!/usr/bin/env bash
# Audit of the Python packages with pip-audit in a throwaway container, no
# cache, so the advisories are current:
#
#   - requirements.txt, litellm-mysubs and semver 3.1.3 or newer, resolved to
#     their latest releases
#   - tests/e2e/browser/requirements.txt, the packages of the browser suite
#   - every package the built image carries, LiteLLM and its dependencies
#     included, listed from the image itself
#
# The image comes from tests/with-image.sh: `npm run test:audit`. The audit
# image has a local name of this checkout and is removed at the end; a removal
# that fails turns a passed audit red, a failed audit keeps its status.
# Usage: tests/audit.sh <image>
set -uo pipefail
cd "$(dirname "$0")/.."
source tests/stack.sh

IMAGE="${1:?usage: tests/audit.sh <image>, run through npm run test:audit}"
AUDIT_IMAGE="litellm-audit-${E2E_OWNER}"
INSTALLED="$(mktemp -d)"
cleanup() {
    local status=$?
    # an INT or TERM does not end the removal of the audit image
    trap - EXIT
    trap '' INT TERM
    rm -rf "${INSTALLED}"
    if ! images_down "${AUDIT_IMAGE}"; then
        echo "==> Audit results: the audit image ${AUDIT_IMAGE} could not be removed" >&2
        [[ ${status} -ne 0 ]] || status=1
    fi
    exit "${status}"
}
trap cleanup EXIT

if ! docker image inspect "${IMAGE}" > /dev/null 2>&1; then
    echo "==> Audit results: ${IMAGE} is not built; run the audit through npm run test:audit"
    exit 1
fi
echo "==> Audit: pip-audit over requirements.txt, tests/e2e/browser/requirements.txt and the packages of ${IMAGE}"
# the metadata lists them, because the image carries no pip
# labelled like the containers of the image contract, so the cleanup of
# tests/with-image.sh finds it also after an interruption
if ! docker run --rm --label "claude.machine-run=${PACTA_LOCK_HOLDER_MACHINE:-}" --label "litellm.e2e-owner=${E2E_OWNER}" \
    --label "litellm.check-run=${E2E_CHECK_RUN:-}" --network none --entrypoint python "${IMAGE}" -c \
    'import importlib.metadata as m; print("\n".join(sorted({d.metadata["Name"] + "==" + d.version for d in m.distributions()})))' \
    > "${INSTALLED}/installed.txt"; then
    echo "==> Audit results: the packages of ${IMAGE} could not be listed"
    exit 1
fi
echo "        packages in the image: $(wc -l < "${INSTALLED}/installed.txt")"

if docker build --no-cache --progress=plain \
        --build-context main=. --build-context browser=tests/e2e/browser --build-context installed="${INSTALLED}" \
        -f tests/audit/Dockerfile -t "${AUDIT_IMAGE}" tests/audit; then
    echo "==> Audit results: no vulnerability reported"
else
    echo "==> Audit results: pip-audit reported a vulnerability or failed, see above"
    exit 1
fi
