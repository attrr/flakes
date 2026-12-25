"""Repository discovery and lazy ctx evaluation via nix eval."""

from __future__ import annotations

import json
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class RepoState:
    flakes_root: Path
    ctx_root: Path
    flakes_ref: str
    ctx_ref: str
    ctx_dirty_or_unbumped: bool


def find_repo(start: Path | None = None) -> RepoState:
    """Locate flakes + ctx roots and decide whether to use `path:` flake refs."""
    cwd = (start or Path.cwd()).resolve()

    flakes_root: Path | None = None
    git_top = subprocess.run(
        ["git", "-C", str(cwd), "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
        check=False,
    )
    if git_top.returncode == 0 and git_top.stdout.strip():
        cand = Path(git_top.stdout.strip()).resolve()
        if (cand / "flake.nix").exists() and (cand / "ctx" / "flake.nix").exists():
            flakes_root = cand
        elif cand.name == "ctx" and (cand.parent / "flake.nix").exists():
            flakes_root = cand.parent

    if flakes_root is None:
        for d in (cwd, *cwd.parents):
            if (d / "flake.nix").exists() and (d / "ctx" / "flake.nix").exists():
                flakes_root = d
                break

    if flakes_root is None:
        raise RuntimeError(
            f"no flakes repository (flake.nix + ctx/flake.nix) found above {cwd}"
        )

    ctx_root = flakes_root / "ctx"

    ctx_status = subprocess.run(
        ["git", "-C", str(ctx_root), "status", "--porcelain"],
        capture_output=True,
        text=True,
        check=False,
    )
    ctx_dirty = ctx_status.returncode == 0 and bool(ctx_status.stdout.strip())

    sub_diff = subprocess.run(
        ["git", "-C", str(flakes_root), "diff", "--quiet", "--", "ctx"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    ctx_unbumped = sub_diff.returncode != 0

    ctx_ref = f"path:{ctx_root}" if ctx_dirty else str(ctx_root)
    if ctx_dirty or ctx_unbumped:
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
        ctx_dirty_or_unbumped=ctx_dirty or ctx_unbumped,
    )


def eval_hosts(repo: RepoState) -> dict[str, dict[str, Any]]:
    """Lazily evaluate host `metadata` and `deploy` fields from system-agnostic `ctx#cluster.hosts`."""
    # Project only needed fields so Nix never forces generators (which throw on pkgs).
    expr = (
        "builtins.mapAttrs (_: h: { "
        "metadata = { inherit (h.metadata) tags group provider; }; "
        "ssh = { inherit (h.ssh) user; }; "
        "inherit (h) deploy; "
        "})"
    )
    r = subprocess.run(
        [
            "nix",
            "eval",
            "--json",
            f"{repo.ctx_ref}#cluster.hosts",
            "--apply",
            expr,
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if r.returncode != 0:
        raise RuntimeError(
            f"nix eval {repo.ctx_ref}#cluster.hosts failed:\n{r.stderr.strip()}"
        )
    return json.loads(r.stdout)
