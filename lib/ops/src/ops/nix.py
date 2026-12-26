"""Shared Nix flake discovery, lazy ctx evaluation, git staging, and `vars` delegation."""

from __future__ import annotations

import json
import platform
import shutil
import subprocess
from dataclasses import dataclass
from functools import cache
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class RepoState:
    flakes_root: Path
    ctx_root: Path
    flakes_ref: str
    ctx_ref: str
    ctx_dirty_or_unbumped: bool


@cache
def system() -> str:
    """Return the admin machine's Nix system string."""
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


def find_ctx_root(start: Path | None = None) -> Path:
    """Locate the ctx repository root from inside ctx or anywhere inside its parent flakes repo."""
    cwd = (start or Path.cwd()).resolve()
    for d in (cwd, *cwd.parents):
        for cand in (d, d / "ctx"):
            if (cand / ".sops.yaml").exists() and (cand / "flake.nix").exists():
                return cand
    raise RuntimeError(f"no ctx root (.sops.yaml + flake.nix) above {cwd}")


def find_flakes_root(ctx_root: Path) -> Path | None:
    """Return the enclosing flakes repo root when ctx is a submodule inside it."""
    parent = ctx_root.parent
    if ctx_root.name == "ctx" and (parent / "flake.nix").exists():
        return parent
    return None


def ctx_has_changes(ctx_root: Path, flakes_root: Path | None = None) -> bool:
    """Return True if ctx has uncommitted changes or an unbumped submodule pointer."""
    st = subprocess.run(
        ["git", "-C", str(ctx_root), "status", "--porcelain"],
        capture_output=True,
        text=True,
        check=False,
    )
    if st.returncode == 0 and st.stdout.strip():
        return True
    if flakes_root is not None:
        diff = subprocess.run(
            ["git", "-C", str(flakes_root), "diff", "--quiet", "HEAD", "--", "ctx"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if diff.returncode != 0:
            return True
    return False


def find_repo(start: Path | None = None) -> RepoState:
    """Locate flakes + ctx roots and decide whether to use `path:` flake refs."""
    cwd = (start or Path.cwd()).resolve()
    ctx_root = find_ctx_root(cwd)
    flakes_root = find_flakes_root(ctx_root)
    if flakes_root is None:
        raise RuntimeError(
            f"no flakes repository (flake.nix + ctx/flake.nix) found above {cwd}"
        )

    dirty_ctx = ctx_has_changes(ctx_root)
    unbumped = (
        subprocess.run(
            ["git", "-C", str(flakes_root), "diff", "--quiet", "HEAD", "--", "ctx"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        ).returncode
        != 0
    )
    dirty_or_unbumped = dirty_ctx or unbumped
    ctx_ref = f"path:{ctx_root}" if dirty_ctx else str(ctx_root)
    if dirty_or_unbumped:
        flakes_ref = f"path:{flakes_root}"
    elif flakes_root == cwd:
        flakes_ref = "."
    else:
        flakes_ref = str(flakes_root)

    return RepoState(
        flakes_root=flakes_root,
        ctx_root=ctx_root,
        flakes_ref=flakes_ref,
        ctx_ref=ctx_ref,
        ctx_dirty_or_unbumped=dirty_or_unbumped,
    )


def eval_cluster_hosts(ctx_root: Path, apply_expr: str) -> dict[str, dict[str, Any]]:
    """Lazily evaluate system-agnostic ctx#cluster.hosts via a Nix --apply projection."""
    ref = f"path:{ctx_root}" if ctx_has_changes(ctx_root) else str(ctx_root)
    r = subprocess.run(
        ["nix", "eval", "--json", f"{ref}#cluster.hosts", "--apply", apply_expr],
        capture_output=True,
        text=True,
        check=False,
    )
    if r.returncode != 0:
        raise RuntimeError(f"nix eval {ref}#cluster.hosts failed:\n{r.stderr.strip()}")
    return json.loads(r.stdout)


def git_stage(
    repo: Path, paths: list[Path], *, removals_only_if_tracked: bool = False
) -> None:
    """Stage paths in `repo`, optionally skipping untracked deleted paths."""
    rels: list[str] = []
    for p in paths:
        rel = str(p.relative_to(repo))
        if removals_only_if_tracked:
            chk = subprocess.run(
                ["git", "-C", str(repo), "ls-files", "--", rel],
                capture_output=True,
                text=True,
                check=False,
            )
            if chk.returncode != 0 or not chk.stdout.strip():
                continue
        rels.append(rel)
    if not rels:
        return
    flags = ["add", "-A", "--"] if removals_only_if_tracked else ["add", "--"]
    subprocess.run(["git", "-C", str(repo), *flags, *rels], check=True)


def run_vars(ctx_root: Path, *args: str) -> None:
    """Invoke the `vars` CLI against `ctx_root`."""
    exe = shutil.which("vars")
    ref = f"path:{ctx_root}" if ctx_has_changes(ctx_root) else str(ctx_root)
    cmd = (
        [exe, *args, "-C", str(ctx_root)]
        if exe
        else ["nix", "run", f"{ref}#vars", "--", *args, "-C", str(ctx_root)]
    )
    subprocess.run(cmd, check=True)
