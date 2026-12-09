#!/usr/bin/env python3
"""A **fake** R7s that speaks the vendor's stock-device protocol.

⛔ **This is not a device.**  It is a local stand-in for the two services a
stock R7s exposes over its WiFi:

  * the vendor's **upload handler** (``POST /uploadfile``) -- the uploaded
    file's *name* is the command channel: the vendor drops that name into a
    double-quoted ``mv`` and nginx runs as root ⇒ ``$( )`` inside the name
    is executed by the shell;
  * an **anonymous FTP** server (the vendor's pure-ftpd), rooted at ``/user``.

**Why it exists.**  The documented new-user path is ``r7s_install.py
--stock``, which uses *exactly* these two protocols -- and the public CI has
neither a device nor a vendor web server.  ⇒ A missing backend method or a
malformed payload only ever shows up on a *user's* device.  That is how
``HttpBackend.push_many`` stayed missing until 2026-12-07.  With this
stand-in the whole chain can be exercised **offline, on a laptop, in
seconds**.

**What it emulates -- and what it does not.**

  ✅ the upload handler's rules (only the basename survives / whitespace is
     trimmed away / ``&`` and a backtick kill the handler with HTTP 500);
  ✅ the shell really executes: the staged script runs, its stdout/stderr
     markers land on the "device", the md5 markers come back over FTP;
  ✅ the FTP round trip (RETR / DELE) against the files the scripts wrote;
  ⚠ the **filesystem is mapped**: the device's ``/user`` and ``/opt`` live
     under a temporary directory here, because a test may not create
     ``/user`` on macOS;
  ⚠ the shell is **macOS ``/bin/sh``**, not the device's busybox -- close,
     but not the same (hence the ``md5sum`` shim);
  ❌ the **vendor's own quirks** are only as good as the rules listed above.
     Those rules were measured on a real box (2026-12-06) and written down
     in the pitfall ledger -- this stand-in reproduces *those*, not the
     vendor's source.
  ❌ **T-19 is deliberately not emulated**: the vendor rewrites or truncates
     a name that contains ``\\`` ``%`` ``"`` ``+`` (one measured example each --
     the general rule was never worked out).  Reproducing four spot examples
     would be guessing, so this stand-in leaves those characters alone.
     What makes that safe is the **client**: ``HttpBackend.BAD`` refuses every
     one of them, so no payload we actually send can be mangled -- and that is
     covered by a test (``tools/r7s_http_backend_test.py``), not by a promise.

**Usage.**

    # by hand, then point the installer at it:
    python3 tools/r7s_fake_vendor.py --serve
    python3 tools/r7s_install.py --backend http --host 127.0.0.1 \
        --http-port 8080 --ftp-port 2121

    # or from a test:
    from r7s_fake_vendor import FakeStockDevice
    with FakeStockDevice() as dev:
        backend = sh.HttpBackend(host="127.0.0.1", port=dev.http_port,
                                 ftp_port=dev.ftp_port)
"""

import argparse
import http.server
import os
import re
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time

# The vendor's upload directory, under /user.  **Must** match
# `r7s_shell.UPLOAD_DIR` -- the installer looks for the staged files there.
UPLOAD_DIR = "WiFi传书"


# --------------------------------------------------------------------------- #
# the upload handler
# --------------------------------------------------------------------------- #
def parse_multipart(body, content_type):
    """Pull (filename, content) out of a multipart/form-data body."""
    m = re.search(r'boundary=("?)([^";]+)\1', content_type or "")
    if not m:
        return None, None
    boundary = ("--" + m.group(2)).encode()
    for part in body.split(boundary)[1:]:
        if part.startswith(b"--"):
            break
        head, sep, data = part.partition(b"\r\n\r\n")
        if not sep:
            continue
        if data.endswith(b"\r\n"):
            data = data[:-2]
        fn = re.search(r'filename="([^"]*)"', head.decode("utf-8", "replace"))
        if fn:
            return fn.group(1), data
    return None, None


