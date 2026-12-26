"""Host facts querying, rendering, and targeted JSON updates."""

from __future__ import annotations

import copy
import json
import re
import secrets
from pathlib import Path

import click

from .nix import cluster_hosts

HOST_NAME_RE = re.compile(r"^[a-z][a-z0-9-]*$")

_DRIFTING_HOSTS_EXPR = """
builtins.mapAttrs (_: h: {
  inherit (h) metadata deploy;
  ssh = { inherit (h.ssh) address external-port user; };
  ssh-host-key = h.credentials.identity.generate;
  services = {
    vless = if h.services.exitnode.vless.enable then {
      inherit (h.services.exitnode.vless) port;
    } else null;
    hysteria2 = if h.services.exitnode.hysteria2.enable then {
      inherit (h.services.exitnode.hysteria2) port up-mbps down-mbps;
    } else null;
    sing-box = h.services.sing-box.enable;
    telemetry-relay = h.services.telemetry.relay.enable;
  };
})
""".strip()


def load_hosts(ctx_root: Path) -> dict[str, dict]:
    return cluster_hosts(ctx_root, _DRIFTING_HOSTS_EXPR)


def drifting_hosts(hosts: dict[str, dict]) -> dict[str, dict]:
    return {
        name: host
        for name, host in sorted(hosts.items())
        if "drifting" in host["metadata"]["tags"]
    }


def downstream_hosts(hosts: dict[str, dict]) -> list[str]:
    return sorted(
        name
        for name, host in hosts.items()
        if host["services"].get("sing-box") or host["services"].get("telemetry-relay")
    )


def random_name(existing: set[str]) -> str:
    first_alpha = "abcdefghjkmnpqrstuvwxyz"
    rest_alpha = "abcdefghjkmnpqrstuvwxyz23456789"
    for _ in range(128):
        name = secrets.choice(first_alpha) + "".join(
            secrets.choice(rest_alpha) for _ in range(3)
        )
        if name not in existing:
            return name
    raise RuntimeError("failed to pick a unique random host name")


def build_facts(
    *,
    provider: str | None,
    engine: str,
    capabilities: dict[str, bool] | None = None,
    arch: str,
    memory_mb: int | None,
    location: str | None,
    upstream: str | None,
    ssh_address: str | None,
    ssh_port: int,
    interface: str | None,
    ipv4_cfg: dict | None,
    ipv6_cfg: dict | None,
    usque_http2: bool,
    vless_port: int,
    hy2_port: int,
    sni: str,
    up_mbps: int,
    down_mbps: int,
) -> dict:
    metadata: dict = {}
    if provider:
        metadata["provider"] = provider
    engine_obj: dict = {"type": engine}
    if capabilities:
        engine_obj["capabilities"] = dict(capabilities)
    metadata["engine"] = engine_obj
    if arch != "x86_64-linux":
        metadata["arch"] = arch
    if memory_mb is not None:
        metadata["specs"] = {"memory": memory_mb}
    hosting: dict = {}
    if location:
        hosting["location"] = location
    if upstream:
        hosting["upstream"] = upstream
    if hosting:
        metadata["hosting"] = hosting

    facts: dict = {
        "profiles": ["drifting"],
        "metadata": metadata,
    }

    ssh: dict = {}
    if ssh_address is not None:
        ssh["address"] = ssh_address
    if ssh_port != 22:
        ssh["external-port"] = ssh_port
    if ssh:
        facts["ssh"] = ssh

    network: dict = {}
    if interface and interface != "eth0":
        network["interface"] = interface
    for stack_name, cfg in (("ipv4", ipv4_cfg), ("ipv6", ipv6_cfg)):
        if not cfg:
            continue
        stack: dict = {}
        for key in ("gateway", "subnet", "addresses", "public"):
            if cfg.get(key):
                stack[key] = cfg[key]
        if stack:
            network[stack_name] = stack
    if network:
        facts["network"] = network

    exitnode: dict = {
        "sni": sni,
        "vless": {
            "enable": True,
            "port": vless_port,
        },
        "hysteria2": {
            "enable": True,
            "port": hy2_port,
            "up-mbps": up_mbps,
            "down-mbps": down_mbps,
        },
    }
    if usque_http2:
        exitnode["egress"] = {"usque": {"http2": True}}
    facts["services"] = {"exitnode": exitnode}
    return facts


def render_facts(facts: dict) -> str:
    return json.dumps(facts, indent=2) + "\n"


def update_facts_tuning(
    facts: dict,
    *,
    sni: str | None = None,
    up_mbps: int | None = None,
    down_mbps: int | None = None,
) -> tuple[dict, bool]:
    updated = copy.deepcopy(facts)
    exitnode = updated.setdefault("services", {}).get("exitnode")
    if not isinstance(exitnode, dict):
        raise click.ClickException("missing `services.exitnode` object in facts.json")
    sni_changed = False

    if sni is not None:
        if exitnode.get("sni") != sni:
            exitnode["sni"] = sni
            sni_changed = True

    if up_mbps is not None or down_mbps is not None:
        hy2 = exitnode.get("hysteria2")
        if not isinstance(hy2, dict):
            raise click.ClickException(
                "missing `services.exitnode.hysteria2` object in facts.json"
            )
        if up_mbps is not None:
            hy2["up-mbps"] = up_mbps
        if down_mbps is not None:
            hy2["down-mbps"] = down_mbps

    return updated, sni_changed
