#!/usr/bin/env python3
"""红果上游断粮监控（兜底源方案 A）。

糖果红果靠每日从上游 Xanerix/guoapp 的 APK 提取模块热更新。
上游若停更，同步脚本只会说“本地已是最新”并以 0 退出，
没人知道粮已经断了，直到官方改协议、红果整片失效。

这个脚本每天随同步工作流跑一次，看两个源的最新 APK 资产
距今多少天：
- 主源 Xanerix/guoapp：超过 STALE_DAYS 天没有新 APK，
  判定疑似断粮，退出码 2，工作流据此开/更新报警 Issue。
- 兜底源 Mnyyds/guoapp（同源 fork）：只报告新鲜度，
  主源断粮时可手动从它提取模块喂现有通道
  （见 docs/hongguo-fallback.md），不自动切换——
  同源同协议，自动切换没有收益，还可能把未验证的
  模块推给全部老用户。
- 主源查不到（仓库没了/无 APK/接口报错）：退出码 3，
  同样报警；兜底源查不到只警告，不报警。

通道机制不变：latest.json + sha256 + 失败回滚照旧。
"""

from __future__ import annotations

import json
import os
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PRIMARY_REPO = "Xanerix/guoapp"
FALLBACK_REPO = "Mnyyds/guoapp"
# 上游 pre-release APK 实测约每周更新（2026-12-17 资产，
# 12-24 检查时 7 天）；14 天没新包才报警，避免正常节奏误报。
STALE_DAYS = 14
TOKEN = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""


def api(repo: str, path: str):
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "candy-watch"}
    if TOKEN:
        headers["Authorization"] = f"Bearer {TOKEN}"
    request = urllib.request.Request(
        f"https://api.github.com/repos/{repo}{path}", headers=headers
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def newest_apk(releases: list) -> tuple[str, str, datetime] | None:
    """在最近几条 Release 里找更新时间最新的 APK 资产。

    上游正式版节奏慢、pre-release 资产滚动更新，
    看资产 updated_at 而不是 Release published_at，
    否则正常节奏也会被判断粮。
    """
    best = None
    for release in releases:
        for asset in release.get("assets", []):
            name = asset.get("name", "")
            if not name.endswith(".apk") or "tv" in name or "x86" in name:
                continue
            updated = parse_time(asset.get("updated_at", ""))
            if updated is None:
                continue
            if best is None or updated > best[2]:
                best = (release.get("tag_name", "?"), name, updated)
    return best


def parse_time(value: str) -> datetime | None:
    try:
        return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=timezone.utc
        )
    except (ValueError, TypeError):
        return None


def age_days(updated: datetime, now: datetime) -> float:
    return (now - updated).total_seconds() / 86400


def bundled_version() -> str:
    try:
        manifest = json.loads(
            (ROOT / "bundled-modules" / "hongguo" / "manifest.json").read_text(
                encoding="utf-8"
            )
        )
        return str(manifest.get("version", "?"))
    except (OSError, ValueError):
        return "?"


def check_source(repo: str, now: datetime) -> tuple[str, float | None]:
    """返回 (报告行, APK 年龄天数)；查不到年龄为 None。"""
    try:
        releases = api(repo, "/releases?per_page=10")
    except Exception as error:  # 网络/仓库不存在都算查不到
        return f"- {repo}：查询失败（{error}）", None
    found = newest_apk(releases if isinstance(releases, list) else [])
    if found is None:
        return f"- {repo}：最近 Release 里没有 APK 资产", None
    tag, name, updated = found
    age = age_days(updated, now)
    return (
        f"- {repo}：最新 APK {name}（{tag}，"
        f"{updated:%Y-%m-%d} 更新，距今 {age:.1f} 天）",
        age,
    )


def main() -> int:
    now = datetime.now(timezone.utc)
    lines = [
        "## 红果上游监控",
        "",
        f"- 糖果内置/通道红果版本：{bundled_version()}",
    ]
    primary_line, primary_age = check_source(PRIMARY_REPO, now)
    fallback_line, _ = check_source(FALLBACK_REPO, now)
    lines.append(f"- 主源{primary_line[1:]}")
    lines.append(f"- 兜底源{fallback_line[1:]}")

    if primary_age is None:
        status, code = "unreachable", 3
        lines.append(
            "\n**报警：主源查不到 APK，上游可能已停更/删仓。**"
            "按 docs/hongguo-fallback.md 手动从兜底源提取喂通道。"
        )
    elif primary_age > STALE_DAYS:
        status, code = "stale", 2
        lines.append(
            f"\n**报警：主源 {primary_age:.1f} 天没有新 APK"
            f"（阈值 {STALE_DAYS} 天），疑似断粮。**"
            "红果当前仍可用则先观察；官方改协议失效时"
            "按 docs/hongguo-fallback.md 手动从兜底源提取喂通道。"
        )
    else:
        status, code = "ok", 0
        lines.append("\n主源新鲜，无需处理。")

    report = "\n".join(lines) + "\n"
    print(report)
    report_path = os.environ.get("HONGGUO_WATCH_REPORT")
    if report_path:
        Path(report_path).write_text(report, encoding="utf-8")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write(report)
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"status={status}\n")
    return code


if __name__ == "__main__":
    sys.exit(main())
