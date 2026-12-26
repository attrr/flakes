"""Drifting host initialization planning and orchestration."""

from __future__ import annotations

import re
import subprocess
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path

import click

from .bench import bench_target
from .deploy import run_bootstrap_push
from .manifest import (
    HOST_NAME_RE,
    build_facts,
    load_hosts,
    random_name,
    render_facts,
)
from .nix import run_vars
from .probe import probe_target
from .ssh import SshSession, Target, is_ip


@dataclass(frozen=True)
class NetworkPlan:
    engine: str
    cap_overrides: dict[str, bool]
    effective_net_admin: bool
    interface: str | None
    ipv4_cfg: dict | None
    ipv6_cfg: dict | None
    ssh_address: str | None


def derive_location(geo: dict | None) -> str | None:
    """Format Cloudflare geo metadata into `<cc>-<cityslug>`."""
    if not geo or not geo.get("country"):
        return None
    cc = str(geo["country"]).lower()
    city = str(geo.get("city") or "")
    slug = re.sub(r"[^a-z0-9]+", "", city.lower())[:12]
    return f"{cc}-{slug}" if slug else cc


def resolve_network_plan(
    *,
    target_host: str,
    probed: dict,
    engine: str | None,
    extra_ipv6: tuple[str, ...] = (),
) -> NetworkPlan:
    """Derive container runtime, capability overrides, IP stacks, and ssh.address."""
    resolved_engine = engine or probed.get("engine") or "podman"
    preset_caps = (
        {"sys_admin": True, "net_admin": True, "mknod": True}
        if resolved_engine in ("lxc", "incus", "openvz")
        else {"sys_admin": False, "net_admin": False, "mknod": False}
    )
    probed_caps = probed.get("capabilities", {})
    cap_overrides = {
        k: v for k, v in probed_caps.items() if k in preset_caps and v != preset_caps[k]
    }
    effective_net_admin = cap_overrides.get("net_admin", preset_caps["net_admin"])
    resolved_iface = probed.get("interface") if effective_net_admin else None

    target_ip = is_ip(target_host)
    ipv4_cfg: dict | None = None
    ipv6_cfg: dict | None = None

    probed_v4 = probed.get("ipv4", {})
    probed_v6 = probed.get("ipv6", {})
    v4_addrs = probed_v4.get("addresses", [])
    v6_addrs = probed_v6.get("addresses", [])

    if effective_net_admin:
        if v4_addrs:
            ipv4_cfg = {
                "gateway": probed_v4.get("gateway"),
                "subnet": v4_addrs[0]["subnet"],
                "addresses": [a["address"] for a in v4_addrs],
            }
            if (
                target_ip is not None
                and target_ip.version == 4
                and target_host not in ipv4_cfg["addresses"]
            ):
                ipv4_cfg["public"] = [target_host]
        elif target_ip is not None and target_ip.version == 4:
            ipv4_cfg = {"public": [target_host]}

        if v6_addrs:
            ipv6_cfg = {
                "gateway": probed_v6.get("gateway"),
                "subnet": v6_addrs[0]["subnet"],
                "addresses": [a["address"] for a in v6_addrs],
            }
        v6_pub = list(dict.fromkeys(extra_ipv6))
        if v6_pub and (
            not ipv6_cfg or set(v6_pub) != set(ipv6_cfg.get("addresses", []))
        ):
            ipv6_cfg = {**(ipv6_cfg or {}), "public": v6_pub}
        elif (
            target_ip is not None
            and target_ip.version == 6
            and (not ipv6_cfg or target_host not in ipv6_cfg.get("addresses", []))
        ):
            ipv6_cfg = {**(ipv6_cfg or {}), "public": [target_host]}
    else:
        v4_pub = (
            [target_host]
            if (target_ip is not None and target_ip.version == 4)
            else [a["address"] for a in v4_addrs if a.get("is_global")]
        )
        if v4_pub:
            ipv4_cfg = {"public": list(dict.fromkeys(v4_pub))}

        v6_pub = list(dict.fromkeys(extra_ipv6))
        if not v6_pub:
            if target_ip is not None and target_ip.version == 6:
                v6_pub = [target_host]
            else:
                v6_pub = [a["address"] for a in v6_addrs if a.get("is_global")]
        if v6_pub:
            ipv6_cfg = {"public": v6_pub}

    ssh_address: str | None = None
    if target_ip is None:
        ssh_address = target_host
    else:
        default_pubs = (ipv4_cfg or {}).get("public", []) or (ipv4_cfg or {}).get(
            "addresses", []
        )
        if not default_pubs:
            default_pubs = (ipv6_cfg or {}).get("public", []) or (ipv6_cfg or {}).get(
                "addresses", []
            )
        if not default_pubs or default_pubs[0] != target_host:
            ssh_address = target_host

    return NetworkPlan(
        engine=resolved_engine,
        cap_overrides=cap_overrides,
        effective_net_admin=effective_net_admin,
        interface=resolved_iface,
        ipv4_cfg=ipv4_cfg,
        ipv6_cfg=ipv6_cfg,
        ssh_address=ssh_address,
    )


