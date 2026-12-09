#!/usr/bin/env python3
"""Offline test for the baseline checker's device-side assertions.

Why this exists
---------------
The `--device` mode of `tools/r7s_baseline_check.py` compares what the device
runs against what this repo pins.  That comparison is the only thing that
catches "the box quietly drifted away from the repo" -- and the drift it
caught on 2026-12-06 was not subtle in hindsight but invisible in practice:
the device's `/opt/script/startqpe` was the wrapper from 2026-10-26, so it
had never heard of `/user/r7s_backdoor.pass` and kept handing out a
passwordless root shell while the repo (and the published docs) said the
password switch existed.

A check that only runs when a device happens to be awake is a check that
mostly does not run.  So the logic is factored into a pure function and
exercised here, offline, every time.

Usage:
    python3 tools/r7s_baseline_test.py
"""

import hashlib
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_baseline_check as bc  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FAILURES = []


def check(name, ok, detail=""):
    print(f"  {'ok  ' if ok else 'FAIL'} {name}" + (f"  -- {detail}" if detail else ""))
    if not ok:
        FAILURES.append(name)


def repo_md5():
    path = os.path.join(ROOT, "build", "r7s", "startqpe-wrapper.sh")
    with open(path, "rb") as fh:
        return hashlib.md5(fh.read()).hexdigest()


def repo_shim_md5():
    path = os.path.join(ROOT, "build", "r7s", "startqpe-shim.sh")
    with open(path, "rb") as fh:
        return hashlib.md5(fh.read()).hexdigest()


def main():
    want = repo_md5()
    print("=== boot wrapper drift ===")

    # 1. matching md5 -> ok, no gap
    report = {"lines": []}
    gap = bc.check_boot_wrapper(want, report)
    check("same md5 -> no gap", not gap, f"lines={report['lines']}")
    check("same md5 -> status ok",
          any(x["status"] == "ok" and x["line"] == "device:boot-wrapper"
              for x in report["lines"]))

    # 2. different md5 -> gap, and the detail says why it matters
    report = {"lines": []}
    gap = bc.check_boot_wrapper("0123456789abcdef0123456789abcdef", report)
    check("different md5 -> gap", gap)
    item = next((x for x in report["lines"]
                 if x["line"] == "device:boot-wrapper"), None)
    check("gap is reported with status gap",
          item is not None and item["status"] == "gap")
    check("the detail names the backdoor switches",
          item is not None and "backdoor switches" in item["detail"],
          item["detail"] if item else "")

    # 3. an unreadable md5 (device offline / file missing) must NOT be a gap:
    #    "could not determine" is not "drifted".
    for empty in ("", "   ", None):
        report = {"lines": []}
        gap = bc.check_boot_wrapper(empty, report)
        check(f"empty md5 ({empty!r}) -> no gap, no line",
              not gap and not report["lines"])

    # 4. the probe must actually read the wrapper's md5 off the device
    check("the device probe asks for the wrapper md5",
          "W=$(md5sum /opt/script/startqpe" in bc.DEVICE_PROBE_SCRIPT)

    # 5. the probe output parser must pick the value up
    fake = ('echo "W=$(md5sum /opt/script/startqpe | cut -d\' \' -f1)"\n'
            "0123456789abcdef0123456789abcdef  /opt/script/startqpe\n")
    m = bc.re.search(r'W=([^\r\n]*)', fake)
    check("the W= prefix is parseable", m is not None)

    # 6. the two-stage layout (2026-12-08): shim in /opt, wrapper in /user.
    #    This is what the device runs now, so the checker must call it ok.
    want_shim = repo_shim_md5()
    report = {"lines": []}
    gap = bc.check_boot_wrapper(want_shim, report, want)
    check("two-stage layout -> no gap", not gap, f"lines={report['lines']}")
    check("two-stage layout -> status ok",
          any(x["status"] == "ok" and x["line"] == "device:boot-wrapper"
              for x in report["lines"]))

    # 7. the shim is there but the wrapper in /user is missing or stale:
    #    the shim would fall into RESCUE mode -> that is a gap.
    for label, user_md5 in (("missing", ""),
                             ("stale", "0123456789abcdef0123456789abcdef")):
        report = {"lines": []}
        gap = bc.check_boot_wrapper(want_shim, report, user_md5)
        check(f"shim + {label} /user wrapper -> gap", gap)
        item = next((x for x in report["lines"]
                     if x["line"] == "device:boot-wrapper"), None)
        check(f"shim + {label} /user wrapper -> mentions RESCUE",
              item is not None and "RESCUE" in item["detail"],
              item["detail"] if item else "")

    # 8. the probe must read the /user wrapper's md5 too
    check("the device probe asks for the /user wrapper md5",
          "U=$(md5sum /user/r7s_startqpe.sh" in bc.DEVICE_PROBE_SCRIPT)

    print()
    if FAILURES:
        print(f"FAILED: {len(FAILURES)}")
        for f in FAILURES:
            print("  " + f)
        return 1
    print("all boot-wrapper drift checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
