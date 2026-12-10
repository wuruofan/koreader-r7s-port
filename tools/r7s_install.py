#!/usr/bin/env python3
"""One-click installer for the R7s.

What it does
------------
    discover device -> push files -> device-side install (apply.sh)
                    -> boot takeover (/opt, two-stage) -> md5 audit -> report

Every step is idempotent: running it twice leaves the device in the same
state.  Nothing here reboots the device -- the takeover only writes
/opt/script/startqpe, and it says so.

Usage
-----
    python3 tools/r7s_install.py --dry-run     # plan only, touches nothing
    python3 tools/r7s_install.py                # install on a modified device
    python3 tools/r7s_install.py --stock        # stock device (RCE first)
    python3 tools/r7s_install.py --check        # only run the self-check
    python3 tools/r7s_install.py --takeover     # /opt takeover (needs a human)

Safety
------
* `--takeover` writes /opt/script/startqpe, which only takes effect after a
  reboot.  A reboot needs a human next to the device (AGENTS.md 0.1), so this
  script never reboots and never fakes one.
* The boot files are written **byte-wise** (never deleted): deleting a file
  in the /opt overlay creates a whiteout and erases the vendor copy.
* Every file the installer overwrites is backed up first, locally, and on the
  device by the installers' own .r7sorig / .bak mechanism.
"""

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_shell as sh  # noqa: E402
import r7s_verify as v  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PORT_DIR = os.path.join(ROOT, "build", "r7s", "koreader-port")
BUILD_DIR = os.path.join(ROOT, "build", "r7s")
MANIFEST = os.path.join(BUILD_DIR, "manifest.tsv")

KO_DIR = "/user/koreader"
STAGE_DIR = "/tmp/ko-port"
# Where KOReader looks for fonts (frontend/fontlist.lua scans "./fonts").
FONT_DIR = "/user/koreader/fonts/"
HTTP_PORT = 8000
# Above this size the file goes over HTTP instead of the telnet heredoc.
# ⚠️ **the threshold is small on purpose**: the telnet heredoc makes the
# device **echo the whole payload back**, and on this power-saving link even
# a 44 KB file needs far more than the default 30 s to drain (the guard
# deploy hit exactly that).  8 KB keeps the heredoc path for the small
# stuff and puts everything real on wget.
BIG_FILE = 8 * 1024

# The manifest carries rows whose "source" is not a file in the repo
# (markers, the vendor package, the wired reader.lua).  They need an explicit
# expectation, and the reason is written next to it.
SPECIAL_EXPECT = {
    # The chooser wiring is applied to the vendor reader.lua; the result must
    # be byte-identical to the copy the device runs today (verified offline
    # against artifacts/logs/r7s-reader-lua-device-20261104.lua).
    "/user/koreader/reader.lua": "adc3e7c6eacf6f624599d2c8457c1fc1",
}


# --------------------------------------------------------------------------- #
# manifest
# --------------------------------------------------------------------------- #
def read_manifest(path=MANIFEST):
    """Return the manifest rows as dicts (comments and blanks dropped)."""
    rows = []
    if not os.path.exists(path):
        return rows
    with open(path, encoding="utf-8") as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 6:
                continue
            if parts[2] == "类别":
                continue                  # the TSV header row
            # ⚠️ **列数不是恒定的**：补丁行多一个「userpatch」子列
            #    （... deploy 作用 userpatch apply ok = 7 列；普通行 6 列）
            # ⇒ 状态取**最后一列**，安装方式取**倒数第二列**，其余按位置。
            # 状态列可能带解释（"skip（2026-11-12 拍板 D1=A ⇒ …）"）⇒
            # 取第一个词，遇到中文括号也断开。
            import re as _re
            state = _re.split(r"[\s（(]", parts[-1])[0] if parts[-1].strip() else ""
            rows.append({
                "src": parts[0],
                "dst": parts[1],
                "kind": parts[2],
                "what": parts[3],
                "how": parts[-2],
                "state": state,
                "state_note": parts[-1][len(state):].strip(),
            })
    return rows


def md5_file(path):
    h = hashlib.md5()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def repo_path(src):
    """Map a manifest source cell to a file in the repo, or None."""
    if not src or src.startswith("（"):
        return None
    if "*" in src:
        return None
    p = os.path.join(ROOT, src)
    return p if os.path.isfile(p) else None


def row_class(row):
    """How the installer gets this row's payload onto the device.

    file   -- a file in the repo, push it
    fonts  -- the font directory, it travels with the staging step
    stage  -- installed by apply.sh from the staging directory
    marker -- a content flag, not a file
    tree   -- the KOReader runtime tree (build/r7s/dist/koreader), pushed
             as one tarball by push_koreader_tree()
    manual -- needs something we do not carry (the operator handles it)
    """
    src = row["src"]
    if row["kind"] == "marker" or row["how"] == "runtime":
        return "marker"
    if "*.ttf" in src:
        return "fonts"
    if src.startswith("（"):
        return "manual"
    if repo_path(src) is not None:
        return "file"
    # The official package: it is not in the repo (AGENTS.md 1) but the
    # installer builds and pushes it, so it is **not** "manual" any more.
    if src.endswith(".zip") and row["dst"].rstrip("/").endswith("koreader"):
        return "tree"
    return "manual"


