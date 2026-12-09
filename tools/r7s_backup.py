#!/usr/bin/env python3
"""Snapshot the boot slot *before* anything writes to it.

Why this exists (2026-12-09):

    `--takeover` replaces ``/opt/script/startqpe``, which is the **last line
    of /etc/init.d/rcS** and the only thing that starts ``telnetd``.  If that
    one file ends up unparsable the device comes up with no network and no
    UI -- and this box has no second command channel (USB is mass storage +
    MTP only), so the only way back in is a human with a USB cable.

    Before that risk is taken, the *factory* boot entry should be on disk
    somewhere other than the device.  It is a symlink into the read-only
    lower layer of the /opt overlay:

        /opt_orig/script/startqpe -> startqpe_guowen_v6

    Our install never touches those bytes (the overlay only shadows them),
    but knowing that -- and having a copy plus a restore recipe -- is what
    turns "I think I can undo it" into a fact you can check at 2 a.m.

What it does: **read-only on the device's boot chain**.  It only

  * reads /proc, md5sums four files, and copies the *factory* boot entry
    into ``/user/r7s_backup/`` (6.5 KB, user data, harmless), then pulls it
    back here;
  * writes a manifest with the measured state and the restore commands.

Safe to run at any time -- before installing, and again afterwards to see
exactly what changed.

    python3 tools/r7s_backup.py --host 192.168.1.23                  # stock
    python3 tools/r7s_backup.py --host 192.168.1.23 --backend http   # same,
        #   on a stock device before telnet exists (needs "WiFi 传输" open)
"""

import argparse
import datetime
import hashlib
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_shell as sh                                    # noqa: E402

STAGE_DIR = "/user/r7s_backup"
FACTORY = "/opt_orig/script/startqpe"
FACTORY_STAGED = STAGE_DIR + "/startqpe_factory"
CURRENT = "/opt/script/startqpe"
BAK = "/opt/script/startqpe.bak"
WRAPPER = "/user/r7s_startqpe.sh"

# One round trip.  Every line stays short on purpose: the device folds at 80
# columns and a fold tail is executed as a new command (T-48).
PROBE = (
    "D=" + STAGE_DIR + "\n"
    "mkdir -p $D\n"
    "echo S:model\n"
    "cat /proc/device-tree/model 2>&1; echo\n"
    "echo S:uptime\n"
    "cat /proc/uptime\n"
    "echo S:overlay\n"
    "grep ' /opt ' /proc/mounts\n"
    "echo S:factory_link\n"
    "readlink " + FACTORY + " 2>&1\n"
    "echo S:factory_md5\n"
    "md5sum " + FACTORY + " 2>&1\n"
    "echo S:factory_size\n"
    "wc -c < " + FACTORY + " 2>&1\n"
    "echo S:current_ls\n"
    "ls -l " + CURRENT + " 2>&1\n"
    "echo S:current_md5\n"
    "md5sum " + CURRENT + " 2>&1\n"
    "echo S:bak_md5\n"
    "md5sum " + BAK + " 2>&1\n"
    "echo S:wrapper_md5\n"
    "md5sum " + WRAPPER + " 2>&1\n"
    "echo S:parts\n"
    "grep mmcblk0 /proc/partitions 2>&1\n"
    "echo S:staged\n"
    "cat " + FACTORY + " > " + FACTORY_STAGED + " 2>/dev/null\n"
    "md5sum " + FACTORY_STAGED + " 2>&1\n"
    "wc -c < " + FACTORY_STAGED + " 2>&1\n"
    "echo S:end\n"
)


_ECHO = {line.strip() for line in PROBE.splitlines() if line.strip()}


def _clean(line):
    """Drop what the telnet session adds: the command echo and ANSI tails.

    A telnet run prints the whole payload once before executing it, so every
    command line comes back verbatim.  ``tr`` already ate the ESC byte, which
    leaves ``[1;32m`` behind (that is what ``ls -l`` colors paths with).
    """
    line = re.sub(r"\[\d+(?:;\d+)*m", "", line)
    if line.startswith("/ # "):
        line = line[4:]
    return line.rstrip()


