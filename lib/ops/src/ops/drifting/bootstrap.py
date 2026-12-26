"""Streaming container-minimal bootstrap and downstream deployment helpers."""

from __future__ import annotations

import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

import click

from ..nix import ctx_has_changes, system
from ..ssh import SshSession, Target, ephemeral_ssh_opts
from .manifest import downstream_hosts, load_hosts

_TAKEOVER_SCRIPT = """
set -eu
PATH="$PATH:/sbin:/usr/sbin"
if tar --help 2>&1 | grep -q -- --numeric-owner; then
  tar -xzpf - -C / --numeric-owner
else
  tar -xzpf - -C /
fi
mkdir -p /sbin /lib/systemd /usr/sbin /usr/lib/systemd
ln -sfn /nix/var/nix/profiles/system/init /sbin/init
ln -sfn /nix/var/nix/profiles/system/init /lib/systemd/systemd
ln -sfn /nix/var/nix/profiles/system/init /usr/sbin/init
ln -sfn /nix/var/nix/profiles/system/init /usr/lib/systemd/systemd
sync
nohup sh -c 'sleep 1; command -v reboot >/dev/null 2>&1 && reboot || /sbin/reboot || /usr/sbin/reboot' >/dev/null 2>&1 </dev/null &
""".strip()


def deploy_hosts(
    flakes_root: Path, targets: list[str], *, label: str = "deploying"
) -> None:
    if not targets:
        return
    click.secho(f"[step] {label} ({', '.join(targets)})...", err=True, fg="cyan")
    exe = shutil.which("deploy-fleet")
    cmd = [exe, *targets] if exe else [sys.executable, "-m", "ops.deploy.cli", *targets]
    r = subprocess.run(cmd, cwd=flakes_root)
    if r.returncode != 0:
        raise click.ClickException(f"{label} failed with exit code {r.returncode}")


def deploy_downstream(
    ctx_root: Path,
    flakes_root: Path,
    targets: list[str] | None = None,
) -> None:
    if targets is None:
        targets = downstream_hosts(load_hosts(ctx_root))
    deploy_hosts(flakes_root, targets, label="deploying downstream")


def _build_bootstrap_image(ctx_root: Path, flakes_root: Path, name: str) -> Path:
    attr = f"legacyPackages.{system()}.bootstrap.images.{name}"
    refs = (
        [f"path:{flakes_root}#{attr}"]
        if ctx_has_changes(ctx_root, flakes_root)
        else [f"{flakes_root}#{attr}", f"path:{flakes_root}#{attr}"]
    )
    build: subprocess.CompletedProcess[str] | None = None
    for idx, ref in enumerate(refs):
        build = subprocess.run(
            ["nix", "build", "--no-link", "--print-out-paths", ref],
            capture_output=True,
            text=True,
        )
        if build.returncode == 0:
            return Path(build.stdout.strip().splitlines()[-1]) / "bin" / f"{name}-image"
        if idx == 0 and len(refs) > 1 and "does not provide attribute" in build.stderr:
            click.secho(
                f"[warn] {attr} not found in git flake; retrying with path:{flakes_root}...",
                err=True,
                fg="yellow",
            )
            continue
        break
    assert build is not None
    raise click.ClickException(f"bootstrap image build failed:\n{build.stderr.strip()}")


def _post_reboot_ssh_args(
    ctx_root: Path,
    name: str,
    target: Target,
    extra_args: list[str] | None = None,
) -> list[str]:
    """Build SSH args to reach the newly booted NixOS/finix host without requiring ~/.ssh/config."""
    ssh_cfg = (load_hosts(ctx_root).get(name) or {}).get("ssh") or {}
    post_target = Target(
        user=ssh_cfg.get("user") or "sysadm",
        host=ssh_cfg.get("address") or target.host,
        port=ssh_cfg.get("external-port") or target.port,
    )
    opts = ephemeral_ssh_opts(
        post_target, extra_args=extra_args, quiet=True, connect_timeout=10
    )
    return [
        *opts,
        "-o",
        "BatchMode=yes",
        "--",
        f"{post_target.user}@{post_target.host}",
    ]


def run_bootstrap_push(
    *,
    ctx_root: Path,
    flakes_root: Path,
    name: str,
    target: Target,
    session: SshSession | None,
    extra_args: list[str] | None = None,
    wait: bool,
    downstream: bool,
) -> None:
    click.secho(f"[step] building bootstrap image for {name}...", err=True, fg="cyan")
    image_bin = _build_bootstrap_image(ctx_root, flakes_root, name)

    ssh_opts = ephemeral_ssh_opts(
        target,
        extra_args=extra_args,
        control_path=session.control_path if session is not None else None,
        quiet=True,
    )
    ssh_cmd = ["ssh", *ssh_opts, "--", f"{target.user}@{target.host}", _TAKEOVER_SCRIPT]

    click.secho(
        f"[step] streaming closure + identity to {target.user}@{target.host}:{target.port}...",
        err=True,
        fg="cyan",
    )
    img_proc = subprocess.Popen([str(image_bin), "--stdout"], stdout=subprocess.PIPE)
    assert img_proc.stdout is not None
    ssh_proc: subprocess.Popen[bytes] | None = None
    try:
        ssh_proc = subprocess.Popen(ssh_cmd, stdin=img_proc.stdout)
        img_proc.stdout.close()
        ssh_rc = ssh_proc.wait()
        img_rc = img_proc.wait()
    except BaseException:
        img_proc.stdout.close()
        if ssh_proc is not None and ssh_proc.poll() is None:
            ssh_proc.terminate()
            ssh_proc.wait()
        if img_proc.poll() is None:
            img_proc.terminate()
            img_proc.wait()
        raise
    if img_rc != 0 and img_rc != -signal.SIGPIPE:
        raise click.ClickException(f"{image_bin.name} failed with exit code {img_rc}")
    if ssh_rc != 0:
        raise click.ClickException(
            f"remote bootstrap transfer failed with exit code {ssh_rc}"
        )
    if img_rc != 0:
        raise click.ClickException(f"{image_bin.name} failed with exit code {img_rc}")

    if session is not None:
        session.close()

    if wait:
        click.secho(
            f"[step] waiting for {name} to reboot into NixOS...", err=True, fg="cyan"
        )
        post_ssh = _post_reboot_ssh_args(ctx_root, name, target, extra_args=extra_args)
        time.sleep(5)
        deadline = time.monotonic() + 90.0
        ready = False
        while time.monotonic() < deadline:
            chk = subprocess.run(
                ["ssh", *post_ssh, "test -L /etc/static && test -e /etc/NIXOS"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            if chk.returncode == 0:
                ready = True
                break
            time.sleep(3)
        if not ready:
            raise click.ClickException(
                f"timed out waiting for {name} to come back over SSH"
            )

        click.secho(
            f"[ok]   {name} is up on NixOS; service status:", err=True, fg="green"
        )
        subprocess.run(
            ["ssh", *post_ssh, "sudo initctl status || initctl status || true"],
            check=False,
        )

    if downstream:
        deploy_downstream(ctx_root, flakes_root)
