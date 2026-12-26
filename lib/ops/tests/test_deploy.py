"""Unit tests for fleet deploy manifest, selection, argv parsing, and reboot helpers."""

from __future__ import annotations

import pytest

from ops.deploy.cli import split_argv
from ops.deploy.manifest import build_manifest, resolve_selection
from ops.ssh import remote_reboot_cmd


def _sample_hosts() -> dict:
    return {
        "alpha": {
            "metadata": {
                "tags": ["server", "exitnode"],
                "group": "edge",
                "provider": "hetzner",
            },
            "ssh": {"user": "sysadm"},
            "deploy": {
                "enable": True,
                "hostname": "alpha",
                "fast-connection": False,
                "strategy": "switch",
                "on-demand": False,
                "order": 1,
            },
        },
        "beta": {
            "metadata": {"tags": ["desktop"], "group": "home", "provider": None},
            "ssh": {"user": "foo"},
            "deploy": {
                "enable": True,
                "hostname": "beta",
                "fast-connection": True,
                "strategy": "boot",
                "on-demand": True,
                "order": 2,
            },
        },
        "disabled": {
            "metadata": {"tags": ["server"], "group": None, "provider": None},
            "ssh": {"user": "root"},
            "deploy": {
                "enable": False,
                "hostname": "disabled",
                "fast-connection": False,
                "strategy": "switch",
                "on-demand": False,
                "order": 0,
            },
        },
    }


def test_build_manifest_and_selection() -> None:
    m = build_manifest(_sample_hosts())
    assert set(m.hosts) == {"alpha", "beta"}
    assert m.selectors["all"] == ["alpha", "beta"]
    assert m.selectors["edge"] == ["alpha"]

    ordered, explicit = resolve_selection(m, ("all",), ("beta",))
    assert ordered == ["alpha"]
    assert explicit == set()

    ordered, explicit = resolve_selection(m, ("beta",), ())
    assert ordered == ["beta"]
    assert explicit == {"beta"}

    with pytest.raises(ValueError, match="no hosts selected"):
        resolve_selection(m, ("alpha",), ("alpha",))


def test_split_argv_rewrites_excludes_and_preserves_deploy_rs_args() -> None:
    cli_args, extra = split_argv(
        ["all", "-beta", "-j", "4", "--", "--dry-activate", "--fast-connection"],
        {"all", "alpha", "beta"},
    )
    assert cli_args == ["all", "--exclude", "beta", "-j", "4"]
    assert extra == ["--dry-activate", "--fast-connection"]


def test_remote_reboot_cmd_handles_root_and_non_systemd() -> None:
    cmd = remote_reboot_cmd(5)
    assert "id -u" in cmd
    assert "systemd-run --quiet --on-active=5s systemctl reboot" in cmd
    assert "nohup sh -c" in cmd
    assert "/sbin:/usr/sbin" in cmd
