"""Shared SSH targeting, ControlMaster sessions, endpoint probing, and reboot helpers."""

from __future__ import annotations

import ipaddress
import shlex
import socket
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

import click

CURL_FIND_SNIPPET = """
CURL=$(command -v curl 2>/dev/null || true)
if [ -z "$CURL" ]; then
  for _c in /nix/store/*-curl-*/bin/curl; do
    if [ -x "$_c" ]; then CURL=$_c; break; fi
  done
fi
if [ -z "${SSL_CERT_FILE:-}" ]; then
  for _ca in /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-bundle.crt; do
    if [ -r "$_ca" ]; then export SSL_CERT_FILE="$_ca"; break; fi
  done
fi
""".strip()


@dataclass(frozen=True)
class Target:
    user: str
    host: str
    port: int


def is_ip(s: str) -> ipaddress.IPv4Address | ipaddress.IPv6Address | None:
    try:
        return ipaddress.ip_address(s)
    except ValueError:
        return None


def parse_port(raw: str, ctx: str) -> int:
    try:
        port = int(raw)
    except ValueError as e:
        raise click.ClickException(f"invalid port '{raw}' in '{ctx}'") from e
    if not (1 <= port <= 65535):
        raise click.ClickException(f"port out of range: {port}")
    return port


def parse_target(spec: str, port_override: int | None = None) -> Target:
    user = "root"
    hostport = spec
    if "@" in spec:
        user, _, hostport = spec.partition("@")
    if not user or not hostport:
        raise click.ClickException(f"invalid target '{spec}'")

    explicit_port: int | None = None
    if hostport.startswith("["):
        host, sep, rest = hostport[1:].partition("]")
        if not sep:
            raise click.ClickException(f"invalid bracketed host in '{spec}'")
        if rest:
            if not rest.startswith(":"):
                raise click.ClickException(f"invalid port suffix in '{spec}'")
            explicit_port = parse_port(rest[1:], spec)
    elif hostport.count(":") == 1:
        host, _, port_str = hostport.partition(":")
        explicit_port = parse_port(port_str, spec)
    else:
        host = hostport

    if not host or host.startswith("-") or user.startswith("-"):
        raise click.ClickException(f"invalid target '{spec}'")

    if port_override is not None:
        parse_port(str(port_override), "-p/--port")
        if explicit_port is not None and explicit_port != port_override:
            raise click.ClickException(
                f"conflicting ports in target '{spec}' (:{explicit_port}) and --port {port_override}"
            )
        port = port_override
    else:
        port = explicit_port if explicit_port is not None else 22

    return Target(user=user, host=host, port=port)


def extra_ssh_args(identity: Path | None, ssh_opts: tuple[str, ...]) -> list[str]:
    args: list[str] = []
    if identity is not None:
        args += ["-i", str(identity.expanduser())]
    for opt in ssh_opts:
        args += ["-o", opt]
    return args


def ephemeral_ssh_opts(
    target: Target,
    *,
    extra_args: list[str] | None = None,
    control_master: str = "no",
    control_path: Path | None = None,
    quiet: bool = False,
    keepalive: bool = False,
    connect_timeout: int = 15,
) -> list[str]:
    """Build standard SSH flags for untrusted/fresh host targets."""
    opts = [
        "-o",
        f"ControlMaster={control_master}",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "-o",
        f"ConnectTimeout={connect_timeout}",
    ]
    if keepalive:
        opts += ["-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"]
    if quiet:
        opts += ["-o", "LogLevel=ERROR"]
    if control_path is not None:
        opts += ["-o", f"ControlPath={control_path}"]
    opts += ["-p", str(target.port), *(extra_args or [])]
    return opts


