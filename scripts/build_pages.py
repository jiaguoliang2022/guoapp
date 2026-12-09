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


# 备选线路小链接的短标签（与 MIRRORS 同序，首选线路作主链接不重复出现）
MIRROR_SHORT = ["加速", "直连", "ghfast", "备用"]


def accelerated(url: str) -> str:
    """首选加速线路地址，所有资产主下载链接统一走它。"""
    return MIRRORS[0][2] + url


def alt_links(url: str) -> str:
    """主链接之外的备选线路小链接：直连明确标注，其余加速线路兜底。"""
    return "".join(
        f'<a href="{html.escape(mirror_url)}">{MIRROR_SHORT[i]}</a>'
        for i, (_, _, mirror_url) in enumerate(mirror_urls(url))
        if i > 0
    )


def asset_chip(asset: dict, label: str) -> str:
    url = asset["browser_download_url"]
    return (
        f'<span class="chip"><a class="chip-main" href="{html.escape(accelerated(url))}">'
        f'{html.escape(label)}<em>{size_label(asset["size"])}</em></a>'
        f'<span class="chip-alt">{alt_links(url)}</span></span>'
    )


def _latest_data(release: dict) -> dict:
    assets = release.get("assets", [])
    phone = pick(assets, "-arm64-v8a.apk", "mobile") or pick(
        assets, "-armeabi-v7a.apk", "mobile"
    )
    match = re.search(r"SHA-256：([0-9a-fA-F]{64})", release.get("body") or "")
    return {
        "assets": assets,
        "phone": phone,
        "version": release.get("name") or release.get("tag_name", ""),
        "digest": match.group(1) if match else "",
        "date": (release.get("published_at") or release.get("created_at") or "")[:10],
        "notes": changelog(release.get("body") or ""),
        "size": size_label(phone["size"]) if phone else "",
    }


def render_hero(release: dict) -> str:
    data = _latest_data(release)
    phone = data["phone"]
    primary = ""
    if phone:
        title, note, url = mirror_urls(phone["browser_download_url"])[0]
        primary = (
            f'<a class="btn primary" href="{html.escape(url)}">下载安卓版'
            f'<span>{html.escape(title)} · {data["size"]}</span></a>'
        )
    return f"""
<section class="hero">
  <p class="eyebrow">手机 · 电视 · 电脑 · 同一个糖果</p>
  <h1>让生活<br>多一点<em>甜</em></h1>
  <p class="lead">糖果是全端短剧应用：安卓手机、电视盒子、Windows、macOS、Linux、iOS 都能装。
  内置红果站源开箱即看，站源还能像插件一样自己装、自己换；追剧、弹幕、离线下载、后台播放，该有的都在。</p>
  <div class="meta">
    <span>版本 <strong>{html.escape(data["version"])}</strong></span>
    <span>安卓包 <strong>{data["size"]}</strong></span>
    <span>支持 <strong>Android 7.0 及以上 · 电视 · 桌面</strong></span>
  </div>
  <div class="cta">{primary}<a class="btn ghost" href="#download">全部平台下载</a></div>
</section>
"""


