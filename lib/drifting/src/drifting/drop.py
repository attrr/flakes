"""Remove host(s) from ctx (and parent flakes), clean vars/.sops.yaml, and redeploy downstream."""

from __future__ import annotations

import re
import shutil
import subprocess
from pathlib import Path

import click

from .deploy import deploy_downstream
from .nix import cluster_hosts, find_flakes_root, find_root, run_vars

_DROP_HOSTS_EXPR = """
builtins.mapAttrs (_: h: {
  metadata = {
    inherit (h.metadata) tags group;
  };
  services = {
    exitnode = h.services.exitnode.enable;
    telemetry = h.services.telemetry.enable;
    sing-box = h.services.sing-box.enable;
    telemetry-relay = h.services.telemetry.relay.enable;
  };
})
""".strip()


def find_ctx_host_dirs(ctx_root: Path) -> dict[str, Path]:
    """Mirror `findNestedHosts` in ctx/modules/cluster/default.nix."""
    found: dict[str, Path] = {}

    def walk(directory: Path) -> None:
        if not directory.is_dir():
            return
        for child in sorted(directory.iterdir()):
            if not child.is_dir() or child.name == "shared":
                continue
            if (child / "default.nix").exists() or (child / "facts.json").exists():
                found[child.name] = child
            else:
                walk(child)

    walk(ctx_root / "hosts")
    return found


def find_flakes_host_paths(flakes_root: Path, name: str) -> list[Path]:
    paths: list[Path] = []
    for candidate in (
        flakes_root / "hosts" / "drifting" / name,
        flakes_root / "hosts" / name,
        flakes_root / "bootstrap" / "rescue" / "hosts" / f"{name}.nix",
    ):
        if candidate.exists():
            paths.append(candidate)
    return paths


def find_cross_references(
    ctx_root: Path,
    drop_names: set[str],
    all_host_dirs: dict[str, Path],
) -> list[tuple[str, str]]:
    """Find remaining ctx host configs referencing `hosts.<name>` for any dropped host."""
    if not drop_names:
        return []
    pattern = re.compile(
        r"(?<![a-zA-Z0-9_-])hosts\.("
        + "|".join(re.escape(n) for n in sorted(drop_names))
        + r")(?![a-zA-Z0-9_-])"
    )
    refs: list[tuple[str, str]] = []
    seen: set[tuple[str, str]] = set()
    for owner, hdir in sorted(all_host_dirs.items()):
        if owner in drop_names:
            continue
        for nix_file in sorted(hdir.rglob("*.nix")):
            text = nix_file.read_text(encoding="utf-8", errors="replace")
            for match in pattern.finditer(text):
                entry = (str(nix_file.relative_to(ctx_root)), match.group(0))
                if entry not in seen:
                    seen.add(entry)
                    refs.append(entry)
    return refs


def _compute_downstream(hosts: dict[str, dict], drop_names: set[str]) -> list[str]:
    dropped_exitnode = any(hosts[n]["services"]["exitnode"] for n in drop_names)
    dropped_telemetry = any(hosts[n]["services"]["telemetry"] for n in drop_names)
    targets: set[str] = set()
    for name, h in hosts.items():
        if name in drop_names:
            continue
        if dropped_exitnode and h["services"]["sing-box"]:
            targets.add(name)
        if dropped_telemetry and h["services"]["telemetry-relay"]:
            targets.add(name)
    return sorted(targets)


def _remove_path(p: Path) -> None:
    if p.is_dir() and not p.is_symlink():
        shutil.rmtree(p)
    else:
        p.unlink()