def parse(out):
    """Split the probe output into the ``S:<name>`` sections."""
    sec = {}
    name = None
    for line in out.splitlines():
        if line.startswith("S:"):
            name = line[2:].strip()
            sec[name] = []
            continue
        if name is None:
            continue
        clean = _clean(line)
        if clean in _ECHO:
            continue
        sec[name].append(clean)
    return {k: "\n".join(v).strip() for k, v in sec.items()}


def first_md5(text):
    """The first 32-hex token, or '' (md5sum prints to stderr on failure)."""
    for tok in text.split():
        if len(tok) == 32 and all(c in "0123456789abcdef" for c in tok):
            return tok
    return ""


def probe(backend):
    return parse(backend.run(PROBE))


def pull_factory(backend, dest):
    """Best-effort copy of the factory boot entry to *dest*.

    ``backend.pull`` is FTP on a stock device (paths relative to /user) and
    gzip-over-telnet once telnet exists -- the file was staged into /user
    first so both channels can see it.
    """
    data = backend.pull(FACTORY_STAGED)
    with open(dest, "wb") as fh:
        fh.write(data)
    return hashlib.md5(data).hexdigest()


def verdict(sec):
    """(state, note) -- what the boot slot looks like right now."""
    fac = first_md5(sec.get("factory_md5", ""))
    cur = first_md5(sec.get("current_md5", ""))
    if not fac:
        return "unknown", ("could not read " + FACTORY + " -- this is not "
                           "the firmware this project was measured on")
    if not cur:
        return "missing", ("there is no " + CURRENT + " at all; the factory "
                           "entry cannot boot this file")
    if cur == fac:
        return "factory", "the boot slot is still the factory file"
    return "modified", ("the boot slot differs from the factory file "
                        "(someone installed here, or this device was "
                        "modified before the snapshot)")


def recipe(sec):
    """The commands to paste when the device will not boot."""
    fac = first_md5(sec.get("factory_md5", "")) or "<factory md5>"
    bak = first_md5(sec.get("bak_md5", ""))
    lines = [
        "RESTORE THE FACTORY BOOT ENTRY (needs a working shell on the device)",
        "",
        "  # /opt is an overlay: the factory file lives in the read-only",
        "  # lower layer, our file shadows it from the writable upper layer.",
        "  # Remove the UPPER copy -- /overlay is already rw, no remount.",
        "  rm /overlay/system/script/startqpe",
        "  sync; reboot",
        "",
        "  # then check:",
        "  ls -l /opt/script/startqpe        # a symlink again",
        "  md5sum /opt/script/startqpe       # " + fac,
        "",
        "  DO NOT use `rm /opt/script/startqpe`: deleting *through* the",
        "  overlay leaves a whiteout in the upper layer, which keeps hiding",
        "  the factory file.  The device would still be unbootable and it",
        "  now looks like the file 'does not exist' (T-59).",
    ]
    if bak:
        lines += [
            "",
            "GO BACK TO THE PREVIOUS BOOT FILE (keeps telnet, undoes the last",
            "install; " + BAK + " = " + bak + ")",
            "",
            "  mount -o remount,rw /opt",
            "  cp " + BAK + " " + CURRENT,
            "  chmod 755 " + CURRENT,
            "  md5sum " + CURRENT + "            # " + bak,
            "  mount -o remount,ro /opt",
        ]
    else:
        lines += [
            "",
            "THERE IS NO " + BAK + " ON THIS DEVICE",
            "  (first install, or the copy failed).  The factory entry above",
            "  is then the only way back.",
        ]
    return "\n".join(lines)


