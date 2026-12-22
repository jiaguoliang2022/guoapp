#!/usr/bin/env python3
"""生成 PC 内置离线 Python 运行时包 python-runtime/。

机制参考 webhtv-pc 的离线包思路（学机制不用其代码）：随包带
独立解释器 + 预装依赖，App 运行时不联网、不依赖系统 Python。

来源：python-build-standalone（astral-sh）install_only_stripped 构建（已去调试符号），
版本/校验和固定在下方，升级时同步改。依赖与安卓 Chaquopy
pip 清单对齐：requests/beautifulsoup4/pycryptodome/pyquery/
json5（pyquery 连带 lxml/cssselect）。

产物：
  <out>/python-runtime/（--name 可改目录名，macOS universal
  双架构用 python-runtime-arm64 / python-runtime-x64）
    python.exe | bin/python3 ...   解释器与标准库
    lib/.../site-packages          预装依赖
    host/desktop_host.py           子进程宿主
    host/spider_runner.py          与安卓共享同一份
    host/base/spider.py            与安卓共享同一份
    host/base/htmlParser.py        旧版 base.htmlParser 兼容面
    host/base/__init__.py
    host/jsonpath.py               垫片（社区脚本高频 import）
    host/cachetools.py             垫片
    host/ujson.py                  垫片
    runtime-manifest.json          版本/平台/依赖清单

用法：
  python3 scripts/build_python_runtime.py --platform windows-x64 --out dist
  python3 scripts/build_python_runtime.py --platform macos-arm64 --out dist
  python3 scripts/build_python_runtime.py --platform linux-x64 --out dist
  # 仅组装 host 源码 + 用当前解释器装依赖（本地验证）：
  python3 scripts/build_python_runtime.py --platform host-only --out /tmp/rt

打包脚本把产物放到 App 可执行文件旁（macOS 双架构两份都放
.app/Contents/Resources/），Dart 侧 lib/python_spider_host.dart
按进程架构选目录定位。

跨架构（如 arm64 构建机打 macos-x64 包）目标解释器跑不起来时，
依赖改用构建机 pip 按目标 platform/abi 只下 wheel 装进
site-packages，不依赖 Rosetta。
"""

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import urllib.request

# python-build-standalone 固定版本（升级时同步更新 PBS_SHA256，
# 从其 GitHub release 的 SHA256SUMS 取值；下载后强制比对）。
PBS_RELEASE = "20251202"
PBS_PYTHON = "3.12.12"
PBS_SHA256 = {
    "windows-x64": "e9a580c6b351dc2dcd01637fbf5ea3a2a0822d3e640104ae09f62f132f744a32",
    "macos-arm64": "8a6b1f121f6a1d1f00f449eeed048a96a052d75c901737403026976c6561f60a",
    "macos-x64": "5713cad240056294d1c0307b501889d9eebd63ff4afde990ca88b05c276c1056",
    "linux-x64": "0c4fea94c5ab7d0c3cc34fced0449310c01cb063de6018413984bf7283afe479",
    "linux-arm64": "b4a9e20da633166c48f44ce0215702aea33cb4f78b7246611a7ddd2191f06199",
}
PLATFORMS = {
    "windows-x64": "x86_64-pc-windows-msvc",
    "macos-arm64": "aarch64-apple-darwin",
    "macos-x64": "x86_64-apple-darwin",
    "linux-x64": "x86_64-unknown-linux-gnu",
    "linux-arm64": "aarch64-unknown-linux-gnu",
}
# 与 android/app/build.gradle.kts chaquopy pip 清单对齐，改一处同步另一处。
DEPENDENCIES = [
    "requests",
    "beautifulsoup4",
    "pycryptodome",
    "pyquery",
    "json5",
]

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHARED = os.path.join(REPO, "android", "shared", "python-spider")


def download(url, dest):
    print("download", url)
    request = urllib.request.Request(url, headers={"User-Agent": "candy-build"})
    with urllib.request.urlopen(request) as response, open(dest, "wb") as out:
        shutil.copyfileobj(response, out)


