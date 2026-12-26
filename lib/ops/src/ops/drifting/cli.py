"""Click commands for drifting host management."""

from __future__ import annotations

import json
from collections.abc import Callable
from pathlib import Path
from typing import Any, TypeVar

import click

from ..nix import find_ctx_root, find_flakes_root, git_stage, run_vars
from ..ssh import SshSession, Target, extra_ssh_args, parse_port, parse_target
from .bench import bench_target
from .bootstrap import deploy_hosts, run_bootstrap_push
from .drop import make_drop_command
from .init import InitOptions, run_init
from .manifest import drifting_hosts, load_hosts, render_facts, update_facts_tuning
from .probe import probe_target

_F = TypeVar("_F", bound=Callable[..., Any])


def _ssh_target_options(fn: _F) -> _F:
    for dec in (
        click.option(
            "-o",
            "--ssh-opt",
            multiple=True,
            metavar="OPT",
            help="Extra -o option passed to ssh (repeatable)",
        ),
        click.option(
            "-i",
            "--identity",
            type=click.Path(path_type=Path),
            default=None,
            help="SSH identity key file",
        ),
        click.option(
            "-p",
            "--port",
            type=int,
            default=None,
            help="SSH port (alternative to HOST:PORT)",
        ),
    ):
        fn = dec(fn)
    return fn


def _parse_ports(raw: str) -> tuple[int, int]:
    parts = [p.strip() for p in raw.split(",")]
    if any(not p for p in parts):
        raise click.ClickException(f"expected P or P1,P2 for --ports, got '{raw}'")
    if len(parts) == 1:
        p1 = parse_port(parts[0], raw)
        if p1 >= 65535:
            raise click.ClickException(
                "cannot derive second port when --ports is 65535; give P1,P2"
            )
        return p1, p1 + 1
    if len(parts) == 2:
        return parse_port(parts[0], raw), parse_port(parts[1], raw)
    raise click.ClickException(f"expected P or P1,P2 for --ports, got '{raw}'")


def _parse_bw(raw: str) -> tuple[int, int]:
    parts = [p.strip() for p in raw.split("/")]
    try:
        if len(parts) == 1:
            n = int(parts[0])
            vals = (n, n)
        elif len(parts) == 2:
            vals = (int(parts[0]), int(parts[1]))
        else:
            raise ValueError
    except ValueError as e:
        raise click.ClickException(
            f"expected N or UP/DOWN for --bw, got '{raw}'"
        ) from e
    if vals[0] <= 0 or vals[1] <= 0:
        raise click.ClickException(f"bandwidth must be positive, got '{raw}'")
    return vals


def _resolve_root(root: Path) -> Path:
    try:
        return find_ctx_root(root)
    except RuntimeError as e:
        raise click.ClickException(str(e)) from e


def _require_drifting_host(
    hosts: dict[str, dict[str, Any]], name: str
) -> dict[str, Any]:
    host = hosts.get(name)
    if host is None:
        raise click.ClickException(f"unknown host '{name}'")
    if "drifting" not in host["metadata"]["tags"]:
        raise click.ClickException(f"host '{name}' is not tagged drifting")
    return host


@click.group(
    name="drifting",
    context_settings={"help_option_names": ["-h", "--help"]},
)
def drifting_group() -> None:
    """Manage ephemeral drifting proxy nodes (see ctx/docs/drifting.md).

    \b
    Quick flow:
      drifting probe root@203.0.113.10 -p 2222
      drifting init root@203.0.113.10 -p 2222 --ports 20001,20002
      drifting tune <name>
      drifting drop <name>
    """


@drifting_group.command(name="ls")
@click.option("-C", "--root", type=click.Path(path_type=Path), default=".")
def cmd_ls(root: Path) -> None:
    """List drifting hosts from ctx."""
    ctx_root = _resolve_root(root)
    hosts = drifting_hosts(load_hosts(ctx_root))
    if not hosts:
        click.echo("no drifting hosts")
        return

    rows = []
    for name, h in hosts.items():
        m = h["metadata"]
        s = h["ssh"]
        vless = h["services"].get("vless") or {}
        hy2 = h["services"].get("hysteria2") or {}
        ssh_dst = f"{s['address']}:{s['external-port']}" if s["address"] else "-"
        mem = f"{m['specs']['memory']}M" if m["specs"]["memory"] else "-"
        bw = f"{hy2['up-mbps']}/{hy2['down-mbps']}" if hy2 else "-"
        rows.append(
            (
                name,
                m["provider"] or "-",
                m["hosting"].get("location") or "-",
                m["hosting"].get("upstream") or "-",
                m["engine"]["type"] or "-",
                mem,
                ssh_dst,
                str(vless.get("port", "-")),
                str(hy2.get("port", "-")),
                bw,
            )
        )

    headers = (
        "NAME",
        "PROVIDER",
        "LOC",
        "UPSTREAM",
        "ENGINE",
        "MEM",
        "SSH",
        "VLESS",
        "HY2",
        "BW",
    )
    widths = [
        max(len(headers[i]), *(len(r[i]) for r in rows)) for i in range(len(headers))
    ]
    fmt = "  ".join(f"{{:<{w}}}" for w in widths)
    click.echo(fmt.format(*headers))
    for r in rows:
        click.echo(fmt.format(*r))


