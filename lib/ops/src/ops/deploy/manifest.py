"""Host manifest and selector resolution built from ctx metadata."""

from __future__ import annotations

from collections import defaultdict
from dataclasses import dataclass
from typing import Any, Literal

from ..nix import RepoState, eval_cluster_hosts

Strategy = Literal["switch", "boot", "reboot"]

_DEPLOY_HOSTS_EXPR = (
    "builtins.mapAttrs (_: h: { "
    "metadata = { inherit (h.metadata) tags group provider; }; "
    "ssh = { inherit (h.ssh) user; }; "
    "inherit (h) deploy; "
    "})"
)


@dataclass(frozen=True)
class HostSpec:
    name: str
    hostname: str
    user: str
    fast_connection: bool
    strategy: Strategy
    on_demand: bool
    order: int


@dataclass(frozen=True)
class Manifest:
    selectors: dict[str, list[str]]
    hosts: dict[str, HostSpec]


def eval_deploy_hosts(repo: RepoState) -> dict[str, dict[str, Any]]:
    return eval_cluster_hosts(repo.ctx_root, _DEPLOY_HOSTS_EXPR)


def build_manifest(raw_hosts: dict[str, dict[str, Any]]) -> Manifest:
    """Derive HostSpecs and selector index (all, name, tags, group, provider, suffix)."""
    hosts: dict[str, HostSpec] = {}
    buckets: dict[str, set[str]] = defaultdict(set)

    for name, entry in raw_hosts.items():
        meta = entry["metadata"]
        deploy = entry["deploy"]
        if not deploy.get("enable", True):
            continue

        hosts[name] = HostSpec(
            name=name,
            hostname=str(deploy["hostname"]),
            user=str(entry["ssh"]["user"]),
            fast_connection=bool(deploy["fast-connection"]),
            strategy=deploy["strategy"],
            on_demand=bool(deploy["on-demand"]),
            order=int(deploy.get("order", 0)),
        )

        buckets["all"].add(name)
        buckets[name].add(name)
        for tag in meta.get("tags") or []:
            buckets[str(tag)].add(name)
        for key in ("group", "provider"):
            val = meta.get(key)
            if val:
                buckets[str(val)].add(name)
        suffix = name.rsplit("-", 1)[-1]
        if suffix:
            buckets[suffix].add(name)

    selectors = {sel: sorted(names) for sel, names in buckets.items()}
    return Manifest(selectors=selectors, hosts=hosts)


def resolve_selection(
    manifest: Manifest,
    selectors: tuple[str, ...],
    excludes: tuple[str, ...],
) -> tuple[list[str], set[str]]:
    """Resolve positive and negative selectors into (sorted_hosts, explicitly_named_hosts)."""
    selected: set[str] = set()
    explicit: set[str] = set()
    avail = ", ".join(sorted(manifest.selectors))

    for sel in selectors:
        if sel not in manifest.selectors:
            raise ValueError(f"unknown selector '{sel}'; available: {avail}")
        selected.update(manifest.selectors[sel])
        if sel in manifest.hosts:
            explicit.add(sel)

    for sel in excludes:
        if sel not in manifest.selectors:
            raise ValueError(f"unknown exclude selector '{sel}'; available: {avail}")
        excluded = set(manifest.selectors[sel])
        selected.difference_update(excluded)
        explicit.difference_update(excluded)

    if not selected:
        raise ValueError("no hosts selected after exclusions")

    return sorted(selected), explicit
