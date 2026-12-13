#!/usr/bin/env python3
"""发布流水线：从私有仓生成公开仓内容（orphan 分支），并可推送。

为什么要有这个脚本
------------------
我们的仓里同时有两类东西：

  * 该公开的：移植层（`build/r7s/`）、面向用户的文档、移植相关工具；
  * 不该公开的：厂商固件与私有代码（版权）、个人台账与工作日志（隐私）、
    通用爆破/CVE 工具（滥用检测）、设备身份（MAC/序列号/内网 IP）。

GitHub 的规则让「同一仓里公开分支 + 私有分支」**根本不存在**：

  * 分支可见性 = 仓库可见性（公开仓的每个分支都是公开的）；
  * 公开仓的 fork 永远是公开的，且不能改可见性。

所以这里用另一条路：**本地 `main` 分支保留全部历史与敏感内容（一个字不动、
不需要洗历史），另开一条 orphan 分支 `publish-main`** —— 它与 `main` **没有
共同祖先**，里面只放白名单里的公开文件。把 `publish-main` 推出去，公开仓的
历史里就只剩公开内容。

⇒ 日常只在 `main` 上干活；发布 = 跑一次本脚本；公开仓是**生成物**，不手改
（手改会被下次发布覆盖）。

用法
----
    python3 tools/r7s_publish.py --dry-run      # 只算文件集 + 审计，不写任何东西
    python3 tools/r7s_publish.py --build        # 生成/更新本地 publish-main 分支
    python3 tools/r7s_publish.py --build --push # 生成 + 推到公开仓

审计是硬闸门：任何一条不过，`--push` 就中止，**不推**。
"""

from __future__ import annotations

import argparse
import fnmatch
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_MANIFEST = REPO_ROOT / "build/r7s/publish-manifest.tsv"
DEFAULT_SCRUB = REPO_ROOT / "build/r7s/publish-scrub.tsv"
DEFAULT_BRANCH = "publish-main"
SOURCE_BRANCH = "main"

# 允许出现的二进制/大文件（字体等），其余超过 MAX_FILE_BYTES 即报错
MAX_FILE_BYTES = 25 * 1024 * 1024
ALLOWED_LARGE = {
    "build/r7s/koreader-port/fonts/LXGWWenKaiScreen.ttf",
    "build/r7s/koreader-port/fonts/HarmonyOS_Sans_Regular.ttf",
}
# fonts/ 目录里允许出现在公开仓的文件：两个字体 + 它们的许可全文 + 说明。
# 方正两款没有开源授权，已由 publish-manifest.tsv 的 exclude 规则挡掉。
ALLOWED_FONT_FILES = {
    "LXGWWenKaiScreen.ttf",
    "HarmonyOS_Sans_Regular.ttf",
    "README.md",
    "LICENSE-LXGWWenKaiScreen-OFL-1.1.txt",
    "LICENSE-HarmonyOS-Sans.txt",
}

# 文档里当例子用的假 MAC —— 不是任何设备的身份，放行
ALLOWED_SAMPLE_MACS = {
    "00:00:00:00:00:00",   # 空 MAC
    "11:22:33:44:55:66",
    "aa:bb:cc:dd:ee:ff",
    "22:33:44:55:66:77",
}


# --------------------------------------------------------------------------- #
# 规则文件
# --------------------------------------------------------------------------- #

