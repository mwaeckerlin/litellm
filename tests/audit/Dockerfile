# pip-audit in a throwaway container over the requirements of the image, of
# the browser suite and over the packages the built image carries; the build
# fails when it reports a vulnerability
FROM python:3.12-slim
RUN pip install --no-cache-dir pip-audit
RUN useradd --create-home auditor
USER auditor
COPY --from=main requirements.txt /audit/image.txt
COPY --from=browser requirements.txt /audit/browser.txt
COPY --from=installed installed.txt /audit/installed.txt
# the pinned litellm-mysubs carries hashes
RUN pip-audit --disable-pip --require-hashes -r /audit/image.txt
RUN pip-audit -r /audit/browser.txt
# the packages of the image are exact versions already, so nothing is resolved
RUN pip-audit --no-deps --disable-pip -r /audit/installed.txt