@drifting_group.command(name="probe")
@click.argument("target", metavar="[USER@]HOST[:PORT]")
@_ssh_target_options
@click.option("--no-bench", is_flag=True, help="Skip SNI and bandwidth benchmarking")
def cmd_probe(
    target: str,
    port: int | None,
    identity: Path | None,
    ssh_opt: tuple[str, ...],
    no_bench: bool,
) -> None:
    """Inspect a newly provisioned container via SSH and benchmark local SNI/bandwidth."""
    t = parse_target(target, port_override=port)
    extra = extra_ssh_args(identity, ssh_opt)
    if no_bench:
        info = probe_target(t, extra_args=extra)
    else:
        with SshSession(t, extra_args=extra) as s:
            info = probe_target(t, session=s, extra_args=extra)
            info.update(bench_target(target=t, session=s, extra_args=extra))
    click.echo(json.dumps(info, indent=2))


@drifting_group.command(name="init")
@click.option("-C", "--root", type=click.Path(path_type=Path), default=".")
@click.argument("target", metavar="[USER@]HOST[:PORT]")
@_ssh_target_options
@click.option("--name", default=None, help="Host name (random 4-char ID if omitted)")
@click.option("--provider", default=None, help="Hosting provider name")
@click.option(
    "--loc", "--location", "location", default=None, help="Hosting PoP/location"
)
@click.option("--upstream", default=None, help="Upstream carrier/network")
@click.option(
    "--ports",
    required=True,
    help="VLESS,HY2 ports (e.g. 20001,20002 or single P -> P,P+1)",
)
@click.option(
    "--sni",
    default=None,
    help="REALITY server-name / ECH outer SNI (auto-probed if omitted)",
)
@click.option(
    "--bw", default=None, help="Hysteria2 UP/DOWN Mbps (auto-benchmarked if omitted)"
)
@click.option(
    "--engine",
    type=click.Choice(["lxc", "incus", "openvz", "podman", "docker"]),
    default=None,
)
@click.option(
    "--memory", type=click.IntRange(min=1), default=None, help="Container RAM in MiB"
)
@click.option("--ipv6", multiple=True, help="Public IPv6 address(es) (repeatable)")
@click.option("--usque-http2", is_flag=True, help="Use HTTP/2 for usque MASQUE")
@click.option("--no-probe", is_flag=True, help="Skip SSH probing (requires --engine)")
@click.option(
    "--no-bench", is_flag=True, help="Skip automatic SNI and bandwidth benchmarking"
)
@click.option(
    "--no-bootstrap", is_flag=True, help="Only write manifest and generate vars"
)
@click.option(
    "--no-downstream",
    is_flag=True,
    help="Skip deploying downstream sing-box/telemetry hosts",
)
@click.option(
    "-n",
    "--dry-run",
    is_flag=True,
    help="Show generated manifest and plan without writing",
)
def cmd_init(
    root: Path,
    target: str,
    port: int | None,
    identity: Path | None,
    ssh_opt: tuple[str, ...],
    name: str | None,
    provider: str | None,
    location: str | None,
    upstream: str | None,
    ports: str,
    sni: str | None,
    bw: str | None,
    engine: str | None,
    memory: int | None,
    ipv6: tuple[str, ...],
    usque_http2: bool,
    no_probe: bool,
    no_bench: bool,
    no_bootstrap: bool,
    no_downstream: bool,
    dry_run: bool,
) -> None:
    """Provision a new drifting node from a fresh container SSH target."""
    ctx_root = _resolve_root(root)
    vless_port, hy2_port = _parse_ports(ports)
    run_init(
        InitOptions(
            ctx_root=ctx_root,
            flakes_root=find_flakes_root(ctx_root),
            target=parse_target(target, port_override=port),
            extra_ssh=extra_ssh_args(identity, ssh_opt),
            vless_port=vless_port,
            hy2_port=hy2_port,
            explicit_bw=_parse_bw(bw) if bw is not None else None,
            name=name,
            provider=provider,
            location=location,
            upstream=upstream,
            engine=engine,
            memory=memory,
            sni=sni,
            ipv6=ipv6,
            usque_http2=usque_http2,
            no_probe=no_probe,
            no_bench=no_bench,
            no_bootstrap=no_bootstrap,
            no_downstream=no_downstream,
            dry_run=dry_run,
        )
    )


