#!/usr/bin/env python3
"""从上游安装包里同步内置红果站源模块。

上游的红果模块在私有仓库 guoapp-modules/hongguo，仓库不可读，
但每次发布/每日构建都会把模块嵌进原生库 libduanju_core.so。
这个脚本从上游 APK 里把 manifest.json 与 main.js 原样切出来，
做完整校验后覆盖 bundled-modules/hongguo。覆盖前会重放本地补丁
（scripts/hongguo_local_patches.py，如真1080），锚点不匹配则中止、不写盘。

用法：
    python3 scripts/sync_hongguo_module.py --dry-run     # 只看有没有新版本
    python3 scripts/sync_hongguo_module.py               # 写入仓库

校验失败不会写盘；写入后请跑 `cd native && go test ./core -run TestBundledModulesParse`。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from hongguo_local_patches import apply as apply_local_patches
from hongguo_local_patches import apply_manifest as apply_local_manifest
from publish_hongguo_module import publish as publish_hongguo_module

ROOT = Path(__file__).resolve().parent.parent
TARGET = ROOT / "bundled-modules" / "hongguo"
UPSTREAM_REPO = "Xanerix/guoapp"
TOKEN = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""

MANIFEST_START = b'"id": "hongguo"'
JS_START = b'const siteBaseUrl = "https://hongguoduanju.com"'
SO_CANDIDATES = (
    "lib/arm64-v8a/libduanju_core.so",
    "lib/armeabi-v7a/libduanju_core.so",
)


def api(path: str) -> dict:
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "candy-sync"}
    if TOKEN:
        headers["Authorization"] = f"Bearer {TOKEN}"
    request = urllib.request.Request(
        f"https://api.github.com/repos/{UPSTREAM_REPO}{path}", headers=headers
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def release_apk(tag: str) -> tuple[str, str]:
    release = api(f"/releases/tags/{tag}") if tag else api("/releases?per_page=40")[0]
    for asset in release.get("assets", []):
        name = asset["name"]
        if name.endswith(".apk") and "arm64" in name and "tv" not in name:
            return release["tag_name"], asset["browser_download_url"]
    raise SystemExit(f"{release['tag_name']} 没有 arm64 安卓包")


def carve(data: bytes) -> tuple[str, str]:
    index = data.find(MANIFEST_START)
    if index < 0:
        raise SystemExit("APK 里没有找到红果清单")
    start = data.rfind(b"{", 0, index)
    depth, in_string, escaped, end = 0, False, False, None
    for cursor in range(start, len(data)):
        char = data[cursor : cursor + 1]
        if in_string:
            if escaped:
                escaped = False
            elif char == b"\\":
                escaped = True
            elif char == b'"':
                in_string = False
        else:
            if char == b'"':
                in_string = True
            elif char == b"{":
                depth += 1
            elif char == b"}":
                depth -= 1
                if depth == 0:
                    end = cursor + 1
                    break
    if end is None:
        raise SystemExit("红果清单括号不平衡")
    manifest = data[start:end].decode("utf-8")

    js_start = data.find(JS_START)
    if js_start < 0:
        raise SystemExit("APK 里没有找到红果入口 JS")
    cursor = js_start
    while cursor < len(data):
        byte = data[cursor]
        if (32 <= byte <= 126) or byte in (9, 10, 13) or 128 <= byte <= 255:
            cursor += 1
            continue
        break
    code = data[js_start:cursor].decode("utf-8")
    code = code[: code.rstrip().rfind("};") + 2] + "\n"
    return manifest, code


def version_of(text: str) -> str:
    return json.loads(text)["version"]


def newer(candidate: str, current: str) -> bool:
    def parts(value: str) -> tuple[int, ...] | None:
        pieces = value.split(".")
        if len(pieces) != 3 or not all(piece.isdigit() for piece in pieces):
            return None
        return tuple(int(piece) for piece in pieces)

    a, b = parts(candidate), parts(current)
    return a is not None and b is not None and a > b


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", default="", help="上游 Release tag，默认取最新一条")
    parser.add_argument("--apk", default="", help="直接指定安装包地址，跳过 Release 查询")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()

    tag, url = (args.tag, args.apk) if args.apk else release_apk(args.tag)
    with tempfile.TemporaryDirectory() as folder:
        apk = Path(folder) / "upstream.apk"
        print(f"下载 {tag or '最新构建'} …")
        urllib.request.urlretrieve(url, apk)
        with zipfile.ZipFile(apk) as archive:
            member = next((name for name in SO_CANDIDATES if name in archive.namelist()), None)
            if member is None:
                raise SystemExit("安装包里没有 libduanju_core.so")
            data = archive.read(member)
    manifest, code = carve(data)
    code = apply_local_patches(code)
    manifest = apply_local_manifest(manifest)

    remote = version_of(manifest)
    local_manifest = (TARGET / "manifest.json").read_text(encoding="utf-8")
    local = version_of(local_manifest)
    print(f"上游 {remote}，本地 {local}")
    if not newer(remote, local):
        print("本地已是最新，无需同步")
        # 通道修复（310 根因）：本地版可能由手动补丁升版而
        # 通道没跟上（内置 1.0.16、latest.json 停 1.0.15），
        # 此前直接 return，通道永远追不上。publish 幂等
        # （固定时间戳同内容同哈希），每次顺手发布对齐，
        # 无脱节时不产生 diff。
        if not args.dry_run:
            publish_hongguo_module()
        return
    print(f"main.js {len(code)} 字节，sha256 {hashlib.sha256(code.encode()).hexdigest()[:16]}…")
    if args.dry_run:
        print("dry-run：未写入")
        return
    TARGET.mkdir(parents=True, exist_ok=True)
    (TARGET / "manifest.json").write_text(manifest.rstrip() + "\n", encoding="utf-8")
    (TARGET / "main.js").write_text(code, encoding="utf-8")
    print(f"已写入 {TARGET}")
    check = subprocess.run(
        ["go", "test", "./core", "-run", "TestBundledModulesParse", "-count=1"],
        cwd=ROOT / "native",
        capture_output=True,
        text=True,
    )
    print(check.stdout.strip() or check.stderr.strip())
    if check.returncode == 0:
        # 发布到 docs 远程清单，应用端自动热更新（真1080补丁已在包内）。
        publish_hongguo_module()
    sys.exit(check.returncode)


if __name__ == "__main__":
    main()
