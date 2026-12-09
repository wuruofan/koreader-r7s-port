#!/usr/bin/env python3
"""Offline dry-run of koreader-port/apply.sh -- verify the installer without a device.

Why
---
`apply.sh` is the core of "one-click install": it is what lays the port,
the userpatches and the fonts into an existing KOReader tree.  It used to
contain two constructs that only work on the device's busybox:

  1. `sed -i 's/.../...\\n.../'` -- the `\\n` in the replacement is a GNU/busybox
     extension.  BSD sed (macOS) rejects it, so the same script behaved
     differently on the two platforms.
  2. `sed -i 's/.../.../' file` with **no** backup suffix -- BSD sed treats the
     *script* as the filename and the *file* as the script: it errors out and
     **silently makes no change**.

Both were found by actually running the installer (2026-11-04), not by reading
it.  This script is the regression gate: it builds a minimal fake KOReader
tree, runs the real `apply.sh` against it, and asserts the resulting state.

It asserts:
  * the port modules land in frontend/device/r7s/
  * all 9 userpatches land in patches/ with the right priority prefixes
    (8-r7s-exit-hint.lua is priority **8**, not 2)
  * `isR7s = no,` is declared in frontend/device/generic/device.lua
  * the sunxi device-type gate is opened in ffi/framebuffer_sunxi.lua
  * the trace build of framebuffer_sunxi.lua is installed
  * .r7sorig backups are created (exactly once)
  * **idempotence**: a second run changes nothing

Usage
-----
    python3 tools/r7s_apply_dryrun.py
    python3 tools/r7s_apply_dryrun.py --keep     # keep the temp tree for inspection

Exit code 0 = all assertions pass.
"""

import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT = os.path.join(REPO, "build", "r7s", "koreader-port")
APPLY = os.path.join(PORT, "apply.sh")

# ⚠️ **没有 2-r7s-chooser.lua**（2026-11-12 拍板 D1 = A）：选择器走「接线打进
# reader.lua」那条路。两条路同时装 ⇒ 选择器会**弹两次**。
EXPECTED_PATCHES = [
    "2-r7s-buffer-restore.lua",
    "2-r7s-configdialog-flashui.lua",
    "2-r7s-flash-clear.lua",
    "2-r7s-menu-focus.lua",
    "2-r7s-network.lua",
    "2-r7s-settings.lua",
    "2-r7s-ui-guard.lua",
    "8-r7s-exit-hint.lua",
]

FAKE_READER = (
    "local file\n"
    "local directory\n"
    "local Profiler = nil\n"
    "local ARGV = arg\n"
    "while true do\n"
    "    local arg = ARGV[1]\n"
    '    if arg == "-h" then\n'
    "        return showusage()\n"
    "    end\n"
    "end\n"
    "\n"
    "-- Start app\n"
)

EXPECTED_MODULES = [
    "chooser.lua", "debug.lua", "device.lua", "frontlight.lua", "gsensor.lua",
    "input_dev.lua", "lockscreen.lua", "network.lua", "powerd.lua",
    "powerkey.lua", "screensaver.lua", "shutdown.lua", "touch_filter.lua",
]


def build_fake_tree(root):
    """A KOReader tree just big enough for apply.sh to run against it."""
    ko = os.path.join(root, "ko")
    for d in ("frontend/device/generic", "ffi", "patches", "fonts"):
        os.makedirs(os.path.join(ko, d), exist_ok=True)

    # The real luajit is an ARM binary -- it cannot run on the Mac.  But if the
    # host has a luajit, delegate to it: that turns two steps from "silently
    # skipped" into "actually executed" -- the syntax gate really compiles
    # every staged file, and the reader.lua wiring really runs.
    # Without a host luajit the stub still exits 0 (nothing is asserted on it).
    stub = os.path.join(ko, "luajit")
    with open(stub, "w") as fh:
        fh.write("#!/bin/sh\n"
                 "# Delegate everything to the host luajit when there is one: that turns\n"
                 "# the syntax gate (\"$KO/luajit\" -e ...) and the reader.lua wiring\n"
                 "# into **real** executions instead of silent no-ops.\n"
                 "if command -v luajit >/dev/null 2>&1; then\n"
                 "    exec luajit \"$@\"\n"
                 "fi\n"
                 "exit 0\n")
    os.chmod(stub, 0o755)

    # A reader.lua with the three anchors the chooser wiring needs, so the
    # wiring step is really exercised (it must end up carrying the marker).
    with open(os.path.join(ko, "reader.lua"), "w") as fh:
        fh.write(FAKE_READER)

    with open(os.path.join(ko, "frontend", "device.lua"), "w") as fh:
        fh.write("local d = {}\nreturn d\n")
    with open(os.path.join(ko, "frontend", "device", "generic", "device.lua"), "w") as fh:
        fh.write("local d = {\n    isSDL = no,\n}\nreturn d\n")
    with open(os.path.join(ko, "ffi", "framebuffer_sunxi.lua"), "w") as fh:
        fh.write("local M = {}\nfunction M.go(self)\n"
                 "    if self.device:isKobo() then\n    end\nend\nreturn M\n")
    return ko


def build_stage(root):
    """The staged port files -- exactly what a push to /tmp/ko-port carries."""
    stage = os.path.join(root, "stage")
    os.makedirs(stage, exist_ok=True)
    for name in os.listdir(PORT):
        if name.endswith(".lua"):
            shutil.copy2(os.path.join(PORT, name), os.path.join(stage, name))
    for name in ("frontend-device.lua", "fb_sunxi.device.lua"):
        shutil.copy2(os.path.join(PORT, name), os.path.join(stage, name))
    return stage


