"""生成糖果的下载站（GitHub Pages）与内置更新清单。

产物：
  dist-pages/index.html   下载页
  dist-pages/v1/latest    客户端 `GET {UPDATE_SERVER_URL}/v1/latest` 读的静态清单
  dist-pages/update.json  同一份清单的别名，便于人工查看与别处引用
"""

from __future__ import annotations

import html
import json
import os
import re
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

REPO = os.environ.get("GITHUB_REPOSITORY", "jiaguoliang2022/guoapp")
TOKEN = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
OUT = Path(os.environ.get("PAGES_OUT", "docs"))

MIRRORS = [
    ("gh-proxy 加速", "推荐，速度较快", "https://gh-proxy.org/"),
    ("GitHub 直连", "官方 Release 原始地址", ""),
    ("ghfast 加速", "备用加速线路", "https://ghfast.top/"),
    ("ghproxy 备用", "较慢，最后兜底", "https://gh-proxy.com/"),
]

ARCH_LABELS = {
    "arm64-v8a": "安卓手机 · arm64（新机型）",
    "armeabi-v7a": "安卓手机 · armeabi（旧机型）",
    "x86_64": "模拟器 · x86_64",
}
TV_LABELS = {
    "arm64-v8a": "电视 · arm64（电视首选）",
    "armeabi-v7a": "电视 · armeabi（老电视）",
}
DESKTOP_LABELS = [
    ("windows-x64-setup.exe", "Windows 安装包"),
    ("windows-x64.zip", "Windows 便携版"),
    ("macos-universal.dmg", "macOS 通用 DMG"),
    ("linux-x86_64.AppImage", "Linux AppImage"),
    ("ios-unsigned.ipa", "iOS 未签名 IPA"),
]


