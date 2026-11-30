#!/bin/sh
# Starts LiteLLM after reading its secrets from files and refusing a
# configuration that loads litellm-mysubs directly, which would bypass the
# provider allowlist of MYSUBS_PROVIDERS.
set -eu

refuse() {
    echo "litellm: $*" >&2
    exit 1
}

# NAME_FILE names a file, a Docker secret, whose content becomes NAME; a value
# in the environment of the container is readable by everyone who can inspect
# it. The value itself is never printed.
for name in LITELLM_MASTER_KEY DATABASE_URL UI_PASSWORD GENERIC_CLIENT_SECRET; do
    eval "file=\${${name}_FILE:-}"
    [ -n "${file}" ] || continue
    eval "direct=\${${name}:-}"
    [ -z "${direct}" ] || refuse "${name} and ${name}_FILE are both set; set one of them"
    [ -f "${file}" ] && [ -r "${file}" ] || refuse "${name}_FILE names ${file}, which cannot be read"
    value=$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "${file}") || refuse "${name}_FILE names ${file}, which cannot be read"
    [ -n "${value}" ] || refuse "${name}_FILE names ${file}, which is empty"
    export "${name}=${value}"
    unset "${name}_FILE"
done

config="${CONFIG_FILE_PATH:-${LITELLM_CONFIG:-}}"
previous=""
for argument in "$@"; do
    case "${previous}" in
        --config | -c) config="${argument}" ;;
    esac
    case "${argument}" in
        --config=*) config="${argument#--config=}" ;;
    esac
    previous="${argument}"
done

# every line that is not a comment, and on it the module name as a whole word
if [ -n "${config}" ] && [ -f "${config}" ] \
    && grep -v '^[[:space:]]*#' "${config}" | grep -Eq '(^|[^A-Za-z0-9_])litellm_mysubs([^A-Za-z0-9_]|$)'; then
    refuse "${config} names litellm_mysubs in litellm_settings.callbacks, which bypasses MYSUBS_PROVIDERS; name mysubs_allowlist.proxy_handler_instance instead"
fi

# the entrypoint of the official image, at the place of its current release first
# and at the place of the earlier ones second
for upstream in /app/docker-entrypoint.sh /app/docker/prod_entrypoint.sh; do
    [ -x "${upstream}" ] && exec "${upstream}" "$@"
done
refuse "the base image has none of /app/docker-entrypoint.sh and /app/docker/prod_entrypoint.sh"
