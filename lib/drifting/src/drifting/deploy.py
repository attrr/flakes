"""Streaming container-minimal bootstrap and downstream deployment helpers."""

from __future__ import annotations

import subprocess
import time
from pathlib import Path

import click

from .manifest import downstream_hosts, load_hosts
from .nix import system
from .ssh import SshSession, Target


def deploy_hosts(
    flakes_root: Path, targets: list[str], *, label: str = "deploying"
) -> None:
    if not targets:
        return
    click.secho(f"[step] {label} ({', '.join(targets)})...", err=True, fg="cyan")
    r = subprocess.run(["nix", "run", f"{flakes_root}#deploy", "--", *targets])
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


def _build_bootstrap_image(flakes_root: Path, name: str) -> Path:
    attr = f"legacyPackages.{system()}.bootstrap.images.{name}"
    refs = [f"{flakes_root}#{attr}", f"path:{flakes_root}#{attr}"]
    build: subprocess.CompletedProcess[str] | None = None
    for idx, ref in enumerate(refs):
        build = subprocess.run(
            ["nix", "build", "--no-link", "--print-out-paths", ref],
            capture_output=True,
            text=True,
        )
        if build.returncode == 0:
            return Path(build.stdout.strip().splitlines()[-1]) / "bin" / f"{name}-image"
        if idx == 0 and "does not provide attribute" in build.stderr:
            click.secho(
                f"[warn] {attr} not found in git flake; retrying with path:{flakes_root}...",
                err=True,
                fg="yellow",
            )
            continue
        break
    assert build is not None
    raise click.ClickException(f"bootstrap image build failed:\n{build.stderr.strip()}")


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
    image_bin = _build_bootstrap_image(flakes_root, name)

    remote_script = """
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
(sleep 1; command -v reboot >/dev/null 2>&1 && reboot || /sbin/reboot || /usr/sbin/reboot) >/dev/null 2>&1 </dev/null &
""".strip()

    ssh_opts = [
        "-o",
        "ControlMaster=no",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "-o",
        "LogLevel=ERROR",
        "-p",
        str(target.port),
        *(extra_args or []),
    ]
    if session is not None and session.control_path is not None:
        ssh_opts += ["-o", f"ControlPath={session.control_path}"]
    ssh_cmd = ["ssh", *ssh_opts, f"{target.user}@{target.host}", remote_script]

    click.secho(
        f"[step] streaming closure + identity to {target.user}@{target.host}:{target.port}...",
        err=True,
        fg="cyan",
    )
    img_proc = subprocess.Popen([str(image_bin), "--stdout"], stdout=subprocess.PIPE)
    assert img_proc.stdout is not None
    try:
        ssh_proc = subprocess.Popen(ssh_cmd, stdin=img_proc.stdout)
    except Exception:
        img_proc.stdout.close()
        img_proc.terminate()
        img_proc.wait()
        raise
    img_proc.stdout.close()
    ssh_rc = ssh_proc.wait()
    img_rc = img_proc.wait()
    if img_rc != 0:
        raise click.ClickException(f"{image_bin.name} failed with exit code {img_rc}")
    if ssh_rc != 0:
        raise click.ClickException(
            f"remote bootstrap transfer failed with exit code {ssh_rc}"
        )

    if session is not None:
        session.close()

    if wait:
        click.secho(
            f"[step] waiting for {name} to reboot into NixOS...", err=True, fg="cyan"
        )
        time.sleep(5)
        deadline = time.monotonic() + 90.0
        ready = False
        while time.monotonic() < deadline:
            chk = subprocess.run(
                [
                    "ssh",
                    "-o",
                    "ConnectTimeout=10",
                    "-o",
                    "BatchMode=yes",
                    name,
                    "test -e /etc/NIXOS",
                ],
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
            ["ssh", name, "sudo initctl status || initctl status || true"], check=False
        )

    if downstream:
        deploy_downstream(ctx_root, flakes_root)
