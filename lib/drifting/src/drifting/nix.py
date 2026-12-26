"""Nix flake discovery, cluster queries, and `vars` CLI delegation."""

from __future__ import annotations

import json
import platform
import shutil
import subprocess
from functools import cache
from pathlib import Path


@cache
def system() -> str:
    """The admin machine's Nix system string."""
    arch = platform.machine()
    sys_name = platform.system().lower()
    if arch in ("x86_64", "aarch64") and sys_name in ("linux", "darwin"):
        return f"{arch}-{sys_name}"
    return subprocess.run(
        ["nix", "eval", "--raw", "--impure", "--expr", "builtins.currentSystem"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


def find_root(start: Path) -> Path:
    """Locate the ctx repository root from inside ctx or its parent flakes repo."""
    for d in (start, start / "ctx", *start.parents):
        if (d / ".sops.yaml").exists() and (d / "flake.nix").exists():
            return d
    raise RuntimeError(f"no ctx root (.sops.yaml + flake.nix) above {start}")


def find_flakes_root(ctx_root: Path) -> Path | None:
    """Return the enclosing flakes repo root when ctx is a submodule inside it."""
    parent = ctx_root.parent
    if ctx_root.name == "ctx" and (parent / "flake.nix").exists():
        return parent
    return None


def cluster_hosts(root: Path, apply_expr: str) -> dict[str, dict]:
    """Lazily evaluate system-agnostic ctx#cluster.hosts via a Nix --apply projection."""
    r = subprocess.run(
        ["nix", "eval", "--json", f"{root}#cluster.hosts", "--apply", apply_expr],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        raise RuntimeError(f"nix eval failed:\n{r.stderr.strip()}")
    return json.loads(r.stdout)


def run_vars(ctx_root: Path, *args: str) -> None:
    """Invoke the `vars` CLI against `ctx_root`."""
    exe = shutil.which("vars")
    cmd = (
        [exe, *args, "-C", str(ctx_root)]
        if exe
        else ["nix", "run", f"{ctx_root}#vars", "--", *args, "-C", str(ctx_root)]
    )
    subprocess.run(cmd, check=True)
