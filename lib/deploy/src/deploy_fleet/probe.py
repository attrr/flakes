"""Agent-free SSH endpoint resolution, reachability probes, and reboot wait."""

from __future__ import annotations

import socket
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor, as_completed

from .manifest import HostSpec


def resolve_ssh_endpoint(alias: str) -> tuple[str, int, bool]:
    """Resolve (hostname, port, uses_proxy) via `ssh -G` without invoking ssh-agent."""
    r = subprocess.run(
        ["ssh", "-G", alias],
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


def probe_host(spec: HostSpec, timeout: float) -> bool:
    host, port, uses_proxy = resolve_ssh_endpoint(spec.hostname)
    if uses_proxy:
        # Cannot raw-TCP probe through ProxyJump/ProxyCommand without invoking ssh-agent.
        return True
    return tcp_reachable(host, port, timeout)


def probe_hosts(specs: list[HostSpec], timeout: float) -> dict[str, bool]:
    if not specs:
        return {}
    results: dict[str, bool] = {}
    with ThreadPoolExecutor(max_workers=min(len(specs), 16)) as pool:
        futs = {pool.submit(probe_host, spec, timeout): spec for spec in specs}
        for fut in as_completed(futs):
            spec = futs[fut]
            results[spec.name] = fut.result()
    return results


def wait_for_reboot(spec: HostSpec, timeout: float, probe_timeout: float) -> bool:
    host, port, uses_proxy = resolve_ssh_endpoint(spec.hostname)
    if uses_proxy:
        time.sleep(5.0)
        return True

    # Brief window for the host to drop off the network before polling recovery.
    down_deadline = time.monotonic() + min(15.0, timeout)
    time.sleep(2.0)
    while time.monotonic() < down_deadline:
        if not tcp_reachable(host, port, min(probe_timeout, 1.5)):
            break
        time.sleep(1.0)

    up_deadline = time.monotonic() + timeout
    while time.monotonic() < up_deadline:
        if tcp_reachable(host, port, probe_timeout):
            return True
        time.sleep(2.0)
    return False
