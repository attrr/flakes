"""Unit tests for drifting probing and init network planning."""

from __future__ import annotations

from drifting.init import derive_location, resolve_network_plan
from drifting.probe import parse_probe_output


def test_parse_probe_output_lxc() -> None:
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
default via fe80::1 dev eth0
---ADDR---
2: eth0@if10: <BROADCAST,UP> mtu 1500
    inet 10.0.0.2/24 brd 10.0.0.255 scope global eth0
    inet6 2001:db8::2/64 scope global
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
    assert plan.ssh_address is None  # matches ipv4.public[0]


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


def test_derive_location() -> None:
    assert derive_location({"country": "US", "city": "San Jose"}) == "us-sanjose"
    assert derive_location({"country": "DE", "city": ""}) == "de"
    assert derive_location(None) is None
