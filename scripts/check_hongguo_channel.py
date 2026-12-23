#!/usr/bin/env python3
"""校验红果热更新通道与内置模块一致（CI 门禁）。

310 审计实证：内置已升 1.0.16，docs 通道 latest.json 仍停
1.0.15，老用户热更新永远拿不到新版且无任何报错。此后凡改
bundled-modules/hongguo 必须同步发布通道：版本、api 槽位、
包名、sha256、包内 manifest/main.js 与内置逐字节一致，
通道目录不留旧版包。任一不符直接红，并给出修复命令。
"""
from __future__ import annotations

import hashlib
import json
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "bundled-modules" / "hongguo"
TARGET = ROOT / "docs" / "v1" / "modules" / "hongguo"
FIX = "修复：python3 scripts/publish_hongguo_module.py 后一并提交 docs/v1/modules/hongguo"


def fail(message: str) -> int:
    print(f"红果通道校验失败：{message}\n{FIX}", file=sys.stderr)
    return 1


def main() -> int:
    try:
        manifest = json.loads((SOURCE / "manifest.json").read_text(encoding="utf-8"))
        latest = json.loads((TARGET / "latest.json").read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return fail(f"清单不可读：{error}")
    version = str(manifest.get("version", ""))
    api = str(manifest.get("api", 1))
    if not version:
        return fail("bundled-modules/hongguo/manifest.json 缺 version")
    release = (latest.get("apis") or {}).get(api)
    if not isinstance(release, dict):
        return fail(f"latest.json 缺 api={api} 槽位（内置 {version}）")
    if str(release.get("version", "")) != version:
        return fail(
            f"通道版本 {release.get('version')} != 内置版本 {version}，"
            "老用户热更新会被卡在旧版"
        )
    package_name = f"hongguo-{version}.zip"
    if release.get("path") != package_name:
        return fail(f"latest.json path={release.get('path')}，应为 {package_name}")
    package = TARGET / package_name
    if not package.is_file():
        return fail(f"通道包缺失：{package.relative_to(ROOT)}")
    digest = hashlib.sha256(package.read_bytes()).hexdigest()
    if str(release.get("sha256", "")).lower() != digest:
        return fail("latest.json sha256 与通道包实际哈希不符，应用端会拒绝安装")
    try:
        with zipfile.ZipFile(package) as archive:
            names = sorted(archive.namelist())
            if names != ["main.js", "manifest.json"]:
                return fail(f"通道包内容应只有 manifest.json+main.js，实际 {names}")
            for name in names:
                if archive.read(name) != (SOURCE / name).read_bytes():
                    return fail(f"通道包内 {name} 与内置文件不一致（同版本不同内容）")
    except (OSError, zipfile.BadZipFile) as error:
        return fail(f"通道包不可读：{error}")
    stale = sorted(
        path.name for path in TARGET.glob("hongguo-*.zip") if path.name != package_name
    )
    if stale:
        return fail(f"通道目录残留旧版包 {stale}")
    print(f"红果通道校验通过：内置 == 通道 == {version}（api {api}，sha256 {digest[:16]}…）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
