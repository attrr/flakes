"""Click CLI entry point for deploy-fleet."""

from __future__ import annotations

import shutil
import sys
import tempfile
from collections.abc import Callable
from pathlib import Path

import click

from ..nix import RepoState, find_repo
from .manifest import (
    HostSpec,
    Manifest,
    Strategy,
    build_manifest,
    eval_deploy_hosts,
    resolve_selection,
)
from .runner import HostResult, probe_hosts, run_bulk_build, run_checks, run_deploys

_OPTIONS_WITH_VALUE = {
    "-j",
    "--jobs",
    "-x",
    "--exclude",
    "--probe-timeout",
    "--wait-timeout",
    "--log-dir",
}


def split_argv(
    argv: list[str], known_selectors: set[str]
) -> tuple[list[str], list[str]]:
    """Split on `--` for deploy-rs args and rewrite `-<selector>` to `--exclude <selector>`."""
    if "--" in argv:
        idx = argv.index("--")
        before, after = argv[:idx], argv[idx + 1 :]
    else:
        before, after = argv, []

    rewritten: list[str] = []
    skip_next = False
    for arg in before:
        if skip_next:
            rewritten.append(arg)
            skip_next = False
            continue
        if arg in _OPTIONS_WITH_VALUE:
            rewritten.append(arg)
            skip_next = True
            continue
        if (
            arg.startswith("-")
            and not arg.startswith("--")
            and len(arg) > 2
            and arg[1:] in known_selectors
        ):
            rewritten.extend(["--exclude", arg[1:]])
        else:
            rewritten.append(arg)

    return rewritten, after


def _print_list(manifest: Manifest) -> None:
    click.echo("Hosts:")
    click.echo(
        f"  {'HOST':<12} {'ORDER':<5} {'STRATEGY':<8} {'LINK':<4} {'ON-DEMAND':<9} SSH"
    )
    for h in sorted(manifest.hosts.values(), key=lambda s: (s.order, s.name)):
        link = "lan" if h.fast_connection else "wan"
        od = "yes" if h.on_demand else "-"
        click.echo(
            f"  {h.name:<12} {h.order:<5} {h.strategy:<8} {link:<4} {od:<9} {h.user}@{h.hostname}"
        )

    groups = {k: v for k, v in manifest.selectors.items() if k not in manifest.hosts}
    click.echo("\nSelectors:")
    for sel in sorted(groups):
        click.echo(f"  {sel:<14} ({len(groups[sel])}) {', '.join(groups[sel])}")


def _print_dry_run(
    *,
    repo: RepoState,
    manifest: Manifest,
    ordered: list[str],
    active: list[HostSpec],
    skipped_results: list[HostResult],
    strategy_for: Callable[[HostSpec], Strategy],
    deploy_rs_args: list[str],
    jobs: int,
    do_bulk_build: bool,
) -> None:
    wan_desc = "unlimited" if jobs == 0 else str(jobs)
    waves = sorted({s.order for s in active})
    wave_desc = (
        f", waves={' -> '.join(str(w) for w in waves)}" if len(waves) > 1 else ""
    )
    click.echo(f"Flake: {repo.flakes_ref}")
    click.echo(
        f"Plan: {len(active)} active, {len(skipped_results)} skipped "
        f"(WAN jobs={wan_desc}, LAN=uncapped, bulk-build={'yes' if do_bulk_build else 'no'}"
        f"{wave_desc})"
    )
    if deploy_rs_args:
        click.echo(f"Extra deploy-rs args: {' '.join(deploy_rs_args)}")
    click.echo(f"\n  {'HOST':<12} {'ORDER':<5} {'ACTION':<8} {'LINK':<4} {'STATUS'}")
    skipped_names = {r.host for r in skipped_results}
    for name in sorted(ordered, key=lambda n: (manifest.hosts[n].order, n)):
        spec = manifest.hosts[name]
        link = "lan" if spec.fast_connection else "wan"
        status = "skip (offline)" if name in skipped_names else "deploy"
        click.echo(
            f"  {name:<12} {spec.order:<5} {strategy_for(spec):<8} {link:<4} {status}"
        )


def _print_summary(results: list[HostResult], log_dir: Path, keep_logs: bool) -> None:
    click.echo("\nSummary:", err=True)
    color_map = {
        "ok": "green",
        "rebooted": "green",
        "skipped": "yellow",
        "failed": "red",
    }
    for r in sorted(results, key=lambda x: x.host):
        timing = f"{r.elapsed:.1f}s" if r.elapsed > 0 else "-"
        detail = f" ({r.detail})" if r.detail else ""
        click.secho(
            f"  {r.host:<12} {r.status:<8} {r.strategy:<6} {timing:<6}{detail}",
            err=True,
            fg=color_map[r.status],
        )

    failed = [r for r in results if r.status == "failed"]
    for r in failed:
        if r.log_path is not None and r.log_path.exists():
            lines = r.log_path.read_text(
                encoding="utf-8", errors="replace"
            ).splitlines()
            click.secho(f"\n--- {r.host} ({r.log_path}) ---", err=True, fg="red")
            click.echo("\n".join(lines[-25:]), err=True)

    if failed and not keep_logs:
        click.secho(f"\nLogs kept in: {log_dir}", err=True, fg="yellow")


