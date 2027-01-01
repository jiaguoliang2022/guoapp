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
    # 上游断粮时手动从兜底源提取喂通道（见 docs/hongguo-fallback.md）：
    python3 scripts/sync_hongguo_module.py --repo Mnyyds/guoapp --dry-run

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
DEFAULT_REPO = "Xanerix/guoapp"
TOKEN = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""

MANIFEST_START = b'"id": "hongguo"'
JS_START = b'const siteBaseUrl = "https://hongguoduanju.com"'
SO_CANDIDATES = (
    "lib/arm64-v8a/libduanju_core.so",
    "lib/armeabi-v7a/libduanju_core.so",
)


def api(repo: str, path: str) -> dict:
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "candy-sync"}
    if TOKEN:
        headers["Authorization"] = f"Bearer {TOKEN}"
    request = urllib.request.Request(
        f"https://api.github.com/repos/{repo}{path}", headers=headers
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        return json.load(response)


def release_apk(repo: str, tag: str) -> tuple[str, str]:
    release = (
        api(repo, f"/releases/tags/{tag}")
        if tag
        else api(repo, "/releases?per_page=40")[0]
    )
    assets = [
        asset
        for asset in release.get("assets", [])
        if asset["name"].endswith(".apk") and "tv" not in asset["name"]
    ]
    # 主源分架构包，优先 arm64；兜底源（如 Mnyyds）是
    # 通用包、文件名不带 arm64，退而取任意安卓包，
    # .so 是否存在由后面的 carve 前检查把关。
    for asset in assets:
        if "arm64" in asset["name"]:
            return release["tag_name"], asset["browser_download_url"]
    if assets:
        return release["tag_name"], assets[0]["browser_download_url"]
    raise SystemExit(f"{repo} {release['tag_name']} 没有安卓包")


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
        # 与应用端 parseModuleVersionParts 对齐：认 v 前缀与
        # 后缀（兜底源实测 1.0.18-DQ），否则兜底新版永远
        # 判不出新、手动喂通道喂不进去。
        core = value.strip().lstrip("vV").split("-")[0].split("+")[0]
        pieces = core.split(".")
        if not pieces or not all(piece.isdigit() for piece in pieces):
            return None
        return tuple(int(piece) for piece in pieces)

    a, b = parts(candidate), parts(current)
    if a is None or b is None:
        return False
    width = max(len(a), len(b))
    return a + (0,) * (width - len(a)) > b + (0,) * (width - len(b))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--tag", default="", help="上游 Release tag，默认取最新一条")
    parser.add_argument("--apk", default="", help="直接指定安装包地址，跳过 Release 查询")
    parser.add_argument(
        "--repo",
        default=DEFAULT_REPO,
        help="提取源仓库 owner/name，默认主源；断粮时手动指定兜底源",
    )
    parser.add_argument(
        "--force-same",
        action="store_true",
        help="同版本也重新提取覆盖（手动喂通道时用；永不降级）",
    )
    parser.add_argument(
        "--skip-local-patches",
        action="store_true",
        help="应急手动喂通道：兜底源 main.js 结构与补丁锚点不符时"
        "跳过本地补丁（真1080/账号/官方榜单/剧评降级，播放优先）",
    )
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repo):
        raise SystemExit(f"--repo 格式应为 owner/name，实际 {args.repo!r}")

    tag, url = (args.tag, args.apk) if args.apk else release_apk(args.repo, args.tag)
    print(f"提取源：{args.repo}")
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
    if args.skip_local_patches:
        print(
            "警告：跳过本地补丁，真1080/账号同步/官方榜单/剧评将降级，"
            "仅应急恢复播放；事后须修补丁锚点再同步一版。"
        )
    else:
        code = apply_local_patches(code)
        manifest = apply_local_manifest(manifest)

    remote = version_of(manifest)
    local_manifest = (TARGET / "manifest.json").read_text(encoding="utf-8")
    local = version_of(local_manifest)
    print(f"上游 {remote}，本地 {local}")
    if args.force_same and remote == local:
        print("--force-same：同版本重新提取覆盖")
    elif not newer(remote, local) and code != (TARGET / "main.js").read_text(
        encoding="utf-8"
    ):
        # 本地版本号因补丁手动升版领先上游（如本地 1.0.16、
        # 上游 1.0.14），但上游代码已变（2027-01-01 实证：
        # 新增小说搜索/DASH 处理且改 CRLF）。只看版本号会
        # 永远停在旧代码，官方协议一变即失效；代码不同就
        # 采用上游新代码，本地版本号末位 +1 发布，永不降级。
        parts = local.lstrip("vV").split("-")[0].split("+")[0].split(".")
        parts[-1] = str(int(parts[-1]) + 1)
        bumped = ".".join(parts)
        data = json.loads(manifest)
        data["version"] = bumped
        manifest = json.dumps(data, ensure_ascii=False, indent=2) + "\n"
        print(f"上游代码已变但版本号落后，采用新代码并升版 {local} -> {bumped}")
    elif not newer(remote, local):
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