def run_init(
    *,
    ctx_root: Path,
    flakes_root: Path | None,
    target: Target,
    extra_ssh: list[str],
    vless_port: int,
    hy2_port: int,
    explicit_bw: tuple[int, int] | None,
    name: str | None,
    provider: str | None,
    location: str | None,
    upstream: str | None,
    engine: str | None,
    memory: int | None,
    sni: str | None,
    ipv6: tuple[str, ...],
    usque_http2: bool,
    no_probe: bool,
    no_bench: bool,
    no_bootstrap: bool,
    no_downstream: bool,
    dry_run: bool,
) -> None:
    existing = set(load_hosts(ctx_root))
    if name is None:
        name = random_name(existing)
    else:
        if not HOST_NAME_RE.match(name):
            raise click.ClickException(f"invalid host name '{name}'")
        if name in existing:
            raise click.ClickException(f"host '{name}' already exists in ctx")

    if no_probe and engine is None:
        raise click.ClickException("--engine is required when --no-probe is set")
    if not no_bootstrap and flakes_root is None and not dry_run:
        raise click.ClickException(
            "cannot bootstrap: parent flakes repo not found (pass --no-bootstrap)"
        )

    with ExitStack() as stack:
        session = (
            stack.enter_context(SshSession(target, extra_args=extra_ssh))
            if (not no_probe or (not no_bootstrap and not dry_run))
            else None
        )

        probed = (
            probe_target(target, session=session, extra_args=extra_ssh)
            if not no_probe
            else {}
        )
        bench: dict = {}
        if not no_probe and not no_bench and (sni is None or explicit_bw is None):
            click.secho(
                "[step] probing local SNI mirrors and Cloudflare speedtest...",
                err=True,
                fg="cyan",
            )
            bench = bench_target(
                target=target,
                session=session,
                extra_args=extra_ssh,
                want_sni=(sni is None),
                want_bw=(explicit_bw is None),
            )
            geo = bench.get("geo")
            if geo:
                click.secho(
                    f"[info] geo={geo.get('country', '?')}/{geo.get('city', '?')} "
                    f"asn={geo.get('asOrganization', '?')}",
                    err=True,
                    fg="blue",
                )
                if location is None:
                    location = derive_location(geo)

        if sni is not None:
            resolved_sni = sni
        else:
            sni_info = bench.get("sni", {})
            if sni_info.get("chosen"):
                resolved_sni = sni_info["chosen"]
                top = (sni_info.get(sni_info.get("source") or "", []) or [{}])[0]
                rtt_str = (
                    f" ({top.get('rtt_ms', '?')} ms, {sni_info.get('source')})"
                    if top
                    else ""
                )
                click.secho(f"[ok]   sni={resolved_sni}{rtt_str}", err=True, fg="green")
            else:
                resolved_sni = "www.haskell.org"
                click.secho(
                    f"[warn] no SNI benchmark result; defaulting to {resolved_sni}",
                    err=True,
                    fg="yellow",
                )

        if explicit_bw is not None:
            up_mbps, down_mbps = explicit_bw
        else:
            bw_info = bench.get("bandwidth", {})
            up_mbps = bw_info.get("up_mbps") or 100
            down_mbps = bw_info.get("down_mbps") or 100
            if bw_info.get("up_mbps") or bw_info.get("down_mbps"):
                click.secho(
                    f"[ok]   bw={up_mbps}/{down_mbps} Mbps "
                    f"(raw {bw_info.get('raw_up_mbps', '?')}/{bw_info.get('raw_down_mbps', '?')} Mbps)",
                    err=True,
                    fg="green",
                )
            else:
                click.secho(
                    "[warn] no bandwidth benchmark result; defaulting to 100/100 Mbps",
                    err=True,
                    fg="yellow",
                )

        net = resolve_network_plan(
            target_host=target.host,
            probed=probed,
            engine=engine,
            extra_ipv6=ipv6,
        )
        resolved_arch = probed.get("arch") or "x86_64-linux"
        resolved_memory = memory if memory is not None else probed.get("memory_mb")

        facts_text = render_facts(
            build_facts(
                provider=provider,
                engine=net.engine,
                capabilities=net.cap_overrides,
                arch=resolved_arch,
                memory_mb=resolved_memory,
                location=location,
                upstream=upstream,
                ssh_address=net.ssh_address,
                ssh_port=target.port,
                interface=net.interface,
                ipv4_cfg=net.ipv4_cfg,
                ipv6_cfg=net.ipv6_cfg,
                usque_http2=usque_http2,
                vless_port=vless_port,
                hy2_port=hy2_port,
                sni=resolved_sni,
                up_mbps=up_mbps,
                down_mbps=down_mbps,
            )
        )

        manifest_path = ctx_root / "hosts" / "drifting" / name / "facts.json"
        if dry_run:
            click.echo(f"# {manifest_path}\n{facts_text}", nl=False)
            click.secho(
                f"[dry-run] would generate vars for {name}, "
                f"{'skip bootstrap' if no_bootstrap else 'bootstrap + wait'}, "
                f"{'skip downstream deploy' if no_downstream else 'deploy downstream'}",
                err=True,
                fg="yellow",
            )
            return

        manifest_path.parent.mkdir(parents=True, exist_ok=True)
        manifest_path.write_text(facts_text, encoding="utf-8")
        subprocess.run(
            [
                "git",
                "-C",
                str(ctx_root),
                "add",
                "--",
                str(manifest_path.relative_to(ctx_root)),
            ],
            check=True,
        )
        click.secho(f"[ok]   wrote {manifest_path}", err=True, fg="green")

        run_vars(ctx_root, "generate")

        if not no_bootstrap:
            assert flakes_root is not None
            run_bootstrap_push(
                ctx_root=ctx_root,
                flakes_root=flakes_root,
                name=name,
                target=target,
                session=session,
                extra_args=extra_ssh,
                wait=True,
                downstream=not no_downstream,
            )
