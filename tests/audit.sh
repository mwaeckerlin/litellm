#!/usr/bin/env bash
# Audit of the Python packages with pip-audit in a throwaway container, no
# cache, so the advisories are current:
#
#   - requirements.txt, the pinned litellm-mysubs with its hashes
#   - tests/e2e/browser/requirements.txt, the packages of the browser suite
#   - every package the built image carries, LiteLLM and its dependencies
#     included, listed from the image itself
#
# Needs the built image: `npm run build`. The audit image has a local name of
# this checkout and is removed at the end.
# Usage: tests/audit.sh [<image>]
set -uo pipefail
cd "$(dirname "$0")/.."

IMAGE="${1:-mwaeckerlin/litellm}"
AUDIT_IMAGE="litellm-audit-$(printf '%s' "${PWD}" | sha256sum | cut -c1-8)"
INSTALLED="$(mktemp -d)"
cleanup() {
    docker image rm "${AUDIT_IMAGE}" > /dev/null 2>&1
    rm -rf "${INSTALLED}"
}
trap cleanup EXIT

if ! docker image inspect "${IMAGE}" > /dev/null 2>&1; then
    echo "==> Audit results: ${IMAGE} is not built; run npm run build first"
    exit 1
fi
echo "==> Audit: pip-audit over requirements.txt, tests/e2e/browser/requirements.txt and the packages of ${IMAGE}"
# the metadata lists them, because the image carries no pip
if ! docker run --rm --network none --entrypoint python "${IMAGE}" -c \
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