# --------------------------------------------------------------------------- #
# push
# --------------------------------------------------------------------------- #
class Pusher:
    """Push files to the device, choosing the channel by size.

    Small files go through the telnet heredoc (no extra moving parts: the
    device does not have to reach this Mac).  Big ones -- the 31 MB of CJK
    fonts -- go over HTTP, because a telnet heredoc of that size takes
    minutes and the device's own wget does it in seconds.
    """

    def __init__(self, backend, dry_run=False):
        self.backend = backend
        self.dry_run = dry_run
        self.http_dir = None
        self.http_port = None
        self.mac_ip = None
        self.http_proc = None

    # -- HTTP side ---------------------------------------------------------
    @staticmethod
    def _free_port(preferred=HTTP_PORT):
        """A port nobody is listening on.

        ⚠️ 8000 is often taken by a leftover download server from an earlier
        session (2026-11-13) -- and binding over it would make the device
        fetch from the **wrong** server.
        """
        import socket
        for port in range(preferred, preferred + 20):
            s = socket.socket()
            try:
                s.bind(("0.0.0.0", port))
                return port
            except OSError:
                continue
            finally:
                s.close()
        raise sh.BackendError("no free port for the HTTP push")

    def _start_http(self):
        if self.http_dir:
            return
        self.http_dir = tempfile.mkdtemp(prefix="r7s-install-http.")
        self.http_port = self._free_port()
        # the device must be able to reach this Mac
        self.mac_ip = v.http_host(self.http_port).split(":")[0]
        # ⚠ **keep the handle**: an orphaned http.server keeps its port and
        #   its temp directory alive, and the next install would then pick
        #   another port -- one leaked server per install (2026-11-13).
        #
        # ⚠ **Not `python3 -m http.server`**: its listen backlog is 5 and a
        #   burst of parallel downloads overflows it -- the device's wget
        #   prints "no response from server" and the file is lost (real
        #   device, 2026-12-07: 10 of 24 files).  tools/r7s_httpd.py has a
        #   backlog of 64 and logs every request.
        self.http_proc = subprocess.Popen(
            [sys.executable, os.path.join(ROOT, "tools", "r7s_httpd.py"),
             str(self.http_port), self.http_dir],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.8)

    def _stop_http(self):
        if self.http_proc is not None:
            try:
                self.http_proc.terminate()
                self.http_proc.wait(timeout=5)
            except Exception:
                pass
            self.http_proc = None
        if self.http_dir:
            shutil.rmtree(self.http_dir, ignore_errors=True)
            self.http_dir = None

    # -- executables: syntax-checked, atomic, backed up -------------------
    def push_script(self, local, remote, expect_md5=None, restart=False,
                    settle=4.0):
        """Replace a shell script on the device the way the guard needs it.

        ⚠️ **Never overwrite the guard with a blind write.**  It is the life
        channel (AGENTS.md 0.1): if the new file is broken, the device stops
        healing its own link and the next failure is unrecoverable.

        The order is the one `tools/r7s_deploy_guard.py` proved:
          push to <remote>.new -> `sh -n` on the device (busybox ash!)
          -> back up the current file -> atomic mv -> `sh -n` again
          -> restore the backup if that fails -> verify the md5
        """
        if self.dry_run:
            return expect_md5 or md5_file(local)
        size = os.path.getsize(local)
        new_path = remote + ".new"
        if size <= BIG_FILE:
            with open(local, "rb") as fh:
                data = fh.read()
            self.backend.push(data, new_path, settle=settle)
        else:
            # ⚠️ **A big file does not survive the telnet heredoc.**  The 134 KB
            #   guard never reached the end of the payload before the
            #   connection closed -- not even the `.new` file existed
            #   afterwards (2026-11-13): the device echoes the whole payload
            #   back, and that echo plus the write to the (slow, flaky) SD
            #   card does not fit in the settle window.  Anything over
            #   BIG_FILE travels over HTTP, detached from the session.
            self._push_http_batch([(local, new_path, expect_md5)])
        backup = f"{remote}.bak-{md5_file(local)[:4]}"
        # One round trip: syntax-check the new file, back up the old one,
        # swap them atomically, check again, and report the md5.
        # `&&` keeps the order: a failed syntax check replaces nothing.
        out = self.backend.run(
            f"sh -n '{new_path}' 2>&1 && "
            f"([ -f '{remote}' ] && cp '{remote}' '{backup}' || true) && "
            f"mv '{new_path}' '{remote}' && chmod 755 '{remote}' && "
            f"sh -n '{remote}' 2>&1 && md5sum '{remote}'\n")
        import re
        m = re.search(r"([0-9a-f]{32})\s+\S", out)
        if not m:
            # Something failed -- put the old file back (or remove the new
            # one if there was no old one: a broken script is worse than a
            # missing one).
            self.backend.run(
                f"if [ -f '{backup}' ]; then cp '{backup}' '{remote}'; "
                f"else rm -f '{remote}'; fi\n")
            raise sh.BackendError(
                f"{remote}: replace or syntax check failed -- restored the "
                f"backup:\n" + out[-400:])
        got = m.group(1)
        if expect_md5 and got != expect_md5:
            raise sh.BackendError(
                f"{remote}: md5 {got} != expected {expect_md5}")
        if restart:
            # ⚠️ **Kill the guard child, NEVER the supervisor.**
            #
            # The supervisor's own command line contains the guard's path
            # (`/bin/sh -c ... /user/r7s_net_guard.sh ...`), so a naive
            # `ps | grep 'r7s_net_guard.sh' | head -1` picks the *supervisor*
            # -- it has the lower pid.  Killing that leaves the device with a
            # guard that nothing will ever restart: the life channel stops
            # healing itself (2026-11-13, real device, guard lost its
            # supervisor exactly this way).
            #
            # So: find the child by its exact `/bin/sh /user/...` prefix,
            # and refuse to touch anything if no supervisor is alive -- a
            # guard without a supervisor is still better than no guard.
            out = self.backend.run(
                "SUP=0\n"
                "for p in /proc/[0-9]*; do\n"
                "  c=$(tr '\\0' ' ' < $p/cmdline 2>/dev/null)\n"
                "  case \"$c\" in\n"
                "    *'-c '*r7s_net_guard.sh*) SUP=1 ;;\n"
                "  esac\n"
                "done\n"
                "if [ \"$SUP\" = 0 ]; then echo R7S_NOSUP; exit 0; fi\n"
                "for p in /proc/[0-9]*; do\n"
                "  c=$(tr '\\0' ' ' < $p/cmdline 2>/dev/null)\n"
                "  case \"$c\" in\n"
                "    '/bin/sh /user/r7s_net_guard.sh'*) "
                "kill ${p#/proc/} 2>/dev/null ;;\n"
                "  esac\n"
                "done\n"
                "sleep 6\n"
                "ps | grep -c '[r]7s_net_guard.sh'\n")
            if v.has_marker(out, "R7S_NOSUP"):
                raise sh.BackendError(
                    f"{remote}: the guard was replaced, but no supervisor is "
                    f"alive to restart it -- refusing to touch the running "
                    f"guard.  A reboot restores the supervisor.")
            say_restart = out.strip().splitlines()[-1] if out.strip() else "?"
            print(f"      guard restarted by its supervisor ({say_restart} procs)")
        return got

    # -- the one entry point ----------------------------------------------
    def push(self, local, remote, expect_md5=None, settle=4.0):
        size = os.path.getsize(local)
        if self.dry_run:
            return expect_md5 or md5_file(local)
        if size <= BIG_FILE:
            with open(local, "rb") as fh:
                data = fh.read()
            # settle=4 is the value r7s_verify.push_file has been using for
            # every push in this project (the device echoes the heredoc and
            # answers with the md5).
            digest = self.backend.push(data, remote, settle=settle)
        else:
            # ⚠ The big file goes over the **detached** HTTP path, not over a
            #   foreground wget: a foreground wget dies with the telnet
            #   session, and that is how the first real install lost a 19 MB
            #   font at the half-way point (2026-11-13).
            digest = self._push_http_batch([(local, remote, expect_md5)])[remote]
        if expect_md5 and digest and digest != expect_md5:
            raise sh.BackendError(
                f"{remote}: device md5 {digest} != expected {expect_md5}")
        return digest

    # -- batch push --------------------------------------------------------
    #
    # ⚠ **How many downloads may run at once.**  The device fetches a burst
    #   of files and the Mac's HTTP server has to accept them all.  With 12
    #   in parallel, **10 of 24** files were lost on the real device
    #   (2026-12-07): the server's listen backlog overflowed, the kernel
    #   completed the connections but the application never accepted them,
    #   and the device's wget printed "no response from server".  The
    #   installer then reported "the device did not finish the downloads"
    #   while most of the batch was already on the device.
    #   Four is comfortably inside the backlog and the wave still moves.
    HTTP_CONCURRENCY = 4
    # How many times a download that did not land may be re-issued.
    HTTP_ROUNDS = 8

    def push_batch(self, items):
        """Push a batch of files in a couple of round trips instead of one each.

        `items` is ``[(local_path, remote_path, expected_md5_or_None), ...]``.
        Small files travel over **one** telnet session (one heredoc each, all
        in the same session); big ones travel over HTTP in detached batches.

        Returns ``{remote: md5}``.
        """
        if self.dry_run:
            return {remote: (expect or md5_file(local))
                    for local, remote, expect in items}
        if not items:
            return {}
        small = [it for it in items if os.path.getsize(it[0]) <= BIG_FILE]
        big = [it for it in items if os.path.getsize(it[0]) > BIG_FILE]
        got = {}
        if small:
            payload = []
            for local, remote, _expect in small:
                with open(local, "rb") as fh:
                    payload.append((fh.read(), remote))
            # ⚠️ **Not every backend has a batch primitive.**  The HTTP
            #    backend (the documented ``--stock`` path) did not have one
            #    until 2026-12-07 ⇒ the install died with an
            #    AttributeError on a stock device, where the public CI
            #    cannot see it (no device, no vendor web server).
            #    Fall back to one file at a time instead of assuming.
            batch = getattr(self.backend, "push_many", None)
            if batch is not None:
                result = batch(payload)
            else:
                result = {}
                for data, remote in payload:
                    result[remote] = self.backend.push(data, remote)
            for local, remote, expect in small:
                if expect and result.get(remote) != expect:
                    raise sh.BackendError(
                        f"{remote}: device md5 {result.get(remote)} != expected {expect}")
                got[remote] = result.get(remote)
        if big:
            got.update(self._push_http_batch(big))
        return got

    def _push_http_batch(self, items):
        """Push several big files over HTTP, detached from the telnet session.

        ⚠ **The download must not die with the connection.**  The first real
        install (2026-11-13) lost a 19 MB font at exactly the half-way point:
        ``nc -w 30`` closed the socket, the foreground wget went with it, and
        the file stayed at 9.5 MB.  So the download runs under ``setsid``
        (the device has busybox setsid and nohup) and the installer polls
        for the result instead of holding the connection open.
        """
        self._start_http()
        entries = []
        for i, (local, remote, expect) in enumerate(items):
            name = os.path.basename(local)
            # A unique URL name: two files with the same basename must not
            # race for the same file on the device.
            uniq = f"{i:03d}_{name}"
            shutil.copy2(local, os.path.join(self.http_dir, uniq))
            url = f"http://{self.mac_ip}:{self.http_port}/{uniq}"
            entries.append((remote, url, expect, os.path.getsize(local)))

        # Start the downloads in waves, so the device is never asked to run
        # a dozen wgets at once.
        for start in range(0, len(entries), self.HTTP_CONCURRENCY):
            chunk = entries[start:start + self.HTTP_CONCURRENCY]
            self._start_wave(chunk)
        return self._await_downloads(
            [(r, e, s) for r, _u, e, s in entries],
            reissue=lambda missing: self._reissue(missing, entries))

    def _start_wave(self, chunk):
        """Start the downloads of one wave; returns nothing, raises on error."""
        lines = []
        for remote, url, _expect, _size in chunk:
            lines.append(
                f"mkdir -p \"$(dirname '{remote}')\" 2>/dev/null\n"
                f"rm -f '{remote}.part'\n"
                f"setsid sh -c \"wget -O '{remote}.part' '{url}' "
                f"&& mv '{remote}.part' '{remote}'\" >/dev/null 2>&1 &\n")
        out = self.backend.run("".join(lines) + "echo R7S_BATCH_OK\n")
        if not v.has_marker(out, "R7S_BATCH_OK"):
            raise sh.BackendError("the device did not acknowledge the download batch")

    def _reissue(self, missing, entries):
        """Download the files that did not land, again.

        A lost download is **not** a fatal error: the server dropped the
        connection (see HTTP_CONCURRENCY), so asking again usually works.
        """
        by_remote = {r: (u, e, s) for r, u, e, s in entries}
        chunk = [(r,) + by_remote[r] for r in missing if r in by_remote]
        if not chunk:
            return
        print(f"      {len(chunk)} file(s) did not land -> downloading them "
              "again", flush=True)
        self._start_wave(chunk)

    def _await_downloads(self, entries, reissue=None):
        """Poll until the detached downloads have landed; return their md5s.

        `entries` is ``[(remote, expect_md5, size), ...]``.

        ⚠️ **The poll has to be cheap** (2026-12-07).  Each poll is a telnet
        round trip, and the backend's default settle window is **8 s** -- so
        a poll with a 3 s sleep costs **11 s** of wall clock.  With a
        76 s budget that is only ~7 polls, and the file can easily land on
        the 6th: the download then *succeeds* and the installer still
        reports a timeout.  That is exactly what happened with the WeRead
        plugin (910 KB, landed at 07:31, install gave up at 07:31+76 s).

        ⇒ Poll with a **short settle** (``md5sum`` returns immediately --
        there is nothing to echo) and give the budget enough rounds.

        ⚠️ **A download that did not land is re-issued**, not waited for
        (2026-12-07): the Mac's HTTP server drops connections when the
        device asks for too many files at once, and the dropped ones never
        arrive no matter how long we poll.  ``reissue(missing)`` starts
        them again.
        """
        want = {remote: expect for remote, expect, _size in entries}
        total = sum(size for _r, _e, size in entries)
        # 100 KB/s is deliberately pessimistic: the measured rate on this link
        # was ~318 KB/s *while the telnet echo was competing for it*.
        budget = total / 100_000.0 + 60.0
        deadline = time.time() + budget
        settle = 1.5
        got = {}
        rounds = 0
        while True:
            got = device_md5_batch(self.backend, list(want), settle=settle)
            missing = [r for r in want if not got.get(r)]
            if not missing:
                break
            if time.time() > deadline or rounds >= self.HTTP_ROUNDS:
                # Before giving up, look once more with a long settle: the
                # last poll may have raced the last byte.
                got = device_md5_batch(self.backend, list(want))
                missing = [r for r in want if not got.get(r)]
                if not missing:
                    break
                raise sh.BackendError(
                    "the device did not finish the downloads within "
                    f"{int(budget)} s; still missing: " + ", ".join(missing))
            if reissue is not None:
                reissue(missing)
                rounds += 1
            time.sleep(2.0)
        for remote, expect in want.items():
            if expect and got[remote] != expect:
                raise sh.BackendError(
                    f"{remote}: device md5 {got[remote]} != expected {expect}")
        return got

    def _push_http(self, local, remote):
        """Single file over the detached HTTP path (kept for one-offs).

        ⚠ This used to be a **foreground** wget inside the telnet session,
        #   which is exactly how the first real install lost a 19 MB font at
        #   the half-way point (2026-11-13): `nc -w 30` closed the socket and
        #   the foreground wget went with it.  The download now runs under
        #   `setsid` and the installer polls for the result.
        """
        return self._push_http_batch([(local, remote, None)])[remote]


