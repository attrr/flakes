#!/usr/bin/env python3
import base64
import hashlib
import hmac
import html
import json
import os
import re
import struct
import sys
import tempfile
import time
from pathlib import Path

import requests
from bs4 import BeautifulSoup

BASE_URL = "https://filelist.io"
USER_AGENT = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36"
REQUEST_TIMEOUT = 20


def generate_totp(secret: str) -> str:
    cleaned = secret.replace(" ", "").upper()
    padding = "=" * ((8 - len(cleaned) % 8) % 8)
    key = base64.b32decode(cleaned + padding)
    counter = int(time.time()) // 30
    msg = struct.pack(">Q", counter)
    digest = hmac.new(key, msg, hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = (struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF) % 1000000
    return f"{code:06d}"


def load_cookies(sess: requests.Session, cookie_file: Path) -> None:
    if not cookie_file.exists():
        return
    try:
        data = json.loads(cookie_file.read_text(encoding="utf-8"))
        for item in data:
            sess.cookies.set(
                item["name"],
                item["value"],
                domain=item.get("domain", ""),
                path=item.get("path", "/"),
            )
    except Exception as exc:
        print(f"Warning: failed to load cookies: {exc}", file=sys.stderr)


def save_cookies(sess: requests.Session, cookie_file: Path) -> None:
    items = [
        {
            "name": c.name,
            "value": c.value,
            "domain": c.domain,
            "path": c.path,
        }
        for c in sess.cookies
    ]
    atomic_write_json(cookie_file, items, mode=0o600)


def atomic_write_json(path: Path, data: object, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
        os.chmod(tmp_name, mode)
        os.replace(tmp_name, path)
    except Exception:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise


def _parse_authed(resp: requests.Response) -> BeautifulSoup | None:
    """Return parsed HTML if *resp* is not a login page, else None."""
    if "login.php" in resp.url:
        return None
    soup = BeautifulSoup(resp.text, "html.parser")
    return None if soup.find("form", id="loginForm") is not None else soup


def _fetch_page(sess: requests.Session, url: str) -> BeautifulSoup | None:
    r = sess.get(url, timeout=REQUEST_TIMEOUT)
    r.raise_for_status()
    return _parse_authed(r)


def login(sess: requests.Session, cookie_file: Path) -> None:
    username = os.environ["FL_USERNAME"]
    password = os.environ["FL_PASS"]
    totp_secret = os.environ["FL_TOTP_SECRET"]

    r = sess.get(f"{BASE_URL}/login.php", timeout=REQUEST_TIMEOUT)
    r.raise_for_status()
    soup = BeautifulSoup(r.text, "html.parser")
    val_input = soup.find("input", {"name": "validator"})
    validator = val_input["value"] if val_input and val_input.has_attr("value") else ""

    payload = {
        "validator": validator,
        "username": username,
        "password": password,
        "code": generate_totp(totp_secret),
        "unlock": "1",
    }
    r_post = sess.post(
        f"{BASE_URL}/takelogin.php", data=payload, timeout=REQUEST_TIMEOUT
    )
    r_post.raise_for_status()

    if _parse_authed(r_post) is None:
        raise RuntimeError("FileList login failed (redirected back to login page)")

    save_cookies(sess, cookie_file)


def fetch_authed(sess: requests.Session, url: str, cookie_file: Path) -> BeautifulSoup:
    soup = _fetch_page(sess, url)
    if soup is None:
        print(f"Session expired while fetching {url}, logging in...", file=sys.stderr)
        sess.cookies.clear()
        login(sess, cookie_file)
        soup = _fetch_page(sess, url)
        if soup is None:
            raise RuntimeError(f"Still redirected to login page after login for {url}")
    save_cookies(sess, cookie_file)
    return soup


def clean_link(href: str) -> str:
    if href.startswith("redir.php?"):
        return href.removeprefix("redir.php?")
    if href.startswith("/"):
        return f"{BASE_URL}{href}"
    if not href.startswith("http"):
        return f"{BASE_URL}/{href}"
    return href


def parse_news(soup: BeautifulSoup) -> list[dict]:
    items = []
    for nb in soup.select("div.nblock"):
        title_el = nb.select_one(".nblock-header h4")
        title = title_el.get_text(" ", strip=True) if title_el else ""

        date_img = nb.select_one("img[alt='Date']")
        raw_date = (
            date_img.parent.get_text(" ", strip=True)
            if date_img and date_img.parent
            else ""
        )
        # Strip relative "(1 day ago)" suffix so timestamps remain stable
        date_ts = re.sub(r"\s*\([^)]*\)\s*$", "", raw_date).strip()

        links = list(
            dict.fromkeys(
                clean_link(a["href"]) for a in nb.select(".nblock-innercontent a[href]")
            )
        )

        colhead = nb.select_one(".nblock-innercontent .colhead")
        body_text = colhead.get_text(" ", strip=True) if colhead else ""
        if len(body_text) > 400:
            body_text = body_text[:397] + "..."

        item_id = f"{date_ts}|{title}"
        items.append(
            {
                "id": item_id,
                "title": title,
                "date": date_ts,
                "body": body_text,
                "links": links,
            }
        )
    return items


def parse_shop(soup: BeautifulSoup) -> dict[str, dict]:
    items = {}
    for form in soup.find_all("form", action="shop.php"):
        opt = form.find("input", {"name": "option"})
        if not opt or not opt.has_attr("value"):
            continue
        opt_id = opt["value"]

        card = form.select_one("div.colhead")
        if not card:
            continue

        title_div = card.find("div", recursive=False)
        name = title_div.get_text(" ", strip=True) if title_div else opt_id

        detail_lines = []
        price_text = ""
        for d in card.select("div"):
            t = d.get_text(" ", strip=True)
            if not t or t == name:
                continue
            if d.find("div"):
                continue
            detail_lines.append(t)
            if "You pay" in t:
                price_text = t

        items[opt_id] = {
            "name": name,
            "price": price_text,
            "details": detail_lines,
        }
    return items


def _redact_tg_token(err: object) -> str:
    return re.sub(r"bot[^/]+", "bot<REDACTED>", str(err))


def send_tg(token: str, chat_id: str, text: str) -> None:
    payload: dict = {
        "chat_id": chat_id,
        "text": text,
        "parse_mode": "HTML",
        "disable_web_page_preview": True,
    }
    if len(text) > 4096:
        # Strip HTML parse_mode when truncating so slicing never splits a tag/entity.
        payload["text"] = re.sub(r"<[^>]+>", "", text)[:4000] + "\n…(truncated)"
        payload.pop("parse_mode", None)
    try:
        resp = requests.post(
            f"https://api.telegram.org/bot{token}/sendMessage",
            json=payload,
            timeout=REQUEST_TIMEOUT,
        )
        resp.raise_for_status()
    except requests.RequestException as exc:
        raise RuntimeError(
            f"Telegram API error ({type(exc).__name__}): {_redact_tg_token(exc)}"
        ) from None


def send_tg_chunks(token: str, chat_id: str, header: str, entries: list[str]) -> None:
    """Send a list of HTML entries split across <=4096-char messages on entry boundaries."""
    batch: list[str] = []
    cur_len = len(header)
    for entry in entries:
        added = len(entry) + (2 if batch else 0)
        if batch and cur_len + added > 4000:
            send_tg(token, chat_id, header + "\n\n".join(batch))
            batch = [entry]
            cur_len = len(header) + len(entry)
        else:
            batch.append(entry)
            cur_len += added
    if batch:
        send_tg(token, chat_id, header + "\n\n".join(batch))


def format_news_msg(item: dict) -> str:
    lines = [
        f"📢 <b>FileList 主页公告: {html.escape(item['title'])}</b>",
        f"🕒 {html.escape(item['date'])}",
    ]
    if item["body"]:
        lines.append(f"\n{html.escape(item['body'])}")
    if item["links"]:
        lines.append("")
        for url in item["links"]:
            lines.append(f"🔗 {html.escape(url)}")
    return "\n".join(lines)


def format_shop_diff(old_shop: dict[str, dict], new_shop: dict[str, dict]) -> list[str]:
    changes = []
    for opt_id, new_item in new_shop.items():
        if opt_id not in old_shop:
            changes.append(
                f"🆕 <b>新增</b>: {html.escape(new_item['name'])} ({html.escape(new_item['price'])})"
            )
            continue
        old_item = old_shop[opt_id]
        if old_item.get("price") != new_item.get("price") or old_item.get(
            "details"
        ) != new_item.get("details"):
            old_desc = " / ".join(
                old_item.get("details") or [old_item.get("price", "")]
            )
            new_desc = " / ".join(
                new_item.get("details") or [new_item.get("price", "")]
            )
            changes.append(
                f"🔄 <b>{html.escape(new_item['name'])}</b>\n"
                f"  旧: {html.escape(old_desc)}\n"
                f"  新: {html.escape(new_desc)}"
            )
    for opt_id, old_item in old_shop.items():
        if opt_id not in new_shop:
            changes.append(f"❌ <b>下架</b>: {html.escape(old_item['name'])}")
    return changes


def main() -> int:
    dry_run = "--dry-run" in sys.argv
    state_dir = Path(
        os.environ.get("STATE_DIRECTORY")
        or os.environ.get("STATE_DIR")
        or "/var/lib/fl-watch"
    )
    cookie_file = state_dir / "cookies.json"
    state_file = state_dir / "state.json"

    tg_token = os.environ.get("TG_BOT_TOKEN", "")
    tg_chat_id = os.environ.get("TG_CHAT_ID", "")
    if not dry_run and (not tg_token or not tg_chat_id):
        print("Error: TG_BOT_TOKEN and TG_CHAT_ID must be set", file=sys.stderr)
        return 1

    sess = requests.Session()
    sess.headers["User-Agent"] = USER_AGENT
    load_cookies(sess, cookie_file)

    try:
        soup_home = fetch_authed(sess, f"{BASE_URL}/index.php", cookie_file)
        soup_shop = fetch_authed(sess, f"{BASE_URL}/shop.php", cookie_file)
        news_items = parse_news(soup_home)
        shop_items = parse_shop(soup_shop)
        if not news_items or not shop_items:
            raise RuntimeError(
                f"Unexpected empty parse result (news={len(news_items)}, shop={len(shop_items)})"
            )
    except Exception as exc:
        err_msg = (
            f"⚠️ <b>FileList 监控抓取失败</b>\n<code>{html.escape(str(exc))}</code>"
        )
        print(err_msg, file=sys.stderr)
        if not dry_run:
            try:
                send_tg(tg_token, tg_chat_id, err_msg)
            except Exception as tg_exc:
                print(
                    f"Failed to send error alert to TG ({type(tg_exc).__name__}): {_redact_tg_token(tg_exc)}",
                    file=sys.stderr,
                )
        return 1

    if dry_run:
        print(
            f"[dry-run] Parsed {len(news_items)} news items, {len(shop_items)} shop items"
        )
        for item in news_items:
            print("NEWS:", item["date"], "|", item["title"], "|", item["links"])
        for opt_id, item in shop_items.items():
            print("SHOP:", opt_id, "|", item["name"], "|", item["price"])
        return 0

    if not state_file.exists():
        state = {
            "seen_news": [item["id"] for item in news_items],
            "shop": shop_items,
        }
        shop_lines = [
            f"• {html.escape(item['name'])}: {html.escape(item['price'])}"
            for item in shop_items.values()
        ]
        startup_msg = (
            f"✅ <b>FileList 监控已启动</b>\n"
            f"已记录 {len(news_items)} 条首页公告、{len(shop_items)} 个商店商品。\n\n"
            f"<b>当前商店快照：</b>\n" + "\n".join(shop_lines)
        )
        send_tg(tg_token, tg_chat_id, startup_msg)
        send_tg(
            tg_token,
            tg_chat_id,
            "📌 <b>最新公告样例（用于核对解析）：</b>\n\n"
            + format_news_msg(news_items[0]),
        )
        atomic_write_json(state_file, state)
        return 0

    state = json.loads(state_file.read_text(encoding="utf-8"))
    seen_list = list(state.get("seen_news", []))
    seen_news = set(seen_list)
    old_shop = state.get("shop", {})

    new_news = [item for item in news_items if item["id"] not in seen_news]
    try:
        for item in reversed(new_news):
            send_tg(tg_token, tg_chat_id, format_news_msg(item))
            seen_news.add(item["id"])
            seen_list.insert(0, item["id"])

        shop_changes = format_shop_diff(old_shop, shop_items)
        if shop_changes:
            send_tg_chunks(
                tg_token, tg_chat_id, "🛒 <b>FileList 商店变动</b>\n\n", shop_changes
            )
        old_shop = shop_items
    finally:
        # Pin currently visible homepage items that were already seen so sticky posts never age out.
        visible_seen = [item["id"] for item in news_items if item["id"] in seen_news]
        ordered_seen = list(dict.fromkeys(visible_seen + seen_list))[:200]
        atomic_write_json(
            state_file,
            {
                "seen_news": ordered_seen,
                "shop": old_shop,
            },
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