def copy_host(runtime_dir):
    host_dir = os.path.join(runtime_dir, "host")
    os.makedirs(os.path.join(host_dir, "base"), exist_ok=True)
    # 308: cachetools/ujson 垫片此前漏拷，PC 上社区脚本
    # `from cachetools import TTLCache` / `import ujson` 整站
    # 加载失败（安卓共享源码里有、PC 包里没有）。与安卓同一份。
    for name in ("desktop_host.py", "spider_runner.py", "jsonpath.py",
                 "cachetools.py", "ujson.py"):
        shutil.copy2(os.path.join(SHARED, name), os.path.join(host_dir, name))
    # base/htmlParser.py 同理漏拷：旧版 `from base.htmlParser
    # import jsoup` 在 PC 必挂。__init__.py 拷真实文件不造空的。
    for name in ("spider.py", "htmlParser.py", "__init__.py"):
        shutil.copy2(
            os.path.join(SHARED, "base", name),
            os.path.join(host_dir, "base", name),
        )


def interpreter_in(runtime_dir):
    for candidate in (
        os.path.join(runtime_dir, "python.exe"),
        os.path.join(runtime_dir, "bin", "python3"),
        os.path.join(runtime_dir, "python3"),
    ):
        if os.path.exists(candidate):
            return candidate
    return None


def install_dependencies(python_exe):
    subprocess.run(
        [python_exe, "-m", "pip", "install", "--no-cache-dir",
         "--disable-pip-version-check", *DEPENDENCIES],
        check=True,
    )


# 跨架构装依赖的目标 wheel platform 标签。macOS 以 App 最低
# 系统版本 12 为准，<=12 的 universal2/单架构 wheel 都能命中。
CROSS_PIP_PLATFORMS = {
    "macos-arm64": "macosx_12_0_arm64",
    "macos-x64": "macosx_12_0_x86_64",
}


def install_dependencies_cross(platform, runtime_dir):
    """目标解释器在构建机跑不了时，用构建机 pip 只下目标架构
    wheel 装进运行时 site-packages（依赖均为 wheel 分发）。"""
    pip_platform = CROSS_PIP_PLATFORMS.get(platform)
    if pip_platform is None:
        raise SystemExit(f"{platform} 无跨架构装依赖路径，请在对应平台构建机上运行本脚本")
    major, minor = PBS_PYTHON.split(".")[:2]
    site_packages = os.path.join(
        runtime_dir, "lib", f"python{major}.{minor}", "site-packages")
    os.makedirs(site_packages, exist_ok=True)
    subprocess.run(
        [sys.executable, "-m", "pip", "install", "--no-cache-dir",
         "--disable-pip-version-check", "--upgrade",
         "--target", site_packages,
         "--platform", pip_platform,
         "--python-version", f"{major}.{minor}",
         "--implementation", "cp",
         "--abi", f"cp{major}{minor}",
         "--only-binary=:all:", *DEPENDENCIES],
        check=True,
    )


# 瘦身白名单护栏（308 复盘）：host 启动 import 链上的标准库
# 与 host 文件永不删。Windows 标准库在 Lib/ 且文件系统大小写
# 不敏感，lib/thread* 曾误删 Lib/threading.py 致 PC 运行时
# 启动即退出码 1（307 包实锤）；任何瘦身 pattern 命中受保护
# 路径一律跳过，pattern 写错也不伤必备文件。
_PROTECTED_BASENAMES = {
    "threading.py", "os.py", "json", "traceback.py", "tempfile.py",
    "hashlib.py", "inspect.py", "ast.py", "contextlib.py",
    "desktop_host.py", "spider_runner.py",
}


def _protected(runtime_dir, path):
    rel = os.path.relpath(path, runtime_dir).replace(os.sep, "/")
    parts = rel.split("/")
    if parts[0] == "host":
        return True
    if parts[0].lower() == "lib" and len(parts) > 1 and parts[1].endswith(".py"):
        return True
    return os.path.basename(path) in _PROTECTED_BASENAMES