# --------------------------------------------------------------------------- #
# install steps
# --------------------------------------------------------------------------- #
def stage_port_files(stage_dir, fonts=None):
    """Copy the port files (and the fonts) into the local staging dir.

    `fonts` is the list of font file names to carry; None means all of them.
    A font the device already has byte for byte is left out on purpose: the
    stage is a **transfer buffer**, not a second copy of the repository, and
    the four CJK fonts are 31.4 MB that would otherwise travel every time.
    """
    os.makedirs(stage_dir, exist_ok=True)
    staged = []
    for name in sorted(os.listdir(PORT_DIR)):
        p = os.path.join(PORT_DIR, name)
        if os.path.isfile(p) and name.endswith((".lua", ".sh")):
            shutil.copy2(p, os.path.join(stage_dir, name))
            staged.append(name)
    font_dir = os.path.join(PORT_DIR, "fonts")
    if os.path.isdir(font_dir):
        wanted = None if fonts is None else set(fonts)
        picked = []
        for f in sorted(os.listdir(font_dir)):
            if not f.endswith(".ttf"):
                continue
            if wanted is not None and f not in wanted:
                continue
            picked.append(f)
        if picked:
            dst = os.path.join(stage_dir, "fonts")
            if os.path.exists(dst):
                shutil.rmtree(dst)
            os.makedirs(dst)
            for f in picked:
                shutil.copy2(os.path.join(font_dir, f), os.path.join(dst, f))
            staged.append("fonts/")
    return staged


def device_mk5(backend, path):
    out = backend.run(f"md5sum '{path}' 2>/dev/null\n")
    import re
    m = re.search(r"([0-9a-f]{32})", out)
    return m.group(1) if m else None


# ⚠️ **设备端有一行长度上限**（2026-11-13 真机实测）：telnet 过去的命令行超过
#    ~1000 字符会被**静默截断**（busybox ash 的行缓冲）⇒ 命令只剩前半截，
#    后面的参数根本没执行，而且**不报错**。
#    ⇒ 批量命令必须按长度分块。
CMD_BUDGET = 600


def device_md5_batch(backend, paths, settle=None):
    """md5 of many files, chunked so no command line gets truncated.

    One telnet round trip costs a settle window (~8 s); doing it per file
    turned a 30-item audit into a four-minute wait.  `md5sum` takes many
    arguments, so one command covers many files -- but the command line has
    to stay under the device's line-buffer limit (CMD_BUDGET).

    ``settle`` shortens the wait when the caller polls in a loop: `md5sum`
    answers immediately, so the long default window is just dead time
    (see ``Pusher._await_downloads``).
    """
    import re
    paths = [p for p in paths if p]
    result = {}
    chunk = []
    for p in paths:
        candidate = chunk + [p]
        if chunk and len("md5sum " + " ".join(f"'{q}'" for q in candidate)) > CMD_BUDGET:
            result.update(_md5_one(backend, chunk, settle))
            chunk = [p]
        else:
            chunk = candidate
    if chunk:
        result.update(_md5_one(backend, chunk, settle))
    return result


def fonts_to_stage(backend, font_dir=None):
    """Which of the repository fonts the device still needs.

    A font the device already has **byte for byte** does not have to travel
    again: the four CJK fonts are 31.4 MB, and pushing them blind is what
    blew the transfer timeout on the first real install (2026-11-13).

    Returns ``(need_fonts, skipped)`` -- a list of file names and a count.
    """
    font_dir = font_dir or os.path.join(PORT_DIR, "fonts")
    repo_fonts = sorted(f for f in os.listdir(font_dir) if f.endswith(".ttf"))
    if not repo_fonts:
        return [], 0
    paths = [f"{FONT_DIR}{f}" for f in repo_fonts]
    on_dev = device_md5_batch(backend, paths)
    need = []
    skipped = 0
    for f in repo_fonts:
        want = md5_file(os.path.join(font_dir, f))
        if on_dev.get(f"{FONT_DIR}{f}") == want:
            skipped += 1
        else:
            need.append(f)
    return need, skipped


def _md5_one(backend, paths, settle=None):
    import re
    cmd = "md5sum " + " ".join(f"'{p}'" for p in paths) + " 2>/dev/null\n"
    out = backend.run(cmd, settle=settle)
    got = {}
    for digest, path in re.findall(r"([0-9a-f]{32})\s+(\S+)", out):
        got[path.strip("'")] = digest
    return got


def fetch_weread(stage_dir, say=print):
    """Download the WeRead plugin on the Mac and stage it for the device.

    The plugin is a **third-party release artifact** (like the official
    KOReader package): it is not in git, it changes on its own schedule,
    and the repo only pins its version and digest in
    ``build/r7s/baselines.tsv``.  ``weread-fetch.sh`` reads that pin,
    downloads the asset and verifies its SHA-256.

    Why the installer calls it: the device-side installer
    (``weread-install.sh``) can only unpack a zip that is already there,
    and apply.sh only calls it when the zip is staged.  Without this step
    the plugin is simply never installed.

    A failure here is **not fatal**: the port works fine without WeRead
    (it is reachable from the KOReader menu), so the install continues
    and says what was lost.
    """
    script = os.path.join(PORT_DIR, "weread-fetch.sh")
    if not os.path.exists(script):
        say("      !! weread-fetch.sh is missing -- the plugin is not installed")
        return False
    say("      fetching the WeRead plugin (version + digest come from "
        "build/r7s/baselines.tsv)")
    try:
        proc = subprocess.run(["sh", script, stage_dir], cwd=ROOT,
                              timeout=600, capture_output=True, text=True)
    except (OSError, subprocess.TimeoutExpired) as exc:
        say(f"      !! the plugin download failed: {exc}")
        return False
    if proc.returncode != 0:
        say("      !! the plugin download failed -- continuing without it "
            "(the port works without WeRead):\n"
            + (proc.stdout or "")[-500:] + (proc.stderr or "")[-500:])
        return False
    zips = [n for n in os.listdir(stage_dir)
            if n.startswith("weread.koplugin-v") and n.endswith(".zip")]
    if not zips:
        say("      !! the plugin zip is not in the stage dir -- continuing "
            "without it")
        return False
    say(f"      staged: {zips[0]}")
    return True


