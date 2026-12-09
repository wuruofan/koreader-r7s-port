#!/usr/bin/env python3
"""Docs link checker — 断链检查。

Why: `tools/r7s_docs_rename.py` 做的是批量 `git mv` + 全仓引用改写，
而批量替换会误伤**相对路径**：目录深度一变（`docs/debug/plans/` → `docs/plans/`），
文件里的 `../../AGENTS.md`、`../06-koreader-port/...` 这类相对链接就会静默断掉。
规范（`docs/README-naming-conventions.md` §5）要求「改完必须跑断链检查」——
本脚本就是那个检查。

What it checks:
  1. Markdown links `](target)` — 相对路径按所在文件解析，仓库根路径直接解析。
  2. 反引号里形如仓库路径的字符串（`docs/...`、`build/...`、`tools/...`、`notes/...`）。

Deliberately NOT checked:
  - 裸文件名（`apply.sh`）—— 那是行文提及，不是链接。
  - 被 `.gitignore` 忽略的路径（`build/r7s/dist/`、`build/probe/` 等构建产物）——
    报告为 skipped，不算断链。
  - 行内代码里的 `](...)`（先把反引号跨度剥掉再扫，避免把代码当链接）。

历史快照不算断链：
  `docs/handoff/` 是**某一天的文件清单与操作记录**，那天的文件后来被改名或删除
  （例如 `r7s-shutdown.sh` 在 `df6ac38` 被删），链接悬空是**正确的时间切片**，
  改它等于篡改历史 ⇒ 这类引用报为 `stale-in-history`，**不影响退出码**。
  活索引（README / SPEC / plan / review / 主题结论文档）里的悬空引用才算断链。

Usage:
    python3 tools/r7s_linkcheck.py            # 扫当前工作区，退出码 1 = 有断链
    python3 tools/r7s_linkcheck.py --quiet    # 只在失败时打印明细
"""

import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

TOPDIRS = ("docs/", "build/", "tools/", "notes/", ".agents/",
           "PROGRESS.md", "AGENTS.md", "README.md")
SKIP_DIRS = {".git", "node_modules", "dist", ".workbuddy", "artifacts"}

# markdown links, relative links resolved against the file's dir
MD_LINK = re.compile(r"\]\(([^)\s]+)")
# backticked repo-relative paths
CODE_PATH = re.compile(r"`([A-Za-z0-9_./-]*/[A-Za-z0-9_./-]+)`")
# inline code spans (stripped before scanning for markdown links)
CODE_SPAN = re.compile(r"`[^`\n]*`")
# fenced code blocks (also stripped: a code sample is not a link)
FENCED_CODE = re.compile(r"```.*?```", re.S)


def git_ignored(relpath):
    r = subprocess.run(["git", "check-ignore", "-q", relpath],
                       cwd=ROOT, capture_output=True)
    return r.returncode == 0


def looks_like_path(target):
    if not target or target.startswith(("http://", "https://", "#", "mailto:")):
        return False
    if " " in target:
        return False
    return "/" in target or target.endswith(".md")


def resolve(src_dir, target):
    if target.startswith("/"):
        return os.path.join(ROOT, target.lstrip("/"))
    if target.startswith(TOPDIRS):
        return os.path.join(ROOT, target)
    return os.path.normpath(os.path.join(src_dir, target))


def main():
    quiet = "--quiet" in sys.argv
    # In the *published* repo the backticked pointers to the maintainer's
    # private files are plain text, not links -- a reader cannot click them
    # and does not expect to.  `--md-only` checks the clickable markdown
    # links alone, which is what the public CI wants.
    md_only = "--md-only" in sys.argv
    broken, skipped, historical = [], [], []
    checked = 0

    for dirpath, dirnames, filenames in os.walk(ROOT):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
        for fn in filenames:
            if not fn.endswith(".md"):
                continue
            path = os.path.join(dirpath, fn)
            rel = os.path.relpath(path, ROOT)
            try:
                text = open(path, encoding="utf-8").read()
            except (OSError, UnicodeDecodeError):
                continue

            # strip inline code spans first: `self[handler](x)` is code, not a link
            stripped = CODE_SPAN.sub("", text)
            # and strip fenced code blocks: a Lua sample like
            # `self[event.handler](self, ...)` is not a markdown link either
            stripped = FENCED_CODE.sub("", stripped)

            targets = []
            for m in MD_LINK.finditer(stripped):
                targets.append(m.group(1).strip())
            if not md_only:
                for m in CODE_PATH.finditer(text):
                    t = m.group(1)
                    if t.startswith(TOPDIRS):
                        targets.append(t)

            for t in targets:
                if not looks_like_path(t):
                    continue
                cand = resolve(dirpath, t)
                checked += 1
                if os.path.exists(cand):
                    continue
                cand_rel = os.path.relpath(cand, ROOT)
                if git_ignored(cand_rel):
                    skipped.append((rel, t, cand_rel))
                elif rel.replace(os.sep, "/").startswith("docs/handoff/"):
                    historical.append((rel, t, cand_rel))
                else:
                    broken.append((rel, t, cand_rel))

    if not quiet or broken:
        print(f"checked {checked} path references under {ROOT}")
    if skipped and not quiet:
        print(f"skipped {len(skipped)} (gitignored build artifacts)")
    if historical and not quiet:
        print(f"stale-in-history: {len(historical)} (docs/handoff/ 时间切片，不算断链)")
        for rel, t, cand in historical:
            print(f"  {rel}: [{t}] -> {cand}")
    if broken:
        print(f"BROKEN ({len(broken)}):")
        for rel, t, cand in broken:
            print(f"  {rel}: [{t}] -> {cand}")
        return 1
    print("no broken links")
    return 0


if __name__ == "__main__":
    sys.exit(main())