def verify_runtime(runtime_dir, platform):
    """出包前必备文件清单校验（308 防线）：slim 后逐项核，
    缺任一直接失败拦构建，不等装机才发现。清单与 Dart 侧
    完整性校验（python_spider_host）+ CI 真 ping import
    全依赖三处对齐：host import 链标准库 + 预装依赖。"""
    if platform == "host-only":
        return
    major, minor = PBS_PYTHON.split(".")[:2]
    if platform.startswith("windows"):
        stdlib = "Lib"
        site = "Lib/site-packages"
        required = ["python.exe", f"python{major}{minor}.dll"]
    else:
        stdlib = f"lib/python{major}.{minor}"
        site = f"{stdlib}/site-packages"
        required = ["bin/python3"]
    required += [
        f"{stdlib}/threading.py", f"{stdlib}/os.py",
        f"{stdlib}/encodings/__init__.py", f"{stdlib}/json/__init__.py",
        f"{stdlib}/traceback.py", f"{stdlib}/tempfile.py",
        f"{site}/requests/__init__.py", f"{site}/bs4/__init__.py",
        f"{site}/Crypto/__init__.py", f"{site}/pyquery/__init__.py",
        f"{site}/lxml/__init__.py", f"{site}/json5/__init__.py",
        "host/desktop_host.py", "host/spider_runner.py",
        "host/base/spider.py", "host/base/htmlParser.py",
        "host/base/__init__.py", "host/jsonpath.py",
        "host/cachetools.py", "host/ujson.py",
    ]
    missing = [r for r in required
               if not os.path.isfile(os.path.join(runtime_dir, r))]
    if missing:
        raise SystemExit(f"python-runtime 必备文件缺失（{platform}）：{missing}")
    print("runtime required files ok", platform)
    # 真 import 全依赖链（308 根治）：文件在不等于能导入
    # （.pyd 缺失/混版同样启动即退）。同架构直接跑目标
    # 解释器；跨架构跑不起来（OSError）只报跳过，CI 对应
    # 平台真 ping 仍阻塞兜底。
    exe = interpreter_in(runtime_dir)
    if exe is None:
        raise SystemExit(f"python-runtime 无解释器（{platform}）")
    code = (
        "import threading, socket, ssl, sqlite3, ctypes, json, "
        "asyncio, urllib.request, hashlib; "
        "import requests, bs4, Crypto, pyquery, lxml, json5; "
        "print('imports ok')"
    )
    env = {k: v for k, v in os.environ.items()
           if k.upper() not in ("PYTHONHOME", "PYTHONPATH",
                                "PYTHONSTARTUP", "PYTHONEXECUTABLE")}
    env.update(PYTHONUTF8="1", PYTHONDONTWRITEBYTECODE="1",
               PYTHONNOUSERSITE="1")
    try:
        proc = subprocess.run(
            [exe, "-s", "-u", "-c", code], capture_output=True,
            text=True, timeout=120, cwd=runtime_dir, env=env)
    except OSError as exc:
        print(f"runtime import check skipped (cross-arch): {exc}")
        return
    if proc.returncode != 0 or "imports ok" not in proc.stdout:
        raise SystemExit(
            f"python-runtime 真 import 失败（{platform}）"
            f"exit={proc.returncode}: {proc.stderr[-2000:]}")
    print("runtime imports ok", platform)


def slim(runtime_dir):
    """瘦身：删头文件、测试套件、tk/idle 等爬虫用不到的大块。

    308 根治：全部精确路径、禁通配符。lib/thread* 通配曾在
    Windows 大小写不敏感下误删 Lib/threading.py（PC 退出码1
    根因）；其余 lib/python*/、lib/tcl* 等通配同类风险一并
    改精确目录名，pattern 不可能跨模块命中。"""
    major, minor = PBS_PYTHON.split(".")[:2]
    stdlib = os.path.join(runtime_dir, "lib", f"python{major}.{minor}")
    exact_dirs = [
        os.path.join(runtime_dir, "include"),
        os.path.join(runtime_dir, "share"),
        os.path.join(stdlib, "test"),
        os.path.join(stdlib, "idlelib"),
        os.path.join(stdlib, "tkinter"),
        os.path.join(stdlib, "turtledemo"),
        os.path.join(stdlib, "ensurepip"),
        os.path.join(stdlib, "site-packages", "pip"),
        os.path.join(stdlib, "site-packages", "setuptools"),
        os.path.join(stdlib, "site-packages", "lxml", "tests"),
        os.path.join(stdlib, "site-packages", "Crypto", "SelfTest"),
        # 跨架构 pip --target 生成的入口脚本（shebang 指向构建机）。
        os.path.join(stdlib, "site-packages", "bin"),
    ]
    # tcl/tk 动态库与数据目录（Unix 布局精确名；Windows 布局
    # 标准库在 Lib/、tcl 在 tcl/，整组不碰）。thread 目录
    # 不再删：体积小且名字与 threading.py 相邻，通配即事故。
    if os.path.isdir(stdlib):
        for ver in ("8.5", "8.6", "9.0"):
            exact_dirs += [
                os.path.join(runtime_dir, "lib", f"tcl{ver}"),
                os.path.join(runtime_dir, "lib", f"tk{ver}"),
                os.path.join(runtime_dir, "lib", f"libtcl{ver}.so"),
                os.path.join(runtime_dir, "lib", f"libtk{ver}.so"),
                os.path.join(runtime_dir, "lib", f"libtcl{ver}.dylib"),
                os.path.join(runtime_dir, "lib", f"libtk{ver}.dylib"),
            ]
        exact_dirs.append(os.path.join(runtime_dir, "lib", "itcl4.2"))
    for path in exact_dirs:
        if _protected(runtime_dir, path):
            continue
        if os.path.isdir(path):
            shutil.rmtree(path, ignore_errors=True)
        elif os.path.isfile(path):
            os.remove(path)
    for root, dirs, _ in os.walk(runtime_dir):
        if "__pycache__" in dirs:
            shutil.rmtree(os.path.join(root, "__pycache__"), ignore_errors=True)
            dirs.remove("__pycache__")