class _UploadHandler(http.server.BaseHTTPRequestHandler):
    """``POST /uploadfile`` -- the vendor's handler."""

    device = None

    def log_message(self, fmt, *args):
        if self.device is not None and self.device.verbose:
            sys.stderr.write("[fake-http] " + (fmt % args) + "\n")

    def do_POST(self):
        if self.path != "/uploadfile":
            self.send_error(404, "not the upload handler")
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            self.send_error(400, "bad Content-Length")
            return
        body = self.rfile.read(length)
        filename, content = parse_multipart(
            body, self.headers.get("Content-Type", ""))
        if filename is None:
            self.send_error(400, "no file part")
            return
        try:
            status, message = self.device.upload(filename, content)
        except Exception as exc:                      # keep the server up
            status, message = 500, "the handler died: %s" % exc
        self.send_response(status)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.end_headers()
        if message:
            self.wfile.write(message.encode("utf-8"))


# --------------------------------------------------------------------------- #
# the anonymous FTP server
# --------------------------------------------------------------------------- #
class _FtpHandler(socketserver.StreamRequestHandler):
    """Just enough FTP for ``ftplib`` in **active** mode.

    ⚠️ The vendor's pure-ftpd refuses passive mode ("425 Unable to open a
    passive connection: Permission denied") ⇒ the client sends ``PORT`` and
    waits for the server to connect back ⇒ that is what this does.
    """

    device = None
    timeout = 120

    # -- plumbing ----------------------------------------------------------
    def reply(self, text):
        self.wfile.write(text.encode("utf-8") + b"\r\n")
        self.wfile.flush()

    def handle(self):
        self.data_addr = None
        self.reply("220 fake R7s FTP ready")
        while True:
            line = self.rfile.readline()
            if not line:
                break
            try:
                text = line.decode("utf-8", "replace").strip()
                cmd, _, arg = text.partition(" ")
                if not self.command(cmd.upper(), arg.strip()):
                    return
            except Exception as exc:                      # keep the server up
                self.reply("451 local error: %s" % exc)

    # -- commands ----------------------------------------------------------
    def command(self, cmd, arg):
        if cmd == "USER":
            self.reply("331 password please")
        elif cmd == "PASS":
            self.reply("230 logged in")
        elif cmd == "ACCT":
            self.reply("230 logged in")
        elif cmd == "TYPE":
            self.reply("200 type set")
        elif cmd == "SYST":
            self.reply("215 UNIX Type: L8")
        elif cmd == "FEAT":
            self.wfile.write(b"211-Features:\r\n SIZE\r\n211 End\r\n")
            self.wfile.flush()
        elif cmd == "OPTS":
            self.reply("200 ok")
        elif cmd == "NOOP":
            self.reply("200 ok")
        elif cmd == "PWD":
            self.reply('257 "/"')
        elif cmd == "CWD":
            self.reply("250 ok")
        elif cmd == "PORT":
            self.set_port(arg)
        elif cmd == "PASV":
            # The vendor refuses passive mode; say so the same way.
            self.reply("500 passive mode is not supported")
        elif cmd == "RETR":
            self.retr(arg)
        elif cmd == "STOR":
            self.stor(arg)
        elif cmd == "DELE":
            self.dele(arg)
        elif cmd == "SIZE":
            local = self.device.ftp_path(arg)
            if os.path.isfile(local):
                self.reply("213 %d" % os.path.getsize(local))
            else:
                self.reply("550 no such file")
        elif cmd in ("LIST", "NLST"):
            self.listing(arg)
        elif cmd == "QUIT":
            self.reply("221 bye")
            return False
        else:
            self.reply("502 not implemented")
        return True

    def set_port(self, arg):
        try:
            nums = [int(x) for x in arg.split(",")]
            host = ".".join(str(n) for n in nums[:4])
            port = nums[4] * 256 + nums[5]
        except Exception:
            self.reply("501 bad PORT argument")
            return
        self.data_addr = (host, port)
        self.reply("200 PORT ok")

    def open_data(self):
        if not self.data_addr:
            self.reply("425 no data connection")
            return None
        try:
            return socket.create_connection(self.data_addr, timeout=30)
        except Exception as exc:
            self.reply("425 cannot open data connection: %s" % exc)
            return None

    def retr(self, arg):
        local = self.device.ftp_path(arg)
        if not os.path.isfile(local):
            self.reply("550 no such file")
            return
        self.reply("150 opening data connection")
        conn = self.open_data()
        if conn is None:
            return
        try:
            with open(local, "rb") as fh:
                while True:
                    chunk = fh.read(65536)
                    if not chunk:
                        break
                    conn.sendall(chunk)
        finally:
            conn.close()
        self.reply("226 transfer complete")

    def stor(self, arg):
        conn = self.open_data()
        if conn is None:
            return
        local = self.device.ftp_path(arg)
        os.makedirs(os.path.dirname(local), exist_ok=True)
        try:
            with open(local, "wb") as fh:
                while True:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    fh.write(chunk)
        finally:
            conn.close()
        self.reply("226 transfer complete")

    def dele(self, arg):
        local = self.device.ftp_path(arg)
        try:
            os.remove(local)
        except OSError:
            self.reply("550 no such file")
            return
        self.reply("250 deleted")

    def listing(self, arg):
        self.reply("150 here comes the listing")
        conn = self.open_data()
        if conn is None:
            return
        try:
            local = self.device.ftp_path(arg) if arg else \
                self.device.ftp_root
            if os.path.isdir(local):
                for name in sorted(os.listdir(local)):
                    conn.sendall((name + "\r\n").encode("utf-8"))
            elif os.path.isfile(local):
                conn.sendall((os.path.basename(local) + "\r\n").encode())
        finally:
            conn.close()
        self.reply("226 listing done")


