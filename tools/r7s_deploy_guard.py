#!/usr/bin/env python3
"""Deploy a new r7s_net_guard.sh to the device, safely, in one command.

Why this exists
---------------
Every guard deploy so far has been a hand-typed sequence of telnet commands, and
every time it was slightly different.  The steps that matter are not obvious and
each one has a real failure mode on this box:

  1. Push to a temp file, never over the live one.  A half-written guard on a
     device whose only lifeline is telnet means a trip to the physical device.
  2. `sh -n` on the device.  The device's /bin/sh is busybox ash, which is not
     bash -- it has no `?:` ternary, and its arithmetic is a subset.  A script
     that parses on the Mac can still be a syntax error there.
  3. Back up the current one, keeping the md5 in the name.
  4. Replace atomically (mv within the same filesystem).
  5. Restart via TERM.  The supervisor loop restarts the guard only when it
     exits non-zero, and the guard's TERM trap exits 143 -- so this is the
     supported way to make a new version live.
  6. Verify the running instance is actually the new file, and that the link is
     still up afterwards.

The rollback path is a single file copy, and the script prints it.

Usage
-----
    python3 tools/r7s_deploy_guard.py                  # deploy build/r7s/r7s_net_guard.sh
    python3 tools/r7s_deploy_guard.py --dry-run        # check only, change nothing
    python3 tools/r7s_deploy_guard.py --script PATH    # deploy a specific file
    python3 tools/r7s_deploy_guard.py --no-restart     # replace but do not restart
"""

import argparse
import hashlib
import os
import re
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "tools"))

try:
    import r7s_verify as verify
except ImportError as exc:  # pragma: no cover
    sys.exit(f"cannot import r7s_verify: {exc}\n(run me from the repo root)")


REMOTE = "/user/r7s_net_guard.sh"
TEMP = "/user/r7s_net_guard.sh.new"
PIDFILE = "/var/run/r7s_net_guard.pid"
STATUS = "/user/r7s_net.status"
LOG = "/user/r7s_net.log"

# The device shell is busybox ash.  Keep this script free of bashisms.
REMOTE_SCRIPT = r"""
NEW=%(new)s
OLD=%(old)s
BACKUP=%(backup)s

echo "--- 1) syntax check on the device (busybox ash, not bash) ---"
sh -n "$NEW" || { echo "SYNTAX FAILED -- aborting, nothing replaced"; exit 1; }
echo "SYNTAX OK"

echo "--- 2) md5 of new vs old ---"
md5sum "$NEW" "$OLD"

echo "--- 3) backup the current guard ---"
cp "$OLD" "$BACKUP" && md5sum "$BACKUP"

echo "--- 4) atomic replace ---"
mv "$NEW" "$OLD" && chmod 755 "$OLD" && md5sum "$OLD"
sh -n "$OLD" || { echo "POST-REPLACE SYNTAX FAILED -- restoring backup"; cp "$BACKUP" "$OLD"; exit 2; }
echo "REPLACED"
"""


def local_md5(path):
    with open(path, "rb") as fh:
        return hashlib.md5(fh.read()).hexdigest()


def run(script, settle=6.0, timeout=120):
    return verify.send_raw(script, settle=settle, timeout=timeout)


