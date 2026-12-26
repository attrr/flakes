"""Two-phase build, reachability probing, and wave-ordered deploy-rs execution."""

from __future__ import annotations

import shlex
import subprocess
import threading
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

import click

from ..ssh import (
    remote_reboot_cmd,
    resolve_ssh_endpoint,
    tcp_reachable,
    wait_for_tcp_reboot,
)
from .manifest import HostSpec, Strategy


@dataclass
class HostResult:
    host: str
    strategy: Strategy
    status: Literal["ok", "rebooted", "skipped", "failed"]
    detail: str = ""
    elapsed: float = 0.0
    log_path: Path | None = None


def probe_hosts(specs: list[HostSpec], timeout: float) -> dict[str, bool]:
    """Check TCP reachability for non-proxied hosts concurrently."""
    if not specs:
        return {}

    def _probe_one(spec: HostSpec) -> bool:
        host, port, uses_proxy = resolve_ssh_endpoint(f"{spec.user}@{spec.hostname}")
        return True if uses_proxy else tcp_reachable(host, port, timeout)

    results: dict[str, bool] = {}
    with ThreadPoolExecutor(max_workers=min(len(specs), 16)) as pool:
        futs = {pool.submit(_probe_one, spec): spec for spec in specs}
        for fut in as_completed(futs):
            results[futs[fut].name] = fut.result()
    return results


def run_checks(flake_ref: str) -> None:
    click.secho(
        f"[check] running `nix flake check {flake_ref}`...", err=True, fg="cyan"
    )
    r = subprocess.run(["nix", "flake", "check", flake_ref], check=False)
    if r.returncode != 0:
        raise click.ClickException(
            f"nix flake check failed with exit code {r.returncode}"
        )


def run_bulk_build(flake_ref: str, specs: list[HostSpec]) -> None:
    attrs = [f"{flake_ref}#deploy.nodes.{s.name}.profiles.system.path" for s in specs]
    click.secho(
        f"[build] building {len(specs)} host(s): {' '.join(s.name for s in specs)}",
        err=True,
        fg="cyan",
    )
    r = subprocess.run(["nix", "build", "--no-link", *attrs], check=False)
    if r.returncode != 0:
        raise click.ClickException(f"nix build failed with exit code {r.returncode}")


def _log_line(lock: threading.Lock, msg: str, fg: str | None = None) -> None:
    with lock:
        click.secho(msg, err=True, fg=fg)


def _deploy_one(
    *,
    spec: HostSpec,
    strategy: Strategy,
    flake_ref: str,
    deploy_rs_args: list[str],
    wan_sem: threading.Semaphore | None,
    stream_output: bool,
    log_dir: Path,
    print_lock: threading.Lock,
) -> HostResult:
    dry_or_test = "--dry-activate" in deploy_rs_args or "--test" in deploy_rs_args
    do_boot = strategy in ("boot", "reboot")

    cmd = ["deploy", "--skip-checks"]
    if not stream_output:
        cmd.append("--no-progress")
    if do_boot and not dry_or_test and "--boot" not in deploy_rs_args:
        cmd.append("--boot")
    cmd.append(f"{flake_ref}#{spec.name}")
    cmd.extend(deploy_rs_args)

    log_path = None if stream_output else log_dir / f"{spec.name}.log"

    acquired = False
    if not spec.fast_connection and wan_sem is not None:
        wan_sem.acquire()
        acquired = True

    t0 = time.monotonic()
    try:
        link = "lan" if spec.fast_connection else "wan"
        _log_line(print_lock, f"[start] {spec.name} ({strategy}, {link})", fg="cyan")
        if stream_output:
            rc = subprocess.run(cmd, check=False).returncode
        else:
            assert log_path is not None
            with log_path.open("w", encoding="utf-8") as fh:
                fh.write(f"$ {shlex.join(cmd)}\n\n")
                fh.flush()
                rc = subprocess.run(
                    cmd, stdout=fh, stderr=subprocess.STDOUT, check=False
                ).returncode
    finally:
        if acquired and wan_sem is not None:
            wan_sem.release()

    elapsed = time.monotonic() - t0
    if rc != 0:
        _log_line(
            print_lock,
            f"[fail]  {spec.name} (deploy exited {rc}, {elapsed:.1f}s)",
            fg="red",
        )
        return HostResult(
            host=spec.name,
            strategy=strategy,
            status="failed",
            detail=f"deploy exited {rc}",
            elapsed=elapsed,
            log_path=log_path,
        )

    if dry_or_test:
        label = "dry/test ok"
    elif strategy == "reboot":
        label = "boot staged"
    elif do_boot:
        label = "booted (pending reboot)"
    else:
        label = "switched"

    _log_line(print_lock, f"[ok]    {spec.name} {label} ({elapsed:.1f}s)", fg="green")
    return HostResult(
        host=spec.name,
        strategy=strategy,
        status="ok",
        detail=label,
        elapsed=elapsed,
        log_path=log_path,
    )


