"""Drifting host initialization planning and orchestration."""

from __future__ import annotations

import re
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import click

from ..nix import git_stage, run_vars
from ..ssh import SshSession, Target, is_ip
from .bench import bench_target
from .bootstrap import run_bootstrap_push
from .manifest import HOST_NAME_RE, build_facts, load_hosts, random_name, render_facts
from .probe import probe_target


@dataclass(frozen=True)
class NetworkPlan:
    engine: str
    cap_overrides: dict[str, bool]
    effective_net_admin: bool
    interface: str | None
    ipv4_cfg: dict[str, Any] | None
    ipv6_cfg: dict[str, Any] | None
    ssh_address: str | None


@dataclass(frozen=True)
class InitOptions:
    ctx_root: Path
    flakes_root: Path | None
    target: Target
    extra_ssh: list[str]
    vless_port: int
    hy2_port: int
    explicit_bw: tuple[int, int] | None = None
    name: str | None = None
    provider: str | None = None
    location: str | None = None
    upstream: str | None = None
    engine: str | None = None
    memory: int | None = None
    sni: str | None = None
    ipv6: tuple[str, ...] = ()
    usque_http2: bool = False
    no_probe: bool = False
    no_bench: bool = False
    no_bootstrap: bool = False
    no_downstream: bool = False
    dry_run: bool = False


def derive_location(geo: dict[str, Any] | None) -> str | None:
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
    probed: dict[str, Any],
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
    ipv4_cfg: dict[str, Any] | None = None
    ipv6_cfg: dict[str, Any] | None = None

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


def _resolve_tuning(opts: InitOptions, bench: dict[str, Any]) -> tuple[str, int, int]:
    if opts.sni is not None:
        resolved_sni = opts.sni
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

    if opts.explicit_bw is not None:
        up_mbps, down_mbps = opts.explicit_bw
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
    return resolved_sni, up_mbps, down_mbps


def run_init(opts: InitOptions) -> None:
    existing = set(load_hosts(opts.ctx_root))
    if opts.name is None:
        name = random_name(existing)
    else:
        if not HOST_NAME_RE.match(opts.name):
            raise click.ClickException(f"invalid host name '{opts.name}'")
        if opts.name in existing:
            raise click.ClickException(f"host '{opts.name}' already exists in ctx")
        name = opts.name

    if opts.no_probe and opts.engine is None:
        raise click.ClickException("--engine is required when --no-probe is set")
    if not opts.no_bootstrap and opts.flakes_root is None and not opts.dry_run:
        raise click.ClickException(
            "cannot bootstrap: parent flakes repo not found (pass --no-bootstrap)"
        )

    location = opts.location
    with ExitStack() as stack:
        need_session = not opts.no_probe or (not opts.no_bootstrap and not opts.dry_run)
        session = (
            stack.enter_context(SshSession(opts.target, extra_args=opts.extra_ssh))
            if need_session
            else None
        )

        probed = (
            probe_target(opts.target, session=session, extra_args=opts.extra_ssh)
            if not opts.no_probe
            else {}
        )
        bench: dict[str, Any] = {}
        if (
            not opts.no_probe
            and not opts.no_bench
            and (opts.sni is None or opts.explicit_bw is None)
        ):
            click.secho(
                "[step] probing local SNI mirrors and Cloudflare speedtest...",
                err=True,
                fg="cyan",
            )
            bench = bench_target(
                target=opts.target,
                session=session,
                extra_args=opts.extra_ssh,
                want_sni=(opts.sni is None),
                want_bw=(opts.explicit_bw is None),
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

        resolved_sni, up_mbps, down_mbps = _resolve_tuning(opts, bench)
        net = resolve_network_plan(
            target_host=opts.target.host,
            probed=probed,
            engine=opts.engine,
            extra_ipv6=opts.ipv6,
        )

        facts_text = render_facts(
            build_facts(
                provider=opts.provider,
                engine=net.engine,
                capabilities=net.cap_overrides,
                arch=probed.get("arch") or "x86_64-linux",
                memory_mb=opts.memory
                if opts.memory is not None
                else probed.get("memory_mb"),
                location=location,
                upstream=opts.upstream,
                ssh_address=net.ssh_address,
                ssh_port=opts.target.port,
                interface=net.interface,
                ipv4_cfg=net.ipv4_cfg,
                ipv6_cfg=net.ipv6_cfg,
                usque_http2=opts.usque_http2,
                vless_port=opts.vless_port,
                hy2_port=opts.hy2_port,
                sni=resolved_sni,
                up_mbps=up_mbps,
                down_mbps=down_mbps,
            )
        )

        manifest_path = opts.ctx_root / "hosts" / "drifting" / name / "facts.json"
        if opts.dry_run:
            click.echo(f"# {manifest_path}\n{facts_text}", nl=False)
            click.secho(
                f"[dry-run] would generate vars for {name}, "
                f"{'skip bootstrap' if opts.no_bootstrap else 'bootstrap + wait'}, "
                f"{'skip downstream deploy' if opts.no_downstream else 'deploy downstream'}",
                err=True,
                fg="yellow",
            )
            return

        manifest_path.parent.mkdir(parents=True, exist_ok=True)
        manifest_path.write_text(facts_text, encoding="utf-8")
        git_stage(opts.ctx_root, [manifest_path])
        click.secho(f"[ok]   wrote {manifest_path}", err=True, fg="green")

        run_vars(opts.ctx_root, "generate")

        if not opts.no_bootstrap:
            assert opts.flakes_root is not None
            run_bootstrap_push(
                ctx_root=opts.ctx_root,
                flakes_root=opts.flakes_root,
                name=name,
                target=opts.target,
                session=session,
                extra_args=opts.extra_ssh,
                wait=True,
                downstream=not opts.no_downstream,
            )
