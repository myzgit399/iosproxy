#!/usr/bin/env python3
"""Push a set of files to GitHub via the API using the locally stored git credential.

Usage: python push_files.py "commit message" path1 path2 ...
Never prints the credential.
"""
import base64
import json
import os
import subprocess
import sys
import urllib.request

REPO = "myzgit399/iosproxy"
API = f"https://api.github.com/repos/{REPO}"


def token() -> str:
    out = subprocess.run(["git", "credential", "fill"], input="protocol=https\nhost=github.com\n\n",
                         capture_output=True, text=True, check=True).stdout
    for line in out.splitlines():
        if line.startswith("password="):
            return line.split("=", 1)[1]
    raise SystemExit("no credential password found")


def call(tok: str, path: str, method: str = "GET", payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(API + path, data=data, method=method, headers={
        "Authorization": f"Bearer {tok}",
        "Accept": "application/vnd.github+json",
        "User-Agent": "hermes",
    })
    with urllib.request.urlopen(req, timeout=120) as resp:
        return json.load(resp)


def main() -> None:
    message = sys.argv[1]
    files = sys.argv[2:]
    tok = token()

    head = call(tok, "/git/ref/heads/main")["object"]["sha"]
    parent = call(tok, f"/git/commits/{head}")

    tree = []
    for path in files:
        with open(path, "rb") as fh:
            blob = call(tok, "/git/blobs", "POST", {
                "content": base64.b64encode(fh.read()).decode(),
                "encoding": "base64",
            })
        tree.append({"path": path, "mode": "100644", "type": "blob", "sha": blob["sha"]})

    new_tree = call(tok, "/git/trees", "POST", {
        "base_tree": parent["tree"]["sha"],
        "tree": tree,
    })
    commit = call(tok, "/git/commits", "POST", {
        "message": message,
        "tree": new_tree["sha"],
        "parents": [head],
    })
    call(tok, "/git/refs/heads/main", "POST", {"sha": commit["sha"], "force": False})
    print("pushed", commit["sha"][:12])


if __name__ == "__main__":
    main()