def api(path: str) -> object:
    request = urllib.request.Request(
        f"https://api.github.com/repos/{REPO}{path}",
        headers={
            "Authorization": f"Bearer {TOKEN}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "guoapp-pages",
        },
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def releases() -> list[dict]:
    data = api("/releases?per_page=40")
    items = [item for item in data if not item.get("draft")]
    # GitHub 的列表顺序偶发把新 Release 排到中间，按语义版本自己排序，避免清单回落旧版。
    return sorted(items, key=release_key, reverse=True)


def release_key(release: dict) -> tuple[int, ...]:
    text = f"{release.get('name') or ''} {release.get('tag_name') or ''}"
    match = re.search(r"\d+\.\d+\.\d+(?:\+\d+)?", text)
    if not match:
        return (0,)
    parts = re.split(r"[.+]", match.group(0))
    return tuple(int(part) for part in parts if part.isdigit())


def display(tag: str, name: str) -> str:
    match = re.search(r"\d+\.\d+\.\d+", name or "") or re.search(r"\d+\.\d+\.\d+", tag or "")
    return match.group(0) if match else (name or tag)


def size_label(size: int) -> str:
    return f"{size / 1024 / 1024:.1f} MB"


def changelog(body: str) -> list[str]:
    lines = []
    started = False
    for raw in (body or "").splitlines():
        line = raw.strip()
        if line.startswith("更新内容"):
            started = True
            continue
        if started and line.startswith("-"):
            lines.append(line[1:].strip())
        elif started and line and not line.startswith("-"):
            break
    return lines


def pick(assets: list[dict], suffix: str, flavor: str = "") -> dict | None:
    for asset in assets:
        name = asset.get("name", "")
        if suffix not in name:
            continue
        if flavor == "tv" and not name.startswith("guoapp-tv-"):
            continue
        if flavor == "mobile" and name.startswith("guoapp-tv-"):
            continue
        return asset
    return None


def mirror_urls(url: str) -> list[tuple[str, str, str]]:
    return [(title, note, (prefix + url) if prefix else url) for title, note, prefix in MIRRORS]


def render_latest(release: dict) -> str:
    assets = release.get("assets", [])
    phone = pick(assets, "-arm64-v8a.apk", "mobile")
    if phone is None:
        phone = pick(assets, "-armeabi-v7a.apk", "mobile")
    version = release.get("name") or release.get("tag_name", "")
    sha = (release.get("body") or "")
    match = re.search(r"SHA-256：([0-9a-fA-F]{64})", sha)
    digest = match.group(1) if match else ""
    published = release.get("published_at") or release.get("created_at") or ""
    date = published[:10]
    notes = changelog(release.get("body") or "")
    buttons = "".join(
        f'<a class="mirror" href="{html.escape(url)}"><span class="mirror-title">{html.escape(title)}</span>'
        f'<span class="mirror-note">{html.escape(note)}</span></a>'
        for title, note, url in mirror_urls(phone["browser_download_url"])
    ) if phone else ""
    tv_cards = ""
    for abi, label in TV_LABELS.items():
        asset = pick(assets, f"-{abi}.apk", "tv")
        if asset:
            tv_cards += (
                f'<a class="chip" href="{html.escape(asset["browser_download_url"])}">'
                f'{html.escape(label)}<em>{size_label(asset["size"])}</em></a>'
            )
    mobile_cards = ""
    for abi, label in ARCH_LABELS.items():
        asset = pick(assets, f"-{abi}.apk", "mobile")
        if asset:
            mobile_cards += (
                f'<a class="chip" href="{html.escape(asset["browser_download_url"])}">'
                f'{html.escape(label)}<em>{size_label(asset["size"])}</em></a>'
            )
    desktop_cards = ""
    for needle, label in DESKTOP_LABELS:
        asset = pick(assets, needle)
        if asset:
            desktop_cards += (
                f'<a class="chip" href="{html.escape(asset["browser_download_url"])}">'
                f'{html.escape(label)}<em>{size_label(asset["size"])}</em></a>'
            )
    note_html = "".join(f"<li>{html.escape(line)}</li>" for line in notes)
    size = size_label(phone["size"]) if phone else ""
    return f"""
<section class="hero">
  <div class="hero-head">
    <span class="pulse"></span>已同步最新版本
  </div>
  <h1>糖果</h1>
  <p class="tagline">短剧客户端 · 全平台安装包下载</p>
  <div class="version-row">
    <strong>{html.escape(version)}</strong>
    <span>{size}</span>
    <span>{html.escape(date)}</span>
  </div>
  {f'<ul class="notes">{note_html}</ul>' if note_html else ''}
  <div class="mirrors">{buttons}</div>
  <details class="digest">
    <summary>SHA-256 校验</summary>
    <code>{html.escape(digest)}</code>
  </details>
  <div class="group">
    <h2>安卓手机 / 平板</h2>
    <div class="chips">{mobile_cards}</div>
  </div>
  <div class="group">
    <h2>安卓电视 / 盒子</h2>
    <div class="chips">{tv_cards}</div>
  </div>
  <div class="group">
    <h2>电脑与 iOS</h2>
    <div class="chips">{desktop_cards}</div>
  </div>
</section>
"""


def render_history(items: list[dict]) -> str:
    rows = []
    for release in items:
        assets = release.get("assets", [])
        phone = pick(assets, "-arm64-v8a.apk", "mobile") or pick(
            assets, "-armeabi-v7a.apk", "mobile"
        )
        if phone is None:
            continue
        notes = changelog(release.get("body") or "")
        summary = " · ".join(notes[:2])
        link = html.escape(phone["browser_download_url"])
        page = html.escape(release["html_url"])
        title = html.escape(display(release.get("tag_name", ""), release.get("name", "")))
        date = html.escape((release.get("published_at") or "")[:10])
        rows.append(
            f"""
<article class="row">
  <div class="row-main">
    <div class="row-title">{title}</div>
    <div class="row-note">{html.escape(summary)}</div>
    <div class="row-meta">{size_label(phone["size"])} · {date}</div>
  </div>
  <div class="row-actions">
    <a class="mini" href="{link}">下载 APK</a>
    <a class="mini ghost" href="{page}">Release</a>
  </div>
</article>"""
        )
    return f"""
<section class="history">
  <h2>历史版本</h2>
  <p class="hint">旧版本仅供回退，新设备建议安装上方最新版。</p>
  {"".join(rows)}
</section>
"""


PAGE = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>糖果 · 安装包下载</title>
<style>
:root {
  color-scheme: dark;
  --ink: #05070a;
  --ink-2: #0b0f14;
  --card: rgba(255,255,255,.06);
  --line: rgba(255,255,255,.10);
  --text: #f4f5f7;
  --muted: rgba(244,245,247,.58);
  --muted-2: rgba(244,245,247,.36);
}
* { box-sizing: border-box; }
body {
  margin: 0;
  background:
    radial-gradient(120% 60% at 50% 0%, rgba(64,120,255,.16), transparent 60%),
    radial-gradient(90% 50% at 80% 10%, rgba(255,140,80,.10), transparent 60%),
    var(--ink);
  color: var(--text);
  font: 15px/1.6 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Noto Sans SC", sans-serif;
  -webkit-font-smoothing: antialiased;
}
.wrap { max-width: 720px; margin: 0 auto; padding: 56px 20px 80px; }
.hero-head { display: inline-flex; align-items: center; gap: 8px; padding: 6px 12px; border: 1px solid var(--line); border-radius: 999px; font-size: 12px; color: var(--muted); }
.pulse { width: 6px; height: 6px; border-radius: 50%; background: #57d68a; box-shadow: 0 0 0 4px rgba(87,214,138,.16); }
h1 { margin: 18px 0 4px; font-size: 46px; line-height: 1.05; letter-spacing: -1.2px; font-weight: 700; }
.tagline { margin: 0; color: var(--muted); font-size: 15px; letter-spacing: .2px; }
.version-row { display: flex; gap: 14px; align-items: baseline; margin-top: 22px; }
.version-row strong { font-size: 22px; letter-spacing: -.4px; }
.version-row span { color: var(--muted-2); font-size: 13px; }
.notes { margin: 18px 0 0; padding: 0; list-style: none; display: grid; gap: 8px; }
.notes li { position: relative; padding-left: 14px; color: var(--muted); font-size: 13.5px; line-height: 1.55; }
.notes li::before { content: ""; position: absolute; left: 0; top: 8px; width: 4px; height: 4px; border-radius: 50%; background: var(--muted-2); }
.mirrors { margin-top: 26px; display: grid; gap: 10px; }
.mirror { display: flex; flex-direction: column; gap: 2px; padding: 16px 20px; border-radius: 999px; background: #f4f5f7; color: #0a0d12; text-decoration: none; }
.mirror-title { font-size: 15px; font-weight: 600; letter-spacing: -.2px; }
.mirror-note { font-size: 12px; color: rgba(10,13,18,.55); }
.digest { margin-top: 18px; border-top: 1px solid var(--line); padding-top: 12px; }
.digest summary { cursor: pointer; color: var(--muted-2); font-size: 12px; list-style: none; }
.digest code { display: block; margin-top: 8px; word-break: break-all; color: var(--muted); font-size: 12px; }
.group { margin-top: 34px; }
h2 { font-size: 13px; letter-spacing: .6px; text-transform: uppercase; color: var(--muted-2); font-weight: 600; margin: 0 0 10px; }
.chips { display: flex; flex-wrap: wrap; gap: 8px; }
.chip { display: inline-flex; align-items: center; gap: 8px; padding: 10px 14px; border-radius: 999px; background: var(--card); border: 1px solid var(--line); color: var(--text); text-decoration: none; font-size: 13px; }
.chip em { font-style: normal; color: var(--muted-2); font-size: 11px; }
.history { margin-top: 54px; }
.hint { color: var(--muted-2); font-size: 12.5px; margin: 0 0 14px; }
.row { display: flex; gap: 16px; justify-content: space-between; align-items: center; padding: 16px 0; border-top: 1px solid var(--line); }
.row-title { font-size: 16px; font-weight: 600; letter-spacing: -.2px; }
.row-note { margin-top: 4px; color: var(--muted); font-size: 12.5px; max-width: 460px; }
.row-meta { margin-top: 6px; color: var(--muted-2); font-size: 11.5px; }
.row-actions { display: flex; gap: 8px; flex-shrink: 0; }
.mini { padding: 9px 16px; border-radius: 999px; background: #f4f5f7; color: #0a0d12; font-size: 12.5px; font-weight: 600; text-decoration: none; }
.mini.ghost { background: transparent; color: var(--muted); border: 1px solid var(--line); }
.foot { margin-top: 48px; color: var(--muted-2); font-size: 12px; text-align: center; }
@media (max-width: 520px) {
  .wrap { padding: 40px 16px 64px; }
  h1 { font-size: 36px; }
  .row { flex-direction: column; align-items: flex-start; }
}
</style>
</head>
<body>
<main class="wrap">
__LATEST__
__HISTORY__
<p class="foot">更新仓库 <a href="https://github.com/__REPO__" style="color:inherit">__REPO__</a></p>
</main>
</body>
</html>
"""


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "v1").mkdir(exist_ok=True)
    data = releases()
    if not data:
        raise SystemExit("没有可用的 Release")
    latest = data[0]
    assets = latest.get("assets", [])
    phone = pick(assets, "-arm64-v8a.apk", "mobile") or pick(assets, "-armeabi-v7a.apk", "mobile")
    if phone is None:
        raise SystemExit("最新 Release 缺少安卓安装包")
    version = display(latest.get("tag_name", ""), latest.get("name", ""))
    version_row = re.search(r"\d+\.\d+\.\d+\+\d+", latest.get("body") or "")
    version_full = version_row.group(0) if version_row else version

    def asset_digest(asset: dict) -> str:
        digest = asset.get("digest") or ""
        return digest.removeprefix("sha256:").lower() if digest.startswith("sha256:") else ""

    # 客户端按资产名取 size/sha256 做完整性校验；旧客户端忽略新字段。
    # digest 来自 GitHub Release 资产 API，缺失时留空，客户端跳过哈希校验。
    payload = {
        "available": True,
        "version": version_full,
        "url": latest["html_url"],
        "downloadUrl": phone["browser_download_url"],
        "size": phone.get("size", 0),
        "sha256": asset_digest(phone),
        "assets": {
            asset["name"]: {"size": asset.get("size", 0), "sha256": asset_digest(asset)}
            for asset in assets
            if asset.get("name")
        },
    }
    manifest = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    (OUT / "v1" / "latest").write_text(manifest, encoding="utf-8")
    (OUT / "update.json").write_text(manifest, encoding="utf-8")

    page = (
        PAGE.replace("__LATEST__", render_latest(latest))
        .replace("__HISTORY__", render_history(data))
        .replace("__REPO__", REPO)
    )
    (OUT / "index.html").write_text(page, encoding="utf-8")
    print("生成完成：", datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC"), version_full)


if __name__ == "__main__":
    main()