def _trigger_reboot_one(
    *,
    spec: HostSpec,
    prev: HostResult,
    delay_sec: int,
    stream_output: bool,
    print_lock: threading.Lock,
) -> HostResult:
    ssh_cmd = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=15",
        "--",
        f"{spec.user}@{spec.hostname}",
        remote_reboot_cmd(delay_sec),
    ]
    t0 = time.monotonic()
    if stream_output:
        _log_line(print_lock, f"[boot]  {spec.name} triggering reboot...", fg="yellow")
        r = subprocess.run(ssh_cmd, check=False)
    else:
        assert prev.log_path is not None
        with prev.log_path.open("a", encoding="utf-8") as fh:
            fh.write(f"\n$ {shlex.join(ssh_cmd)}\n")
            fh.flush()
            r = subprocess.run(
                ssh_cmd, stdout=fh, stderr=subprocess.STDOUT, check=False
            )
    dt = time.monotonic() - t0

    if r.returncode != 0:
        _log_line(
            print_lock,
            f"[fail]  {spec.name} (deploy --boot ok, reboot ssh exited {r.returncode})",
            fg="red",
        )
        return HostResult(
            host=spec.name,
            strategy=prev.strategy,
            status="failed",
            detail=f"reboot ssh exited {r.returncode}",
            elapsed=prev.elapsed + dt,
            log_path=prev.log_path,
        )

    _log_line(
        print_lock, f"[ok]    {spec.name} reboot scheduled (+{delay_sec}s)", fg="green"
    )
    return HostResult(
        host=spec.name,
        strategy=prev.strategy,
        status="rebooted",
        detail="reboot triggered",
        elapsed=prev.elapsed + dt,
        log_path=prev.log_path,
    )


def _wait_reboot_one(
    *,
    spec: HostSpec,
    prev: HostResult,
    wait_timeout: float,
    probe_timeout: float,
    print_lock: threading.Lock,
) -> HostResult:
    t0 = time.monotonic()
    _log_line(print_lock, f"[wait]  {spec.name} waiting for reboot...", fg="yellow")
    ok = wait_for_tcp_reboot(
        f"{spec.user}@{spec.hostname}", wait_timeout, probe_timeout
    )
    dt = time.monotonic() - t0
    if not ok:
        _log_line(
            print_lock,
            f"[fail]  {spec.name} (timed out waiting after reboot)",
            fg="red",
        )
        return HostResult(
            host=spec.name,
            strategy=prev.strategy,
            status="failed",
            detail="reboot wait timeout",
            elapsed=prev.elapsed + dt,
            log_path=prev.log_path,
        )
    _log_line(print_lock, f"[ok]    {spec.name} back online ({dt:.1f}s)", fg="green")
    return HostResult(
        host=spec.name,
        strategy=prev.strategy,
        status="rebooted",
        detail="back online",
        elapsed=prev.elapsed + dt,
        log_path=prev.log_path,
    )