def drop_hosts(
    *,
    root: Path,
    names: tuple[str, ...],
    no_downstream: bool,
    yes: bool,
    dry_run: bool,
    force: bool = False,
    drifting_only: bool = False,
) -> None:
    ctx_root = find_root(root.resolve())
    flakes_root = find_flakes_root(ctx_root)
    hosts = cluster_hosts(ctx_root, _DROP_HOSTS_EXPR)
    host_dirs = find_ctx_host_dirs(ctx_root)
    unique_names = list(dict.fromkeys(names))
    drop_set = set(unique_names)

    for name in unique_names:
        h = hosts.get(name)
        if h is None:
            raise click.ClickException(f"unknown host '{name}'")
        if drifting_only and "drifting" not in h["metadata"]["tags"]:
            raise click.ClickException(f"refusing to drop non-drifting host '{name}'")

    refs = find_cross_references(ctx_root, drop_set, host_dirs)
    if refs and not force:
        details = "\n".join(f"  - {rel}: references `{expr}`" for rel, expr in refs)
        raise click.ClickException(
            f"other ctx hosts still reference host(s) being dropped:\n{details}\n"
            "update those references first (or pass --force)"
        )

    ctx_paths: list[Path] = []
    flakes_paths: list[Path] = []
    for name in unique_names:
        hdir = host_dirs.get(name)
        if hdir is not None and hdir.exists():
            ctx_paths.append(hdir)
        vdir = ctx_root / "vars" / "hosts" / name
        if vdir.exists():
            ctx_paths.append(vdir)
        if flakes_root is not None:
            flakes_paths.extend(find_flakes_host_paths(flakes_root, name))

    downstream = _compute_downstream(hosts, drop_set) if not no_downstream else []

    if dry_run:
        for p in ctx_paths + flakes_paths:
            click.echo(f"[dry-run] rm -rf {p}")
        click.echo("[dry-run] re-sync .sops.yaml & rekey vars")
        if downstream:
            click.echo(f"[dry-run] deploy downstream: {', '.join(downstream)}")
        return

    if not yes:
        desc = ", ".join(
            f"{n} ({hosts[n]['metadata']['group'] or 'no-group'})" for n in unique_names
        )
        click.confirm(f"Drop host(s): {desc}?", abort=True)

    for p in ctx_paths + flakes_paths:
        _remove_path(p)
        click.secho(f"[ok]   removed {p}", err=True, fg="green")

    if ctx_paths:
        subprocess.run(
            [
                "git",
                "-C",
                str(ctx_root),
                "add",
                "-A",
                "--",
                *(str(p.relative_to(ctx_root)) for p in ctx_paths),
            ],
            check=True,
        )
    if flakes_paths and flakes_root is not None:
        subprocess.run(
            [
                "git",
                "-C",
                str(flakes_root),
                "add",
                "-A",
                "--",
                *(str(p.relative_to(flakes_root)) for p in flakes_paths),
            ],
            check=True,
        )

    run_vars(ctx_root, "rekey")

    if downstream:
        if flakes_root is None:
            raise click.ClickException(
                "cannot deploy downstream: parent flakes repo not found"
            )
        deploy_downstream(ctx_root, flakes_root, targets=downstream)


@click.command(name="drop")
@click.option("-C", "--root", type=click.Path(path_type=Path), default=".")
@click.argument("names", nargs=-1, required=True)
@click.option("--no-downstream", is_flag=True, help="Skip deploying downstream hosts")
@click.option(
    "-f",
    "--force",
    is_flag=True,
    help="Proceed even if other ctx hosts reference target",
)
@click.option("-y", "--yes", is_flag=True, help="Do not prompt for confirmation")
@click.option(
    "-n",
    "--dry-run",
    is_flag=True,
    help="Show what would be removed without changing anything",
)
def cmd_drop(
    root: Path,
    names: tuple[str, ...],
    no_downstream: bool,
    force: bool,
    yes: bool,
    dry_run: bool,
) -> None:
    """Remove host(s) from ctx/flakes, clean vars/.sops.yaml, and redeploy downstream.

    \b
    Example:
      drop host-a
      drop host-a host-b -y
    """
    drop_hosts(
        root=root,
        names=names,
        no_downstream=no_downstream,
        yes=yes,
        dry_run=dry_run,
        force=force,
        drifting_only=False,
    )


def main() -> None:
    cmd_drop()
