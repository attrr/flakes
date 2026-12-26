"""Unit tests for ctx host drop discovery, cross-reference detection, and downstream calculation."""

from __future__ import annotations

from pathlib import Path

from ops.drifting.drop import (
    _compute_downstream,
    find_cross_references,
    find_ctx_host_dirs,
)


def test_find_ctx_host_dirs_mirrors_nested_discovery(tmp_path: Path) -> None:
    (tmp_path / "hosts" / "alpha").mkdir(parents=True)
    (tmp_path / "hosts" / "alpha" / "default.nix").write_text("{}\n")

    (tmp_path / "hosts" / "local" / "beta").mkdir(parents=True)
    (tmp_path / "hosts" / "local" / "beta" / "default.nix").write_text("{}\n")

    (tmp_path / "hosts" / "drifting" / "g1a2").mkdir(parents=True)
    (tmp_path / "hosts" / "drifting" / "g1a2" / "facts.json").write_text("{}\n")

    (tmp_path / "hosts" / "shared" / "ignored").mkdir(parents=True)
    (tmp_path / "hosts" / "shared" / "ignored" / "default.nix").write_text("{}\n")

    found = find_ctx_host_dirs(tmp_path)
    assert set(found) == {"alpha", "beta", "g1a2"}
    assert found["beta"] == tmp_path / "hosts" / "local" / "beta"
    assert found["g1a2"] == tmp_path / "hosts" / "drifting" / "g1a2"


def test_find_cross_references_dedups_and_ignores_self(tmp_path: Path) -> None:
    for rel, content in (
        ("hosts/ren/default.nix", "{ a = hosts.ren.foo; }\n"),
        ("hosts/yata/default.nix", "{ a = hosts.ren.ips; b = hosts.ren.key; }\n"),
        ("hosts/iwa/default.nix", "{ x = hosts.ren.url; y = hosts.ren-2.url; }\n"),
    ):
        p = tmp_path / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content)

    host_dirs = find_ctx_host_dirs(tmp_path)
    refs = find_cross_references(tmp_path, {"ren"}, host_dirs)
    assert refs == [
        ("hosts/iwa/default.nix", "hosts.ren"),
        ("hosts/yata/default.nix", "hosts.ren"),
    ]


def test_compute_downstream() -> None:
    hosts = {
        "exit1": {
            "services": {
                "exitnode": True,
                "telemetry": True,
                "sing-box": False,
                "telemetry-relay": False,
            }
        },
        "plain": {
            "services": {
                "exitnode": False,
                "telemetry": False,
                "sing-box": False,
                "telemetry-relay": False,
            }
        },
        "gw": {
            "services": {
                "exitnode": False,
                "telemetry": False,
                "sing-box": True,
                "telemetry-relay": False,
            }
        },
        "relay": {
            "services": {
                "exitnode": True,
                "telemetry": False,
                "sing-box": False,
                "telemetry-relay": True,
            }
        },
    }
    assert _compute_downstream(hosts, {"exit1"}) == ["gw", "relay"]
    assert _compute_downstream(hosts, {"plain"}) == []
    assert _compute_downstream(hosts, {"relay"}) == ["gw"]