def ensure_dist(say=print):
    """Make sure the KOReader runtime tree exists; build it if it does not.

    ⚠️ **This is what made "one click" possible** (2026-12-06).

    The official KOReader package is **not in git** (AGENTS.md 1: the repo
    carries the *port layer*, not the upstream binaries), so it has to be
    downloaded and assembled.  ``build/r7s/make-dist.sh`` does that: it
    fetches the pinned release, verifies its SHA-256 against
    ``build/r7s/baselines.tsv``, unpacks it, trims the device-specific
    files and copies the launcher in.

    Until now the installer never called it, so a *new* user following the
    README had to run ``make-dist.sh`` by hand before the installer would
    find anything to install -- and if they did not, the port files landed
    on a device with **no KOReader at all**.

    Returns the path to the tree (``build/r7s/dist/koreader``) or None if
    it could not be produced.
    """
    dist = os.path.join(BUILD_DIR, "dist", "koreader")
    if os.path.isfile(os.path.join(dist, "luajit")):
        say(f"      KOReader tree already built: {dist}")
        return dist
    script = os.path.join(BUILD_DIR, "make-dist.sh")
    if not os.path.exists(script):
        say(f"      !! {script} is missing -- cannot build the KOReader tree")
        return None
    say("      KOReader tree missing -> running build/r7s/make-dist.sh "
        "(downloads the pinned release, ~41 MB, verifies sha256)")
    try:
        proc = subprocess.run(["sh", script], cwd=ROOT, timeout=1800,
                              capture_output=True, text=True)
    except subprocess.TimeoutExpired:
        say("      !! make-dist.sh timed out (30 min)")
        return None
    if proc.returncode != 0:
        say(f"      !! make-dist.sh failed (rc={proc.returncode}):\n"
            f"{proc.stdout[-800:]}{proc.stderr[-800:]}")
        return None
    if not os.path.isfile(os.path.join(dist, "luajit")):
        say("      !! make-dist.sh finished but the tree is not there")
        return None
    say(f"      KOReader tree built: {dist}")
    return dist


def push_koreader_tree(backend, pusher, dist, say=print):
    """Put the KOReader runtime on the device.

    The tree is ~81 MB in ~1000 files.  Pushing that file by file over
    telnet is hopeless (each one is a round trip), so it travels as **one
    tarball** over the detached HTTP path -- the same channel the fonts
    already use -- and the device unpacks it with its own busybox ``tar``.

    Why tar and not zip: the device was checked on 2026-10-28 and has
    ``tar``/``gzip``/``unzip``/``wget``/``sha256sum``; but zip does not
    carry the executable bit in a way busybox restores reliably, and
    KOReader's ``luajit``/``fbink``/``.so`` files **must** stay
    executable.  ``tar`` preserves the mode bits exactly.

    ⚠️ **Two rules that keep a re-install harmless** (2026-12-06):

    1. **Never wipe the tree.**  The first version of this function
       unpacked into a staging directory and then replaced
       ``/user/koreader`` wholesale.  That would have deleted the
       **user-generated** files inside it -- the downloaded dictionaries
       (``data/dict``), the OCR models (``data/tessdata``), the user's own
       userpatches (``data/patches``) and ``cr3.ini``.  The books live
       outside (``/user/书城下载`` etc.), so they were safe, but the
       dictionaries were not.  Now the archive is unpacked **over** the
       existing tree: the official files are replaced, everything else
       stays.
    2. **Skip when the device already runs that version.**  ``git-rev``
       records the upstream version; if the device already has it, there
       is nothing to do (the port layer is a separate step -- apply.sh).
       That is what makes re-running the installer cheap and safe.
    """
    tgz = os.path.join(BUILD_DIR, "dist", "koreader.tgz")

    # -- 0. is the device already on this version? ------------------------
    want_rev = ""
    rev_path = os.path.join(dist, "git-rev")
    if os.path.isfile(rev_path):
        with open(rev_path, encoding="utf-8") as fh:
            want_rev = fh.read().strip()
    if want_rev:
        out = backend.run("cat /user/koreader/git-rev 2>/dev/null\n")
        have_rev = ""
        for line in out.splitlines():
            line = line.strip()
            if line.startswith("v") and " " not in line:
                have_rev = line
        if have_rev == want_rev:
            say(f"      KOReader {want_rev} is already on the device "
                "-> nothing to push (the port layer is apply.sh's job)")
            return

    say(f"      packing {dist} -> {tgz}")
    try:
        # -C dist  ⇒ the archive contains "koreader/..." (one top level dir)
        proc = subprocess.run(
            ["tar", "czf", tgz, "-C", os.path.dirname(dist), "koreader"],
            capture_output=True, text=True, timeout=900)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise sh.BackendError(f"cannot pack the KOReader tree: {exc}")
    if proc.returncode != 0:
        raise sh.BackendError("tar failed:\n" + (proc.stderr or "")[-600:])
    size = os.path.getsize(tgz)
    say(f"      packed: {size/1048576:.1f} MB")

    # The device must not run out of room: the archive plus the unpacked
    # tree are both on the SD card at the same time.
    out = backend.run(
        f"df -k /user 2>/dev/null | tail -1 | awk '{{print $4}}'\n")
    free_kb = 0
    for line in out.splitlines():
        parts = line.split()
        if parts and parts[0].isdigit():
            free_kb = int(parts[0])
    need_kb = size // 1024 + 200 * 1024        # archive + unpacked tree
    if free_kb and free_kb < need_kb:
        raise sh.BackendError(
            f"not enough room on the device: /user has {free_kb//1024} MB "
            f"free, the install needs about {need_kb//1024} MB")

    pusher.push(tgz, "/tmp/koreader.tgz", settle=6.0)
    say(f"      pushed the tree ({size/1048576:.1f} MB)")

    # Unpack **over** the existing tree.
    #
    # ⚠️ Not into a staging dir that then replaces the tree: the tree holds
    #    **user-generated** files (downloaded dictionaries in data/dict, the
    #    OCR models in data/tessdata, the user's own userpatches in
    #    data/patches, cr3.ini) -- replacing the tree wholesale would
    #    delete them (measured on the real device 2026-12-07:
    #    /user/koreader/data is 8.6 MB, mostly dictionaries).
    #
    #    `tar xzf` over an existing directory replaces the files that are
    #    in the archive and **leaves everything else alone** -- exactly the
    #    semantics we want.  The books live outside the tree anyway
    #    (/user/书城下载, /user/BaiduNetDisk).
    #
    # The port layer is applied afterwards by apply.sh, which is what
    # actually installs our own files into the tree.
    script = (
        f"mkdir -p /user/koreader && "
        f"tar xzf /tmp/koreader.tgz -C /user && "
        f"test -x /user/koreader/luajit && "
        f"chmod 755 /user/koreader/luajit /user/koreader/fbink "
        f"/user/koreader/fbdepth 2>/dev/null; "
        f"rm -f /tmp/koreader.tgz; "
        f"md5sum /user/koreader/luajit\n"
    )
    out = backend.run(script)
    import re
    m = re.search(r"([0-9a-f]{32})\s+\S", out)
    if not m:
        raise sh.BackendError(
            "the KOReader tree did not unpack (no luajit on the device):\n"
            + out[-800:])
    say("      unpacked into /user/koreader (over the old tree -- "
        "your dictionaries and userpatches are kept)")


BACKUP_KEEP = 2


def prune_old_backups(backend, targets, say=print):
    """Keep only the newest BACKUP_KEEP backups per file.

    ⚠️ **A re-install must not grow the device without bound.**  Every run
    stamps a fresh ``*.bak-pre<time>`` next to each file it touches.  On the
    maintainer's device that had already piled up ~40 files per run -- three
    runs left 120+ stale copies of the same scripts on an SD card.

    The newest two are kept: one is "before this run", the other is "before
    the previous run", which is enough to roll back a single bad install.
    Older ones are deleted.  ``ls -1t`` sorts by mtime, newest first; the
    delete loop below removes everything from the third line on.

    ⚠️ **All three backup spellings are pruned, not just one.**  They come
    from different places and each of them used to pile up:

      ``<file>.bak-pre<stamp>``  the installer's own rollback point
      ``<file>.bak-<md5[:4]>``   ``push_script``'s "previous bytes"
      ``<file>.bak.<something>``  the older hand-made variants (``.bak.v617``)

    ⚠️ **The exact name ``<file>.bak`` is NOT pruned** -- for
    ``r7s_net_guard.sh`` that is the restore point the rollback watchdog
    (``r7s_net_rollback.sh``) rewrites the guard from.  None of the three
    globs above match it, which is exactly why it stays.
    """
    if not targets:
        return
    # ⚠️ **One path per line, fed by a heredoc.**  The device's terminal
    #    wraps at 80 columns, and a wrapped command line becomes **two
    #    commands** -- the tail of the first line runs as if it were a new
    #    one.  A long `ls ... | sed ... | while ...` line is exactly that
    #    shape.
    #
    # ⚠️ `sed -n '3,$p'` **prints** lines 3..end -- and the loop below
    #    deletes exactly what it reads.  `sed '3,$d'` would print the
    #    first two lines and delete **the two newest** backups instead of
    #    the old ones (2026-12-07, real device: every fresh backup was
    #    gone minutes later).
    script = (
        "while read f; do\n"
        "  ls -1t \"$f\".bak-pre* \"$f\".bak-* \"$f\".bak.* 2>/dev/null "
        "| sed -n '" + str(BACKUP_KEEP + 1) + ",$p' "
        "| while read old; do rm -f \"$old\"; done\n"
        "done <<'R7SEOF'\n"
        + "\n".join(targets) + "\nR7SEOF\n")
    backend.run(script)
    say(f"      pruned: kept the newest {BACKUP_KEEP} backups per file")


