#!/usr/bin/env python3
"""GET-only signed OVH API client for tests/smoke.sh.

Usage: ovh-api-get.py /cloud/project/<id>/...

Reads the variables the Terraform provider reads: OVH_ENDPOINT (ovh-eu,
ovh-ca, ovh-us or a base URL), OVH_APPLICATION_KEY, OVH_APPLICATION_SECRET
and OVH_CONSUMER_KEY. Prints the JSON body. Exits 4 on HTTP 404 and 1 on any
other error. It sends GET requests only, so it can never change anything.
"""
import hashlib
import os
import sys
import urllib.error
import urllib.request

ENDPOINTS = {
    "ovh-eu": "https://eu.api.ovh.com/1.0",
    "ovh-ca": "https://ca.api.ovh.com/1.0",
    "ovh-us": "https://api.us.ovhcloud.com/1.0",
}


def main() -> None:
    if len(sys.argv) != 2 or not sys.argv[1].startswith("/"):
        sys.exit("usage: ovh-api-get.py /cloud/project/<id>/...")
    base = ENDPOINTS.get(os.environ["OVH_ENDPOINT"], os.environ["OVH_ENDPOINT"])
    app_key = os.environ["OVH_APPLICATION_KEY"]
    app_secret = os.environ["OVH_APPLICATION_SECRET"]
    consumer_key = os.environ["OVH_CONSUMER_KEY"]
    url = base + sys.argv[1]
    timestamp = urllib.request.urlopen(base + "/auth/time", timeout=10).read().decode().strip()
    signed = "+".join([app_secret, consumer_key, "GET", url, "", timestamp])
    request = urllib.request.Request(url, headers={
        "X-Ovh-Application": app_key,
        "X-Ovh-Consumer": consumer_key,
        "X-Ovh-Timestamp": timestamp,
        "X-Ovh-Signature": "$1$" + hashlib.sha1(signed.encode()).hexdigest(),
    })
    try:
        sys.stdout.write(urllib.request.urlopen(request, timeout=30).read().decode())
    except urllib.error.HTTPError as error:
        sys.stderr.write(f"HTTP {error.code} {error.read().decode()}\n")
        sys.exit(4 if error.code == 404 else 1)


if __name__ == "__main__":
    main()