class SshSession:
    """Reusable ControlMaster SSH connection for probing and bootstrapping a new host."""

    def __init__(self, target: Target, extra_args: list[str] | None = None):
        self.target = target
        self.extra_args = list(extra_args or [])
        self._dir: tempfile.TemporaryDirectory[str] | None = None
        self.control_path: Path | None = None
        self._external = False

    def _opts(self, *, control_master: str, quiet: bool = False) -> list[str]:
        return ephemeral_ssh_opts(
            self.target,
            extra_args=self.extra_args,
            control_master=control_master,
            control_path=self.control_path,
            quiet=quiet,
            keepalive=True,
        )

    @property
    def dest(self) -> str:
        return f"{self.target.user}@{self.target.host}"

    def __enter__(self) -> SshSession:
        chk = subprocess.run(
            [
                "ssh",
                "-O",
                "check",
                "-p",
                str(self.target.port),
                *self.extra_args,
                "--",
                self.dest,
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if chk.returncode == 0:
            self._external = True
            return self

        self._dir = tempfile.TemporaryDirectory(prefix="drifting-ssh-")
        self.control_path = Path(self._dir.name) / "cm.sock"
        cmd = [
            "ssh",
            *self._opts(control_master="yes", quiet=False),
            "-N",
            "-f",
            "--",
            self.dest,
        ]
        r = subprocess.run(cmd)
        if r.returncode != 0:
            self.close()
            raise click.ClickException(
                f"failed to open SSH ControlMaster to {self.dest}:{self.target.port}"
            )
        return self

    def close(self) -> None:
        if (
            not self._external
            and self.control_path is not None
            and self.control_path.exists()
        ):
            subprocess.run(
                [
                    "ssh",
                    *self._opts(control_master="no", quiet=True),
                    "-O",
                    "exit",
                    "--",
                    self.dest,
                ],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        if self._dir is not None:
            self._dir.cleanup()
            self._dir = None
        self.control_path = None
        self._external = False

    def __exit__(self, *_args) -> None:
        self.close()

    def run(
        self, remote_cmd: str, capture_stdout: bool = False
    ) -> subprocess.CompletedProcess[str]:
        cmd = [
            "ssh",
            *self._opts(control_master="no", quiet=True),
            "--",
            self.dest,
            remote_cmd,
        ]
        return subprocess.run(
            cmd,
            text=True,
            stdout=subprocess.PIPE if capture_stdout else None,
        )


def run_remote_sh(
    script: str,
    *,
    target: Target | None = None,
    ssh_alias: str | None = None,
    session: SshSession | None = None,
    extra_args: list[str] | None = None,
) -> subprocess.CompletedProcess[str]:
    if session is not None:
        return session.run(script, capture_stdout=True)
    if ssh_alias is not None:
        cmd = ["ssh", "-o", "ConnectTimeout=15", "--", ssh_alias, script]
        return subprocess.run(cmd, text=True, stdout=subprocess.PIPE)
    assert target is not None
    opts = ephemeral_ssh_opts(target, extra_args=extra_args)
    cmd = ["ssh", *opts, "--", f"{target.user}@{target.host}", script]
    return subprocess.run(cmd, text=True, stdout=subprocess.PIPE)


def resolve_ssh_endpoint(alias: str) -> tuple[str, int, bool]:
    """Resolve (hostname, port, uses_proxy) via `ssh -G` without invoking ssh-agent."""
    r = subprocess.run(
        ["ssh", "-G", "--", alias],
        capture_output=True,
        text=True,
        check=False,
    )
    if r.returncode != 0:
        return alias, 22, False

    host = alias
    port = 22
    uses_proxy = False
    for line in r.stdout.splitlines():
        parts = line.split(None, 1)
        if len(parts) != 2:
            continue
        key, val = parts[0].lower(), parts[1].strip()
        if key == "hostname":
            host = val
        elif key == "port":
            try:
                port = int(val)
            except ValueError:
                pass
        elif key in ("proxyjump", "proxycommand") and val.lower() != "none":
            uses_proxy = True

    return host, port, uses_proxy


def tcp_reachable(host: str, port: int, timeout: float) -> bool:
    try:
        with socket.create_connection((host, port), timeout=timeout):
            return True
    except OSError:
        return False


def remote_reboot_cmd(delay_sec: int) -> str:
    """Build a reboot command safe under both systemd (NixOS) and finix/POSIX containers."""
    body = (
        'PATH="$PATH:/sbin:/usr/sbin"; '
        "if command -v systemd-run >/dev/null 2>&1; then "
        f"systemd-run --quiet --on-active={delay_sec}s systemctl reboot; "
        f"else nohup sh -c 'sleep {delay_sec}; reboot' >/dev/null 2>&1 </dev/null & fi"
    )
    return (
        f'if [ "$(id -u)" = 0 ]; then sh -c {shlex.quote(body)}; '
        f"else sudo sh -c {shlex.quote(body)}; fi"
    )


def wait_for_tcp_reboot(alias: str, timeout: float, probe_timeout: float) -> bool:
    """Wait for an SSH host to drop off TCP and recover after a scheduled reboot."""
    host, port, uses_proxy = resolve_ssh_endpoint(alias)
    if uses_proxy:
        time.sleep(8.0)
        return True

    down_deadline = time.monotonic() + min(20.0, timeout)
    time.sleep(1.0)
    while time.monotonic() < down_deadline:
        if not tcp_reachable(host, port, min(probe_timeout, 1.5)):
            break
        time.sleep(0.5)

    up_deadline = time.monotonic() + timeout
    while time.monotonic() < up_deadline:
        if tcp_reachable(host, port, probe_timeout):
            return True
        time.sleep(2.0)
    return False