def _filter_reachable(
    manifest: Manifest,
    ordered: list[str],
    explicit: set[str],
    strategy_for: Callable[[HostSpec], Strategy],
    *,
    probe_all: bool,
    no_probe: bool,
    probe_timeout: float,
) -> tuple[list[HostSpec], list[HostResult]]:
    if no_probe:
        return [manifest.hosts[n] for n in ordered], []

    to_probe = [
        manifest.hosts[name]
        for name in ordered
        if name not in explicit and (probe_all or manifest.hosts[name].on_demand)
    ]
    if not to_probe:
        return [manifest.hosts[n] for n in ordered], []

    click.secho(
        f"[probe] checking reachability ({', '.join(s.name for s in to_probe)})...",
        err=True,
        fg="cyan",
    )
    reachability = probe_hosts(to_probe, probe_timeout)
    active: list[HostSpec] = []
    skipped: list[HostResult] = []
    for name in ordered:
        spec = manifest.hosts[name]
        if name in reachability and not reachability[name]:
            skipped.append(
                HostResult(
                    host=name,
                    strategy=strategy_for(spec),
                    status="skipped",
                    detail="offline",
                )
            )
        else:
            active.append(spec)
    return active, skipped


def build_cli(
    repo: RepoState | None,
    manifest: Manifest | None,
    deploy_rs_args: list[str],
) -> click.Command:
    @click.command(
        context_settings={"help_option_names": ["-h", "--help"]},
        epilog=(
            "Selectors may be a host, tag, group, provider, suffix, or 'all'. "
            "Exclude with -<selector> or -x/--exclude <selector>. "
            "Append '-- <deploy-rs args>' to forward extra flags to deploy-rs."
        ),
    )
    @click.argument("selectors", nargs=-1)
    @click.option(
        "-x",
        "--exclude",
        "excludes",
        multiple=True,
        help="Exclude hosts matching selector (repeatable; shorthand: -<selector>).",
    )
    @click.option(
        "-j",
        "--jobs",
        default=2,
        show_default=True,
        type=click.IntRange(min=0),
        help="Max concurrent WAN deploys (0 = unlimited; fast-connection LAN hosts are uncapped).",
    )
    @click.option(
        "--switch", "mode_switch", is_flag=True, help="Force switch strategy."
    )
    @click.option("--boot", "mode_boot", is_flag=True, help="Force boot-only strategy.")
    @click.option(
        "--reboot", "mode_reboot", is_flag=True, help="Force boot + reboot strategy."
    )
    @click.option(
        "--wait", is_flag=True, help="Wait for rebooted hosts' SSH port to recover."
    )
    @click.option(
        "--wait-timeout",
        default=120.0,
        show_default=True,
        type=click.FloatRange(min=0.1),
        help="Timeout in seconds when waiting for a rebooted host.",
    )
    @click.option(
        "--probe-timeout",
        default=2.0,
        show_default=True,
        type=click.FloatRange(min=0.1),
        help="TCP probe timeout in seconds for on-demand hosts.",
    )
    @click.option(
        "--probe-all",
        is_flag=True,
        help="Probe all non-explicit hosts and skip offline ones.",
    )
    @click.option(
        "--no-probe",
        is_flag=True,
        help="Do not probe on-demand hosts; attempt all selected targets.",
    )
    @click.option(
        "--continue-on-error",
        is_flag=True,
        help="Continue to later order waves even if an earlier wave has failures.",
    )
    @click.option(
        "--checks", is_flag=True, help="Run `nix flake check` once before building."
    )
    @click.option(
        "--skip-build",
        is_flag=True,
        help="Skip phase-1 bulk `nix build` (auto-skipped with --remote-build).",
    )
    @click.option(
        "-n",
        "--dry-run",
        is_flag=True,
        help="Resolve selectors and probes, print plan, and exit.",
    )
    @click.option(
        "--list",
        "list_all",
        is_flag=True,
        help="List hosts, strategies, and selectors.",
    )
    @click.option(
        "--log-dir",
        type=click.Path(path_type=Path),
        default=None,
        help="Directory for per-host deploy logs (multi-host mode).",
    )
    def cli(
        selectors: tuple[str, ...],
        excludes: tuple[str, ...],
        jobs: int,
        mode_switch: bool,
        mode_boot: bool,
        mode_reboot: bool,
        wait: bool,
        wait_timeout: float,
        probe_timeout: float,
        probe_all: bool,
        no_probe: bool,
        continue_on_error: bool,
        checks: bool,
        skip_build: bool,
        dry_run: bool,
        list_all: bool,
        log_dir: Path | None,
    ) -> None:
        assert repo is not None and manifest is not None
        if list_all:
            _print_list(manifest)
            return
        if not selectors:
            raise click.UsageError(
                "specify at least one selector (or --list); e.g. `all`, `exitnode`, `all -kled`"
            )

        mode_flags: list[Strategy] = []
        if mode_switch:
            mode_flags.append("switch")
        if mode_boot:
            mode_flags.append("boot")
        if mode_reboot:
            mode_flags.append("reboot")
        if len(mode_flags) > 1:
            raise click.UsageError(
                f"conflicting strategy flags: {', '.join(mode_flags)}"
            )
        override_strategy: Strategy | None = mode_flags[0] if mode_flags else None

        if probe_all and no_probe:
            raise click.UsageError("--probe-all and --no-probe are mutually exclusive")

        try:
            ordered, explicit = resolve_selection(manifest, selectors, excludes)
        except ValueError as e:
            raise click.ClickException(str(e)) from e

        def effective_strategy(spec: HostSpec) -> Strategy:
            if override_strategy is not None:
                return override_strategy
            if "--switch" in deploy_rs_args:
                return "switch"
            if "--boot" in deploy_rs_args:
                return "boot"
            return spec.strategy

        active, skipped_results = _filter_reachable(
            manifest,
            ordered,
            explicit,
            effective_strategy,
            probe_all=probe_all,
            no_probe=no_probe,
            probe_timeout=probe_timeout,
        )

        if repo.ctx_dirty_or_unbumped:
            click.secho(
                f"warn: ctx has uncommitted or unbumped changes; using {repo.flakes_ref}",
                err=True,
                fg="yellow",
            )

        do_bulk_build = not skip_build and "--remote-build" not in deploy_rs_args
        if dry_run:
            _print_dry_run(
                repo=repo,
                manifest=manifest,
                ordered=ordered,
                active=active,
                skipped_results=skipped_results,
                strategy_for=effective_strategy,
                deploy_rs_args=deploy_rs_args,
                jobs=jobs,
                do_bulk_build=do_bulk_build,
            )
            return

        if not active:
            click.secho(
                "All selected hosts are offline; nothing to deploy.",
                err=True,
                fg="yellow",
            )
            _print_summary(skipped_results, Path("."), keep_logs=True)
            return

        if checks:
            run_checks(repo.flakes_ref)
        if do_bulk_build:
            run_bulk_build(repo.flakes_ref, active)

        keep_logs = log_dir is not None
        need_log_dir = keep_logs or len(active) > 1
        effective_log_dir = (
            log_dir
            if log_dir is not None
            else (
                Path(tempfile.mkdtemp(prefix="flakes-deploy-"))
                if need_log_dir
                else Path(".")
            )
        )
        if need_log_dir:
            effective_log_dir.mkdir(parents=True, exist_ok=True)

        any_failed = False
        try:
            deploy_results = run_deploys(
                specs=active,
                strategy_for=effective_strategy,
                flake_ref=repo.flakes_ref,
                deploy_rs_args=deploy_rs_args,
                jobs=jobs,
                log_dir=effective_log_dir,
                wait=wait,
                wait_timeout=wait_timeout,
                probe_timeout=probe_timeout,
                continue_on_error=continue_on_error,
            )
            results = skipped_results + deploy_results
            any_failed = any(r.status == "failed" for r in results)
            if len(active) > 1 or skipped_results or any_failed:
                _print_summary(
                    results, effective_log_dir, keep_logs=keep_logs or not need_log_dir
                )
        finally:
            if need_log_dir and not keep_logs and not any_failed:
                shutil.rmtree(effective_log_dir, ignore_errors=True)

        if any_failed:
            sys.exit(1)

    return cli


def main() -> None:
    raw_argv = sys.argv[1:]
    before_sep = raw_argv[: raw_argv.index("--")] if "--" in raw_argv else raw_argv
    if any(arg in ("-h", "--help") for arg in before_sep):
        build_cli(None, None, []).main(
            args=["--help"], prog_name="deploy", standalone_mode=True
        )
        return

    try:
        repo = find_repo()
        manifest = build_manifest(eval_deploy_hosts(repo))
    except RuntimeError as e:
        click.secho(f"Error: {e}", err=True, fg="red")
        sys.exit(1)

    cli_args, deploy_rs_args = split_argv(raw_argv, set(manifest.selectors))
    build_cli(repo, manifest, deploy_rs_args).main(
        args=cli_args,
        prog_name="deploy",
        standalone_mode=True,
    )


if __name__ == "__main__":
    main()
