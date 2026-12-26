"""Unit tests for drifting probing, benchmarking, root discovery, and init network planning."""

from __future__ import annotations

from pathlib import Path

from ops.drifting.bench import _derive_non_mirror_host, parse_bw_output
from ops.drifting.init import derive_location, resolve_network_plan
from ops.drifting.probe import parse_probe_output
from ops.nix import find_ctx_root


def test_parse_probe_output_lxc_and_peer_prefix() -> None:
    raw = """
ARCH=x86_64
CPU=2
ROOTFS=ext4
OPENVZ=0
CAPEFF=0000000008201000
MEMTOTAL_KB=262144
CGROUP_MAX=134217728
---ROUTE4---
default via 10.0.0.1 dev eth0
---ROUTE6---
default via fe80::1 dev eth1
---ADDR---
2: eth0@if10: <BROADCAST,UP> mtu 1500
    inet 10.0.0.2 peer 10.0.0.1/24 scope global eth0
3: eth1: <BROADCAST,UP> mtu 1500
    inet6 2001:db8::2/64 scope global
    inet6 2001:db8::99/64 scope global temporary
    inet6 fe80::1234/64 scope link
""".strip()
    out = parse_probe_output(raw)
    assert out["arch"] == "x86_64-linux"
    assert out["engine"] == "lxc"
    assert out["capabilities"] == {"sys_admin": True, "net_admin": True, "mknod": True}
    assert out["memory_mb"] == 128
    assert out["interface"] == "eth0"
    assert out["ipv4"]["gateway"] == "10.0.0.1"
    assert out["ipv4"]["addresses"][0]["address"] == "10.0.0.2"
    assert out["ipv4"]["addresses"][0]["subnet"] == "/24"
    assert [a["address"] for a in out["ipv6"]["addresses"]] == ["2001:db8::2"]


def test_parse_probe_output_openvz_and_podman() -> None:
    vz = parse_probe_output(
        "ARCH=aarch64\nOPENVZ=1\nROOTFS=simfs\nCAPEFF=0000000000001000\n"
    )
    assert vz["arch"] == "aarch64-linux"
    assert vz["engine"] == "openvz"

    pod = parse_probe_output(
        "ARCH=x86_64\nOPENVZ=0\nROOTFS=overlay\nCAPEFF=0000000000000000\n"
    )
    assert pod["engine"] == "podman"
    assert pod["capabilities"]["net_admin"] is False


def test_resolve_network_plan_nat_lxc() -> None:
    probed = {
        "engine": "lxc",
        "capabilities": {"sys_admin": False, "net_admin": True, "mknod": False},
        "interface": "eth0",
        "ipv4": {
            "gateway": "10.0.0.1",
            "addresses": [{"address": "10.0.0.2", "subnet": "/24", "is_global": False}],
        },
        "ipv6": {
            "gateway": "fe80::1",
            "addresses": [
                {"address": "2001:db8::2", "subnet": "/64", "is_global": True}
            ],
        },
    }
    plan = resolve_network_plan(target_host="203.0.113.10", probed=probed, engine=None)
    assert plan.engine == "lxc"
    assert plan.cap_overrides == {"sys_admin": False, "mknod": False}
    assert plan.effective_net_admin is True
    assert plan.interface == "eth0"
    assert plan.ipv4_cfg == {
        "gateway": "10.0.0.1",
        "subnet": "/24",
        "addresses": ["10.0.0.2"],
        "public": ["203.0.113.10"],
    }
    assert plan.ssh_address is None


def test_resolve_network_plan_podman_without_net_admin() -> None:
    probed = {
        "engine": "podman",
        "capabilities": {"sys_admin": False, "net_admin": False, "mknod": False},
        "interface": "eth0",
        "ipv4": {
            "addresses": [{"address": "10.88.0.2", "subnet": "/16", "is_global": False}]
        },
        "ipv6": {
            "addresses": [
                {"address": "2001:db8::5", "subnet": "/64", "is_global": True}
            ]
        },
    }
    plan = resolve_network_plan(target_host="198.51.100.4", probed=probed, engine=None)
    assert plan.effective_net_admin is False
    assert plan.interface is None
    assert plan.ipv4_cfg == {"public": ["198.51.100.4"]}
    assert plan.ipv6_cfg == {"public": ["2001:db8::5"]}
    assert plan.ssh_address is None


def test_derive_location_and_mirror_filter() -> None:
    assert derive_location({"country": "US", "city": "San Jose"}) == "us-sanjose"
    assert derive_location({"country": "DE", "city": ""}) == "de"
    assert derive_location(None) is None

    assert _derive_non_mirror_host("mirror.adelaide.edu.au") == "adelaide.edu.au"
    assert _derive_non_mirror_host("ftp.research.edu") == "research.edu"
    assert _derive_non_mirror_host("geo.mirror.pkgbuild.com") == "pkgbuild.com"
    assert _derive_non_mirror_host("arch-mirror.example.org") == "example.org"
    assert _derive_non_mirror_host("foo.arch.org") is None


def test_parse_bw_output_and_find_ctx_root_from_subdir(tmp_path: Path) -> None:
    bw = parse_bw_output("DOWN_BPS=12500000\nUP_BPS=6250000\n")
    assert bw["raw_down_mbps"] == 100.0
    assert bw["raw_up_mbps"] == 50.0
    assert bw["down_mbps"] == 90
    assert bw["up_mbps"] == 40

    ctx = tmp_path / "flakes" / "ctx"
    ctx.mkdir(parents=True)
    (ctx / ".sops.yaml").write_text("")
    (ctx / "flake.nix").write_text("{}")
    sub = tmp_path / "flakes" / "hosts" / "daisy"
    sub.mkdir(parents=True)
    assert find_ctx_root(sub) == ctx