def remote_state():
    """Return a dict of the guard's live state on the device."""
    script = f"""
echo "GUARD_MD5:$(md5sum {REMOTE} | cut -d' ' -f1)"
echo "GUARD_PID:$(cat {PIDFILE} 2>/dev/null)"
echo "STATUS:$(cat {STATUS} 2>/dev/null)"
echo "BACKUPS:"
ls -l {REMOTE}.bak.* 2>/dev/null
echo "PROCS:"
for p in /proc/[0-9]*; do
  c=$(tr '\\0' ' ' < "$p/cmdline" 2>/dev/null)
  case "$c" in */r7s_net_guard.sh*) echo "  pid=$(basename $p)";; esac
done
"""
    out = run(script, settle=5.0, timeout=60)
    state = {}
    for key in ("GUARD_MD5", "GUARD_PID", "STATUS"):
        m = re.search(rf"^{key}:(.*)$", out, re.M)
        if m:
            state[key] = m.group(1).strip()
    state["raw"] = out
    return state


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--script", default=os.path.join(REPO, "build", "r7s", "r7s_net_guard.sh"),
                    help="guard script to deploy")
    ap.add_argument("--dry-run", action="store_true", help="check only")
    ap.add_argument("--no-restart", action="store_true", help="replace but do not restart")
    args = ap.parse_args()

    if not os.path.exists(args.script):
        sys.exit(f"no such file: {args.script}")

    want = local_md5(args.script)
    print(f"local  {args.script}")
    print(f"       md5 {want}  {os.path.getsize(args.script)} bytes")

    before = remote_state()
    print(f"\nremote {REMOTE}")
    print(f"       md5 {before.get('GUARD_MD5', '?')}  pid {before.get('GUARD_PID', '?')}")
    print(f"       status: {before.get('STATUS', '?')}")

    if before.get("GUARD_MD5") == want:
        print("\n==> already the same md5, nothing to do")
        return 0

    if args.dry_run:
        print("\n==> dry run, nothing changed")
        return 0

    backup = f"{REMOTE}.bak.{want[:4]}"
    print(f"\n==> pushing to {TEMP}")
    with open(args.script, "rb") as fh:
        data = fh.read()
    # A heredoc over this power-saving WiFi needs minutes, not seconds: the
    # device echoes the whole payload back, so the transfer is twice the bytes.
    # Size the window from the payload instead of hard-coding it for the 44 KB
    # guard this tool was written for -- at 137 KB (v6.18) the old budget
    # expired first and the push aborted with "push returned no md5"
    # (2026-10-31, nothing was replaced; a retry with the sized window took 40 s).
    size = len(data)
    settle = max(8.0, size / 8000.0)
    timeout = max(180.0, size * 4.0)
    print(f"    payload {size} bytes -> settle {settle:.0f}s, timeout {timeout:.0f}s")
    pushed = verify.push_file(TEMP, data, settle=settle, timeout=timeout)
    # push_file returns the device's own md5 of what arrived, or None on failure.
    if not pushed:
        print("    push returned no md5 -- aborting", file=sys.stderr)
        return 1
    print(f"    device reports md5 {pushed}")
    if pushed != want:
        print(f"    MISMATCH: device {pushed} != local {want} -- aborting", file=sys.stderr)
        return 1
    print("    transfer verified")

    print("\n==> verifying + replacing on the device")
    script = REMOTE_SCRIPT % {"new": TEMP, "old": REMOTE, "backup": backup}
    out = run(script, settle=8.0, timeout=120)
    print(out)
    if not verify.has_marker(out, "REPLACED"):
        print("\n==> device did not confirm the replace -- aborting before restart", file=sys.stderr)
        return 1

    if args.no_restart:
        print("\n==> --no-restart: the new script is on disk but the old instance is still running")
        return 0

    print("\n==> restarting the guard (TERM -> rc=143 -> supervisor restarts it)")
    restart = f"""
OLD=$(cat {PIDFILE} 2>/dev/null)
echo "old pid=$OLD"
[ -n "$OLD" ] && kill "$OLD" 2>/dev/null
sleep 4
for p in /proc/[0-9]*; do
  c=$(tr '\\0' ' ' < "$p/cmdline" 2>/dev/null)
  case "$c" in */r7s_net_guard.sh*) echo "new pid=$(basename $p)";; esac
done
echo "pidfile=$(cat {PIDFILE} 2>/dev/null)"
echo "--- log ---"
tail -4 {LOG}
"""
    out = run(restart, settle=10.0, timeout=90)
    print(out)

    after = remote_state()
    print(f"\n==> after restart")
    print(f"       md5 {after.get('GUARD_MD5', '?')}  pid {after.get('GUARD_PID', '?')}")
    print(f"       status: {after.get('STATUS', '?')}")

    ok = after.get("GUARD_MD5") == want
    print(f"\n==> {'OK' if ok else 'MISMATCH'}: device md5 {'matches' if ok else 'DIFFERS FROM'} local")
    print(f"    rollback: cp {backup} {REMOTE}")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