def load_rules(path: Path) -> list[tuple[str, str, str, str]]:
    """读 publish-manifest.tsv：rule<TAB>src-pattern<TAB>dest<TAB>note。

    rule: include | exclude
    dest: `-` = 保持原路径；`.` = 去掉 src-pattern 的固定前缀后放到仓库根
    """
    rules = []
    with open(path, encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 3:
                raise SystemExit(f"{path}:{lineno}: 需要 rule<TAB>pattern<TAB>dest 三列")
            rule, pattern, dest = parts[0].strip(), parts[1].strip(), parts[2].strip()
            note = parts[3].strip() if len(parts) > 3 else ""
            if rule not in ("include", "exclude"):
                raise SystemExit(f"{path}:{lineno}: rule 只能是 include/exclude")
            if dest not in ("-", "."):
                raise SystemExit(f"{path}:{lineno}: dest 只能是 `-` 或 `.`")
            rules.append((rule, pattern, dest, note))
    return rules


def load_scrub(path: Path) -> list[tuple[str, str, str]]:
    """读 publish-scrub.tsv：pattern<TAB>replacement<TAB>note。"""
    rules = []
    with open(path, encoding="utf-8") as fh:
        for lineno, raw in enumerate(fh, 1):
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                raise SystemExit(f"{path}:{lineno}: 需要 pattern<TAB>replacement 两列")
            rules.append((parts[0], parts[1], parts[2] if len(parts) > 2 else ""))
    return rules


# --------------------------------------------------------------------------- #
# glob：** 跨目录，* 不跨 /，? 单字符
# --------------------------------------------------------------------------- #

def glob_to_regex(pattern: str) -> re.Pattern:
    """把我们的 glob 语法翻成正则。

    * `**` 单独出现 = 任意（含 `/`）
    * `**/`  = 任意多个完整目录段
    * `*`    = 单段内任意字符（**不跨 `/`**）
    * `?`    = 单段内单个字符
    * 结尾的 `/**` = 该目录下的全部内容
    """
    if pattern.endswith("/**"):
        head, tail = pattern[:-3], "/(?:.*)?"
    else:
        head, tail = pattern, ""
    out = ["^"]
    i = 0
    while i < len(head):
        if head.startswith("**/", i):
            out.append("(?:[^/]+/)*")
            i += 3
        elif head.startswith("**", i):
            out.append(".*")
            i += 2
        elif head[i] == "*":
            out.append("[^/]*")
            i += 1
        elif head[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(head[i]))
            i += 1
    out.append(tail)
    out.append("$")
    return re.compile("".join(out))


def fixed_prefix(pattern: str) -> str:
    """取 pattern 里第一个通配符之前的固定目录前缀（用于 dest=`.` 的映射）。"""
    cut = len(pattern)
    for token in ("**/", "**", "*", "?"):
        idx = pattern.find(token)
        if idx != -1:
            cut = min(cut, idx)
    prefix = pattern[:cut]
    return prefix.rstrip("/") + "/" if prefix and not prefix.endswith("/") else prefix


def select_files(rules, tracked: list[str]) -> tuple[dict[str, str], list[tuple[str, str]]]:
    """按规则挑文件。返回 (src -> dest 映射, 被排除的文件列表)。"""
    chosen: dict[str, str] = {}
    excluded: list[tuple[str, str]] = []
    compiled = [(r, glob_to_regex(p), p, d, n) for r, p, d, n in rules]
    for path in tracked:
        hit = None
        for rule, rx, pattern, dest, note in compiled:
            if rx.match(path):
                hit = (rule, pattern, dest, note)
                break                      # 第一条命中的规则说了算
        if hit is None:
            continue
        rule, pattern, dest, note = hit
        if rule == "exclude":
            excluded.append((path, note))
            continue
        if dest == ".":
            prefix = fixed_prefix(pattern)
            rel = path[len(prefix):] if path.startswith(prefix) else Path(path).name
        else:
            rel = path
        chosen[path] = rel
    return chosen, excluded


# --------------------------------------------------------------------------- #
# 脱敏
# --------------------------------------------------------------------------- #

def scrub_text(text: str, rules) -> str:
    for pattern, replacement, _note in rules:
        if pattern in text:
            text = text.replace(pattern, replacement)
    return text


# --------------------------------------------------------------------------- #
# 审计（三道闸门）
# --------------------------------------------------------------------------- #

def audit(chosen: dict[str, str], excluded, scrub_rules, contents: dict[str, str],
          rules) -> list[str]:
    problems: list[str] = []

    # 闸门 1：发布集里不得有任何命中 **exclude 规则** 的路径
    # （选文件时是「第一条命中说了算」，所以这里重新用全部 exclude 规则复查，
    #   防止规则顺序写错导致敏感路径混进来）
    excludes = [(glob_to_regex(p), p, note) for r, p, _d, note in rules if r == "exclude"]
    for src, dest in chosen.items():
        for rx, pattern, note in excludes:
            if rx.match(src):
                problems.append(f"[路径] {src} 命中排除规则 `{pattern}`（{note}）")
                break
        for rx, pattern, _note in excludes:
            if rx.match(dest):
                problems.append(f"[路径] 发布目标 {dest} 命中排除规则 `{pattern}`")
                break

    # 闸门 2：敏感字符串不得残留在任何发布文件里（含原始 MAC/序列号/网段/本机路径）
    needles = [p for p, _r, _n in scrub_rules]
    # 额外：MAC 大写写法
    needles += [n.upper() for n in needles if re.fullmatch(r"[0-9a-f:]{17}", n)]
    for dest, text in contents.items():
        for needle in needles:
            if needle and needle in text:
                problems.append(f"[敏感] {dest} 里仍有 `{needle}`")

    # 闸门 3：体积与字体清单
    for src, dest in chosen.items():
        size = (REPO_ROOT / src).stat().st_size if (REPO_ROOT / src).exists() else 0
        if size > MAX_FILE_BYTES and src not in ALLOWED_LARGE:
            problems.append(f"[体积] {src} 有 {size/1048576:.1f} MB，超上限")
    fonts = {Path(d).name for d in chosen.values() if "/fonts/" in d}
    for f in sorted(fonts - ALLOWED_FONT_FILES):
        problems.append(f"[许可] 字体 {f} 不在允许清单里")
    return problems


# --------------------------------------------------------------------------- #
# git 操作
# --------------------------------------------------------------------------- #

def git(*args, cwd=None, check=True, capture=True):
    cmd = ["git", "-C", str(cwd or REPO_ROOT)] + list(args)
    proc = subprocess.run(cmd, capture_output=capture, text=True)
    if check and proc.returncode != 0:
        raise SystemExit(f"git {' '.join(args)} 失败:\n{proc.stderr or proc.stdout}")
    return proc


def tracked_files() -> list[str]:
    """Every file the release may contain: the tracked ones **plus** the
    untracked ones that are not ignored.

    ⚠️ **Untracked files count** (2026-12-06).  ``git ls-files`` alone
    only lists what is already committed, so a file that was just created
    and not yet ``git add``-ed silently **did not reach the public repo**
    -- and the release looked perfectly fine (the audit passed, the file
    count was just a bit lower).  That is how ``tools/r7s_find_test.py``
    went missing from the first "one click" release.

    The release must therefore fail loudly on a file that is *meant* to be
    published but is not tracked yet, rather than quietly shipping without
    it.  ``--others --exclude-standard`` gives the untracked, non-ignored
    files; ``git check-ignore`` keeps the build artifacts out.
    """
    out = git("ls-files").stdout.split("\n")
    files = [p for p in out if p.strip()]
    extra = git("ls-files", "--others", "--exclude-standard").stdout.split("\n")
    for p in extra:
        p = p.strip()
        if p and p not in files:
            files.append(p)
    return files


def branch_exists(branch: str) -> bool:
    return git("rev-parse", "--verify", "--quiet", f"refs/heads/{branch}",
               check=False).returncode == 0


def build_branch(chosen: dict[str, str], scrub_rules, branch: str, message: str) -> Path:
    """在临时 worktree 里重建 orphan（或已存在的）发布分支。"""
    wt = Path(tempfile.mkdtemp(prefix="r7s-publish-"))
    try:
        if branch_exists(branch):
            git("worktree", "add", "--force", str(wt), branch)
        else:
            git("worktree", "add", "--detach", str(wt), SOURCE_BRANCH)
            git("checkout", "--orphan", branch, cwd=wt)
            git("rm", "-rq", "--cached", ".", cwd=wt)
            # 清空工作树（orphan 分支带着源分支的文件）
            for child in wt.iterdir():
                if child.name == ".git":
                    continue
                if child.is_dir():
                    shutil.rmtree(child)
                else:
                    child.unlink()

        # 清空发布分支的已跟踪内容，只留这次要发布的文件
        git("rm", "-rq", "--cached", ".", cwd=wt, check=False)
        for child in wt.iterdir():
            if child.name == ".git":
                continue
            if child.is_dir():
                shutil.rmtree(child)
            else:
                child.unlink()

        for src, dest in chosen.items():
            source = REPO_ROOT / src
            if not source.exists():
                continue
            target = wt / dest
            target.parent.mkdir(parents=True, exist_ok=True)
            try:
                text = source.read_text(encoding="utf-8")
            except UnicodeDecodeError:
                shutil.copy2(source, target)
                continue
            target.write_text(scrub_text(text, scrub_rules), encoding="utf-8")
            os.chmod(target, source.stat().st_mode & 0o777)

        git("add", "-A", cwd=wt)
        # 内容没变就别硬提交 —— 否则 `git commit` 会以 "nothing to commit" 失败，
        # 把整条发布流程打断（第二次发布最容易撞上）。
        if git("diff", "--cached", "--quiet", cwd=wt, check=False).returncode == 0:
            head = git("rev-parse", "HEAD", cwd=wt).stdout.strip()
            print(f"=== 内容与上一次发布一致，沿用提交 {head[:10]}（不新起提交）===")
            return wt
        git("-c", "user.name=publish-bot", "-c", "user.email=publish@localhost",
            "commit", "-q", "-m", message, cwd=wt)
        return wt
    except BaseException:
        shutil.rmtree(wt, ignore_errors=True)
        git("worktree", "prune", check=False)
        raise


def push(branch: str, remote: str, repo: str, wt: Path) -> None:
    """推发布分支到公开仓的 main。

    默认**快进**（不用 force）：公开仓的历史是一条发布链，快进才能保住链上的
    commit hash（别人贴的链接不会因为一次发布就失效）。
    如果远端 main 与本地发布分支分叉（有人直接改了生成物），快进会被 Git 拒绝
    —— 这是**故意的**：那属于「有人手改了生成物」，需要人看一眼再决定，
    此时显式加 `--force` 覆盖。
    """
    args = ["push"]
    if os.environ.get("R7S_PUBLISH_FORCE") == "1":
        args.append("--force")
    refspec = f"{branch}:main"
    if remote == "-":
        git(*args, repo, refspec, cwd=wt)
    else:
        git("remote", "add", "public", repo, check=False)
        git(*args, "public", refspec, cwd=wt)


# --------------------------------------------------------------------------- #

def check_repo() -> list[str]:
    """**自检模式**（公开仓 CI 用）：审计**当前仓库**自己的内容。

    这一模式**不依赖**脱敏映射表 —— 因为那张表里存的是**我们这台机器**的真实
    MAC/序列号，公开仓当然不能有它；而且发布时被替换成占位符后，它对公开仓
    也没有审计价值了。

    所以公开仓这边改成**模式化**检查：认「长得像设备标识的东西」，而不是认
    「我们那台设备的具体值」：

      * 任何 6 段十六进制的 MAC 形态（`xx:xx:xx:xx:xx:xx`，大小写都认）
        —— 公开文档里写的 `18:93:7F:xx:xx:xx` 不是六段十六进制，不会误报；
      * 禁区的目录（厂商材料 / 个人日志 / 通用攻击工具）；
      * 字体白名单；
      * 单文件体积上限。
    """
    problems: list[str] = []
    tracked = tracked_files()

    # 源仓本来就含私有内容 ⇒ 这个模式只适用于**发布出去的那个仓**
    if (REPO_ROOT / "build/r7s/public").is_dir():
        print("这是**源仓**（含 artifacts/ 等私有内容）⇒ 自检模式不适用；"
              "请用 --dry-run 审计即将发布的那一份。")
        return ["源仓不是发布仓"]

    forbidden_prefixes = [
        "artifacts/", "docs/handoff/", "docs/03-attack-surface/", "docs/04-exploit/",
        "docs/05-cve/", "tools/telnet/", "tools/cve/", "tools/ftp/", "tools/http/",
        "tools/epub/", "tools/r7s_rce/", "tools/archive/", "build/r7s/archive/",
        "build/r7s/dist/", "build/r7s/kernel/",
    ]
    mac_rx = re.compile(r"(?i)(?<![0-9a-f])[0-9a-f]{2}(?::[0-9a-f]{2}){5}(?![0-9a-f])")

    for path in tracked:
        for bad in forbidden_prefixes:
            if path.startswith(bad):
                problems.append(f"[路径] {path} 落在禁区 {bad}")
        src = REPO_ROOT / path
        if not src.is_file():          # 目录、软链接（.workbuddy/skills/*）跳过
            continue
        size = src.stat().st_size
        if size > MAX_FILE_BYTES:
            if path not in ALLOWED_LARGE:
                problems.append(f"[体积] {path} 有 {size/1048576:.1f} MB，超上限")
            continue
        try:
            text = src.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for m in mac_rx.finditer(text):
            hit = m.group(0).lower()
            if hit in ALLOWED_SAMPLE_MACS:
                continue          # 文档里的示例 MAC
            problems.append(f"[敏感] {path} 里出现 MAC 形态的串 `{m.group(0)}`")
            break
    fonts = {Path(p).name for p in tracked if "/fonts/" in p}
    for f in sorted(fonts - ALLOWED_FONT_FILES):
        problems.append(f"[许可] 字体 {f} 不在允许清单里")
    return problems


def main() -> int:
    ap = argparse.ArgumentParser(description="生成并发布公开仓内容")
    ap.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    ap.add_argument("--scrub", default=str(DEFAULT_SCRUB))
    ap.add_argument("--branch", default=DEFAULT_BRANCH)
    ap.add_argument("--repo", default="", help="公开仓地址（git@github.com:... 或 https://...）")
    ap.add_argument("--remote", default="-", help="已存在的 remote 名；`-` 表示用 --repo 直接推")
    ap.add_argument("--message", default="", help="发布提交信息")
    ap.add_argument("--build", action="store_true", help="生成/更新本地发布分支")
    ap.add_argument("--push", action="store_true", help="推送到公开仓（会先过审计）")
    ap.add_argument("--dry-run", action="store_true", help="只列文件集并审计，不写盘")
    ap.add_argument("--check-repo", action="store_true",
                    help="自检模式：审计当前仓库自己的内容（公开仓 CI 用这个）")
    args = ap.parse_args()

    # 自检模式**先**短路：它不依赖 manifest / scrub 那两张表
    # （公开仓里没有 scrub 表 —— 那是源仓的私有资产）。
    if args.check_repo:
        problems = check_repo()
        if problems:
            print("=== 自检未通过 ===")
            for p in problems:
                print(f"  ✗ {p}")
            return 1
        print(f"=== 自检通过：{len(tracked_files())} 个跟踪文件，"
              f"无 MAC 形态串、无禁区路径、字体白名单正确 ===")
        return 0

    rules = load_rules(Path(args.manifest))
    scrub_rules = load_scrub(Path(args.scrub))
    tracked = tracked_files()
    chosen, excluded = select_files(rules, tracked)

    if not chosen:
        print("白名单没选出任何文件 —— 检查 publish-manifest.tsv")
        return 2

    # A file that is meant to be published but is not committed yet would
    # ship as an untracked file -- it works, but the *next* release from a
    # clean checkout would not have it.  Say so instead of shipping a
    # difference between "now" and "later".
    untracked = git("ls-files", "--others", "--exclude-standard").stdout.split("\n")
    untracked = {p.strip() for p in untracked if p.strip()}
    late = sorted(p for p in untracked if p in chosen)
    if late:
        print(f"=== 注意：有 {len(late)} 个将被发布的文件还没 git add ===")
        for p in late[:10]:
            print(f"  ? {p}")
        if len(late) > 10:
            print(f"  ... 还有 {len(late) - 10} 个")
        print("  （不 add 也能发布，但下一次从干净检出发布就会缺它们）")

    # 预演：按源文件内容做一次脱敏后的敏感串检查
    contents: dict[str, str] = {}
    for src, dest in chosen.items():
        source = REPO_ROOT / src
        if not source.exists():
            continue
        try:
            contents[dest] = scrub_text(source.read_text(encoding="utf-8"), scrub_rules)
        except UnicodeDecodeError:
            pass

    problems = audit(chosen, excluded, scrub_rules, contents, rules)

    total = sum((REPO_ROOT / s).stat().st_size for s in chosen
                if (REPO_ROOT / s).exists())
    print(f"=== 发布集：{len(chosen)} 个文件，{total/1048576:.1f} MB ===")
    for src in sorted(chosen):
        print(f"  {src}  ->  {chosen[src]}")
    print(f"=== 被排除：{len(excluded)} 个文件（规则命中） ===")
    if problems:
        print("=== 审计未通过 ===")
        for p in problems:
            print(f"  ✗ {p}")
    else:
        print("=== 审计通过：三道闸门都过 ===")

    if args.dry_run or not (args.build or args.push):
        return 1 if problems else 0

    if problems:
        print("\n审计没过 ⇒ 不生成、不推送。")
        return 1

    message = args.message or f"release: 公开内容同步 {len(chosen)} 个文件"
    wt = build_branch(chosen, scrub_rules, args.branch, message)
    try:
        print(f"=== 已生成分支 {args.branch}（worktree: {wt}）===")
        if args.push:
            if not args.repo and args.remote == "-":
                print("没有指定 --repo 或 --remote ⇒ 不推送。")
                return 1
            push(args.branch, args.remote, args.repo, wt)
            print(f"=== 已推送到 {args.repo or args.remote} 的 main ===")
    finally:
        git("worktree", "remove", "--force", str(wt), check=False)
        shutil.rmtree(wt, ignore_errors=True)
        git("worktree", "prune", check=False)
    return 0


if __name__ == "__main__":
    sys.exit(main())
