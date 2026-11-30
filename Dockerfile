# the official LiteLLM image, published by BerriAI for amd64 and arm64; it
# brings Python, LiteLLM and the unprivileged user nonroot (uid 65532)
FROM ghcr.io/berriai/litellm:main-latest AS build
# the base image can end with an unprivileged user; the install steps run as root
USER root
COPY requirements.txt /tmp/mysubs/requirements.txt
# pip exists only for this install: the base image ships none, and the runtime
# stays as upstream built it
RUN --mount=type=cache,target=/root/.cache/pip,uid=0,gid=0 python -m ensurepip && python -m pip install --no-deps --require-hashes -r /tmp/mysubs/requirements.txt && python -m pip uninstall --yes pip
COPY files/mysubs_allowlist.py /usr/local/lib/mwaeckerlin/mysubs_allowlist.py
COPY files/siwc.py /usr/local/lib/mwaeckerlin/siwc.py
COPY files/config.yaml /etc/litellm/config.yaml
COPY --chmod=755 files/entrypoint.sh /usr/local/bin/mysubs-entrypoint
# the subscription credentials, owner only, and the UI copy LiteLLM writes when
# it runs without root
RUN install -d -o nonroot -g nonroot -m 700 /home/nonroot/.litellm /home/nonroot/.litellm/mysubs
RUN install -d -o nonroot -g nonroot -m 755 /var/lib/litellm /var/lib/litellm/ui /var/lib/litellm/assets
ENV PYTHONPATH=/usr/local/lib/mwaeckerlin \
    HOME=/home/nonroot \
    LITELLM_NON_ROOT=true \
    MYSUBS_PATH=/mysubs \
    MYSUBS_PROVIDERS=openai-codex,openai-siwc
USER nonroot
VOLUME /home/nonroot/.litellm/mysubs
EXPOSE 4000
HEALTHCHECK --interval=30s --timeout=10s --start-period=120s --retries=10 \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:4000/health/liveliness', timeout=5)"]
ENTRYPOINT ["/usr/local/bin/mysubs-entrypoint"]
CMD ["--config", "/etc/litellm/config.yaml", "--port", "4000"]

FROM build