@drifting_group.command(name="tune")
@click.option("-C", "--root", type=click.Path(path_type=Path), default=".")
@click.argument("name")
@click.option("--sni-only", is_flag=True, help="Only benchmark and update SNI")
@click.option("--bw-only", is_flag=True, help="Only benchmark and update bandwidth")
@click.option(
    "--no-deploy", is_flag=True, help="Update manifest/vars without deploying"
)
@click.option(
    "-n", "--dry-run", is_flag=True, help="Benchmark and show changes without writing"
)
def cmd_tune(
    root: Path,
    name: str,
    sni_only: bool,
    bw_only: bool,
    no_deploy: bool,
    dry_run: bool,
) -> None:
    """Re-benchmark SNI and bandwidth on a running drifting host and update its manifest."""
    if sni_only and bw_only:
        raise click.ClickException("--sni-only and --bw-only are mutually exclusive")
    ctx_root = _resolve_root(root)
    flakes_root = find_flakes_root(ctx_root)
    hosts = load_hosts(ctx_root)
    _require_drifting_host(hosts, name)

    manifest_path = ctx_root / "hosts" / "drifting" / name / "facts.json"
    if not manifest_path.exists():
        raise click.ClickException(f"facts.json not found: {manifest_path}")
    if not no_deploy and not dry_run and flakes_root is None:
        raise click.ClickException(
            "cannot deploy: parent flakes repo not found (pass --no-deploy)"
        )

    want_sni = not bw_only
    want_bw = not sni_only
    click.secho(f"[step] benchmarking {name} over SSH...", err=True, fg="cyan")
    bench = bench_target(ssh_alias=name, want_sni=want_sni, want_bw=want_bw)
    if not bench:
        raise click.ClickException(f"benchmark produced no results on {name}")

    new_sni = bench.get("sni", {}).get("chosen") if want_sni else None
    bw_info = bench.get("bandwidth", {}) if want_bw else {}
    new_up = bw_info.get("up_mbps") if want_bw else None
    new_down = bw_info.get("down_mbps") if want_bw else None

    if new_sni is None and new_up is None and new_down is None:
        raise click.ClickException(
            f"benchmark produced no usable SNI or bandwidth results on {name}"
        )

    old_facts = json.loads(manifest_path.read_text(encoding="utf-8"))
    new_facts, sni_changed = update_facts_tuning(
        old_facts, sni=new_sni, up_mbps=new_up, down_mbps=new_down
    )
    new_text = render_facts(new_facts)
    unchanged = new_facts == old_facts

    if dry_run:
        click.echo(json.dumps(bench, indent=2))
        if unchanged:
            click.secho("[dry-run] no manifest changes", err=True, fg="yellow")
        else:
            click.echo(f"# {manifest_path}\n{new_text}", nl=False)
        return

    if unchanged:
        click.secho(
            f"[ok]   {name} already matches probed values", err=True, fg="green"
        )
        return

    manifest_path.write_text(new_text, encoding="utf-8")
    git_stage(ctx_root, [manifest_path])
    click.secho(f"[ok]   updated {manifest_path}", err=True, fg="green")

    if sni_changed:
        run_vars(ctx_root, "generate")

    if not no_deploy:
        assert flakes_root is not None
        clients = sorted(n for n, h in hosts.items() if h["services"].get("sing-box"))
        deploy_hosts(flakes_root, [name, *(c for c in clients if c != name)])


@drifting_group.command(name="bootstrap")
@click.option("-C", "--root", type=click.Path(path_type=Path), default=".")
@click.argument("name")
@click.argument("target", metavar="[USER@]HOST[:PORT]", required=False, default=None)
@_ssh_target_options
@click.option(
    "--no-wait", is_flag=True, help="Do not wait for host to come back over SSH"
)
@click.option("--no-downstream", is_flag=True, help="Skip deploying downstream hosts")
def cmd_bootstrap(
    root: Path,
    name: str,
    target: str | None,
    port: int | None,
    identity: Path | None,
    ssh_opt: tuple[str, ...],
    no_wait: bool,
    no_downstream: bool,
) -> None:
    """Stream container-minimal image onto an already-declared drifting host."""
    ctx_root = _resolve_root(root)
    flakes_root = find_flakes_root(ctx_root)
    if flakes_root is None:
        raise click.ClickException("cannot bootstrap: parent flakes repo not found")

    hosts = load_hosts(ctx_root)
    host = _require_drifting_host(hosts, name)

    if target is None:
        addr = host["ssh"]["address"]
        if not addr:
            raise click.ClickException(
                f"host '{name}' has no ssh.address; pass TARGET explicitly"
            )
        resolved_port = (
            parse_port(str(port), "-p/--port")
            if port is not None
            else host["ssh"]["external-port"]
        )
        t = Target(user="root", host=addr, port=resolved_port)
    else:
        t = parse_target(target, port_override=port)

    run_bootstrap_push(
        ctx_root=ctx_root,
        flakes_root=flakes_root,
        name=name,
        target=t,
        session=None,
        extra_args=extra_ssh_args(identity, ssh_opt),
        wait=not no_wait,
        downstream=not no_downstream,
    )


drifting_group.add_command(make_drop_command(drifting_only=True))


def main() -> None:
    drifting_group()
