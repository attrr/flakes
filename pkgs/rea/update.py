#!/usr/bin/env python3
import json
import os
import re
import subprocess
import urllib.request

DIR = os.path.dirname(os.path.abspath(__file__))
SOURCES = os.path.join(DIR, "sources.json")
DUMMY = "sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="


def write_sources(data):
    with open(SOURCES, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")


with urllib.request.urlopen(
    "https://registry.npmjs.org/rea-agents/latest", timeout=30
) as r:
    latest = json.loads(r.read().decode("utf-8"))

old_raw = open(SOURCES, encoding="utf-8").read() if os.path.exists(SOURCES) else None
if old_raw is not None and json.loads(old_raw).get("version") == latest["version"]:
    print(f"[update] rea already at {latest['version']}")
    raise SystemExit(0)

data = {
    "version": latest["version"],
    "url": latest["dist"]["tarball"],
    "hash": latest["dist"]["integrity"],
    "npmDepsHash": DUMMY,
}
write_sources(data)

try:
    proc = subprocess.run(
        ["nix", "build", "--no-link", ".#rea"],
        cwd=os.path.join(DIR, "../.."),
        text=True,
        capture_output=True,
    )
    m = re.search(r"got:\s+(sha256-\S+)", proc.stderr)
    if not m:
        raise SystemExit(proc.stderr)
    data["npmDepsHash"] = m.group(1)
    write_sources(data)
except BaseException:
    if old_raw is not None:
        with open(SOURCES, "w", encoding="utf-8") as f:
            f.write(old_raw)
    raise
print(f"[update] rea -> {data['version']}")