BACKDOOR_PASS_FILE = "/user/r7s_backdoor.pass"


def write_backdoor_pass(backend, password, say=print,
                        path=BACKDOOR_PASS_FILE):
    """Write the maintenance channel's password file -- **before the first boot**.

    ⚠️ **The password is only read at boot time.**  The wrapper decides
    which login program telnetd gets *before* it starts telnetd ⇒ a
    password written **after** the install means the device boots with a
    **passwordless root shell** on 2323 until the next reboot.
    ⇒ The installer writes it *during* the install, so the very first
    boot already asks for a password.

    The file's content is the password, verbatim: the login program
    compares it with ``$(cat "$PASS_FILE")`` ⇒ **no trailing newline**
    (``printf '%s'``, not ``echo``), and a password containing an inner
    newline cannot work (documented in INSTALL.md).

    Returns True when the file landed with the expected byte count.
    """
    if not password:
        return False
    # Single quotes protect everything except a single quote itself.
    quoted = "'" + password.replace("'", "'\\''") + "'"
    out = backend.run(
        "printf '%s' " + quoted + " > " + path + " && "
        "chmod 600 " + path + " && "
        "wc -c < " + path + "\n")
    want = len(password.encode("utf-8"))
    got = 0
    for line in out.splitlines():
        line = line.strip()
        if line.isdigit():
            got = int(line)
            break
    if got != want:
        raise sh.BackendError(
            "the backdoor password was not written correctly "
            f"({got} bytes on the device, expected {want}) -- refusing to "
            "leave a half-written password file behind")
    say("      backdoor password written (2323 will ask for it from the "
        "first boot)")
    return True


def write_boot_markers(backend, say=print):
    """Create the boot-time switches the wrapper reads **once, at boot**.

    Three empty marker files; each one changes what the *next* boot does:

    ============================  ==========================================
    ``/user/r7s_chooser_on``     the boot chooser exists (first boot: ask once)
    ``/user/r7s_link_fuse_on``   the cross-reboot link fuse is enabled
    ``/user/r7s_link_armed``     the fuse may count failures (this one is armed)
    ============================  ==========================================

    ⚠️ **Why the chooser marker has to be written here** (2026-12-11):
    the wrapper only shows the chooser when this file exists (gate 2 in
    ``build/r7s/startqpe-wrapper.sh``).  The installer never wrote it => a
    freshly installed device booted **straight into the factory**, the chooser
    never appeared, KOReader never started -- and INSTALL.md's own acceptance
    criterion 3 (``own=koreader``) could not pass.  The offline boot
    simulator reproduces it: scenario A (no marker) ends in ``exec_factory``
    with zero KOReader processes.

    ⚠️ **Why "armed" means "installed"**: the whole install runs over the
    factory's WiFi transfer, so at this moment the device's WiFi is known good
    and its configuration is saved.  Every failure *after* that is a
    **regression**, not "not configured yet" -- which is exactly what the fuse
    should react to.  Without this file the counter stays at 0 and the fuse can
    never trip, so a brand-new user cannot end up with a black screen (life
    mode has no screen) because of a fuse that misfired on "I have not set up
    WiFi yet".
    """
    markers = (
        ("/user/r7s_chooser_on", "boot chooser enabled"),
        ("/user/r7s_link_fuse_on", "cross-reboot link fuse enabled"),
        ("/user/r7s_link_armed", "link fuse armed (this device is installed)"),
    )
    for path, why in markers:
        out = backend.run("touch " + path + " 2>/dev/null; echo rc=$?\n")
        if not v.has_marker(out, "rc=0"):
            raise sh.BackendError("could not create " + path + ":\n" + out[-400:])
        say("      " + path + " (" + why + ")")


