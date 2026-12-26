"""Automatic local SNI mirror selection and Cloudflare bandwidth benchmarking."""

from __future__ import annotations

import http.client
import json
import os
import shlex
import socket
import ssl
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

import click

from ..ssh import CURL_FIND_SNIPPET, SshSession, Target, is_ip, run_remote_sh

ARCH_MIRRORS_URL = "https://archlinux.org/mirrors/status/json/"
ARCH_MIRRORS_TTL = 86400
# sing-box's REALITY server rejects target handshake records exceeding its 8 KiB s2c buffer.
REALITY_MAX_RECORD_BYTES = 8192
USER_AGENT = "flakes-drifting/1"
FALLBACK_SNI = (
    "www.samba.org",
    "docs.voidlinux.org",
    "www.haskell.org",
    "ocaml.org",
    "www.haproxy.org",
    "www.dovecot.org",
    "www.postfix.org",
    "ffmpeg.org",
)

_MIRROR_SUBDOMAIN_TOKENS = (
    "mirror",
    "arch",
    "ftp",
    "dl",
    "download",
    "pkg",
    "package",
    "repo",
    "linux",
    "files",
)
_SLD_MARKERS = {"co", "ac", "edu", "org", "com", "net", "gov", "ne", "or"}

_GEO_SCRIPT = (
    "set -eu\n"
    + CURL_FIND_SNIPPET
    + """
if [ -z "$CURL" ]; then
  echo "NO_CURL=1"
  exit 0
fi
META=$("$CURL" -fsS --max-time 5 -H 'Referer: https://speed.cloudflare.com/' https://speed.cloudflare.com/meta 2>/dev/null) \\
  && printf '%s\\n' "$META" \\
  || "$CURL" -fsS --max-time 5 https://1.1.1.1/cdn-cgi/trace 2>/dev/null \\
  || true
"""
)

_SNI_PROLOGUE = (
    "set -eu\n"
    + CURL_FIND_SNIPPET
    + r"""
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
probe_one() {
  h="$3"
  hdr=$("$CURL" -sS -I --connect-timeout 4 --max-time 5 --tlsv1.3 --http2 -w '\n__META__ %{http_version} %{http_code} %{time_appconnect}' "https://$h/" 2>/dev/null || true)
  meta=$(printf '%s\n' "$hdr" | awk '/^__META__ / {print $2, $3, $4}')
  ver=$(printf '%s' "$meta" | awk '{print $1}')
  if [ "$ver" != "2" ] && [ "${h#www.}" != "$h" ]; then
    h="${h#www.}"
    hdr=$("$CURL" -sS -I --connect-timeout 4 --max-time 5 --tlsv1.3 --http2 -w '\n__META__ %{http_version} %{http_code} %{time_appconnect}' "https://$h/" 2>/dev/null || true)
    meta=$(printf '%s\n' "$hdr" | awk '/^__META__ / {print $2, $3, $4}')
    ver=$(printf '%s' "$meta" | awk '{print $1}')
  fi
  code=$(printf '%s' "$meta" | awk '{print $2}')
  t=$(printf '%s' "$meta" | awk '{print $3}')
  cdn=$(printf '%s\n' "$hdr" | tr -d '\r' | awk '
    {
      l = tolower($0)
      if (l ~ /^(cf-ray|cf-cache-status|x-amz-cf-id|x-amz-cf-pop|x-fastly-request-id|fastly-restarts|x-akamai-|akamai-|x-vercel-id|x-vercel-cache|x-nf-request-id|x-azure-ref|x-msedge-ref|x-sucuri-id|x-cdn):/) { c = 1; exit }
      if (l ~ /^x-served-by:.*cache-/) { c = 1; exit }
      if (l ~ /^via:.*(cloudfront|fastly|akamai)/) { c = 1; exit }
      if (l ~ /^server:.*(cloudflare|akamaighost|bunnycdn|amazons3|netlify|vercel|fastly|sucuri|ddos-guard|stackpath|edgecast|gws|sffe)/) { c = 1; exit }
    }
    END { print (c ? 1 : 0) }
  ')
  [ -n "$ver" ] && printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$2" "$h" "$ver" "$code" "$t" "$cdn" > "$tmp/$1"
}
"""
)

