#!/usr/bin/env python3
"""One entry point for the three maintenance flows of this project.

Why this exists
---------------
The maintenance flows used to live only as prose inside plan documents
(`docs/plans/2026-12-06-open-source-and-maintenance-model.md` section 7).
Prose is a fine place to *explain* a flow, but it is a bad place to *run* one:
every time somebody upgraded KOReader or cut a plugin release, the checklist
was re-derived from memory, and the checks that were easy to skip were skipped.

This script turns the three flows into commands with gates:

    gates             run every offline gate; non-zero exit if any of them fail
    koreader-upgrade  bump the pinned upstream KOReader baseline (plan / apply)
    plugin-release    prepare a plugin release (specs, package, checksum sidecar)
    publish           publish the public repository (delegates to r7s_publish.py)
    status            print the three pinned baselines and what is pending

Everything here is **offline or read-only** except:

  * `koreader-upgrade --apply`   edits two files in this repository and
                                 rebuilds `build/r7s/dist/` (a local artefact)
  * `plugin-release --apply`     edits the plugin checkout's `dist/` only
  * `publish`                   pushes to the public repository

None of them touches the device, and none of them reboots it. The device
side of the flows (install, reboot, acceptance) is documented in
`docs/runbooks/port-change-and-install.md` and is deliberately *not*
automated: rebooting the R7s needs a human next to it, because `wlan0` is the
only life channel (AGENTS.md section 0.1).

Usage
-----
    python3 tools/r7s_update.py gates
    python3 tools/r7s_update.py status
    python3 tools/r7s_update.py koreader-upgrade --version 2026.08.01
    python3 tools/r7s_update.py koreader-upgrade --version 2026.08.01 --apply
    python3 tools/r7s_update.py plugin-release --version 1.8.14 --apply
    python3 tools/r7s_update.py publish --repo git@github.com:wuruofan/koreader-r7s-port.git

Exit codes
----------
    0  everything asked for succeeded
    1  a gate failed (the output says which one)
    2  the tool could not run (missing helper, network down, bad arguments)
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASELINES = os.path.join(ROOT, "build", "r7s", "baselines.tsv")
MAKE_DIST = os.path.join(ROOT, "build", "r7s", "make-dist.sh")

# `gh` and `luajit` live in /usr/local/bin on the maintainer's machine, which
# is *not* on the PATH a non-interactive agent shell gets.  Looking there
# explicitly turns "command not found" into a real run.
EXTRA_BIN_DIRS = ("/usr/local/bin", "/opt/homebrew/bin")


def _extend_path():
    parts = [p for p in os.environ.get("PATH", "").split(os.pathsep) if p]
    for extra in EXTRA_BIN_DIRS:
        if os.path.isdir(extra) and extra not in parts:
            parts.insert(0, extra)
    os.environ["PATH"] = os.pathsep.join(parts)


def _which(name):
    path = shutil.which(name)
    if path:
        return path
    for extra in EXTRA_BIN_DIRS:
        cand = os.path.join(extra, name)
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def run(cmd, cwd=None, timeout=900, env=None):
    """Run a command; return (rc, output).  Never raises on a non-zero rc."""
    proc = subprocess.run(cmd, cwd=cwd or ROOT, timeout=timeout,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          env=env)
    out = proc.stdout.decode("utf-8", "replace")
    return proc.returncode, out


def tail(text, lines=12):
    rows = (text or "").rstrip().splitlines()
    return "\n".join(rows[-lines:])


# --------------------------------------------------------------------------- #
# baselines.tsv
# --------------------------------------------------------------------------- #
def read_baselines():
    """Return [(header_fields, row_fields)] for the data rows of baselines.tsv."""
    rows = []
    with open(BASELINES, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            fields = line.split("\t")
            if fields[0] == "线名":
                continue
            rows.append(fields)
    return rows


def write_baselines(rows):
    """Rewrite baselines.tsv, keeping the original comment header verbatim."""
    with open(BASELINES, "r", encoding="utf-8") as fh:
        original = fh.read()
    head = []
    for line in original.splitlines(True):
        if line.startswith("#"):
            head.append(line)
        else:
            break
    body = ["\t".join(fields) + "\n" for fields in rows]
    with open(BASELINES, "w", encoding="utf-8") as fh:
        fh.write("".join(head))
        fh.writelines(body)


def baseline_row(name):
    for fields in read_baselines():
        if fields and fields[0] == name:
            return fields
    return None


# --------------------------------------------------------------------------- #
# gates
# --------------------------------------------------------------------------- #
class Gate:
    def __init__(self, key, title, cmd, cwd=None, skip_if=None,
                 rc_fail=(1,), rc_skip=(2,), classify=None):
        self.key = key
        self.title = title
        self.cmd = cmd
        self.cwd = cwd
        self.skip_if = skip_if
        self.rc_fail = rc_fail
        self.rc_skip = rc_skip
        # classify(rc, out) -> ("PASS"|"WARN"|"FAIL"|"SKIP", detail)
        self.classify = classify


def _classify_baseline(rc, out):
    """A drift in the registry is not the same thing as a broken change.

    `r7s_baseline_check.py` exits 1 for *any* finding.  For a gate, only a
    `gap` is a regression: a `behind` means "upstream moved on, that is a
    planned upgrade", and a `warn` is advisory.  Both are reported, neither
    blocks the commit.
    """
    try:
        report = json.loads(out)
    except ValueError:
        return ("FAIL" if rc else "PASS"), "the checker did not print JSON"
    worst = "PASS"
    detail = []
    for item in report.get("lines", []):
        status = item.get("status")
        if status == "gap":
            worst = "FAIL"
            detail.append(f"gap: {item.get('line')}")
        elif status in ("behind", "warn"):
            if worst == "PASS":
                worst = "WARN"
            detail.append(f"{status}: {item.get('line')}")
        elif status == "unknown":
            if worst == "PASS":
                worst = "SKIP"
            detail.append(f"unknown: {item.get('line')}")
    for issue in report.get("constant_issues", []):
        worst = "FAIL"
        detail.append(f"constant: {issue}")
    return worst, "; ".join(detail)


def build_gates():
    py = sys.executable
    return [
        Gate("shell-syntax", "设备侧脚本语法闸门（sh -n）",
             ["sh", "-n"] + sorted(_device_shell_scripts()),
             skip_if=None),
        Gate("port-dryrun", "移植装机干跑（apply.sh 幂等回归）",
             [py, "tools/r7s_apply_dryrun.py"],
             skip_if=lambda: None if _which("luajit") else "luajit 不在 PATH"),
        Gate("baseline", "三条基线漂移检查（上游 / 设备 pin / 脚本常量）",
             [py, "tools/r7s_baseline_check.py", "--json"],
             skip_if=lambda: None if _which("gh") else "gh 不在 PATH",
             classify=_classify_baseline),
        Gate("baseline-test", "基线检查器的离线单测（设备侧判据）",
             [py, "tools/r7s_baseline_test.py"]),
        Gate("shell-test", "HTTP 后端载荷编码器离线单测（厂商表单约束）",
             [py, "tools/r7s_shell_test.py"]),
        Gate("install-test", "一键安装器的离线单测（分类 / 打包 / 插件暂存）",
             [py, "tools/r7s_install_test.py"]),
        Gate("stock-test", "原厂机路径的离线单测（假设备：HTTP 注入 + FTP）",
             [py, "tools/r7s_http_backend_test.py"]),
        Gate("find-test", "设备发现机制的离线单测（型号识别 / 占位符 MAC）",
             [py, "tools/r7s_find_test.py"]),
        Gate("backup-test", "引导位快照与恢复配方的离线单测（不误删合并视图）",
             [py, "tools/r7s_backup_test.py"]),
        Gate("pages-check", "GitHub Pages 站点检查（四件套 / front matter / 链接）",
             [py, "tools/r7s_pages_check.py"]),
        Gate("boot-sim", "引导链离线模拟（wrapper 原文 + 顺序不变量）",
             [py, "tools/r7s_boot_sim.py"]),
        Gate("publish-audit", "发布前审计（白名单 + 脱敏 + 三道闸门）",
             [py, "tools/r7s_publish.py", "--dry-run"],
             skip_if=lambda: _missing(
                 "build/r7s/publish-scrub.tsv",
                 "本仓不含发布脱敏表（那是维护者私有的：本机 MAC / 序列号）")),
        Gate("progress-gate", "进度台账格式闸门",
             [py, "tools/r7s_progress_gate.py"],
             skip_if=lambda: _missing(
                 "PROGRESS.md", "本仓不含维护者私有的进度台账")),
    ]


def _missing(rel, reason):
    """A gate whose input the *published* repo does not carry must skip.

    The public README tells contributors to run the gate suite, but the
    public tree deliberately leaves out the maintainer's scrub table (it
    holds this machine's MAC and serial) and the private progress ledger.
    Crashing with a FileNotFoundError there would look like a broken
    project; skipping with a reason is honest and keeps the suite usable
    in both trees.
    """
    return None if os.path.exists(os.path.join(ROOT, rel)) else reason


def _device_shell_scripts():
    """Every shell script that ends up on the device, plus the tool scripts."""
    out = []
    for sub in ("build/r7s", "build/r7s/koreader-port", "tools"):
        d = os.path.join(ROOT, sub)
        if not os.path.isdir(d):
            continue
        for name in sorted(os.listdir(d)):
            if name.endswith(".sh"):
                out.append(os.path.join(sub, name))
    return out


def cmd_gates(args):
    gates = build_gates()
    if args.only:
        wanted = set(args.only)
        gates = [g for g in gates if g.key in wanted]
        if not gates:
            print("no such gate: " + ", ".join(args.only))
            return 2
    failed = []
    skipped = []
    warned = []
    for gate in gates:
        reason = gate.skip_if() if gate.skip_if else None
        if reason:
            print(f"SKIP {gate.key:14s} {gate.title}  -- {reason}")
            skipped.append(gate.key)
            continue
        rc, out = run(gate.cmd, cwd=gate.cwd or ROOT)
        if gate.classify:
            state, detail = gate.classify(rc, out)
        elif rc == 0:
            state, detail = "PASS", ""
        elif rc in gate.rc_skip:
            state, detail = "SKIP", f"rc={rc}"
        else:
            state, detail = "FAIL", f"rc={rc}"
        print(f"{state:4s} {gate.key:14s} {gate.title}"
              + (f"  -- {detail}" if detail else ""))
        if state == "FAIL":
            print(tail(out, 20))
            failed.append(gate.key)
        elif state == "WARN":
            print(tail(out, 6))
            warned.append(gate.key)
        elif state == "SKIP":
            print(tail(out, 6))
            skipped.append(gate.key)
    print()
    print(f"gates: {len(gates)} total, {len(failed)} failed, "
          f"{len(warned)} warned, {len(skipped)} skipped")
    if warned:
        print("warned (not blocking): " + ", ".join(warned))
    if failed:
        print("failed: " + ", ".join(failed))
        return 1
    return 0


# --------------------------------------------------------------------------- #
# koreader-upgrade
# --------------------------------------------------------------------------- #
def _gh_release_asset(repo, tag, asset_name):
    """Return {name, digest, size, url} for the asset with *that exact name*.

    The name must match exactly.  A prefix match is wrong here: a release
    carries several kindle variants (``koreader-kindle-v2026.07.1.zip`` and
    ``koreader-kindle-legacy-v2026.07.1.zip``), and only the first one is
    the artifact this project pins -- the legacy one is a different build
    with a different sha256.
    """
    if not _which("gh"):
        return None, "gh 不在 PATH（装 gh 或把它加进 PATH）"
    rc, out = run(["gh", "api",
                   f"repos/{repo}/releases/tags/{tag}",
                   "--jq", ".assets[] | [.name, .digest, .size, "
                           ".browser_download_url] | @tsv"])
    if rc != 0:
        return None, tail(out, 4)
    siblings = []
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) < 4:
            continue
        if parts[0] == asset_name:
            return {"name": parts[0], "digest": parts[1],
                    "size": parts[2], "url": parts[3]}, None
        siblings.append(parts[0])
    if siblings:
        return None, (f"{tag} 里没有 {asset_name}；这个 release 的资产是："
                      + ", ".join(siblings[:8]))
    return None, f"{tag} 里没有 {asset_name} 资产"


def _gh_tag_commit(repo, tag):
    """Resolve a tag to the commit it points at.

    Annotated tags need one extra hop: `git/ref` gives the *tag object*,
    and the commit is one level deeper.  The GitHub API is used instead of
    `git ls-remote` because the koreader repo has a lot of refs and
    ls-remote takes tens of seconds.
    """
    rc, out = run(["gh", "api", f"repos/{repo}/git/ref/tags/{tag}",
                   "--jq", ".object.type + \" \" + .object.sha"], timeout=60)
    if rc != 0:
        return None
    parts = out.split()
    if len(parts) != 2:
        return None
    kind, sha = parts
    if kind == "commit":
        return sha
    rc, out = run(["gh", "api", f"repos/{repo}/git/tags/{sha}",
                   "--jq", ".object.sha"], timeout=60)
    if rc != 0:
        return None
    return out.strip() or None


def cmd_koreader_upgrade(args):
    version = args.version.lstrip("v")
    repo = "koreader/koreader"
    tag = f"v{version}"
    # The asset this project pins: the *current* kindle build, not the
    # "legacy" (Kindle 1st gen) variant that sits next to it in the same
    # release.
    asset_name = f"koreader-kindle-v{version}.zip"
    asset, err = _gh_release_asset(repo, tag, asset_name)
    if asset is None:
        print(f"cannot resolve the upstream asset: {err}")
        return 2
    digest = (asset["digest"] or "").split(":")[-1].strip().lower()
    if len(digest) != 64:
        print(f"upstream asset has no usable sha256 digest: {asset!r}")
        return 2
    commit = args.commit or _gh_tag_commit(repo, tag) or ""
    row = baseline_row("koreader")
    if row is None:
        print("baselines.tsv has no 'koreader' row")
        return 2
    new = list(row)
    new[2] = tag
    new[3] = commit or row[3]
    new[4] = asset["name"]
    new[5] = digest
    new[8] = "gap"          # the device still runs the old pin until installed
    print(f"upstream asset : {asset['name']}  ({asset['size']} B)")
    print(f"sha256         : {digest}")
    print(f"tag commit     : {commit or '(unknown)'}")
    print()
    print("plan:")
    print(f"  baselines.tsv  koreader row -> {tag} / {new[5][:16]}...")
    print(f"  make-dist.sh   KO_VERSION={version}  SHA256_EXPECTED={digest[:16]}...")
    if not args.apply:
        print()
        print("dry run.  Re-run with --apply to write the two files.")
        return 0
    rows = read_baselines()
    for i, fields in enumerate(rows):
        if fields[0] == "koreader":
            rows[i] = new
    write_baselines(rows)
    print("\nbaselines.tsv updated.")

    with open(MAKE_DIST, "r", encoding="utf-8") as fh:
        text = fh.read()
    text = re.sub(r'(?m)^KO_VERSION="\$\{KO_VERSION:-[^"]*\}"',
                  f'KO_VERSION="${{KO_VERSION:-{version}}}"', text)
    text = re.sub(r'(?m)^SHA256_EXPECTED="\$\{SHA256_EXPECTED:-[^"]*\}"',
                  f'SHA256_EXPECTED="${{SHA256_EXPECTED:-{digest}}}"', text)
    with open(MAKE_DIST, "w", encoding="utf-8") as fh:
        fh.write(text)
    print("make-dist.sh updated.")

    if args.no_build:
        print("\nskipping the dist rebuild (--no-build).")
        return 0
    print("\n==> rebuilding build/r7s/dist (downloads the upstream package)")
    rc, out = run(["sh", "build/r7s/make-dist.sh"], timeout=1800)
    print(out[-3000:])
    if rc != 0:
        print(f"make-dist.sh failed (rc={rc})")
        return 1
    print("==> port dry-run against the fresh tree")
    rc, out = run([sys.executable, "tools/r7s_apply_dryrun.py"])
    print(tail(out, 20))
    if rc != 0:
        print("the port dry-run FAILED -- do not install")
        return 1
    print()
    print("done.  Next (device side, needs a human):")
    print("  1. docs/runbooks/upgrade-koreader.md -- merge the two upstream files")
    print("  2. install + reboot + acceptance")
    return 0


# --------------------------------------------------------------------------- #
# plugin-release
# --------------------------------------------------------------------------- #
def cmd_plugin_release(args):
    repo = os.path.abspath(args.repo)
    if not os.path.isdir(repo):
        print(f"plugin checkout not found: {repo}")
        return 2
    meta = os.path.join(repo, "_meta.lua")
    if not os.path.isfile(meta):
        print(f"no _meta.lua in {repo}")
        return 2
    with open(meta, "r", encoding="utf-8") as fh:
        text = fh.read()
    m = re.search(r'^\s*version\s*=\s*"([^"]+)"', text, re.M)
    if not m:
        print("cannot read the version out of _meta.lua")
        return 2
    version = m.group(1)
    if args.version and args.version != version:
        print(f"_meta.lua says {version}, you asked for {args.version}")
        print("  the version lives in _meta.lua -- change it there first.")
        return 2
    if not re.match(r"^\d+\.\d+\.\d+$", version):
        print(f"the version must be X.Y.Z (got {version})")
        return 2

    print(f"plugin version : {version}")
    print(f"checkout       : {repo}")

    updater = os.path.join(repo, "weread", "lib", "updater.lua")
    repo_name = None
    if os.path.isfile(updater):
        with open(updater, "r", encoding="utf-8") as fh:
            um = re.search(r'local\s+repository\s*=\s*"([^"]+)"', fh.read())
        if um:
            repo_name = um.group(1)
            print(f"OTA channel    : {repo_name}")

    print("\n==> lua specs")
    rc, out = run(["bash", "scripts/run_lua_specs.sh"], cwd=repo)
    print(tail(out, 8))
    if rc != 0:
        print(f"specs FAILED (rc={rc}) -- do not package")
        return 1

    print("==> package")
    rc, out = run(["bash", "scripts/package_release.sh"], cwd=repo)
    print(tail(out, 8))
    if rc != 0:
        print(f"package_release.sh FAILED (rc={rc})")
        return 1
    archive = os.path.join(repo, "dist", f"weread.koplugin-v{version}.zip")
    if not os.path.isfile(archive):
        print(f"expected artefact is missing: {archive}")
        return 1

    digest = _sha256(archive)
    sidecar = archive + ".sha256"
    print(f"archive        : {archive}  ({os.path.getsize(archive)} B)")
    print(f"sha256         : {digest}")
    print(f"sidecar        : {sidecar}")

    # The updater looks the two assets up by exact name; a mismatch means the
    # device would download and then fail to verify.
    expected_archive = f"weread.koplugin-v{version}.zip"
    if os.path.basename(archive) != expected_archive:
        print(f"asset name mismatch: {archive} vs {expected_archive}")
        return 1

    if not args.apply:
        print()
        print("dry run.  Re-run with --apply to write the .sha256 sidecar.")
        print("(the archive itself is already written by package_release.sh)")
        return 0

    with open(sidecar, "w", encoding="utf-8") as fh:
        fh.write(f"{digest}  {expected_archive}\n")
    print(f"\nsidecar written: {sidecar}")

    print()
    print("next (needs your explicit go -- pushing and releasing are not")
    print("done by this tool):")
    print(f"  git -C {repo} tag v{version}")
    print(f"  git -C {repo} push origin v{version}")
    print(f"  gh release create v{version} {expected_archive} {sidecar} \\")
    print(f"      --repo {repo_name or 'wuruofan/weread.koplugin'} \\")
    print("      --title \"v%s\" --notes-file <notes>")
    return 0


def _sha256(path):
    rc, out = run(["shasum", "-a", "256", path])
    if rc != 0:
        return ""
    return out.split()[0] if out.split() else ""


# --------------------------------------------------------------------------- #
# publish / status
# --------------------------------------------------------------------------- #
def cmd_publish(args):
    """Thin wrapper around r7s_publish.py.

    `--check` is a different thing: r7s_publish.py's self-check mode audits
    *the repository it is running in*, so it has to be run inside a clone of
    the published repository -- not in this source repo.
    """
    if args.check:
        target = os.path.abspath(args.check)
        if not os.path.isdir(target):
            print(f"not a directory: {target}")
            return 2
        cmd = [sys.executable, os.path.join(target, "tools", "r7s_publish.py"),
               "--check-repo"]
        cwd = target
    else:
        cmd = [sys.executable, "tools/r7s_publish.py"]
        cwd = ROOT
        if args.dry_run:
            cmd.append("--dry-run")
        else:
            if args.build:
                cmd.append("--build")
            if args.push:
                cmd.append("--push")
            if args.repo:
                cmd += ["--repo", args.repo]
    # The published repo deliberately does not carry the scrub table (it
    # holds the maintainer's MAC and serial), so the publish pipeline
    # cannot run there.  Say so instead of crashing with a traceback --
    # the public README points contributors at this command.
    scrub = os.path.join(ROOT, "build", "r7s", "publish-scrub.tsv")
    if not os.path.exists(scrub):
        print("本仓不含发布脱敏表（build/r7s/publish-scrub.tsv，维护者私有）")
        print("⇒ 发布流水线在公开仓里跑不了，这是正常的。")
        print("公开仓自己的内容自检用：python3 tools/r7s_publish.py --check-repo")
        return 0
    print("$ " + " ".join(cmd))
    rc, out = run(cmd, cwd=cwd, timeout=1800)
    print(out[-6000:])
    return rc


def cmd_status(args):
    rows = read_baselines()
    print(f"{'line':18s} {'pin':28s} {'state':8s} note")
    print("-" * 100)
    for fields in rows:
        while len(fields) < 10:
            fields.append("")
        note = fields[9]
        if len(note) > 60:
            note = note[:57] + "..."
        print(f"{fields[0]:18s} {fields[2]:28s} {fields[8]:8s} {note}")
    print()
    for rel in ("build/r7s/dist", "build/probe"):
        p = os.path.join(ROOT, rel)
        if os.path.isdir(p):
            print(f"{rel}: {len(os.listdir(p))} entries")
    return 0


# --------------------------------------------------------------------------- #
def main():
    _extend_path()
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd")

    g = sub.add_parser("gates", help="run every offline gate")
    g.add_argument("--only", action="append",
                   help="run only these gates (repeatable)")
    g.set_defaults(func=cmd_gates)

    u = sub.add_parser("koreader-upgrade",
                        help="bump the pinned upstream KOReader baseline")
    u.add_argument("--version", required=True, help="e.g. 2026.08.01")
    u.add_argument("--commit", default=None, help="override the tag commit")
    u.add_argument("--apply", action="store_true", help="write the changes")
    u.add_argument("--no-build", action="store_true",
                   help="do not rebuild build/r7s/dist")
    u.set_defaults(func=cmd_koreader_upgrade)

    p = sub.add_parser("plugin-release", help="prepare a plugin release")
    p.add_argument("--repo", default=os.path.join(
        os.path.dirname(ROOT), "weread.koplugin"),
        help="the plugin checkout (default: ../weread.koplugin)")
    p.add_argument("--version", default=None,
                   help="assert the version in _meta.lua")
    p.add_argument("--apply", action="store_true",
                   help="write the .sha256 sidecar")
    p.set_defaults(func=cmd_plugin_release)

    b = sub.add_parser("publish", help="publish the public repository")
    b.add_argument("--repo", default=None, help="public repository URL")
    b.add_argument("--build", action="store_true")
    b.add_argument("--push", action="store_true")
    b.add_argument("--dry-run", action="store_true",
                   help="audit only, write nothing")
    b.add_argument("--check", metavar="DIR", default=None,
                   help="run the published repo's own self-check in DIR")
    b.set_defaults(func=cmd_publish)

    s = sub.add_parser("status", help="print the pinned baselines")
    s.set_defaults(func=cmd_status)

    args = ap.parse_args()
    if not getattr(args, "func", None):
        ap.print_help()
        return 2
    return args.func(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except subprocess.TimeoutExpired as e:
        sys.stderr.write(f"r7s_update: timed out: {e}\n")
        sys.exit(2)
    except KeyboardInterrupt:
        sys.exit(130)