def manifest(sec, state, note, pulled):
    now = datetime.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S %z")
    rows = [
        ("model", sec.get("model", "")),
        ("uptime", sec.get("uptime", "")),
    ]
    body = [
        "r7s boot-slot snapshot",
        "=" * 60,
        "taken:   " + now,
        "state:   " + state + " -- " + note,
        "",
        "-- device --",
    ]
    for k, v in rows:
        body.append("%-12s %s" % (k + ":", v))
    body += [
        "",
        "-- /opt overlay --",
        sec.get("overlay", "(not found)"),
        "",
        "-- factory boot entry (read-only lower layer) --",
        "path:       " + FACTORY,
        "symlink ->  " + (sec.get("factory_link", "") or "(not a symlink)"),
        "md5:        " + (first_md5(sec.get("factory_md5", "")) or "UNREADABLE"),
        "size:       " + (sec.get("factory_size", "").splitlines() or [""])[0],
        "",
        "-- live boot slot --",
        sec.get("current_ls", "(not found)"),
        "md5:        " + (first_md5(sec.get("current_md5", "")) or "none"),
        "",
        "-- rollback slot --",
        "md5:        " + (first_md5(sec.get("bak_md5", "")) or "none")
        + "   (" + BAK + ")",
        "",
        "-- wrapper (the file the shim execs) --",
        "md5:        " + (first_md5(sec.get("wrapper_md5", "")) or "none")
        + "   (" + WRAPPER + ")",
        "",
        "-- partitions --",
        sec.get("parts", "(none)"),
        "",
        "-- copy pulled to this directory --",
        pulled or "(none -- the device could not be read over this channel)",
        "",
        recipe(sec),
        "",
    ]
    return "\n".join(body)


def snapshot(backend, out):
    """Probe, pull, write the manifest.  Returns (state, text)."""
    sec = probe(backend)
    if "end" not in sec:
        raise sh.BackendError("the probe did not finish -- the device "
                              "answered nothing usable")
    state, note = verdict(sec)
    dest = os.path.join(out, "startqpe_factory")
    pulled = ""
    try:
        got = pull_factory(backend, dest)
    except Exception as exc:                                  # noqa: BLE001
        got = ""
        pulled = "(the copy failed: %s)" % str(exc)[:120]
    want = first_md5(sec.get("factory_md5", ""))
    if got:
        if want and got != want:
            pulled = ("%s (%d B) -- MD5 MISMATCH: %s != %s, DO NOT TRUST IT"
                      % (os.path.basename(dest), os.path.getsize(dest),
                         got, want))
        else:
            pulled = "%s (%d B) md5 %s -- matches the device" % (
                os.path.basename(dest), os.path.getsize(dest), got)

    text = manifest(sec, state, note, pulled)
    with open(os.path.join(out, "manifest.txt"), "w") as fh:
        fh.write(text)
    return state, text


def main():
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--host", default=None)
    ap.add_argument("--backend", choices=("telnet", "http"), default="telnet",
                    help="telnet: the device already has 2323 (installed). "
                         "http: stock firmware with 'WiFi 传输' open")
    ap.add_argument("--http-port", type=int, default=80)
    ap.add_argument("--ftp-port", type=int, default=21)
    ap.add_argument("--out", default=None,
                    help="directory for the snapshot (default: ./r7s-backup-<date>)")
    a = ap.parse_args()

    host = a.host or os.environ.get("R7S_HOST")
    if not host:
        # Same lookup as the installer: by model, never by a MAC (the one in
        # the published repo is a placeholder and can never match).
        import r7s_find
        print("no --host given -> looking for the device on this LAN")
        try:
            host = r7s_find.locate(os.environ.get("R7S_MAC",
                                                  "<DEVICE_MAC>"),
                                   model=r7s_find.MODEL)
        except Exception as exc:
            raise SystemExit("the device was not found (%s).\n  Pass "
                             "--host <the IP shown in 'WiFi 传输'>." % exc)
    out = a.out or ("r7s-backup-" + datetime.date.today().isoformat())
    os.makedirs(out, exist_ok=True)

    backend = (sh.HttpBackend(host=host, port=a.http_port, ftp_port=a.ftp_port)
               if a.backend == "http" else sh.TelnetBackend(host=host))
    print("backend: " + backend.describe())

    try:
        state, text = snapshot(backend, out)
    except sh.BackendError as exc:
        raise SystemExit(str(exc))
    print(text)
    print("written: " + os.path.join(out, "manifest.txt"))

    if state == "unknown":
        print("\n!! the factory boot entry could not be read -- do not treat "
              "this snapshot as a rollback plan")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