_BW_SCRIPT = (
    "set -eu\n"
    + CURL_FIND_SNIPPET
    + r"""
DOWN=$("$CURL" -sS -o /dev/null --max-time 8 -H 'Referer: https://speed.cloudflare.com/' -w '%{speed_download}\n' 'https://speed.cloudflare.com/__down?bytes=25000000' 2>/dev/null || true)
UP=$(dd if=/dev/zero bs=1M count=10 2>/dev/null | "$CURL" -sS -o /dev/null --max-time 8 -H 'Referer: https://speed.cloudflare.com/' -w '%{speed_upload}\n' -X POST --data-binary @- 'https://speed.cloudflare.com/__up' 2>/dev/null || true)
echo "DOWN_BPS=${DOWN:-0}"
echo "UP_BPS=${UP:-0}"
"""
)


def _derive_non_mirror_host(host: str) -> str | None:
    """Derive root domain from a mirror FQDN to avoid exposing bulk file mirrors."""
    parts = host.lower().strip(".").split(".")
    if len(parts) < 2:
        return None
    min_len = (
        3
        if (len(parts) >= 3 and len(parts[-1]) == 2 and parts[-2] in _SLD_MARKERS)
        else 2
    )
    base_parts = parts[-min_len:]
    if any(
        tok in label.split("-")
        for label in base_parts[:-1]
        for tok in _MIRROR_SUBDOMAIN_TOKENS
    ):
        return None
    return ".".join(base_parts)


def _is_academic_or_org(base: str) -> bool:
    parts = base.split(".")
    return (
        parts[-1] in ("edu", "org")
        or (len(parts) >= 3 and parts[-2] in ("ac", "edu", "org"))
        or base.startswith(("tu-", "uni-", "fh-", "rwth-", "fu-", "hu-", "eth"))
    )


def _cache_path() -> Path:
    base = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
    return base / "flakes-ops" / "arch-mirrors.json"


