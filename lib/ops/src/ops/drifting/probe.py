"""Container runtime, architecture, memory, and network probing."""

from __future__ import annotations

import ipaddress
import re
from typing import Any

import click

from ..ssh import SshSession, Target, run_remote_sh

ARCH_MAP = {
    "x86_64": "x86_64-linux",
    "amd64": "x86_64-linux",
    "aarch64": "aarch64-linux",
    "arm64": "aarch64-linux",
}

PROBE_SCRIPT = r"""
set -eu
echo "ARCH=$(uname -m)"
echo "CPU=$(nproc 2>/dev/null || awk '/^processor/{c++} END{print c ? c : 1}' /proc/cpuinfo 2>/dev/null || echo 1)"
echo "ROOTFS=$(awk '$2 == "/" { fs = $3 } END { print fs }' /proc/mounts 2>/dev/null || true)"
echo "OPENVZ=$([ -d /proc/vz ] && [ ! -d /proc/bc ] && echo 1 || echo 0)"
if [ "$(id -u)" = 0 ]; then
  echo "CAPEFF=$(awk '/^CapEff:/ { print $2 }' /proc/self/status 2>/dev/null || true)"
else
  echo "CAPEFF=$(awk '/^CapBnd:/ { print $2 }' /proc/self/status 2>/dev/null || true)"
fi
echo "MEMTOTAL_KB=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null || true)"
CGROUP_MAX=""
if [ -r /sys/fs/cgroup/memory.max ]; then
  CGROUP_MAX=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || true)
elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
  CGROUP_MAX=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || true)
fi
echo "CGROUP_MAX=$CGROUP_MAX"
echo "---ROUTE4---"
ip -4 route show default 2>/dev/null || true
echo "---ROUTE6---"
ip -6 route show default 2>/dev/null || true
echo "---ADDR---"
ip addr show 2>/dev/null || true
"""


def _parse_default_route(lines: list[str]) -> tuple[str | None, str | None]:
    for ln in lines:
        tokens = ln.split()
        if not tokens or tokens[0] != "default":
            continue
        gw = None
        dev = None
        for i, tok in enumerate(tokens):
            if tok == "via" and i + 1 < len(tokens):
                gw = tokens[i + 1]
            elif tok == "dev" and i + 1 < len(tokens):
                dev = tokens[i + 1].split("@", 1)[0]
        return gw, dev
    return None, None


def parse_probe_output(raw: str) -> dict[str, Any]:
    kv: dict[str, str] = {}
    sections: dict[str, list[str]] = {"ROUTE4": [], "ROUTE6": [], "ADDR": []}
    cur: str | None = None
    for line in raw.splitlines():
        if line in ("---ROUTE4---", "---ROUTE6---", "---ADDR---"):
            cur = line.strip("-")
            continue
        if cur is None:
            k, sep, v = line.partition("=")
            if sep:
                kv[k] = v.strip()
        else:
            sections[cur].append(line)

    raw_arch = kv.get("ARCH", "")
    arch = ARCH_MAP.get(raw_arch, raw_arch or "x86_64-linux")

    cap_hex = kv.get("CAPEFF", "")
    capabilities: dict[str, bool] = {}
    if cap_hex:
        try:
            cap_val = int(cap_hex, 16)
            capabilities = {
                "sys_admin": bool(cap_val & (1 << 21)),
                "net_admin": bool(cap_val & (1 << 12)),
                "mknod": bool(cap_val & (1 << 27)),
            }
        except ValueError:
            pass
    cap_net_admin = capabilities.get("net_admin", False)
    rootfs = kv.get("ROOTFS", "")
    if kv.get("OPENVZ") == "1":
        engine = "openvz"
    else:
        engine = "lxc" if (cap_net_admin and rootfs != "overlay") else "podman"

    mem_candidates: list[int] = []
    cgroup_raw = kv.get("CGROUP_MAX", "")
    if cgroup_raw.isdigit():
        val = int(cgroup_raw)
        if val < (1 << 60):
            mem_candidates.append(max(1, val // (1024 * 1024)))
    mem_kb_raw = kv.get("MEMTOTAL_KB", "")
    if mem_kb_raw.isdigit():
        mem_candidates.append(max(1, round(int(mem_kb_raw) / 1024)))
    memory_mb = min(mem_candidates) if mem_candidates else None

    cpu_raw = kv.get("CPU", "")
    cpu = int(cpu_raw) if cpu_raw.isdigit() else None

    gw4, dev4 = _parse_default_route(sections["ROUTE4"])
    gw6, dev6 = _parse_default_route(sections["ROUTE6"])
    iface = dev4 or dev6
    iface4 = dev4 or iface
    iface6 = dev6 or iface

    ipv4_addrs: list[dict[str, Any]] = []
    ipv6_addrs: list[dict[str, Any]] = []
    cur_iface: str | None = None
    for ln in sections["ADDR"]:
        hdr = re.match(r"^\d+:\s+([^:\s]+):", ln)
        if hdr:
            cur_iface = hdr.group(1).split("@", 1)[0]
            continue
        stripped = ln.strip()
        if not stripped.startswith(("inet ", "inet6 ")):
            continue
        parts = stripped.split()
        if (
            cur_iface == "lo"
            or "scope link" in stripped
            or "scope host" in stripped
            or any(
                flag in parts
                for flag in ("tentative", "dadfailed", "deprecated", "temporary")
            )
            or len(parts) < 2
        ):
            continue
        addr_tok = parts[1]
        if (
            "/" not in addr_tok
            and len(parts) >= 4
            and parts[2] == "peer"
            and "/" in parts[3]
        ):
            addr_tok = f"{addr_tok}/{parts[3].split('/', 1)[1]}"
        try:
            net = ipaddress.ip_interface(addr_tok)
        except ValueError:
            continue
        expected_iface = iface4 if net.version == 4 else iface6
        if expected_iface and cur_iface and cur_iface != expected_iface:
            continue
        entry = {
            "address": str(net.ip),
            "subnet": f"/{net.network.prefixlen}",
            "interface": cur_iface or "",
            "is_global": net.ip.is_global,
        }
        (ipv4_addrs if net.version == 4 else ipv6_addrs).append(entry)

    return {
        "arch": arch,
        "engine": engine,
        "capabilities": capabilities,
        "rootfs": rootfs,
        "memory_mb": memory_mb,
        "cpu": cpu,
        "interface": iface,
        "ipv4": {"gateway": gw4, "addresses": ipv4_addrs},
        "ipv6": {"gateway": gw6, "addresses": ipv6_addrs},
    }


def probe_target(
    target: Target,
    session: SshSession | None = None,
    extra_args: list[str] | None = None,
) -> dict[str, Any]:
    r = run_remote_sh(
        PROBE_SCRIPT, target=target, session=session, extra_args=extra_args
    )
    if r.returncode != 0:
        raise click.ClickException(
            f"probe failed on {target.user}@{target.host}:{target.port} (exit {r.returncode})"
        )
    return parse_probe_output(r.stdout)
