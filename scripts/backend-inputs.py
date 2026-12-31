#!/usr/bin/env python3
"""Identify builds eligible to reuse the previous signed Flock service."""

import hashlib
import json
from pathlib import Path
import subprocess

def output(*args):
    return subprocess.check_output(args)

package = json.loads(output("swift", "package", "--disable-keychain", "--disable-netrc", "describe", "--type", "json"))
paths = {Path(name) for name in (
    "Package.swift", "Package.resolved", "scripts/backend-inputs.py",
    "scripts/package-flock.sh", "scripts/bundle-flock.sh", "scripts/flock-installation.sh",
)}
targets = [t for t in package["targets"] if "flockd" in t.get("product_memberships", [])]
if not any(t["name"] == "flockd" for t in targets):
    raise SystemExit("flockd: missing Swift package product")

for target in targets:
    root = Path(target["path"])
    paths.update(p for p in root.rglob("*") if p.is_file())

digest = hashlib.sha256()
for command in (("swift", "--version"), ("xcodebuild", "-version"),
                ("xcrun", "--sdk", "macosx", "--show-sdk-build-version"), ("uname", "-m")):
    digest.update(output(*command))
for path in sorted(paths):
    digest.update(path.as_posix().encode() + b"\0")
    digest.update(hashlib.sha256(path.read_bytes()).digest())
print(digest.hexdigest())
