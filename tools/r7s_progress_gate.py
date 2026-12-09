#!/usr/bin/env python3
"""PROGRESS.md 格式闸门。

AGENTS.md §6：「每次写入 PROGRESS.md 后都要跑格式闸门 —— 不只是 load 和 save 时。
『基本都跑』的闸门等于没跑。」

所以它是脚本，不是内联命令。

**本仓库这一份是本项目的真源**（随仓库走、跨机器都在、能进 CI）。
`progressing` skill 里也有一份等价的内联副本（用户级，脱离仓库也能用）——
**两份判据必须一致**；若以后改了这里的规则，记得同步 skill 那份
（`~/.agents/skills/progressing/SKILL.md` 的闸门脚本段）。

判据
----
1. **单行 ≤ 256 字符** —— 整读成本是每个会话都在付的；一行的长度上限就是它的可读性上限。
2. **每条目有闭合后缀** —— `Done when:` / `Awaiting:` / `Restart:` 三选一。
   没有闭合后缀的条目 = 没人知道它什么时候算完 = 永远挂着。
3. **指针路径真实存在** —— 台账是索引，不是正文；`Detail:` / `Restart:` 指向的
   文件不存在 = 断链。
4. **段容量上限** —— Open ≤ 15 / Verify ≤ 10 / Paused ≤ 10：
   段一旦超量，就说明该关的没关、该归档的没归档。
5. **总量上限** —— 文件过大时闸门本身就会失效（人开始跳过它）。
   详情属于各自的 spec/plan/debug 文件。
6. **一条目一行** —— 缩进行与野行都是「台账被当正文用」的信号。

用法
----
    python3 tools/r7s_progress_gate.py [PROGRESS.md]

退出码 0 = 全部通过。
"""

import os
import re
import sys

PATH = "PROGRESS.md"
MAX_LINE = 256
MAX_LINES = 60
MAX_CHARS = 12000
CAPS = {"Open": 15, "Verify": 10, "Paused": 10}
CLOSERS = ("Done when:", "Awaiting:", "Restart:")
ENTRY_RE = re.compile(r"^- \[\d{4}-\d{2}-\d{2}\]\s")
DETAIL_RE = re.compile(r"Detail:\s*`?([^`\s]+)`?")
RESTART_RE = re.compile(r"Restart:\s*`?([^\s。；，,]+)`?")


def root() -> str:
    """仓库根（从本文件位置往上找 .git）。"""
    p = os.path.abspath(os.getcwd())
    while p != "/":
        if os.path.isdir(os.path.join(p, ".git")):
            return p
        p = os.path.dirname(p)
    return os.path.abspath(os.getcwd())


def gate(path: str) -> int:
    repo = root()
    with open(path, encoding="utf-8") as fh:
        raw = fh.read()
    lines = raw.split("\n")
    problems: list[str] = []
    counts: dict[str, int] = {}
    section = None
    in_comment = False

    for no, line in enumerate(lines, 1):
        s = line.strip()
        if not s:
            continue
        if s.startswith("<!--"):
            in_comment = not in_comment
            continue
        if in_comment:
            continue
        if line[:1] in (" ", "\t"):
            problems.append(
                f"L{no}: 缩进行 —— 一条目一行；详情搬去 Detail: 文件"
            )
            continue
        if s.startswith("# "):
            continue
        if s.startswith("## "):
            section = s[3:].strip()
            if section not in CAPS:
                problems.append(
                    f"L{no}: 未知段 '## {section}' —— 只能是 {', '.join(sorted(CAPS))}"
                )
            continue
        if s.startswith(">"):
            if re.fullmatch(r"> Last updated: \d{4}-\d{2}-\d{2}", s):
                continue
            if len(s) <= 200 and re.fullmatch(
                r"> (Managed by .*|.*由 .* skill 管理.*|.*一条目一行.*"
                r"|.*格式契约.*|.*闸门.*)",
                s,
            ):
                continue
            problems.append(
                f"L{no}: '>' 行只能是日期头、短 managed-by 横幅或一行格式说明"
            )
            continue
        if s.startswith("- "):
            counts[section] = counts.get(section, 0) + 1
            if len(line) > MAX_LINE:
                problems.append(
                    f"L{no}: 行长 {len(line)} > {MAX_LINE} —— 压成一行，详情搬去 Detail: 文件"
                )
            if not any(c in line for c in CLOSERS):
                problems.append(
                    f"L{no}: 条目缺闭合后缀（{' / '.join(CLOSERS)}）—— 不知道它什么时候算完"
                )
            cands = []
            for rx in (DETAIL_RE, RESTART_RE):
                m = rx.search(line)
                if m:
                    cands.append(m.group(1))
            if not cands:
                problems.append(f"L{no}: 没有 Detail:/Restart: 指针 —— 台账是索引，不是正文")
            elif not any(os.path.exists(os.path.join(repo, c)) for c in cands):
                problems.append(f"L{no}: 指针路径不存在（Detail/Restart）→ {cands}")
            continue
        problems.append(f"L{no}: 野行 —— 一条目一行；详情搬去 Detail: 文件")

    for name, cap in CAPS.items():
        c = counts.get(name, 0)
        if c > cap:
            problems.append(f"## {name}: {c} 条 > {cap} —— 该关的关掉、该归档的归档")

    if len(lines) > MAX_LINES:
        problems.append(f"总量 {len(lines)} 行 > {MAX_LINES}")
    if len(raw) > MAX_CHARS:
        problems.append(f"总量 {len(raw)} 字符 > {MAX_CHARS} —— 详情搬去各自的文档")

    entries = sum(counts.values())
    if problems:
        print(f"FAIL — {os.path.basename(path)}: {len(raw)} chars, {entries} entries")
        for p in problems:
            print("  - " + p)
        return 1
    print(f"clean — {os.path.basename(path)}: {len(raw)} chars, {entries} entries")
    return 0


if __name__ == "__main__":
    target = sys.argv[1] if len(sys.argv) > 1 else os.path.join(root(), PATH)
    sys.exit(gate(target))