def render_download(release: dict) -> str:
    data = _latest_data(release)
    assets, phone = data["assets"], data["phone"]
    buttons = "".join(
        f'<a class="mirror" href="{html.escape(url)}"><span class="mirror-title">{html.escape(title)}</span>'
        f'<span class="mirror-note">{html.escape(note)}</span></a>'
        for title, note, url in mirror_urls(phone["browser_download_url"])
    ) if phone else ""
    tv_cards = "".join(
        asset_chip(asset, label)
        for abi, label in TV_LABELS.items()
        if (asset := pick(assets, f"-{abi}.apk", "tv"))
    )
    mobile_cards = "".join(
        asset_chip(asset, label)
        for abi, label in ARCH_LABELS.items()
        if (asset := pick(assets, f"-{abi}.apk", "mobile"))
    )
    desktop_cards = "".join(
        asset_chip(asset, label)
        for needle, label in DESKTOP_LABELS
        if (asset := pick(assets, needle))
    )
    note_html = "".join(f"<li>{html.escape(line)}</li>" for line in data["notes"])
    return f"""
<section class="section" id="download">
  <p class="kicker">下载糖果</p>
  <h2>选你的设备，直接装。</h2>
  <p class="sub">当前版本 {html.escape(data["version"])}（{html.escape(data["date"])} 发布）。
  安卓手机与电视是分开的安装包，别装错；覆盖安装可保留追剧与观看记录。
  所有平台链接默认走 GitHub 加速线路，点不动时用旁边小字的直连或备用线路。</p>
  {f'<div class="notes-box"><h3>本次更新</h3><ul class="notes">{note_html}</ul></div>' if note_html else ''}
  <h3 class="group-title">安卓手机 / 平板 · 加速线路</h3>
  <div class="mirrors">{buttons}</div>
  <div class="group"><h3 class="group-title">安卓手机 / 平板 · 按架构</h3><div class="chips">{mobile_cards}</div></div>
  <div class="group"><h3 class="group-title">安卓电视 / 盒子 · 加速下载</h3><div class="chips">{tv_cards}</div></div>
  <div class="group"><h3 class="group-title">电脑与 iOS · 加速下载</h3><div class="chips">{desktop_cards}</div></div>
  <details class="digest"><summary>SHA-256 校验（安卓手机包）</summary><code>{html.escape(data["digest"])}</code></details>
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
        rows.append(
            "<tr>"
            f'<td class="v">{html.escape(display(release.get("tag_name", ""), release.get("name", "")))}</td>'
            f"<td>{html.escape(summary)}</td>"
            f'<td class="d">{html.escape((release.get("published_at") or "")[:10])}<br>{size_label(phone["size"])}</td>'
            f'<td class="a"><a href="{html.escape(accelerated(phone["browser_download_url"]))}">加速下载</a>'
            f'<span class="alt">{alt_links(phone["browser_download_url"])}</span>'
            f'<a href="{html.escape(release["html_url"])}">Release</a></td>'
            "</tr>"
        )
    return f"""
<section class="section" id="history">
  <p class="kicker">版本记录</p>
  <h2>每个版本改了什么。</h2>
  <p class="sub">旧版本仅供回退，新设备建议安装上方最新版。</p>
  <div class="table-wrap"><table>
    <thead><tr><th>版本</th><th>更新内容</th><th>日期 / 大小</th><th>下载</th></tr></thead>
    <tbody>{"".join(rows)}</tbody>
  </table></div>