# --------------------------------------------------------------------------- #
# the device
# --------------------------------------------------------------------------- #
class FakeStockDevice:
    """A stock R7s, faked well enough to install KOReader on it."""

    def __init__(self, root=None, http_port=0, ftp_port=0, verbose=False):
        self.root = os.path.abspath(root) if root else \
            tempfile.mkdtemp(prefix="r7s-fake-")
        self._own_root = root is None
        self.verbose = verbose
        self.http_port = http_port
        self.ftp_port = ftp_port
        self.uploads = 0
        self.commands = []
        self._counter = 0
        self._http = None
        self._ftp = None
        self._make_layout()

    # -- the "device's" filesystem ------------------------------------------
    def _write_bin(self, name, body):
        path = os.path.join(self.root, "bin", name)
        with open(path, "w") as fh:
            fh.write(body)
        os.chmod(path, 0o755)
        return path

    def _make_layout(self):
        for rel in ("user/" + UPLOAD_DIR, "user/.vendor_tmp", "opt/script",
                    "dev", "tmp", "bin"):
            os.makedirs(os.path.join(self.root, rel), exist_ok=True)
        # /dev/null as a regular file: the payload redirects stdin from it.
        with open(os.path.join(self.root, "dev", "null"), "w"):
            pass

        # -- the device's tools ------------------------------------------------
        # The device is busybox: `md5sum`, `wget`, `setsid`.  macOS has
        # `md5`, `curl` and no `setsid` => shims, with the device's paths
        # mapped onto this fake's root.
        self._write_bin("r7s-path",
            "#!/bin/sh\n"
            "# Map a device path onto this fake device's root.\n"
            "# The device has /user (data), /opt (overlay) and /tmp (ramdisk);\n"
            "# a test may not create any of them => they live under the root.\n"
            "ROOT='" + self.root + "'\n"
            'for p in "$@"; do\n'
            "  case \"$p\" in\n"
            "    /user|/user/*|/opt|/opt/*|/tmp|/tmp/*)\n"
            '      printf \'%s%s\\n\' "$ROOT" "$p" ;;\n'
            "    *) printf '%s\\n' \"$p\" ;;\n"
            "  esac\n"
            "done\n")

        self._write_bin("md5sum",
            "#!/bin/sh\n"
            "# The device has busybox md5sum; macOS has md5.\n"
            "# ⚠ The output format matters: busybox prints `<hash>  <path>`\n"
            "#    and the installer parses it with that shape -- and the path\n"
            "#    it prints must be the one that was asked for, not the\n"
            "#    mapped one.  A file that is not there prints **nothing**\n"
            "#    (busybox writes to stderr, which the caller discards).\n"
            "ROOT='" + self.root + "'\n"
            'if [ "$1" = "-c" ]; then\n'
            "  rc=0\n"
            "  while read -r want path; do\n"
            '    [ -n "$path" ] || continue\n'
            '    got=$(md5 -q "$(r7s-path "$path")" 2>/dev/null)\n'
            '    if [ "$want" != "$got" ]; then\n'
            '      echo "$path: FAILED"; rc=1\n'
            "    else\n"
            '      echo "$path: OK"\n'
            "    fi\n"
            '  done < "$2"\n'
            "  exit $rc\n"
            "fi\n"
            "[ $# -gt 0 ] || exit 2\n"
            'for p in "$@"; do\n'
            '  f=$(r7s-path "$p")\n'
            '  [ -f "$f" ] || continue\n'
            '# The caller asked for a device path => print that one back,\n'
            '# not the path inside this fake.\n'
            '  case "$p" in\n'
            '    "$ROOT"/*) p=${p#"$ROOT"} ;;\n'
            "  esac\n"
            '  printf \'%s  %s\\n\' "$(md5 -q "$f")" "$p"\n'
            "done\n")

        self._write_bin("wget",
            "#!/bin/sh\n"
            "# The device has busybox wget; macOS has curl.\n"
            'out=""; url=""\n'
            "while [ $# -gt 0 ]; do\n"
            "  case \"$1\" in\n"
            '    -O) out="$2"; shift 2 ;;\n'
            "    -*) shift ;;\n"
            '    *) url="$1"; shift ;;\n'
            "  esac\n"
            "done\n"
            '[ -n "$url" ] || exit 2\n'
            '[ -n "$out" ] || out="${url##*/}"\n'
            'exec curl -fsSL -o "$(r7s-path "$out")" "$url"\n')

        self._write_bin("setsid",
            "#!/bin/sh\n"
            "# The device has busybox setsid; the payload already backgrounds\n"
            "# the job with `&`, so running it in the foreground is equivalent.\n"
            'exec "$@"\n')

        # The `sh` the device runs.  ⚠ A device script is stored **byte for
        # byte** (the installer md5-audits every file it pushes), but on the
        # device it sees /user, /opt and /tmp.  ⇒ translate the paths **when
        # it runs**, not when it is stored.
        #
        # ⚠ The translation has to be **idempotent**: a staged command often
        #    runs another shell (`setsid sh -c "wget ..."`), so the text is
        #    translated once by the outer level and would be translated
        #    again by the inner one -- which would double the root prefix.
        #    ⇒ translate only when the root is not in the text yet.
        self._write_bin("sh",
            "#!/bin/sh\n"
            "# The fake device's shell.\n"
            "# A script is stored byte for byte but must still find /user,\n"
            "# /opt and /tmp => translate them when it runs.\n"
            "ROOT='" + self.root + "'\n"
            "translate() {\n"
            '  sed -e "s#/user#$ROOT/user#g" \\\n'
            '      -e "s#/opt#$ROOT/opt#g" \\\n'
            '      -e "s#/tmp#$ROOT/tmp#g"\n'
            "}\n"
            'if [ "$1" = "-c" ] && [ $# -ge 2 ]; then\n'
            '  script="$2"; shift 2\n'
            '  case "$script" in\n'
            '    *"$ROOT"*) exec /bin/sh -c "$script" "$@" ;;\n'
            "  esac\n"
            '  tmp="${TMPDIR:-/tmp}/r7s-fake-shc.$$"\n'
            '  printf \'%s\\n\' "$script" | translate > "$tmp"\n'
            '  /bin/sh "$tmp" "$@"\n'
            "  rc=$?\n"
            '  rm -f "$tmp"\n'
            "  exit $rc\n"
            "fi\n"
            'if [ $# -ge 1 ] && [ -f "$1" ]; then\n'
            '  if grep -q -F "$ROOT" "$1"; then\n'
            '    exec /bin/sh "$1" "$@"\n'
            "  fi\n"
            '  tmp="${TMPDIR:-/tmp}/r7s-fake-sh.$$"\n'
            '  translate < "$1" > "$tmp"\n'
            "  shift\n"
            '  /bin/sh "$tmp" "$@"\n'
            "  rc=$?\n"
            '  rm -f "$tmp"\n'
            "  exit $rc\n"
            "fi\n"
            'exec /bin/sh "$@"\n')

    # -- path mapping -------------------------------------------------------
    def map_payload(self, text):
        """Expand the payload's own placeholders -- **nothing else**.

        The payload spells paths with ``${S}`` (= ``$(pwd)``), because the
        upload handler eats whitespace -- and on the device ``$(pwd)`` is
        ``/``.  The *absolute* paths are left alone on purpose: they are
        translated when the command **runs** (see the ``sh`` wrapper), and
        translating them twice would double the root prefix.
        """
        return text.replace("$(pwd)", "/").replace("${S}", "/")

    def map_text(self, text):
        """Map the device's absolute paths onto this fake root.

        The device's shell sees ``/user``, ``/opt`` and ``/tmp``; here they
        are ``<root>/user``, ``<root>/opt`` and ``<root>/tmp``.

        ⚠ The placeholders are substituted **first**: the root path itself
        must never be rewritten by the later absolute-path replacements.
        """
        text = self.map_payload(text)
        text = text.replace("/dev/null", "\x00DEVNULL\x00")
        text = text.replace("/opt", "\x00OPT\x00")
        text = text.replace("/user", "\x00USER\x00")
        text = text.replace("/tmp", "\x00TMP\x00")
        text = text.replace("\x00DEVNULL\x00",
                            os.path.join(self.root, "dev", "null"))
        text = text.replace("\x00OPT\x00", os.path.join(self.root, "opt"))
        text = text.replace("\x00USER\x00", os.path.join(self.root, "user"))
        text = text.replace("\x00TMP\x00", os.path.join(self.root, "tmp"))
        return text

    def device_path(self, path):
        """Map a device path (``/user/x``) to a path in this fake root."""
        return self.map_text(path)

    # -- the shell ----------------------------------------------------------
    def shell(self, cmd, timeout=300):
        """Run a command on the "device"."""
        env = dict(os.environ)
        env["PATH"] = (os.path.join(self.root, "bin") + ":"
                       + env.get("PATH", ""))
        self.commands.append(cmd)
        try:
            proc = subprocess.run(["/bin/sh", "-c", cmd], cwd=self.root,
                                  env=env, stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, timeout=timeout)
        except subprocess.TimeoutExpired:
            return 124, b"", b"timeout"
        return proc.returncode, proc.stdout, proc.stderr

    # -- the upload handler -------------------------------------------------
    def upload(self, filename, content):
        """Emulate ``POST /uploadfile``; returns (status, message)."""
        # --- the rules the real handler applies (measured 2026-12-06) ---
        name = os.path.basename(filename)      # only the basename survives
        name = re.sub(r"\s+", "", name)        # trim() eats whitespace runs
        if "&" in name or "`" in name:
            return 500, "the handler died"
        if name in ("", ".", ".."):
            return 500, "bad name"

        # --- the handler saves the file, then runs `mv "<name>" <dest>` ---
        # ⚠ The vendor saves the upload under a **short** temporary name and
        #    the *client's* name is only the destination => an injection name
        #    (which is a whole command, hundreds of characters) never becomes
        #    a file name on the device.  Emulating that is also what keeps
        #    the fake from hitting the file name length limit.
        tmpdir = os.path.join(self.root, "user", ".vendor_tmp")
        os.makedirs(tmpdir, exist_ok=True)
        # ⚠ Stored **byte for byte**: the installer md5-audits every file it
        #    pushes, and on the device the bytes are unchanged.  The path
        #    translation happens when the script *runs* (see the `sh`
        #    wrapper in `_make_layout`).
        self._counter += 1
        tmp = os.path.join(tmpdir, "up%06d" % self._counter)
        with open(tmp, "wb") as fh:
            fh.write(content)

        dest = os.path.join(self.root, "user", UPLOAD_DIR)
        # ⚠ The `$( )` inside the name is expanded **by the shell** while it
        #    prepares the `mv` arguments => that is where our command runs.
        #    For an injection name the destination becomes `x<output>.txt`
        #    => the `mv` moves the temp file there and does no harm, exactly
        #    like on the real device.
        self.shell('mv "' + tmp + '" "' + dest + "/" + self.map_payload(name) + '"')
        self.uploads += 1
        return 200, ""

    # -- FTP paths ----------------------------------------------------------
    @property
    def ftp_root(self):
        return os.path.join(self.root, "user")

    def ftp_path(self, arg):
        """Map an FTP path (relative to /user) into this fake root."""
        parts = [p for p in (arg or "").split("/") if p not in ("", ".", "..")]
        return os.path.join(self.ftp_root, *parts)

    # -- lifecycle ----------------------------------------------------------
    def start(self):
        device = self

        class H(_UploadHandler):
            pass
        H.device = device
        self._http = http.server.ThreadingHTTPServer(
            ("127.0.0.1", self.http_port), H)
        self._http.daemon_threads = True
        self.http_port = self._http.server_address[1]
        threading.Thread(target=self._http.serve_forever, daemon=True).start()

        class F(_FtpHandler):
            pass
        F.device = device
        F.allow_reuse_address = True
        self._ftp = socketserver.ThreadingTCPServer(("127.0.0.1",
                                                     self.ftp_port), F)
        self._ftp.daemon_threads = True
        self.ftp_port = self._ftp.server_address[1]
        threading.Thread(target=self._ftp.serve_forever, daemon=True).start()
        return self

    def stop(self):
        for srv in (self._http, self._ftp):
            if srv is not None:
                try:
                    srv.shutdown()
                    srv.server_close()
                except Exception:
                    pass
        self._http = None
        self._ftp = None
        if self._own_root:
            shutil.rmtree(self.root, ignore_errors=True)

    def __enter__(self):
        return self.start()

    def __exit__(self, *exc):
        self.stop()
        return False

    # -- introspection ------------------------------------------------------
    def describe(self):
        return (f"fake R7s: http={self.http_port} ftp={self.ftp_port} "
                f"root={self.root}")


# --------------------------------------------------------------------------- #
def main():
    ap = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--serve", action="store_true",
                    help="run the fake device until ctrl-c (default)")
    ap.add_argument("--http-port", type=int, default=8080)
    ap.add_argument("--ftp-port", type=int, default=2121)
    ap.add_argument("--root", default=None,
                    help="keep the device's files here instead of a temp dir")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    dev = FakeStockDevice(root=args.root, http_port=args.http_port,
                          ftp_port=args.ftp_port, verbose=args.verbose)
    dev.start()
    print(dev.describe())
    print()
    print("the vendor's upload handler : "
          f"http://127.0.0.1:{dev.http_port}/uploadfile")
    print("the vendor's anonymous FTP  : "
          f"ftp://127.0.0.1:{dev.ftp_port}/   (root = {dev.ftp_root})")
    print()
    print("point the installer at it:")
    print(f"  python3 tools/r7s_install.py --backend http --host 127.0.0.1 \\")
    print(f"      --http-port {dev.http_port} --ftp-port {dev.ftp_port}")
    print()
    print("ctrl-c to stop")
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        print("\nstopping")
    finally:
        dev.stop()


if __name__ == "__main__":
    main()