def run_apply(ko, stage):
    proc = subprocess.run(["sh", APPLY, ko, stage],
                          capture_output=True, text=True)
    return proc


def snapshot(ko):
    """Everything that matters, as a comparable dict."""
    out = {}
    pdir = os.path.join(ko, "patches")
    out["patches"] = sorted(os.listdir(pdir)) if os.path.isdir(pdir) else []
    rdir = os.path.join(ko, "frontend", "device", "r7s")
    out["modules"] = sorted(os.listdir(rdir)) if os.path.isdir(rdir) else []
    for rel in ("frontend/device/generic/device.lua", "ffi/framebuffer_sunxi.lua",
                "frontend/device.lua"):
        path = os.path.join(ko, rel)
        out[rel] = open(path).read() if os.path.exists(path) else None
    out["backups"] = sorted(
        os.path.join(dp, f).replace(ko + os.sep, "")
        for dp, _, fs in os.walk(ko) for f in fs if f.endswith(".r7sorig"))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true", help="keep the temp tree")
    args = ap.parse_args()

    problems = []
    root = tempfile.mkdtemp(prefix="r7s-apply-dryrun.")
    try:
        ko = build_fake_tree(root)
        stage = build_stage(root)

        first = run_apply(ko, stage)
        if "APPLY_OK" not in first.stdout:
            problems.append("first run did not reach APPLY_OK:\n" +
                            (first.stdout + first.stderr)[-800:])
        snap1 = snapshot(ko)

        # -- assertions on the resulting tree ------------------------------
        if snap1["patches"] != sorted(EXPECTED_PATCHES):
            problems.append("patches mismatch:\n  got      %s\n  expected %s"
                            % (snap1["patches"], sorted(EXPECTED_PATCHES)))
        if snap1["modules"] != sorted(EXPECTED_MODULES):
            problems.append("port modules mismatch:\n  got      %s\n  expected %s"
                            % (snap1["modules"], sorted(EXPECTED_MODULES)))
        gen = snap1["frontend/device/generic/device.lua"] or ""
        if "isR7s = no," not in gen:
            problems.append("generic/device.lua is missing 'isR7s = no,'")
        sunxi = snap1["ffi/framebuffer_sunxi.lua"] or ""
        if "isKobo() or self.device:isR7s()" not in sunxi:
            problems.append("framebuffer_sunxi.lua gate was not opened")
        if "tag" not in sunxi:
            problems.append("framebuffer_sunxi.lua trace build was not installed")
        if len(snap1["backups"]) < 3:
            problems.append("expected at least 3 .r7sorig backups, got %s"
                            % snap1["backups"])
        if "8-r7s-exit-hint.lua" not in snap1["patches"]:
            problems.append("8-r7s-exit-hint.lua missing (priority 8, not 2!)")

        # -- the chooser wiring (D1 = A) ------------------------------------
        # reader.lua must have been wired (marker present) and the chooser
        # module must sit where reader.lua's dofile() looks for it.
        reader = os.path.join(ko, "reader.lua")
        reader_src = open(reader).read() if os.path.exists(reader) else ""
        if "r7s_chooser_requested" not in reader_src:
            problems.append("reader.lua was NOT wired (no chooser marker) -- "
                            "the wiring step did not run")
        chooser = os.path.join(ko, "r7s-chooser.lua")
        if not os.path.exists(chooser):
            problems.append("$KO/r7s-chooser.lua missing (reader.lua dofile()s it)")

        # -- the WeRead plugin path -----------------------------------------
        # apply.sh used to hardcode `weread.koplugin-v1.6.0.zip`, i.e. a third
        # copy of the plugin version.  It must now discover whatever version
        # was staged, so that upgrading the plugin means editing the registry
        # (build/r7s/baselines.tsv) and nothing else.
        #
        # Only the **code** is checked -- the comments in apply.sh mention the
        # old file name on purpose (to explain what changed), and a comment
        # cannot cause a wrong version to be installed.
        apply_code = "\n".join(
            ln for ln in open(APPLY, encoding="utf-8").read().splitlines()
            if not ln.lstrip().startswith("#")
        )
        if re.search(r'weread\.koplugin-v\d', apply_code):
            problems.append("apply.sh hardcodes a plugin version -- it must "
                            "discover weread.koplugin-v*.zip instead")
        if "weread.pin" not in apply_code:
            problems.append("apply.sh does not consult weread.pin")

        # -- idempotence ---------------------------------------------------
        second = run_apply(ko, stage)
        if "APPLY_OK" not in second.stdout:
            problems.append("second run did not reach APPLY_OK:\n" +
                            (second.stdout + second.stderr)[-800:])
        snap2 = snapshot(ko)
        for key in snap1:
            if snap1[key] != snap2[key]:
                problems.append("not idempotent: %s changed on the second run" % key)
    finally:
        if args.keep:
            print("kept: %s" % root)
        else:
            shutil.rmtree(root, ignore_errors=True)

    if problems:
        print("FAIL — apply.sh dry-run: %d problem(s)" % len(problems))
        for p in problems:
            print("  - %s" % p)
        return 1
    print("PASS — apply.sh dry-run: %d patches, %d port modules, idempotent"
          % (len(EXPECTED_PATCHES), len(EXPECTED_MODULES)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
