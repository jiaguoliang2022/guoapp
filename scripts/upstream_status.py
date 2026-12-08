#!/usr/bin/env python3
"""对比上游（Xanerix/guoapp）与糖果分支的修复/功能差异。

糖果的仓库历史是从上游 2.0.7+119 的快照重新起的，和上游没有共同祖先，
不能直接 cherry-pick。这个脚本用「文件内容是否已经一致」来判断每条上游
提交大概有没有被我们吸收，生成 docs/upstream-status.md 供人工核对。

用法：
    python3 scripts/upstream_status.py [--base fce6ac0] [--remote upstream]
"""

from __future__ import annotations

import argparse
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

GROUPS = [
    ("fix", ("fix", "修复")),
    ("feat", ("feat", "新增", "支持")),
    ("perf", ("perf", "优化")),
    ("build", ("build", "ci", "chore")),
]


def git(*args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=ROOT, capture_output=True, text=True, check=True
    ).stdout


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default="fce6ac0", help="糖果导入的上游快照提交")
    parser.add_argument("--remote", default="upstream")
    args = parser.parse_args()

    git("fetch", "-q", args.remote, "main")
    upstream = f"{args.remote}/main"
    commits = git(
        "log", "--reverse", "--format=%H%x09%an%x09%s", f"{args.base}..{upstream}"
    ).splitlines()

    rows = []
    for line in commits:
        sha, author, subject = line.split("\t", 2)
        files = [
            item.split("\t")[1]
            for item in git("show", "--name-status", "--format=", sha).splitlines()
            if item.strip()
        ]
        same, diff, missing = 0, 0, 0
        for path in files:
            try:
                ours = git("rev-parse", f"HEAD:{path}").strip()
            except subprocess.CalledProcessError:
                missing += 1
                continue
            try:
                theirs = git("rev-parse", f"{sha}:{path}").strip()
            except subprocess.CalledProcessError:
                continue
            if ours == theirs:
                same += 1
            else:
                diff += 1
        if diff == 0 and missing == 0:
            state = "已一致"
        elif same == 0:
            state = "未包含"
        else:
            state = "需核对"
        rows.append((sha[:7], author, subject, state, len(files), same, diff, missing))

    def bucket(subject: str) -> str:
        for name, keys in GROUPS:
            if any(key in subject.lower() for key in keys):
                return name
        return "other"

    lines = [
        "# 上游同步状态",
        "",
        f"上游：`https://github.com/Xanerix/guoapp`，基线快照：`{args.base}`（2.0.7+119 之后）。",
        "",
        "状态含义：",
        "",
        "- **已一致**：这条提交改到的文件，我们当前内容与上游改完后的内容完全相同。",
        "- **需核对**：部分文件相同、部分不同，可能我们改过或只吸收了一部分。",
        "- **未包含**：改到的文件我们全都不同，需要逐条看是否值得移植。",
        "",
        "> 这是内容比对，不是语义判断。UI 类文件我们重做过，天然会显示「未包含」。",
        "",
    ]
    for name in ("fix", "feat", "perf", "build", "other"):
        subset = [row for row in rows if bucket(row[2]) == name]
        if not subset:
            continue
        lines += [f"## {name}", "", "| 提交 | 说明 | 状态 | 文件 | 相同/不同/缺失 |", "| --- | --- | --- | --- | --- |"]
        for sha, _author, subject, state, total, same, diff, missing in subset:
            lines.append(
                f"| `{sha}` | {subject.replace('|', '/')} | {state} | {total} | {same}/{diff}/{missing} |"
            )
        lines.append("")
    out = ROOT / "docs" / "upstream-status.md"
    out.parent.mkdir(exist_ok=True)
    out.write_text("\n".join(lines), encoding="utf-8")
    print(f"已写入 {out}，共 {len(rows)} 条上游提交")


if __name__ == "__main__":
    main()
