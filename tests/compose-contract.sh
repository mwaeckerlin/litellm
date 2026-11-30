#!/usr/bin/env bash
# Compose contract: the deployment wiring the stack promises.
#
#   - the compose file renders and builds exactly the image mwaeckerlin/litellm
#   - the volume of the credentials sits on the path litellm-mysubs writes,
#     the home of the image's user, and the Dockerfile declares that volume
#   - `npm run deploy` pushes every image the compose file builds, and the
#     workflow calls the shared build from the branch master
#   - every published port names its bind address, 127.0.0.1 by default
#
# Usage: tests/compose-contract.sh

set -uo pipefail
cd "$(dirname "$0")/.."

PASS=0
FAIL=0
declare -a FAILED_NAMES

_pass() { PASS=$((PASS + 1)); echo "  PASS  $1"; }
_fail() { FAIL=$((FAIL + 1)); FAILED_NAMES+=("$1"); echo "  FAIL  $1: $2"; }

echo "==> Compose contract: litellm stack wiring"

# the path litellm-mysubs writes credentials.json and models.json to:
# Path.home() / ".litellm" / "mysubs" with HOME of the image
DATA_PATH="/home/nonroot/.litellm/mysubs"

if ! CONFIG=$(docker compose config --format json 2>/dev/null); then
    _fail "compose_renders" "docker compose config failed"
else
    _pass "compose_renders"

    BUILT=$(python3 -c '
import json, sys
services = json.load(sys.stdin)["services"]
print(" ".join(sorted("{}={}".format(n, s.get("image")) for n, s in services.items() if "build" in s)))' <<< "${CONFIG}")
    if [[ "${BUILT}" == "litellm=mwaeckerlin/litellm" ]]; then
        _pass "builds_mwaeckerlin_litellm"
    else
        _fail "builds_mwaeckerlin_litellm" "built services: ${BUILT}"
    fi

    TARGETS=$(python3 -c '
import json, sys
service = json.load(sys.stdin)["services"]["litellm"]
print(" ".join("{}:{}:{}".format(v.get("type"), v.get("source"), v.get("target")) for v in service.get("volumes", [])))' <<< "${CONFIG}")
    if [[ "${TARGETS}" == "volume:mysubs:${DATA_PATH}" ]] \
        && grep -qx "VOLUME ${DATA_PATH}" Dockerfile \
        && grep -q "HOME=/home/nonroot" Dockerfile; then
        _pass "mysubs_volume_on_data_path"
    else
        _fail "mysubs_volume_on_data_path" "volumes: '${TARGETS}', Dockerfile VOLUME and HOME must name ${DATA_PATH}"
    fi

    # the keys reach the container as files under /run/secrets, never as values
    # of its environment, and the container runs as nonroot of the image
    WIRING=$(python3 -c '
import json, sys
service = json.load(sys.stdin)["services"]["litellm"]
env = service.get("environment") or {}
print(service.get("user"), env.get("LITELLM_MASTER_KEY_FILE"),
      sorted(name for name in ("LITELLM_MASTER_KEY", "DATABASE_URL", "UI_PASSWORD") if name in env),
      " ".join(sorted(secret["source"] for secret in service.get("secrets", []))))' <<< "${CONFIG}")
    if [[ "${WIRING}" == "65532:65532 /run/secrets/litellm_master_key [] database_url litellm_master_key ui_password" ]]; then
        _pass "secrets_from_files_as_nonroot"
    else
        _fail "secrets_from_files_as_nonroot" "user, master key file, secret values in the environment, secrets: ${WIRING}"
    fi

    # no capability, no new privileges, a read-only root file system with memory
    # file systems where LiteLLM writes: the settings the image contract starts
    # the image with (starts_read_only_without_capabilities)
    HARDENING=$(python3 -c '
import json, sys
service = json.load(sys.stdin)["services"]["litellm"]
print(service.get("cap_drop"), service.get("read_only"), service.get("security_opt"),
      sorted(entry.split(":")[0] for entry in service.get("tmpfs", [])))' <<< "${CONFIG}")
    if [[ "${HARDENING}" == "['ALL'] True ['no-new-privileges:true'] ['/home/nonroot/.cache', '/tmp', '/var/lib/litellm']" ]]; then
        _pass "service_hardened"
    else
        _fail "service_hardened" "cap_drop, read_only, security_opt, tmpfs: ${HARDENING}"
    fi

    DEPLOYED=$(python3 -c '
import json
words = json.load(open("package.json"))["scripts"].get("deploy", "").split()
print(" ".join(sorted(words[words.index("push") + 1:])) if words[:3] == ["docker", "compose", "push"] else "")')
    BUILT_NAMES=$(python3 -c '
import json, sys
services = json.load(sys.stdin)["services"]
print(" ".join(sorted(n for n, s in services.items() if "build" in s and s.get("image"))))' <<< "${CONFIG}")
    if [[ -n "${BUILT_NAMES}" && "${BUILT_NAMES}" == "${DEPLOYED}" ]]; then
        _pass "deploy_pushes_every_built_image"
    else
        _fail "deploy_pushes_every_built_image" "built: '${BUILT_NAMES}', deploy pushes: '${DEPLOYED}'"
    fi
fi

if grep -q 'uses: mwaeckerlin/scratch/.github/workflows/docker-image.yml@master' .github/workflows/docker.yml \
    && grep -q 'secrets: inherit' .github/workflows/docker.yml \
    && grep -qE '^\s+branches: \[master\]$' .github/workflows/docker.yml; then
    _pass "workflow_calls_shared_build"
else
    _fail "workflow_calls_shared_build" ".github/workflows/docker.yml does not call the shared docker-image workflow on master"
fi

# prints the entries of every `ports:` list of the YAML text on stdin
_ports() {
    awk '
        /^[[:space:]]*ports:[[:space:]]*$/ { match($0, /^[[:space:]]*/); indent = RLENGTH; inside = 1; next }
        inside && /^[[:space:]]*#/ { next }
        inside && /^[[:space:]]*-/ { match($0, /^[[:space:]]*/); if (RLENGTH > indent) { sub(/^[[:space:]]*-[[:space:]]*/, ""); print; next } }
        inside && /^[[:space:]]*$/ { next }
        { inside = 0 }
    '
}

# the entries that do not start with a bind address variable defaulting to
# the loopback address
_open_ports() {
    grep -v -E '^"?\$\{[A-Z_]*BIND_ADDRESS:-127\.0\.0\.1\}:'
}

PORTS=$(_ports < docker-compose.yml)
OPEN=$(_open_ports <<< "${PORTS}")
if [[ -z "${PORTS}" ]]; then
    _fail "port_on_loopback" "no published port found in docker-compose.yml"
elif [[ -n "${OPEN}" ]]; then
    _fail "port_on_loopback" "published without a bind address on 127.0.0.1: $(echo ${OPEN})"
else
    _pass "port_on_loopback"
fi

# the detection itself: an entry without a bind address must be found
if [[ -n "$(printf 'services:\n  x:\n    ports:\n      - 8080:8080\n' | _ports | _open_ports)" ]]; then
    _pass "selftest_open_port_detected"
else
    _fail "selftest_open_port_detected" "an entry without a bind address was not found"
fi

echo ""
echo "==> Compose contract results: ${PASS} passed, ${FAIL} failed"
if [[ ${FAIL} -gt 0 ]]; then
    echo "==> Failed contracts: ${FAILED_NAMES[*]}"
    exit 1
fi