def install(backend, pusher, rows, dry_run=False, verbose=True,
            with_plugin=True, backdoor_pass=None):
    """Push and install everything the manifest says to install."""
    report = []

    def say(msg):
        if verbose:
            print(msg, flush=True)

    # -- 0a. the maintenance channel's password ----------------------------
    # ⚠️ It has to be written **before** the first boot: the wrapper picks
    #    telnetd's login program at boot time, so a password written after
    #    the install leaves a passwordless root shell until the next reboot.
    if not dry_run and backdoor_pass:
        say("[0/5] backdoor password")
        write_backdoor_pass(backend, backdoor_pass, say=say)

    # -- 0. back up what we are about to touch ------------------------------
    # ⚠️ apply.sh 的 `.r7sorig` 是**一次性**的（已存在就不刷新）⇒ 它是
    #    「装端口之前」的原件，不是「这次改动之前」的状态 ⇒ 不能当回退点。
    #    ⇒ 装机前给每个要动的文件打一个**带时间戳**的备份。
    stamp = time.strftime("%Y%m%d-%H%M%S")
    targets = []
    for row in rows:
        if row["state"] != "ok":
            continue
        dst = row["dst"]
        if not dst.startswith("/") or dst.startswith("/opt/"):
            continue
        if dst.endswith("/"):
            continue      # a directory, not a file: nothing to back up
        if row_class(row) in ("marker", "manual"):
            continue
        targets.append(dst)
    if not dry_run and targets:
        # ⚠️ **Every path goes on its own line, fed by a heredoc.**
        #
        #    The device's terminal wraps at 80 columns, and a wrapped
        #    command line becomes **two commands**: the tail of the first
        #    line is executed as if it were a new one.  That is how
        #    ``echo 'R7SBAK /user/koreader/'`` ended up running on a
        #    *directory* (2026-12-07) -- and a long ``cp`` can be split in
        #    half the same way.
        #
        #    ⚠️ **The commands must not end with `&&`** either: a line
        #    ending in ``&&`` is an *incomplete* command, so the shell
        #    continues the list on the next line ⇒ all 41 backups become
        #    ONE chain ⇒ one target that is missing on the device
        #    silently cancels every backup after it.
        #
        #    Each successful copy says so, so the count can be checked
        #    instead of assumed.
        script = (
            "while read f; do\n"
            "  [ -f \"$f\" ] && cp \"$f\" \"$f.bak-pre" + stamp + "\" "
            "&& echo \"R7SBAK $f\"\n"
            "done <<'R7SEOF'\n"
            + "\n".join(targets) + "\nR7SEOF\n")
        out = backend.run(script)
        made = set()
        for line in out.splitlines():
            line = line.strip()
            if line.startswith("R7SBAK "):
                made.add(line[len("R7SBAK "):].strip())
        missing = [d for d in targets if d not in made]
        say(f"[0/5] backups: {len(made)}/{len(targets)} files -> "
            f"*.bak-pre{stamp}")
        if missing:
            say(f"      !! no backup for {len(missing)} target(s) -- the file "
                "is not on the device (it may be a fresh install): "
                + ", ".join(missing[:6])
                + (" ..." if len(missing) > 6 else ""))
        prune_old_backups(backend, targets, say=say)

    # -- 0b. the KOReader runtime itself ------------------------------------
    # ⚠️ **This is the step that used to be missing** (2026-12-06): the
    #    official package is NOT in git (AGENTS.md 1) and `make-dist.sh` was
    #    never called by the installer, so a fresh machine got the port files
    #    but **no KOReader at all**.  A user following the README had to run
    #    `make-dist.sh` by hand first -- that is not "one click".
    if not dry_run:
        dist = ensure_dist(say=say)
        if dist:
            push_koreader_tree(backend, pusher, dist, say=say)

    # -- 1. stage + push the port, then run apply.sh -----------------------
    if not dry_run:
        backend.run(f"rm -rf {STAGE_DIR}; mkdir -p {STAGE_DIR}\n")
    local_stage = tempfile.mkdtemp(prefix="r7s-install-stage.")

    # Fonts the device already has byte for byte are not carried again.
    # (The first real install pushed 31.4 MB of fonts that were already
    # there -- and the 19 MB one is what blew the 30 s transfer timeout.)
    font_dir = os.path.join(PORT_DIR, "fonts")
    if dry_run:
        need_fonts = sorted(f for f in os.listdir(font_dir) if f.endswith(".ttf"))
        skipped_fonts = 0
    else:
        need_fonts, skipped_fonts = fonts_to_stage(backend, font_dir)
        if skipped_fonts:
            say(f"      fonts: {skipped_fonts}/"
                f"{len(need_fonts) + skipped_fonts} already on the device "
                f"byte for byte -> not staged")

    staged = stage_port_files(local_stage, need_fonts)
    say(f"[1/5] stage: {len(staged)} entries -> {STAGE_DIR}")

    # The WeRead plugin: fetch it on the Mac, stage the zip, and let
    # apply.sh (section 1i) install it on the device.
    #
    # ⚠️ **This step did not exist before 2026-12-06.**  `apply.sh` has
    #    always been able to install the plugin -- but only if a
    #    `weread.koplugin-v*.zip` and its `weread.pin` are staged.  Nothing
    #    ever fetched them (`weread-fetch.sh` is a **Mac-side** script and
    #    the installer never called it), so the plugin silently never got
    #    installed: apply.sh just logged "no weread.koplugin-v*.zip staged".
    if not dry_run and with_plugin:
        fetch_weread(local_stage, say=say)
    elif not dry_run:
        say("      WeRead plugin: skipped (--no-plugin)")

    # One batch, two round trips: the small files over a single telnet
    # session, the big ones over detached HTTP downloads.
    # ⚠ Every file carries its expected md5: a truncated payload must be
    #   caught here, not discovered three steps later as a broken module.
    items = []
    for name in staged:
        if name.endswith("/"):
            continue
        local = os.path.join(local_stage, name)
        items.append((local, f"{STAGE_DIR}/{name}", md5_file(local)))
    for f in need_fonts:
        items.append((os.path.join(local_stage, "fonts", f),
                      f"{STAGE_DIR}/fonts/{f}",
                      md5_file(os.path.join(font_dir, f))))
    # The plugin zip and its pin (if the fetch worked) go along with them.
    for name in sorted(os.listdir(local_stage)):
        if not (name.startswith("weread.koplugin-v") and name.endswith(".zip")):
            continue
        items.append((os.path.join(local_stage, name),
                      f"{STAGE_DIR}/{name}", md5_file(os.path.join(local_stage, name))))
    pin = os.path.join(local_stage, "weread.pin")
    if os.path.exists(pin):
        items.append((pin, f"{STAGE_DIR}/weread.pin", md5_file(pin)))
    pusher.push_batch(items)
    say(f"      pushed {len(items)} files")

    if not dry_run:
        out = backend.run(f"sh {STAGE_DIR}/apply.sh {KO_DIR} {STAGE_DIR}\n")
        if not v.has_marker(out, "APPLY_OK"):
            raise sh.BackendError(
                "apply.sh did not reach APPLY_OK:\n" + out[-1500:])
        say("[2/5] apply.sh: OK")
    else:
        say("[2/5] apply.sh: (dry run)")

    # -- 3. the boot-chain files (direct) ----------------------------------
    direct = []
    for row in rows:
        if row["state"] != "ok":
            continue
        if row["how"] != "direct":
            continue
        if row_class(row) != "file":
            continue      # markers, the vendor package: not ours to push
        if row["dst"].startswith("/opt/"):
            # /opt is an overlay that is **read-only at boot** and a delete
            # there creates a whiteout => the only legal way in is the
            # two-stage takeover (remount rw -> write -> md5 -> remount ro).
            continue
        src = repo_path(row["src"])
        if src is None:
            continue
        direct.append((src, row["dst"], row))
    say(f"[3/5] direct push: {len(direct)} files")
    # Skip the files the device already has byte for byte -- but still make
    # sure they are executable: a `wget -O` once stripped the exec bit and
    # that cost a device-wide outage (2026-10-26).
    todo = []
    chmodme = []
    if direct and not dry_run:
        have = device_md5_batch(backend, [dst for _s, dst, _r in direct])
        for src, dst, row in direct:
            want = md5_file(src)
            if have.get(dst) == want:
                chmodme.append(dst)
                report.append((row, want))
            else:
                todo.append((src, dst, row, want))
        if chmodme:
            # ⚠ Chunk by **length**, not by count: the device truncates a
            #   command line silently at ~1000 characters (SPEC 0.2).
            lines = [f"chmod 755 '{d}'" for d in chmodme]
            chunk = []
            for line in lines:
                if chunk and len(" ".join(chunk + [line])) > CMD_BUDGET:
                    backend.run("\n".join(chunk) + "\n")
                    chunk = [line]
                else:
                    chunk.append(line)
            if chunk:
                backend.run("\n".join(chunk) + "\n")
            say(f"      {len(chmodme)} already identical -> skipped "
                f"(exec bit re-checked)")
    else:
        todo = [(s, d, r, md5_file(s)) for s, d, r in direct]
    for src, dst, row, want in todo:
        if src.endswith(".sh"):
            # a shell script gets the syntax-checked, atomic treatment
            pusher.push_script(src, dst, expect_md5=want,
                               restart=(dst.endswith("r7s_net_guard.sh")))
        else:
            pusher.push(src, dst, expect_md5=want)
        report.append((row, want))
    if todo:
        say(f"      pushed {len(todo)} files")

    say("[3/5] direct push done")
    shutil.rmtree(local_stage, ignore_errors=True)
    return report


def audit(backend, rows, dry_run=False, say=print):
    """Every ok row must be on the device with the right md5."""
    bad = []
    warned = []
    # ---- collect what to check, then ask for all the md5s at once ---------
    want = {}
    # Existence-only checks: the file must be there, its content is
    # version-dependent (the upstream release changes it).
    presence = []
    for row in rows:
        if row["state"] != "ok":
            continue
        dst = row["dst"]
        if not dst.startswith("/"):
            continue
        cls = row_class(row)
        if cls in ("marker", "manual"):
            continue                      # content flags / not ours to carry
        if cls == "tree":
            # The KOReader runtime: the installer pushes it as a tree, so
            # check the things that prove it landed -- the interpreter and
            # the version stamp.  Their content changes with every upstream
            # release, so only their presence is stable enough to audit.
            presence.append("/user/koreader/luajit")
            presence.append("/user/koreader/git-rev")
            continue
        if cls == "fonts":
            # the font directory travels with the stage -> check file by file
            fdir = os.path.join(PORT_DIR, "fonts")
            for f in sorted(os.listdir(fdir)):
                if f.endswith(".ttf"):
                    want[f"{dst}{f}"] = md5_file(os.path.join(fdir, f))
            continue
        expect = SPECIAL_EXPECT.get(dst)
        src = repo_path(row["src"])
        if expect is None and src:
            expect = md5_file(src)
        if expect is not None:
            want[dst] = expect
    if dry_run or not (want or presence):
        return
    got = device_md5_batch(backend, list(want) + presence)
    for dst in presence:
        if got.get(dst):
            continue
        bad.append(f"  {dst}: MISSING (the KOReader runtime did not land)")
    for dst, expect in want.items():
        actual = got.get(dst)
        if actual == expect:
            continue
        if dst.startswith("/opt/"):
            # the boot chain is only ours after an explicit takeover
            warned.append(f"  {dst}: device={actual or 'MISSING'} expected={expect}"
                          "  (run with --takeover, then reboot)")
            continue
        bad.append(f"  {dst}: device={actual or 'MISSING'} expected={expect}")
    for w in warned:
        say("WARNING" + w)
    if bad:
        raise sh.BackendError("md5 audit failed:\n" + "\n".join(bad))
    say("      all ok")


# --------------------------------------------------------------------------- #
# self-check (T5)
# --------------------------------------------------------------------------- #
def self_check(backend, rows):
    """Machine-verifiable health report -- no human eyes needed."""
    checks = []

    def add(name, ok, detail=""):
        checks.append((name, ok, detail))

    out = backend.run(
        "id\n"
        "ps | grep -c '[r]7s_net_guard'\n"
        "ip -4 addr show wlan0 2>/dev/null | grep -o 'inet [0-9.]*' | head -1\n"
        "netstat -ltn 2>/dev/null | grep -c ':2323'\n"
        "ip route 2>/dev/null | grep -c default\n"
        "cat /user/r7s_net.status 2>/dev/null\n"
    )
    lines = [l.strip() for l in out.splitlines() if l.strip()]
    text = "\n".join(lines)
    add("在设备上能跑命令（uid=0）", "uid=0" in text, text.splitlines()[0] if lines else "")
    add("guard 在跑", "r7s_net_guard" in text or "aw=" in text)
    add("wlan0 有 IPv4", "inet " in text)
    add("2323 在听", ":2323" in text)
    add("有默认路由", "default" in text)

    # the patch set that is actually in effect
    out = backend.run("ls /user/koreader/patches/ 2>/dev/null | grep '\\.lua$'\n")
    live = sorted(l.strip() for l in out.splitlines() if l.strip().endswith(".lua"))
    expected = sorted(r["dst"].rsplit("/", 1)[-1] for r in rows
                      if r["state"] == "ok" and r["how"] == "userpatch")
    missing = [p for p in expected if p not in live]
    add("生效补丁集 == 期望", not missing,
        ("missing: " + ", ".join(missing)) if missing else
        ("live: " + ", ".join(live)))
    return checks


