# the simulated OpenAI endpoints, the seed of the subscription volume and the
# HTTP client of the test, on the official LiteLLM image: Python with httpx and
# cryptography, without anything of the image under test
FROM ghcr.io/berriai/litellm:main-latest
# the base image now ends with an unprivileged user; the directories are made as root
USER root
COPY simulator.py seed.py request.py /simulator/
COPY fixtures/ /simulator/fixtures/
RUN install -d -o nonroot -g nonroot -m 755 /test-ca
RUN install -d -o nonroot -g nonroot -m 700 /home/nonroot/.litellm /home/nonroot/.litellm/mysubs
ENV HOME=/home/nonroot
USER nonroot
ENTRYPOINT ["python", "-I"]
CMD ["/simulator/simulator.py"]
