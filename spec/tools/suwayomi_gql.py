#!/usr/bin/env python3
"""Minimal Suwayomi GraphQL probe.

Cloudflare's Browser Integrity Check rejects Python's TLS fingerprint with
`error code: 1010`, so requests are made through curl. Credentials come from
BASE_URL / AUTH_USER / AUTH_PASS in the environment.
"""
import json, os, subprocess, sys

BASE = os.environ["BASE_URL"].rstrip("/")
USER = os.environ["AUTH_USER"]
PASS = os.environ["AUTH_PASS"]


def gql(query: str, variables: dict | None = None) -> dict:
    body = json.dumps({"query": query, "variables": variables or {}})
    proc = subprocess.run(
        ["curl", "-sS", "-m", "300", "-u", f"{USER}:{PASS}",
         "-X", "POST", f"{BASE}/api/graphql",
         "-H", "Content-Type: application/json",
         "-A", "ZenOS/0.1 (KOReader)",
         "--data-binary", body],
        capture_output=True, text=True)
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError:
        return {"error": "non-json response", "stdout": proc.stdout[:2000], "stderr": proc.stderr[:500]}


if __name__ == "__main__":
    print(json.dumps(gql(sys.stdin.read()), indent=1))