def _atomic_write_text(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    tmp_path = Path(tmp)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
        os.replace(tmp_path, path)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def _load_arch_mirrors() -> dict[str, Any] | None:
    cache = _cache_path()
    now = time.time()
    if cache.exists() and (now - cache.stat().st_mtime) < ARCH_MIRRORS_TTL:
        try:
            return json.loads(cache.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            pass
    try:
        req = urllib.request.Request(
            ARCH_MIRRORS_URL, headers={"User-Agent": USER_AGENT}
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            raw = resp.read().decode("utf-8")
        data = json.loads(raw)
        _atomic_write_text(cache, raw)
        return data
    except (OSError, ValueError, http.client.HTTPException):
        if cache.exists():
            try:
                return json.loads(cache.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                return None
        return None


def fetch_local_mirrors(country_code: str | None, limit: int = 25) -> list[str]:
    if not country_code:
        return []
    data = _load_arch_mirrors()
    if not isinstance(data, dict):
        return []
    cc = country_code.upper()
    candidates: list[tuple[int, float, str]] = []
    for entry in data.get("urls", []):
        if (
            entry.get("protocol") != "https"
            or entry.get("active") is not True
            or entry.get("completion_pct") != 1.0
            or entry.get("score") is None
            or (entry.get("country_code") or "").upper() != cc
        ):
            continue
        parsed = urllib.parse.urlparse(entry.get("url") or "")
        host = parsed.hostname
        if not host or parsed.port not in (None, 443) or is_ip(host) is not None:
            continue
        base = _derive_non_mirror_host(host)
        if not base:
            continue
        prio = 0 if _is_academic_or_org(base) else 1
        candidates.append((prio, float(entry["score"]), base))

    candidates.sort(key=lambda item: (item[0], item[1]))
    seen: set[str] = set()
    hosts: list[str] = []
    for _, _, base in candidates:
        if base not in seen:
            seen.add(base)
            hosts.append(f"www.{base}")
            if len(hosts) >= limit:
                return hosts
    return hosts


def _pick_sni(
    local: list[dict[str, Any]], fallback: list[dict[str, Any]]
) -> tuple[str | None, str | None]:
    if local:
        return local[0]["host"], "local"
    if fallback:
        return fallback[0]["host"], "fallback"
    return None, None


def parse_sni_output(raw: str) -> dict[str, Any]:
    local: list[dict[str, Any]] = []
    fallback: list[dict[str, Any]] = []
    for line in raw.splitlines():
        parts = line.strip().split("\t")
        if len(parts) != 6:
            continue
        kind, host, ver, code_str, appconnect, cdn_flag = parts
        if ver != "2" or cdn_flag != "0":
            continue
        try:
            code = int(code_str)
            rtt = float(appconnect)
        except ValueError:
            continue
        if not (200 <= code < 400) or rtt <= 0:
            continue
        rec = {"host": host, "rtt_ms": round(rtt * 1000, 1)}
        if kind == "local":
            local.append(rec)
        elif kind == "fallback":
            fallback.append(rec)

    local.sort(key=lambda r: r["rtt_ms"])
    fallback.sort(key=lambda r: r["rtt_ms"])
    chosen, source = _pick_sni(local, fallback)
    return {"chosen": chosen, "source": source, "local": local, "fallback": fallback}


def _is_reality_compatible(host: str) -> bool:
    """Verify TLS 1.3 + h2 and that no server handshake TLS record exceeds REALITY's buffer."""
    in_bio = ssl.MemoryBIO()
    out_bio = ssl.MemoryBIO()
    ctx = ssl.create_default_context()
    ctx.set_alpn_protocols(["h2", "http/1.1"])
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ssl_obj = ctx.wrap_bio(in_bio, out_bio, server_hostname=host)

    records: list[int] = []
    buf = b""
    try:
        with socket.create_connection((host, 443), timeout=5) as sock:
            sock.settimeout(5)
            while True:
                try:
                    ssl_obj.do_handshake()
                    break
                except ssl.SSLWantReadError:
                    data = out_bio.read()
                    if data:
                        sock.sendall(data)
                    chunk = sock.recv(16384)
                    if not chunk:
                        return False
                    buf += chunk
                    in_bio.write(chunk)
                    while len(buf) >= 5:
                        rlen = int.from_bytes(buf[3:5], "big")
                        if len(buf) < 5 + rlen:
                            break
                        records.append(5 + rlen)
                        buf = buf[5 + rlen :]
        return (
            ssl_obj.version() == "TLSv1.3"
            and ssl_obj.selected_alpn_protocol() == "h2"
            and bool(records)
            and max(records) <= REALITY_MAX_RECORD_BYTES
        )
    except (OSError, ssl.SSLError):
        return False


def _is_directory_index(host: str) -> bool:
    """Return True if https://<host>/ serves a directory listing (e.g. a mirror root)."""
    try:
        req = urllib.request.Request(
            f"https://{host}/", headers={"User-Agent": USER_AGENT}
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            snippet = resp.read(4096).decode("utf-8", errors="ignore").lower()
            return "<title>index of /" in snippet or "<h1>index of /" in snippet
    except (OSError, ValueError, http.client.HTTPException):
        return False


def _filter_sni_candidates(sni_result: dict[str, Any]) -> dict[str, Any]:
    for key in ("local", "fallback"):
        filtered = [
            r
            for r in sni_result.get(key, [])
            if _is_reality_compatible(r["host"]) and not _is_directory_index(r["host"])
        ]
        sni_result[key] = filtered[:5] if key == "local" else filtered
    chosen, source = _pick_sni(
        sni_result.get("local", []), sni_result.get("fallback", [])
    )
    sni_result["chosen"] = chosen
    sni_result["source"] = source
    return sni_result


def recommend_mbps(raw_mbps: float | None) -> int | None:
    if raw_mbps is None or raw_mbps <= 0:
        return None
    return max(20, int(round(raw_mbps * 0.9 / 10) * 10))


def parse_bw_output(raw: str) -> dict[str, Any]:
    vals: dict[str, float] = {}
    for line in raw.splitlines():
        k, sep, v = line.partition("=")
        if sep and k in ("DOWN_BPS", "UP_BPS"):
            try:
                vals[k] = float(v.strip())
            except ValueError:
                pass
    raw_down = (
        round(vals["DOWN_BPS"] * 8 / 1_000_000, 1)
        if vals.get("DOWN_BPS", 0) > 0
        else None
    )
    raw_up = (
        round(vals["UP_BPS"] * 8 / 1_000_000, 1) if vals.get("UP_BPS", 0) > 0 else None
    )
    return {
        "raw_up_mbps": raw_up,
        "raw_down_mbps": raw_down,
        "up_mbps": recommend_mbps(raw_up),
        "down_mbps": recommend_mbps(raw_down),
    }


def _parse_geo(out: str) -> dict[str, Any]:
    if out.startswith("{"):
        try:
            meta = json.loads(out)
            return {
                k: meta.get(k)
                for k in ("country", "city", "asOrganization", "asn", "clientIp")
                if meta.get(k) is not None
            }
        except json.JSONDecodeError:
            return {}
    if "loc=" not in out:
        return {}
    trace = dict(
        (k.strip(), v.strip())
        for line in out.splitlines()
        for k, sep, v in (line.partition("="),)
        if sep
    )
    geo: dict[str, Any] = {}
    if trace.get("loc"):
        geo["country"] = trace["loc"]
    if trace.get("ip"):
        geo["clientIp"] = trace["ip"]
    if trace.get("colo"):
        geo["colo"] = trace["colo"]
    return geo


def _build_sni_script(country_code: str | None) -> str:
    local_hosts = fetch_local_mirrors(country_code, limit=25)
    local_set = set(local_hosts)
    fallback_hosts = [h for h in FALLBACK_SNI if h not in local_set]
    items = [("local", h) for h in local_hosts] + [
        ("fallback", h) for h in fallback_hosts
    ]

    # Bound concurrency to 4 so 64 MiB containers do not thrash or time out.
    lines: list[str] = []
    for i, (kind, host) in enumerate(items, start=1):
        lines.append(f"probe_one {i} {shlex.quote(kind)} {shlex.quote(host)} &")
        if i % 4 == 0:
            lines.append("wait")
    lines.extend(["wait", 'cat "$tmp"/* 2>/dev/null || true'])
    return _SNI_PROLOGUE + "\n".join(lines) + "\n"


def bench_target(
    *,
    target: Target | None = None,
    ssh_alias: str | None = None,
    session: SshSession | None = None,
    extra_args: list[str] | None = None,
    want_sni: bool = True,
    want_bw: bool = True,
) -> dict[str, Any]:
    def _run(script: str):
        return run_remote_sh(
            script,
            target=target,
            ssh_alias=ssh_alias,
            session=session,
            extra_args=extra_args,
        )

    r = _run(_GEO_SCRIPT)
    if r.returncode != 0:
        raise click.ClickException(f"benchmark connection failed (exit {r.returncode})")
    out = r.stdout.strip()
    if out == "NO_CURL=1":
        click.secho(
            "[warn] curl not found on target; skipping sni/bw benchmark",
            err=True,
            fg="yellow",
        )
        return {}

    result: dict[str, Any] = {}
    geo = _parse_geo(out)
    if geo:
        result["geo"] = geo

    if want_sni:
        sr = _run(_build_sni_script(geo.get("country")))
        if sr.returncode == 0:
            result["sni"] = _filter_sni_candidates(parse_sni_output(sr.stdout))

    if want_bw:
        br = _run(_BW_SCRIPT)
        if br.returncode == 0:
            result["bandwidth"] = parse_bw_output(br.stdout)

    return result
