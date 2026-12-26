"""SSH targeting, ControlMaster sessions, and remote shell execution."""

from __future__ import annotations

import ipaddress
import subprocess
import tempfile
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

    if not host:
        raise click.ClickException(f"missing host in '{spec}'")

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


class SshSession:
    """Reusable ControlMaster SSH connection for probing and bootstrapping a new host."""

    def __init__(self, target: Target, extra_args: list[str] | None = None):
        self.target = target
        self.extra_args = list(extra_args or [])
        self._dir: tempfile.TemporaryDirectory[str] | None = None
        self.control_path: Path | None = None
        self._external = False

    def _base_opts(self, *, control_master: str, quiet: bool = False) -> list[str]:
        opts = [
            "-o",
            f"ControlMaster={control_master}",
            "-o",
            "StrictHostKeyChecking=no",
            "-o",
            "UserKnownHostsFile=/dev/null",
            "-o",
            "ConnectTimeout=15",
            "-p",
            str(self.target.port),
            *self.extra_args,
        ]
        if quiet:
            opts += ["-o", "LogLevel=ERROR"]
        if self.control_path is not None:
            opts += ["-o", f"ControlPath={self.control_path}"]
        return opts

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
            *self._base_opts(control_master="yes", quiet=False),
            "-N",
            "-f",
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
                    *self._base_opts(control_master="no", quiet=True),
                    "-O",
                    "exit",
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
            *self._base_opts(control_master="no", quiet=True),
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
        cmd = ["ssh", "-o", "ConnectTimeout=15", ssh_alias, script]
        return subprocess.run(cmd, text=True, stdout=subprocess.PIPE)
    assert target is not None
    cmd = [
        "ssh",
        "-o",
        "ControlMaster=no",
        "-o",
        "StrictHostKeyChecking=no",
        "-o",
        "UserKnownHostsFile=/dev/null",
        "-o",
        "ConnectTimeout=15",
        "-p",
        str(target.port),
        *(extra_args or []),
        f"{target.user}@{target.host}",
        script,
    ]
    return subprocess.run(cmd, text=True, stdout=subprocess.PIPE)