def build(platform, out_dir, keep_archive=False, name="python-runtime"):
    if not name or os.path.basename(name) != name:
        raise SystemExit(f"--name 只能是单层目录名：{name!r}")
    runtime_dir = os.path.join(out_dir, name)
    if os.path.exists(runtime_dir):
        shutil.rmtree(runtime_dir)
    os.makedirs(runtime_dir)

    if platform == "host-only":
        # 本地验证：不带解释器，host 源码 + 当前解释器装依赖到
        # runtime_dir/site-packages，Dart 侧走 CANDY_PYTHON_HOST。
        copy_host(runtime_dir)
        target = os.path.join(runtime_dir, "site-packages")
        subprocess.run(
            [sys.executable, "-m", "pip", "install", "--no-cache-dir",
             "--target", target, *DEPENDENCIES],
            check=True,
        )
    else:
        triple = PLATFORMS[platform]
        archive_name = (
            f"cpython-{PBS_PYTHON}+{PBS_RELEASE}-{triple}-install_only_stripped.tar.gz"
        )
        url = (
            "https://github.com/astral-sh/python-build-standalone/releases/"
            f"download/{PBS_RELEASE}/{archive_name}"
        )
        archive = os.path.join(out_dir, archive_name)
        if not os.path.exists(archive):
            download(url, archive)
        with open(archive, "rb") as fh:
            digest = hashlib.file_digest(fh, "sha256").hexdigest()
        expected = PBS_SHA256[platform]
        if digest != expected:
            raise SystemExit(
                f"sha256 不符，拒绝解包：{archive_name} 期望 {expected} 实际 {digest}"
            )
        print("sha256 ok", digest)
        with tarfile.open(archive) as tar:
            for member in tar.getmembers():
                # 只接受包内顶层 python/ 下的成员，剥掉一层；
                # filter='data' 拒绝绝对路径/.. 与危险链接。
                if not member.name.startswith("python/"):
                    continue
                member.name = member.name[len("python/"):]
                if not member.name:
                    continue
                tar.extract(member, runtime_dir, filter="data")
        if not keep_archive:
            os.remove(archive)
        copy_host(runtime_dir)
        python_exe = interpreter_in(runtime_dir)
        if python_exe is None:
            raise SystemExit(f"解包后未找到解释器：{runtime_dir}")
        # 同架构（或 Rosetta 能跑）直接用目标解释器装依赖；
        # 跑不了（如 arm64 机打 x64 包且无 Rosetta、Intel 机打
        # arm64 包）改跨架构只下 wheel 装，两条都失败才报错。
        try:
            install_dependencies(python_exe)
        except (OSError, subprocess.CalledProcessError) as exc:
            print(f"目标解释器装依赖失败（{exc}），改跨架构装 wheel")
            try:
                install_dependencies_cross(platform, runtime_dir)
            except (OSError, subprocess.CalledProcessError) as cross_exc:
                raise SystemExit(
                    f"依赖安装失败：目标解释器 {exc}；跨架构 {cross_exc}"
                )

    slim(runtime_dir)
    verify_runtime(runtime_dir, platform)
    manifest = {
        "python": PBS_PYTHON if platform != "host-only" else sys.version.split()[0],
        "platform": platform,
        "dependencies": DEPENDENCIES,
        "host": "host/desktop_host.py",
    }
    with open(os.path.join(runtime_dir, "runtime-manifest.json"), "w") as fh:
        json.dump(manifest, fh, ensure_ascii=False, indent=2)
    print("done", runtime_dir)
    return runtime_dir


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--platform", required=True,
                        choices=[*PLATFORMS, "host-only"])
    parser.add_argument("--out", required=True)
    parser.add_argument("--name", default="python-runtime",
                        help="产物目录名（macOS 双架构用 python-runtime-arm64/x64）")
    parser.add_argument("--keep-archive", action="store_true")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    build(args.platform, args.out, keep_archive=args.keep_archive, name=args.name)


if __name__ == "__main__":
    main()