def _flush_wave_reboots(
    *,
    to_reboot: list[tuple[HostSpec, HostResult]],
    wave_map: dict[str, HostResult],
    stream_output: bool,
    wait: bool,
    wait_timeout: float,
    probe_timeout: float,
    print_lock: threading.Lock,
) -> None:
    delay_sec = 5 if len(to_reboot) > 1 else 1
    if len(to_reboot) > 1:
        click.secho(
            f"[boot]  scheduling reboot (+{delay_sec}s) on {len(to_reboot)} host(s): "
            f"{' '.join(s.name for s, _ in to_reboot)}",
            err=True,
            fg="yellow",
        )
    with ThreadPoolExecutor(max_workers=len(to_reboot)) as pool:
        futs = [
            pool.submit(
                _trigger_reboot_one,
                spec=spec,
                prev=prev,
                delay_sec=delay_sec,
                stream_output=stream_output,
                print_lock=print_lock,
            )
            for spec, prev in to_reboot
        ]
        for fut in as_completed(futs):
            res = fut.result()
            wave_map[res.host] = res

    if not wait:
        return
    to_wait = [
        (spec, wave_map[spec.name])
        for spec, _ in to_reboot
        if wave_map[spec.name].status == "rebooted"
    ]
    if not to_wait:
        return
    with ThreadPoolExecutor(max_workers=len(to_wait)) as pool:
        futs = [
            pool.submit(
                _wait_reboot_one,
                spec=spec,
                prev=prev,
                wait_timeout=wait_timeout,
                probe_timeout=probe_timeout,
                print_lock=print_lock,
            )
            for spec, prev in to_wait
        ]
        for fut in as_completed(futs):
            res = fut.result()
            wave_map[res.host] = res


def run_deploys(
    *,
    specs: list[HostSpec],
    strategy_for: Callable[[HostSpec], Strategy],
    flake_ref: str,
    deploy_rs_args: list[str],
    jobs: int,
    log_dir: Path,
    wait: bool,
    wait_timeout: float,
    probe_timeout: float,
    continue_on_error: bool = False,
) -> list[HostResult]:
    stream_output = len(specs) == 1
    dry_or_test = "--dry-activate" in deploy_rs_args or "--test" in deploy_rs_args
    wan_sem = threading.Semaphore(jobs) if jobs > 0 else None
    print_lock = threading.Lock()

    spec_by_name = {s.name: s for s in specs}
    waves = [
        (order, [s for s in specs if s.order == order])
        for order in sorted({s.order for s in specs})
    ]

    results: list[HostResult] = []
    for idx, (order, wave_specs) in enumerate(waves):
        if len(waves) > 1:
            click.secho(
                f"[wave]  order={order}: {' '.join(s.name for s in wave_specs)}",
                err=True,
                fg="cyan",
            )

        wave_map: dict[str, HostResult] = {}
        with ThreadPoolExecutor(max_workers=len(wave_specs)) as pool:
            futs = [
                pool.submit(
                    _deploy_one,
                    spec=spec,
                    strategy=strategy_for(spec),
                    flake_ref=flake_ref,
                    deploy_rs_args=deploy_rs_args,
                    wan_sem=wan_sem,
                    stream_output=stream_output,
                    log_dir=log_dir,
                    print_lock=print_lock,
                )
                for spec in wave_specs
            ]
            for fut in as_completed(futs):
                res = fut.result()
                wave_map[res.host] = res

        # Flush reboots together AFTER all deploys in the wave finish so rebooting
        # an active exitnode cannot sever another concurrent host's `nix copy`.
        to_reboot = [
            (spec_by_name[name], res)
            for name, res in sorted(wave_map.items())
            if res.status == "ok" and res.strategy == "reboot" and not dry_or_test
        ]
        if to_reboot:
            _flush_wave_reboots(
                to_reboot=to_reboot,
                wave_map=wave_map,
                stream_output=stream_output,
                wait=wait,
                wait_timeout=wait_timeout,
                probe_timeout=probe_timeout,
                print_lock=print_lock,
            )

        wave_results = list(wave_map.values())
        results.extend(wave_results)

        remaining = [s for _, ws in waves[idx + 1 :] for s in ws]
        if (
            remaining
            and not continue_on_error
            and any(r.status == "failed" for r in wave_results)
        ):
            rem_names = ", ".join(s.name for s in remaining)
            click.secho(
                f"[abort] wave order={order} had failures; skipping remaining: {rem_names}",
                err=True,
                fg="red",
            )
            for s in remaining:
                results.append(
                    HostResult(
                        host=s.name,
                        strategy=strategy_for(s),
                        status="skipped",
                        detail="aborted (earlier wave failed)",
                    )
                )
            break

    return results
