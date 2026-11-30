"""One HTTP request to the proxy under test, printed as `STATUS <code>` and the body.

Usage: request.py [--key | --token TOKEN] [--json] [--follow] [--ca FILE] [--data JSON | --form NAME=VALUE …]
                  [--wait SECONDS --until STATUS [--contains TEXT]] METHOD URL

--key sends LITELLM_E2E_MASTER_KEY as bearer token, --token another one,
--json asks for a JSON answer, --follow follows redirects on the same host, as
a Prometheus scrape does (`/metrics` answers 307 to `/metrics/`), --ca trusts
the certificates of that bundle (the simulator of the test stack), --data
sends a JSON body, --form one field of a form each. With --wait the request
is repeated until it answers STATUS (and its body carries TEXT), at most
SECONDS long: the proxy starts and loads the stored models in the background,
and no event of its own announces that it is done.

An answer that is not followed prints `LOCATION <address>` after the status,
and `ERROR <text>` when the address carries the `error` of the subscription
page, decoded as the page shows it.
"""

from __future__ import annotations

import argparse
import json
import os
import ssl
import sys
import time
import urllib.parse

import httpx


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--key", action="store_true")
    parser.add_argument("--token")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--follow", action="store_true")
    parser.add_argument("--ca")
    parser.add_argument("--data")
    parser.add_argument("--form", action="append", default=[])
    parser.add_argument("--wait", type=float, default=0.0)
    parser.add_argument("--until", type=int)
    parser.add_argument("--contains", default="")
    parser.add_argument("method")
    parser.add_argument("url")
    args = parser.parse_args()

    headers = {}
    if args.key:
        headers["Authorization"] = "Bearer " + os.environ["LITELLM_E2E_MASTER_KEY"]
    elif args.token:
        headers["Authorization"] = "Bearer " + args.token
    if args.json:
        headers["Accept"] = "application/json"
    body = json.loads(args.data) if args.data else None
    form = dict(field.split("=", 1) for field in args.form) or None

    deadline = time.monotonic() + args.wait
    while True:
        location = ""
        try:
            response = httpx.request(
                args.method,
                args.url,
                headers=headers,
                json=body,
                data=form,
                timeout=120,
                follow_redirects=args.follow,
                verify=ssl.create_default_context(cafile=args.ca) if args.ca else True,
            )
            status, text = response.status_code, response.text
            location = response.headers.get("location", "")
        except httpx.HTTPError as error:
            status, text = 0, f"{type(error).__name__}: {error}"
        done = args.until is None or (status == args.until and args.contains in text)
        if done or time.monotonic() >= deadline:
            print(f"STATUS {status}")
            if location:
                print(f"LOCATION {location}")
                error = urllib.parse.parse_qs(urllib.parse.urlsplit(location).query).get("error")
                if error:
                    print(f"ERROR {error[0]}")
            print(text)
            return 0
        time.sleep(2)


if __name__ == "__main__":
    sys.exit(main())