# --------------------------------------------------------------------------- #
# boot takeover (T6)
# --------------------------------------------------------------------------- #
def _backup_boot_file(backend):
    """Step 4 of `takeover()`: keep the previous boot file in the rollback slot.

    Runs **after** `mount -o remount,rw /opt`: on the read-only overlay the
    copy fails, and with stderr discarded and no rc check that failure was
    invisible (T-55) -- the slot stayed empty and INSTALL.md's promise
    ("first install = the vendor script") was simply false.

    "Is there anything to back up?" is asked of the **device state**, never
    of the error text (T-58):
      * no startqpe at all  -> benign (a fresh device), say so -- and do
        **not** touch the old .bak, it may be the only boot file left on
        the box;
      * startqpe exists but the copy failed -> **fatal**.  Installing now
        puts an unverified shim in the boot slot with no way back, and /opt
        is still writable here, so we can still stop.

    The rollback slot holds **one** generation: this run's `cp` overwrites
    whatever is in it.  Keep the previous generation before it is lost --
    /user is a real partition with room; the /opt overlay must stay lean
    (that is the whole point of "backups go to /user").
    """
    out = backend.run(
        "if [ -f /opt/script/startqpe ]; then\n"
        "  echo src=present\n"
        "  if [ -f /opt/script/startqpe.bak ]; then\n"
        "    mv /opt/script/startqpe.bak /user/r7s_startqpe.bak 2>&1\n"
        "    echo moved=$?\n"
        "  else\n"
        "    echo moved=none\n"
        "  fi\n"
        "  a=$(md5sum /opt/script/startqpe | cut -d' ' -f1)\n"
        "  cp /opt/script/startqpe /opt/script/startqpe.bak 2>&1\n"
        "  echo cp_rc=$?\n"
        # one short line per command: the device folds at 80 columns and
        # EXECUTES the folded tail (T-48)
        "  if [ -f /opt/script/startqpe ]\n"
        "  then echo src_after=present\n"
        "  else echo src_after=absent\n"
        "  fi\n"
        "  b=$(md5sum /opt/script/startqpe.bak | cut -d' ' -f1)\n"
        "  echo live_md5=$a\n"
        "  echo bak_md5=$b\n"
        "  if [ -n \"$a\" ] && [ \"$a\" = \"$b\" ]; then\n"
        "    echo backup_ok=1\n"
        "  else\n"
        "    echo backup_ok=0\n"
        "  fi\n"
        "else\n"
        "  echo src=absent\n"
        "fi\n"
    )
    if v.has_marker(out, "src=absent"):
        # Nothing to preserve.  Not fatal, but the rollback slot is not
        # what INSTALL.md promises -- say it out loud.
        print("NOTE: /opt/script/startqpe does not exist -- nothing to back "
              "up (fresh device); the rollback slot was left as it was.")
        return
    if not v.has_marker(out, "src=present"):
        raise sh.BackendError(
            "could not tell whether /opt/script/startqpe exists:\n" + out[-400:])

    if v.has_marker(out, "moved=0"):
        print("kept the previous rollback slot -> /user/r7s_startqpe.bak")
    elif v.has_marker(out, "moved=none"):
        print("no previous rollback slot to keep (first install)")
    else:
        # Not fatal: the install itself is still safe, but this generation
        # of the rollback slot is about to be overwritten and lost.
        print("WARNING: could not move the old rollback slot to /user -- "
              "it will be overwritten by this run:\n" + out[-400:])

    if v.has_marker(out, "backup_ok=1"):
        print("backed up the previous boot file -> /opt/script/startqpe.bak")
    elif v.has_marker(out, "src_after=absent"):
        # The source vanished between the two commands -- nothing to
        # preserve after all.  Benign, but visible.
        print("NOTE: the previous boot file disappeared while backing it up "
              "-- the rollback slot stays empty.")
    else:
        raise sh.BackendError(
            "could not back up the previous boot file -- refusing to install "
            "without a rollback slot:\n" + out[-400:])


def _write_shim(backend, shim_src):
    """Step 5 of `takeover()`: put the shim in the boot slot, byte-wise.

    Returns the md5 it wrote.  The `remount,ro` belongs to the caller
    (step 6), so a raise from here still leaves /opt read-only.
    """
    with open(shim_src, "rb") as fh:
        data = fh.read()
    # The `&&` chain is the point: a failed `sh -n` replaces nothing and the
    # live startqpe stays exactly as it was.
    script = (
        "cat > /opt/script/.startqpe.new << 'KOEOF'\n"
        + (data.decode() if data.endswith(b"\n") else data.decode() + "\n")
        + "KOEOF\n"
        "sh -n /opt/script/.startqpe.new 2>&1 && "
        "chmod 755 /opt/script/.startqpe.new && "
        "mv /opt/script/.startqpe.new /opt/script/startqpe && "
        "sh -n /opt/script/startqpe 2>&1 && md5sum /opt/script/startqpe\n"
    )
    want = md5_file(shim_src)
    try:
        out = backend.run(script)
        import re
        m = re.search(r"([0-9a-f]{32})", out)
        if not m or m.group(1) != want:
            raise sh.BackendError(
                f"startqpe md5 mismatch (got {m.group(1) if m else 'none'}, want {want})")
    except Exception:
        # The `mv` has already happened by the time an md5 mismatch shows up,
        # so the live boot file is the new one -- put the old one back, or
        # the device boots a file nobody has verified.
        #
        # ⚠️ The restore may not be assumed: it must actually land -- checked
        # by rc **and** by comparing the md5 of the restored file with the
        # backup.  A silent failure here means the device boots an
        # **unverified** shim at the next power cycle, which is exactly the
        # situation AGENTS.md 0.1 says is unrecoverable without a human next
        # to the box.
        out = backend.run(
            "cp /opt/script/startqpe.bak /opt/script/startqpe 2>&1\n"
            "rc=$?\n"
            "echo restore_rc=$rc\n"
            "a=$(md5sum /opt/script/startqpe.bak | cut -d' ' -f1)\n"
            "b=$(md5sum /opt/script/startqpe | cut -d' ' -f1)\n"
            "echo bak_md5=$a\n"
            "echo live_md5=$b\n"
            "if [ \"$rc\" = \"0\" ] && [ -n \"$a\" ] && [ \"$a\" = \"$b\" ]; then\n"
            "  echo restore_ok=1\n"
            "else\n"
            "  echo restore_ok=0\n"
            "fi\n"
        )
        if v.has_marker(out, "restore_ok=1"):
            print("restored the previous boot file from "
                  "/opt/script/startqpe.bak")
        elif v.has_marker(out, "bak_md5="):
            # The backup is empty/absent -- there is nothing to restore
            # from, so the live file is the NEW one.
            print("!!! RESTORE IMPOSSIBLE -- there is no usable backup.")
            print("!!! /opt/script/startqpe is the NEW, UNVERIFIED file and "
                  "the device may boot it after the next power cycle.")
            print("!!! Put a known-good startqpe there by hand before "
                  "rebooting:")
            print("!!!   mount -o remount,rw /opt")
            print("!!!   cp <known-good> /opt/script/startqpe")
            print("!!!   chmod 755 /opt/script/startqpe")
            print("!!!   mount -o remount,ro /opt")
        else:
            print("!!! RESTORE FAILED -- /opt/script/startqpe does NOT match "
                  "/opt/script/startqpe.bak")
            print("!!! The device may boot an UNVERIFIED shim after the next "
                  "power cycle.")
            print("!!! Fix it by hand before rebooting:")
            print("!!!   mount -o remount,rw /opt")
            print("!!!   cp /opt/script/startqpe.bak /opt/script/startqpe")
            print("!!!   mount -o remount,ro /opt")
        raise
    return want