</section>
"""


PAGE = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>糖果 Candy · 全端短剧应用下载</title>
<meta name="description" content="糖果是全端短剧应用：安卓手机、电视、Windows、macOS、Linux、iOS。内置红果站源，模块化站源管理，弹幕、离线下载、后台播放、应用内更新。">
<style>
:root {
  color-scheme: dark;
  --bg: #0e1014; --bg2: #14171f; --card: rgba(28,31,38,.72);
  --line: rgba(255,255,255,.09); --text: #f4f5f7;
  --muted: rgba(244,245,247,.62); --muted2: rgba(244,245,247,.38);
  --grad: linear-gradient(120deg, #8b5cf6, #3b82f6);
}
* { box-sizing: border-box; }
html { scroll-behavior: smooth; }
body { margin: 0; background:
    radial-gradient(90% 480px at 15% -80px, rgba(139,92,246,.28), transparent 60%),
    radial-gradient(80% 420px at 90% 0, rgba(59,130,246,.22), transparent 60%),
    var(--bg);
  color: var(--text);
  font: 15px/1.65 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Noto Sans SC", sans-serif;
  -webkit-font-smoothing: antialiased; }
a { color: inherit; }
.wrap { max-width: 1080px; margin: 0 auto; padding: 0 20px 72px; }
nav { position: sticky; top: 0; z-index: 9; backdrop-filter: blur(18px);
  background: rgba(14,16,20,.72); border-bottom: 1px solid var(--line); }
.nav-in { max-width: 1080px; margin: 0 auto; padding: 12px 20px; display: flex; align-items: center; gap: 22px; }
.logo { font-size: 20px; font-weight: 800; letter-spacing: .5px; text-decoration: none;
  background: var(--grad); -webkit-background-clip: text; background-clip: text; color: transparent; }
.logo small { font-size: 10px; letter-spacing: 2px; color: var(--muted2); -webkit-text-fill-color: var(--muted2); margin-left: 6px; }
.nav-links { margin-left: auto; display: flex; gap: 18px; align-items: center; }
.nav-links a { color: var(--muted); text-decoration: none; font-size: 13.5px; }
.nav-links a:hover { color: var(--text); }
.nav-dl { background: var(--grad); color: #fff !important; padding: 7px 16px; border-radius: 999px; font-weight: 600; }
.hero { padding: 72px 0 30px; }
.eyebrow { color: var(--muted); font-size: 13px; letter-spacing: 2px; margin: 0 0 14px; }
h1 { margin: 0; font-size: clamp(44px, 8vw, 76px); line-height: 1.08; letter-spacing: -1px; font-weight: 800; }
h1 em { font-style: normal; background: var(--grad); -webkit-background-clip: text; background-clip: text; color: transparent; }
.lead { max-width: 640px; color: var(--muted); font-size: 16.5px; margin: 22px 0 0; }
.meta { display: flex; flex-wrap: wrap; gap: 10px 26px; margin-top: 26px; color: var(--muted); font-size: 13.5px; }
.meta strong { color: var(--text); }
.cta { display: flex; flex-wrap: wrap; gap: 12px; margin-top: 30px; }
.btn { display: inline-flex; flex-direction: column; padding: 13px 26px; border-radius: 999px;
  text-decoration: none; font-weight: 700; font-size: 15px; line-height: 1.3; }
.btn span { font-size: 11.5px; font-weight: 500; opacity: .75; }
.btn.primary { background: var(--grad); color: #fff; box-shadow: 0 10px 32px rgba(99,102,241,.35); }
.btn.ghost { border: 1px solid var(--line); color: var(--text); justify-content: center; background: var(--card); }
.section { padding: 56px 0 6px; }
.kicker { color: #a78bfa; font-size: 12.5px; letter-spacing: 2.5px; font-weight: 700; margin: 0 0 8px; }
h2 { margin: 0; font-size: clamp(26px, 4.5vw, 36px); letter-spacing: -.5px; line-height: 1.2; }
.sub { color: var(--muted); max-width: 680px; margin: 12px 0 0; }
.grid { display: grid; grid-template-columns: repeat(3, 1fr); gap: 14px; margin-top: 28px; }
.card { background: var(--card); border: 1px solid var(--line); border-radius: 18px; padding: 22px; }
.card .ic { width: 38px; height: 38px; border-radius: 12px; background: var(--grad);
  display: grid; place-items: center; font-size: 17px; color: #fff; margin-bottom: 14px; }
.card h3 { margin: 0 0 6px; font-size: 16px; }
.card p { margin: 0; color: var(--muted); font-size: 13.5px; }
.points { display: grid; grid-template-columns: 1fr 1fr; gap: 12px 28px; margin-top: 26px; }
.point { border-left: 2px solid rgba(139,92,246,.55); padding-left: 16px; }
.point strong { display: block; margin-bottom: 2px; }
.point span { color: var(--muted); font-size: 13.5px; }
.steps { display: grid; grid-template-columns: repeat(3, 1fr); gap: 14px; margin-top: 28px; }
.step-col { background: var(--card); border: 1px solid var(--line); border-radius: 18px; padding: 22px; }
.step-col h3 { margin: 0 0 16px; font-size: 16px; }
.step { display: flex; gap: 12px; margin-bottom: 16px; }
.step:last-child { margin-bottom: 0; }
.step b { flex: none; width: 24px; height: 24px; border-radius: 50%; background: var(--grad);
  color: #fff; font-size: 12.5px; display: grid; place-items: center; margin-top: 2px; }
.step strong { display: block; font-size: 14px; }
.step span { color: var(--muted); font-size: 13px; }
.faq { margin-top: 26px; display: grid; gap: 10px; }
.faq details { background: var(--card); border: 1px solid var(--line); border-radius: 14px; padding: 16px 20px; }
.faq summary { cursor: pointer; font-weight: 600; font-size: 14.5px; }
.faq p { color: var(--muted); font-size: 13.5px; margin: 10px 0 0; }
.notes-box { margin-top: 24px; background: var(--card); border: 1px solid var(--line); border-radius: 18px; padding: 20px 22px; }
.notes-box h3 { margin: 0 0 10px; font-size: 15px; }
.notes { margin: 0; padding: 0; list-style: none; display: grid; gap: 7px; }
.notes li { position: relative; padding-left: 15px; color: var(--muted); font-size: 13.5px; }
.notes li::before { content: ""; position: absolute; left: 0; top: 9px; width: 5px; height: 5px; border-radius: 50%; background: #8b5cf6; }
.group { margin-top: 26px; }
.group-title { font-size: 13px; letter-spacing: 1px; color: var(--muted2); margin: 26px 0 12px; }
.mirrors { display: grid; grid-template-columns: repeat(2, 1fr); gap: 10px; }
.mirror { display: flex; flex-direction: column; gap: 1px; padding: 15px 20px; border-radius: 16px;
  background: var(--card); border: 1px solid var(--line); text-decoration: none; }
.mirror:first-child { background: var(--grad); border: none; color: #fff; }
.mirror-title { font-weight: 700; font-size: 14.5px; }
.mirror-note { font-size: 12px; opacity: .65; }
.chips { display: flex; flex-wrap: wrap; gap: 8px; }
.chip { display: inline-flex; align-items: center; gap: 8px; padding: 10px 15px; border-radius: 999px;
  background: var(--card); border: 1px solid var(--line); text-decoration: none; font-size: 13px; }
.chip em { font-style: normal; color: var(--muted2); font-size: 11px; margin-left: 8px; }
.chip-main { color: var(--text); text-decoration: none; font-weight: 600; }
.chip-alt { display: inline-flex; gap: 8px; border-left: 1px solid var(--line); padding-left: 10px; }
.chip-alt a { color: var(--muted2); text-decoration: none; font-size: 11px; }
.chip-alt a:hover { color: #a78bfa; }
.digest { margin-top: 22px; border-top: 1px solid var(--line); padding-top: 12px; }
.digest summary { cursor: pointer; color: var(--muted2); font-size: 12px; }
.digest code { display: block; margin-top: 8px; word-break: break-all; color: var(--muted); font-size: 12px; }
.table-wrap { margin-top: 24px; overflow-x: auto; border: 1px solid var(--line); border-radius: 16px; }
table { width: 100%; border-collapse: collapse; font-size: 13.5px; min-width: 640px; }
th { text-align: left; color: var(--muted2); font-size: 12px; letter-spacing: 1px; padding: 13px 16px; border-bottom: 1px solid var(--line); }
td { padding: 13px 16px; border-bottom: 1px solid var(--line); color: var(--muted); vertical-align: top; }
tr:last-child td { border-bottom: none; }
td.v { color: var(--text); font-weight: 700; white-space: nowrap; }
td.d { white-space: nowrap; font-size: 12px; }
td.a { white-space: nowrap; }
td.a a { color: #a78bfa; text-decoration: none; margin-right: 12px; font-weight: 600; }
td.a .alt a { color: var(--muted2); font-weight: 400; font-size: 11.5px; margin-right: 8px; }
.foot { margin-top: 56px; padding-top: 22px; border-top: 1px solid var(--line);
  color: var(--muted2); font-size: 12.5px; display: flex; flex-wrap: wrap; gap: 8px 22px; }
.foot a { color: var(--muted); text-decoration: none; }
@media (max-width: 820px) { .grid, .steps { grid-template-columns: 1fr 1fr; } .points { grid-template-columns: 1fr; } }
@media (max-width: 560px) {
  .grid, .steps, .mirrors { grid-template-columns: 1fr; }
  .nav-links a:not(.nav-dl) { display: none; }
  .hero { padding-top: 48px; }
}
</style>
</head>
<body>
<nav><div class="nav-in">
  <a class="logo" href="#">糖果<small>CANDY</small></a>
  <div class="nav-links">
    <a href="#features">功能</a><a href="#player">播放</a><a href="#start">上手</a>
    <a href="#faq">常见问题</a><a href="#history">版本记录</a>
    <a class="nav-dl" href="#download">下载</a>
  </div>
</div></nav>
<main class="wrap">
__HERO__

<section class="section" id="features">
  <p class="kicker">功能一览</p>
  <h2>找剧、追剧、看剧，一处搞定。</h2>
  <div class="grid">
    <div class="card"><div class="ic">▦</div><h3>发现 · 榜单 · 分类</h3>
      <p>首页推荐、热门榜单、题材分类一路往下翻，点海报进详情，选集、追剧、下载都在一页。</p></div>
    <div class="card"><div class="ic">◈</div><h3>模块化站源</h3>
      <p>内置红果站源开箱即看；站源以模块管理，可在线安装、导出备份、从本地文件热加载，换源不用换 App。</p></div>
    <div class="card"><div class="ic">▶</div><h3>预载与整集缓存</h3>
      <p>播放进度到 5% 就提前预载下一集，短剧整集缓存到本地，自动连播不转圈，回看直接命中缓存。</p></div>
    <div class="card"><div class="ic">≡</div><h3>弹幕</h3>
      <p>开关、位置、行数、字号都能调，播放页里直接改，不用退出去翻设置。</p></div>
    <div class="card"><div class="ic">↓</div><h3>离线下载</h3>
      <p>整集下载到本地，没网也能看；下载管理里统一查看与清理。</p></div>
    <div class="card"><div class="ic">◐</div><h3>后台与小窗播放</h3>
      <p>切后台、息屏继续播，退出播放页有小窗续播，进度按秒保存，下次接着看。</p></div>
    <div class="card"><div class="ic">◎</div><h3>追剧 · 历史 · 同步</h3>
      <p>追剧与观看历史本机管理，还能用 WebDAV 在自己的设备间同步，换机不丢进度。</p></div>
    <div class="card"><div class="ic">↻</div><h3>应用内更新</h3>
      <p>多条加速线路自动切换，断点续传不重下，下载完做完整性校验，坏包不会装进手机。</p></div>
    <div class="card"><div class="ic">✦</div><h3>V3 界面与电视焦点</h3>
      <p>深色玻璃界面与皮肤色板，手机、平板、电脑、电视各有适配布局；电视端遥控焦点专门打磨，选剧不迷路。</p></div>
  </div>
</section>

<section class="section" id="player">
  <p class="kicker">播放页</p>
  <h2>控制条会自己让开，下一集提前备好。</h2>
  <div class="points">
    <div class="point"><strong>下一集不用等。</strong>
      <span>进度到 5% 就开始预载，拖进度条到中后段也立即触发；短剧整集缓存，自动连播无缝衔接。</span></div>
    <div class="point"><strong>弹幕归你管。</strong>
      <span>播放页内开关弹幕，位置、行数、字号随手调，竖屏也不会挡住画面。</span></div>
    <div class="point"><strong>放下手机也不停。</strong>
      <span>后台、息屏、小窗三种续播，回来点开就是刚才那一秒。</span></div>
    <div class="point"><strong>电视上用遥控器选。</strong>
      <span>电视版单独适配横屏与遥控焦点，方向键选剧、确定开播，不用学新操作。</span></div>
  </div>
</section>

<section class="section" id="start">
  <p class="kicker">三分钟上手</p>
  <h2>装完就会用，不用看说明书。</h2>
  <div class="steps">
    <div class="step-col"><h3>● 安卓手机 / 平板</h3>
      <div class="step"><b>1</b><div><strong>下载对应架构的包</strong>
        <span>新机型选 arm64，旧机型选 armeabi；系统提示「未知来源」时允许本次安装。</span></div></div>
      <div class="step"><b>2</b><div><strong>打开就能看</strong>
        <span>内置红果站源，无需配置；在发现页点一张海报进详情开播。</span></div></div>
      <div class="step"><b>3</b><div><strong>想换站源再装模块</strong>
        <span>到模块管理里在线安装或导入本地模块包，站源随装随换。</span></div></div>
    </div>
    <div class="step-col"><h3>● 电视 / 盒子</h3>
      <div class="step"><b>1</b><div><strong>下电视版安装包</strong>
        <span>电视与手机是分开的包（带 tv 字样），新盒子选 arm64，老盒子选 armeabi。</span></div></div>
      <div class="step"><b>2</b><div><strong>U 盘或电视助手安装</strong>
        <span>把 APK 拷到 U 盘插电视，或用电视助手推送安装。</span></div></div>
      <div class="step"><b>3</b><div><strong>遥控器选剧</strong>
        <span>方向键移动焦点，确定键开播；追剧与历史和手机各记各的，可用 WebDAV 同步。</span></div></div>
    </div>
    <div class="step-col"><h3>● 电脑与 iOS</h3>
      <div class="step"><b>1</b><div><strong>Windows / macOS / Linux</strong>
        <span>Windows 有安装包与便携版，macOS 用通用 DMG，Linux 用 AppImage。</span></div></div>
      <div class="step"><b>2</b><div><strong>iOS 是未签名 IPA</strong>
        <span>需要用自己的证书或侧载工具签名后安装，不能直接点开装。</span></div></div>
      <div class="step"><b>3</b><div><strong>数据互通靠 WebDAV</strong>
        <span>各端填同一个 WebDAV，追剧与历史就能同步过去。</span></div></div>
    </div>
  </div>
</section>

__DOWNLOAD__

<section class="section" id="faq">
  <p class="kicker">常见问题</p>
  <h2>装不上、选错包、更新失败。</h2>
  <div class="faq">
    <details><summary>提示「未知来源 / 无法安装」怎么办？</summary>
      <p>在系统设置里允许当前浏览器或文件管理器「安装未知应用」，再重新点安装包。电视盒子可能要在「设置 → 安全」里打开「允许安装第三方应用」。</p></details>
    <details><summary>arm64、armeabi、电视版，该下哪个？</summary>
      <p>近几年的手机和盒子基本都是 arm64，优先下它；装不上再试 armeabi（旧机型）。电视一定要下带 tv 字样的电视版，手机包在电视上布局不对。x86_64 是给模拟器用的。</p></details>
    <details><summary>手机上能装，电视上装不上？</summary>
      <p>先确认电视是 Android 系统（三星 Tizen、LG webOS 装不了），且系统在 Android 7.0 及以上；再确认下的是电视版、架构选对。电视自带安装器拒绝时，换电视助手或 U 盘文件管理器安装。</p></details>
    <details><summary>iOS 的 IPA 为什么装不上？</summary>
      <p>IPA 未签名是正常状态，需要用自己的 Apple ID 证书或侧载工具签名后才能安装，这是 iOS 的限制，不是包坏了。</p></details>
    <details><summary>应用内更新下载慢或失败？</summary>
      <p>更新会自动在多条加速线路间切换并断点续传，下载完还会校验完整性；一直失败可以到本页手动下最新包覆盖安装，追剧与记录不会丢。</p></details>
    <details><summary>换手机了，追剧和进度怎么带走？</summary>
      <p>在旧设备设置里配好 WebDAV 同步，新设备填同一个 WebDAV 拉取即可；站源模块也可以先导出备份，再在新设备导入。</p></details>
  </div>
</section>

__HISTORY__

<footer class="foot">
  <span>糖果 Candy · 开源项目（GPL-3.0）</span>
  <a href="https://github.com/__REPO__">源码仓库 __REPO__</a>
  <a href="https://github.com/__REPO__/releases">全部版本</a>
</footer>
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
        PAGE.replace("__HERO__", render_hero(latest)).replace("__DOWNLOAD__", render_download(latest))
        .replace("__HISTORY__", render_history(data))
        .replace("__REPO__", REPO)
    )
    (OUT / "index.html").write_text(page, encoding="utf-8")
    print("生成完成：", datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC"), version_full)


if __name__ == "__main__":
    main()