def takeover(backend, pusher, dry_run=False):
    """Install the boot files -- byte-wise, never delete.

    **Two** files since 2026-12-08 (the two-stage install):

      /user/r7s_startqpe.sh  = the wrapper (all the logic)
      /opt/script/startqpe  = the shim (a tiny launcher in front of it)

    Why two: ``/opt/script/startqpe`` is the file that starts telnetd, and
    ``/etc/init.d/rcS:134`` is the **last** line of the boot script -- if that
    file fails to parse, nothing else starts (no telnetd, no guard, no WiFi)
    and the device is unreachable; USB on this machine is mass-storage + MTP
    only, so there is no second command channel.  With the shim in front, a
    broken wrapper still leaves the device reachable: the shim starts telnetd
    **and the guard** itself (telnet is a network service -- without wlan0
    there is nothing to connect to).

    The rollback watchdog (r7s_net_rollback.sh) must already be on the
    device: it is what brings the device back if the new guard fails.
    """
    wrapper_src = os.path.join(BUILD_DIR, "startqpe-wrapper.sh")
    shim_src = os.path.join(BUILD_DIR, "startqpe-shim.sh")
    for path in (wrapper_src, shim_src):
        if not os.path.exists(path):
            raise sh.BackendError("missing " + path)
    target = "/opt/script/startqpe"

    if dry_run:
        print(f"would write /user/r7s_startqpe.sh (md5 {md5_file(wrapper_src)})")
        print(f"would write {target} (shim, md5 {md5_file(shim_src)})")
        print("would create /user/r7s_chooser_on, /user/r7s_link_fuse_on, "
              "/user/r7s_link_armed")
        return

    # 1. the watchdog first -- it is the safety net for everything after
    rb = os.path.join(BUILD_DIR, "r7s_net_rollback.sh")
    if os.path.exists(rb):
        with open(rb, "rb") as fh:
            backend.push(fh.read(), "/user/r7s_net_rollback.sh")

    # 2. the wrapper goes to the writable partition.  push_script's contract:
    #    push to <remote>.new -> `sh -n` on the device (busybox ash!) -> back
    #    up -> atomic mv -> `sh -n` again -> restore the backup if that fails.
    #    If this step fails we never touch /opt, so the device keeps booting
    #    the way it does now.
    pusher.push_script(wrapper_src, "/user/r7s_startqpe.sh")
    prune_old_backups(backend, ["/user/r7s_startqpe.sh"])

    # 3. /opt is an overlay and is read-only at boot
    out = backend.run(
        "mount -o remount,rw /opt 2>&1; echo rc=$?\n")
    if not v.has_marker(out, "rc=0"):
        raise sh.BackendError("remount /opt rw failed:\n" + out[-400:])

    # 4-6 run with /opt writable, and step 6 is a `finally` on purpose:
    # until 2026-12-09 the `remount,ro` sat at the end of the happy path plus
    # one hand-written branch, so **every raise** in between (a fatal backup,
    # an md5 mismatch, a surprise exception) left the overlay writable for the
    # rest of the session -- a hole nobody is looking at.  Reproduced with the
    # fake backend before fixing.
    try:
        _backup_boot_file(backend)          # 4. the rollback slot
        want = _write_shim(backend, shim_src)   # 5. the new boot file
    finally:
        # 6. back to read-only -- always, and **checked**
        out = backend.run("mount -o remount,ro /opt 2>&1; echo rc=$?\n")
        ro_ok = v.has_marker(out, "rc=0")
        if not ro_ok:
            print("!!! /opt is still writable -- remount ro failed:\n"
                  + out[-400:])
    if not ro_ok:
        raise sh.BackendError("/opt is still writable -- remount ro failed")

    # 7. the boot-time switches. They are read by the wrapper **once, at
    #    boot** => they must exist before the first boot, not after it.
    #    (The chooser marker is what makes the first boot ask; the fuse
    #    markers are what make the fuse armed instead of inert.)
    write_boot_markers(backend)

    print(f"startqpe written (shim md5 {want}) -- **takes effect only after a reboot**")
    print(f"wrapper written to /user/r7s_startqpe.sh (md5 {md5_file(wrapper_src)})")
    print("reboot needs a human next to the device: hold power 6 s to cut power,")
    print("then short-press 1 s to power on (AGENTS.md 0.1).")


# --------------------------------------------------------------------------- #
def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--backend", choices=("telnet", "http"), default="telnet")
    ap.add_argument("--host", default=None)
    ap.add_argument("--dry-run", action="store_true",
                    help="plan only; do not touch the device")
    ap.add_argument("--check", action="store_true", help="only run the self-check")
    ap.add_argument("--takeover", action="store_true",
                    help="also write /opt/script/startqpe (needs a reboot after)")
    ap.add_argument("--stock", action="store_true",
                    help="stock device: go through the RCE backend first")
    ap.add_argument("--no-plugin", action="store_true",
                    help="do not download/install the WeRead plugin "
                         "(the port works without it)")
    ap.add_argument("--backdoor-pass", default=None,
                    help="password for the maintenance channel (2323); "
                         "it is written before the first boot, so the "
                         "device never boots with a passwordless root shell")
    ap.add_argument("--backdoor-pass-file", default=None,
                    help="read that password from a file instead of the "
                         "command line (safer: argv shows up in ps)")
    ap.add_argument("--http-port", type=int, default=80,
                    help="port of the vendor's upload handler (default 80; "
                         "the fake stock device in tools/r7s_fake_vendor.py "
                         "uses a high port)")
    ap.add_argument("--ftp-port", type=int, default=21,
                    help="port of the vendor's anonymous FTP (default 21; "
                         "the fake stock device uses a high port)")
    args = ap.parse_args()

    rows = read_manifest()
    if not rows:
        sys.exit("r7s_install: manifest is empty or missing: " + MANIFEST)

    if args.dry_run:
        # A plan must not need the device to be reachable -- that is the whole
        # point of a dry run.
        todo = [r for r in rows if r["state"] == "ok"]
        buckets = {}
        for r in todo:
            buckets.setdefault(row_class(r), []).append(r)
        print(f"would install {len(todo)} manifest items:")
        for cls in ("file", "fonts", "stage", "tree", "marker", "manual"):
            items = buckets.get(cls, [])
            if not items:
                continue
            print(f"  -- {cls} ({len(items)}) --")
            for r in items:
                print(f"     {r['how']:8s} {r['dst']}")
        print()
        print("  file  = repo file, pushed to the device")
        print("  fonts = travels with the staging step (apply.sh copies it)")
        print("  stage = installed by apply.sh out of the staging directory")
        print("  tree  = the KOReader runtime, pushed as one tarball")
        print("  marker= a content flag, not a file (the operator sets it)")
        print("  manual= needs something we do not carry -- the operator handles it")
        print()
        print("besides the manifest, the installer does this on its own:")
        dist = os.path.join(BUILD_DIR, "dist", "koreader")
        if os.path.isfile(os.path.join(dist, "luajit")):
            print("  [0] KOReader runtime: already built "
                  "(build/r7s/dist/koreader) -> pushed as one tarball")
        else:
            print("  [0] KOReader runtime: NOT built -> runs "
                  "build/r7s/make-dist.sh (downloads the pinned release, "
                  "~41 MB, verifies sha256), then pushes it as one tarball")
        if args.no_plugin:
            print("  [1] WeRead plugin: skipped (--no-plugin)")
        else:
            print("  [1] WeRead plugin: fetched on the Mac by "
                  "weread-fetch.sh (version + digest from baselines.tsv), "
                  "staged, installed by apply.sh")
        print("  [2] port layer: apply.sh (idempotent)")
        print("  [3] boot chain: r7s_net_guard.sh + friends")
        print("  [4] md5 audit, then the machine-checkable self-check")
        skip = [r for r in rows if r["state"] not in ("ok",)]
        if skip:
            print("skipped:")
            for r in skip:
                print(f"  [{r['state']}] {r['dst']}")
        return 0

    # -- 5. find the device ------------------------------------------------
    # No --host?  Ask the LAN.  The lookup identifies the device by its
    # **model** (epd78a), not by the maintainer's MAC -- which is a
    # placeholder in the published repo and can never match there.
    host = args.host or os.environ.get("R7S_HOST")
    if not host:
        try:
            import r7s_find
            print("no --host given -> looking for the device on this LAN "
                  "(by model, not by MAC)")
            host = r7s_find.locate(
                os.environ.get("R7S_MAC", "<DEVICE_MAC>"),
                model=r7s_find.MODEL)
        except Exception as exc:
            host = None
            print(f"  (the lookup failed: {exc})")
        if not host:
            raise sh.BackendError(
                "the device was not found on this LAN.\n"
                "  The screen of the device shows its IP in 'WiFi 传输' ->\n"
                "  run the command again with --host <that IP>.")
        print(f"  found: {host}")

    backend = (sh.HttpBackend(host=host, port=args.http_port,
                              ftp_port=args.ftp_port)
               if (args.backend == "http" or args.stock)
               else sh.TelnetBackend(host=host))
    print(f"backend: {backend.describe()}")

    if args.check:
        ok = True
        for name, good, detail in self_check(backend, rows):
            print(f"  {'ok  ' if good else 'FAIL'} {name}"
                  + (f"  -- {detail}" if detail and not good else ""))
            ok = ok and good
        return 0 if ok else 1

    pusher = Pusher(backend)
    try:
        password = args.backdoor_pass
        if args.backdoor_pass_file:
            with open(args.backdoor_pass_file, encoding="utf-8") as fh:
                password = fh.read().rstrip("\n")
        if password is not None and not password:
            raise sh.BackendError("the backdoor password is empty")
        install(backend, pusher, rows, with_plugin=not args.no_plugin,
                backdoor_pass=password)
        if args.takeover:
            takeover(backend, pusher)
        print("[4/5] md5 audit")
        audit(backend, rows)
        print()
        print("== self-check ==")
        ok = True
        for name, good, detail in self_check(backend, rows):
            print(f"  {'ok  ' if good else 'FAIL'} {name}"
                  + (f"  -- {detail}" if detail and not good else ""))
            ok = ok and good
        return 0 if ok else 1
    finally:
        pusher._stop_http()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except sh.BackendError as e:
        sys.stderr.write(f"r7s_install: {e}\n")
        sys.exit(2)
