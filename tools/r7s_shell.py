#!/usr/bin/env python3
"""One interface for "run something" and "move a file" on the R7s.

Why this exists
---------------
The project has two very different devices to talk to, and each one used to
need its own bespoke incantation:

  * **modified device** -- telnet 2323, root, no password.  Everything we
    installed ourselves is reachable this way.
  * **stock device** -- no telnet.  The vendor web server has a command
    injection in the upload handler (`onupload.lua` puts the `file_name`
    form field straight into a double-quoted shell string), and the vendor
    FTP service is anonymous.  That pair is enough to run commands and to
    move files, but the payload rules are strict.

Rather than sprinkle those rules over the codebase, they live here once.

The three load-bearing details of the telnet backend are in
`.agents/skills/r7s-device-debug/SKILL.md`; do not "simplify" them:
  a sleep to hold stdin open, `tr` to strip telnet IAC + ANSI, LC_ALL=C for
  byte transparency.

Usage
-----
    python3 tools/r7s_shell.py --exec 'id'
    python3 tools/r7s_shell.py --script probe.sh
    python3 tools/r7s_shell.py --push local.txt /user/local.txt
    python3 tools/r7s_shell.py --pull /user/local.txt -o local.txt
    python3 tools/r7s_shell.py --backend http --exec 'id'   # stock device

Exit code 0 = the command ran (its output is on stdout).  `--push` prints
the device-side md5; `--pull` writes the bytes out.

Scope
-----
The HTTP backend abuses a command injection in the vendor's upload handler
(`onupload.lua`).  That flaw exists on every device of this model, not just
yours, and running this backend hands a root shell to whoever runs it.  Use it
only on a device you own, and turn the vendor "WiFi transfer" page off when you
are done.  The telnet backend is the same story: you installed that shell
yourself, on your own machine.
"""

import argparse
import ftplib
import os
import re
import sys
import time
import urllib.error
import urllib.request
import uuid

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_verify as v  # noqa: E402

TELNET_PORT = 2323
# The stock device's upload dir.  `onupload.lua` hardcodes it, and the
# injection's cwd is /user, so paths in a payload are relative to /user
# unless they start with one.
UPLOAD_DIR = "WiFi传书"


class BackendError(RuntimeError):
    pass


# --------------------------------------------------------------------------- #
# telnet backend (modified device)
# --------------------------------------------------------------------------- #
class TelnetBackend:
    name = "telnet"

    def __init__(self, host=None, settle=8.0, timeout=30.0):
        self.host = host or v.device_host()
        self.settle = settle
        self.timeout = timeout

    def describe(self):
        return f"telnet {self.host}:{TELNET_PORT}"

    def run(self, script, settle=None):
        """Run a script and return its output.

        ``settle`` overrides the wait after the script was sent.  A caller
        that polls in a loop (``md5sum`` answers immediately) can shorten
        it -- otherwise every poll costs the full default window.
        """
        return v.send_raw(script,
                          settle=self.settle if settle is None else settle,
                          timeout=self.timeout)

    def push(self, data, remote, settle=None):
        digest = v.push_file(remote, data,
                             settle=self.settle if settle is None else settle,
                             timeout=max(self.timeout, 45.0))
        if not digest:
            raise BackendError(
                f"push to {remote} returned no md5 -- the file may be truncated")
        return digest

    # -- batch push --------------------------------------------------------
    # How many files go into one telnet session.
    #
    # ⚠ **The first real batch push (2026-11-13) lost the tail.**  42 files
    #   in one session: the device answered with the md5 of the first 58
    #   files and then the session ended before the last 5 were processed.
    #   The lost ones were exactly the alphabetically last ones, so the
    #   device had not caught up when the connection closed.  Hence:
    #   small batches, and a retry for whatever did not come back.
    BATCH_FILES = 12
    BATCH_ATTEMPTS = 3

    def push_many(self, items, settle=None):
        """Push several files over telnet, a few per session.

        Why this exists
        ---------------
        Every push used to be its own round trip, and a round trip on this
        power-saving link costs 6-12 s (the device echoes the payload back
        and the connection has to drain before the answer comes).  A real
        install pushes ~60 files, so the install spent ten minutes in round
        trips alone -- and the first real install (2026-11-13) hit exactly
        that wall before it even reached the files that needed changing.

        How the payload is read back
        ----------------------------
        The device echoes the whole heredoc, so the payload itself cannot be
        parsed out of the output.  Each file is therefore followed by a
        marker line ``R7SMD5:<token>:<remote>:<md5>`` that only the device
        can produce.  The token is random per call, so a file that happens
        to contain the marker text cannot fool the parser.

        The script is built as **bytes** and handed to ``send_raw`` as bytes:
        the payload is then byte-exact (``send_raw`` encodes a str as utf-8,
        which would mangle a latin-1 file).

        Returns {remote: md5}; raises BackendError if a file did not land.
        """
        if not items:
            return {}
        result = {}
        chunks = [items[i:i + self.BATCH_FILES]
                  for i in range(0, len(items), self.BATCH_FILES)]
        for chunk in chunks:
            pending = list(chunk)
            for attempt in range(self.BATCH_ATTEMPTS):
                out = self._send_chunk(pending, settle)
                got = self._parse_markers(out)
                pending = [(d, r) for d, r in pending if r not in got]
                result.update(got)
                if not pending:
                    break
                if attempt + 1 < self.BATCH_ATTEMPTS:
                    time.sleep(2.0)
            if pending:
                raise BackendError(
                    "batch push: no md5 came back for: "
                    + ", ".join(r for _d, r in pending))
        return result

    def _send_chunk(self, chunk, settle=None):
        """Send one small batch and return the device's raw answer."""
        token = uuid.uuid4().hex[:8]
        eof = f"R7SEOF_{token}"
        chunks = []
        for data, remote in chunk:
            if not isinstance(data, bytes):
                raise BackendError(f"push_many expects bytes for {remote}")
            if "'" in remote or " " in remote:
                raise BackendError(f"unsafe path for a heredoc push: {remote!r}")
            chunks.append(
                f"cat > '{remote}' <<'{eof}'\n".encode()
                + data
                + (b"" if data.endswith(b"\n") else b"\n")
                + f"{eof}\n".encode()
                + (f"echo \"R7SMD5:{token}:{remote}:"
                   f"$(md5sum '{remote}' | cut -d' ' -f1)\"\n").encode()
            )
        script = b"".join(chunks)
        settle = self.settle if settle is None else settle
        # The device still has to write every file and answer with its md5
        # after the payload is in; give it room before the socket closes.
        settle = max(settle, 3.0 + len(script) / 5000.0)
        timeout = max(self.timeout, 30.0 + len(script) / 2000.0)
        return v.send_raw(script, settle=settle, timeout=timeout)

    @staticmethod
    def _parse_markers(out):
        """Pull {remote: md5} out of the device's answer.

        The token is part of the marker, and the device echoes the script
        back -- so a marker in the echo never carries an md5 and cannot be
        mistaken for an answer.
        """
        got = {}
        for token, remote, digest in re.findall(
                r"R7SMD5:(\w+):(\S+):([0-9a-f]{32})", out):
            got[remote] = digest
        return got

    def pull(self, remote):
        return v.pull_gzip(remote)


class _FtpClient(ftplib.FTP):
    """``ftplib.FTP`` with a settable port.

    ⚠️ ``ftplib.FTP.__init__`` connects **immediately**, and the port it
    uses is the class attribute ``FTP.port`` (21) -- read inside
    ``connect()``.  ⇒ the instance attribute has to be set *before* the
    base class runs, which is what this subclass is for.
    """

    def __init__(self, host, port, timeout):
        self.port = port
        ftplib.FTP.__init__(self, host, timeout=timeout)


# --------------------------------------------------------------------------- #
# http backend (stock device): upload-handler injection + anonymous FTP
# --------------------------------------------------------------------------- #
class HttpBackend:
    """Command execution through the upload handler's filename injection.

    The vendor's `onupload.lua` drops the uploaded file's name straight into
    a double-quoted `mv` command, and nginx runs as root -- so `$(...)`
    inside the name is executed by the shell.

    The name is the only channel, and the vendor's parser is picky about it.
    Every rule below was measured on the real box (2026-12-06); the evidence
    lives in `docs/debug/traps-and-pitfalls.md`:

      * the upload module keeps only the **basename** of the name
        => the payload cannot contain `/`;
      * the handler's Lua `trim()` deletes **every whitespace run**
        => no literal spaces, use `${IFS}`;
      * `&` and a backtick make the handler die with **HTTP 500**;
      * `\\`, `%`, `"`, `+` and blanks come back changed or truncated.

    A command therefore cannot be spelled out in the name.  It is uploaded as
    an ordinary file instead (file *content* is unrestricted), and the
    injection only has to say "run that file".
    """

    name = "http"

    def __init__(self, host=None, port=80, timeout=60.0, ftp_port=21):
        self.host = host or v.device_host()
        self.port = port
        self.timeout = timeout
        # The vendor's pure-ftpd listens on 21.  It is a parameter so that
        # the **fake stock device** (tools/r7s_fake_vendor.py) can serve it
        # on a high port -- port 21 is privileged, and a test may not bind it.
        self.ftp_port = ftp_port

    def describe(self):
        return f"http {self.host}:{self.port}/uploadfile + ftp"

    # -- internals ---------------------------------------------------------
    # Characters the vendor's parser mangles or chokes on.  `&` and a
    # backtick kill the handler (HTTP 500); the rest come back changed.
    BAD = set('&`\\"%+ \t\r\n')

    @classmethod
    def _check(cls, text):
        """Refuse a payload the vendor's parser would mangle."""
        bad = sorted(set(text) & cls.BAD)
        if bad:
            raise BackendError(
                "payload contains characters the vendor's parser mangles: "
                + " ".join(repr(c) for c in bad))
        return text

    @staticmethod
    def _layer2(template):
        """Expand the placeholders of a layer-2 command template.

        @IFS@ -> ${IFS}   whitespace that survives the vendor's trim()
        @S@   -> $(pwd)   the shell's cwd is `/`, so this yields a slash
        """
        return (template.replace("@IFS@", "${IFS}")
                        .replace("@S@", "$(pwd)"))

    def _inject_name(self, inner):
        """Wrap a layer-2 command in the vendor's injection shape."""
        self._check(inner)
        return self._check("x$(sh${IFS}-c${IFS}'" + inner + "').txt")

    def _post(self, filename, content=b""):
        """Upload one file part; the name is the injection channel."""
        self._check(filename)
        boundary = "----b" + uuid.uuid4().hex
        body = (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="files[]"; filename="{filename}"\r\n'
            f"Content-Type: application/octet-stream\r\n\r\n"
        ).encode() + content + f"\r\n--{boundary}--\r\n".encode()
        req = urllib.request.Request(
            f"http://{self.host}:{self.port}/uploadfile", data=body,
            headers={"Content-Type":
                     f"multipart/form-data; boundary={boundary}"})
        try:
            return urllib.request.urlopen(req, timeout=self.timeout).status
        except urllib.error.HTTPError as e:
            return e.code
        except urllib.error.URLError as e:
            raise BackendError(f"upload failed: {e}")

    def _inject(self, inner):
        code = self._post(self._inject_name(inner))
        if code != 200:
            raise BackendError(f"upload handler returned HTTP {code}")
        return code

    def _ftp(self):
        # ⚠️ `ftplib.FTP` always connects to port 21 and gives no way to
        #    change it at construction time (the port is the class attribute
        #    `FTP.port`, read inside `connect()`).  ⇒ set it on the instance
        #    *before* the base class connects.
        f = _FtpClient(self.host, self.ftp_port, self.timeout)
        # The vendor's pure-ftpd refuses passive mode ("425 Unable to open a
        # passive connection: Permission denied"), so every FTP client here
        # must use PORT (active mode) instead.
        f.set_pasv(False)
        f.login("anonymous", "a@b.c")
        return f

    def _ftp_get(self, path):
        f = self._ftp()
        buf = []
        try:
            f.retrbinary(f"RETR {path}", buf.append)
            return b"".join(buf)
        finally:
            try:
                f.quit()
            except Exception:
                pass

    def _ftp_del(self, path):
        try:
            f = self._ftp()
            try:
                f.delete(path)
            except Exception:
                pass
            finally:
                try:
                    f.quit()
                except Exception:
                    pass
        except Exception:
            pass

    # -- interface ---------------------------------------------------------
    def run(self, script, settle=None):
        """Run a shell script on the stock device; return its output.

        The script is uploaded as an ordinary file (file *content* is
        unrestricted -- only the *name* is parsed by the vendor), and the
        injection only has to locate that file and run it.

        The redirections live **inside** the staged script, not in the
        injection: in a POSIX shell `}` does not end a word, so `sh${f}2>err`
        is the single word `sh${f}2` and the redirect target becomes
        `/dev/null2`.  Only the staged script can use ordinary shell syntax.

        ``settle`` is accepted for symmetry with the telnet backend (which
        waits a fixed window after sending).  Here the round trip is
        request/response, so there is nothing to wait for -- it is ignored.
        """
        token = uuid.uuid4().hex[:12]
        stage = f"r7s_cmd_{token}.sh"
        out_marker = f".r7s_out_{token}"
        err_marker = f".r7s_err_{token}"

        staged = (
            "#!/bin/sh\n"
            f"exec > /user/{out_marker} 2> /user/{err_marker}\n"
            + script
            + ("\n" if not script.endswith("\n") else "")
        )
        code = self._post(stage, staged.encode("utf-8", "replace"))
        if code != 200:
            raise BackendError(f"staging upload returned HTTP {code}")

        # `${S}` is the shell's cwd ("/" -- the nginx worker runs there), so
        # it is how an absolute path is spelled without a literal `/`.
        # `WiFi*` matches the vendor's upload directory without naming its
        # non-ASCII characters.  The stdin of `sh` is closed so that a
        # missing script cannot make it wait on the telnet session forever.
        inner = self._layer2(
            "S=@S@;"
            "sh@IFS@$(ls@IFS@${S}user${S}WiFi*${S}" + stage +
            "|head@IFS@-1)<${S}dev${S}null")
        self._inject(inner)

        try:
            try:
                out = self._ftp_get(out_marker)
            except ftplib.error_perm:
                raise BackendError(
                    "the injected command produced no output marker -- it "
                    "probably died before writing anything")
            try:
                err = self._ftp_get(err_marker)
            except ftplib.error_perm:
                err = b""
        finally:
            self._ftp_del(out_marker)
            self._ftp_del(err_marker)
            self._ftp_del(f"{UPLOAD_DIR}/{stage}")
            self._ftp_del(f"{UPLOAD_DIR}/x.txt")
        if err.strip():
            out = out + b"\n[stderr]\n" + err
        return out.decode("utf-8", "replace")

    def push(self, data, remote, settle=None):
        """Upload a file and move it to `remote`; return the device-side md5."""
        base = os.path.basename(remote)
        if not base or base in (".", ".."):
            raise BackendError(f"bad remote path: {remote!r}")
        self._check(base)
        token = uuid.uuid4().hex[:12]
        marker = f".r7s_md5_{token}"

        # 1) the upload lands in the vendor's upload directory
        code = self._post(base, data)
        if code != 200:
            raise BackendError(f"upload handler returned HTTP {code}")

        # 2) move it into place and checksum it.  Every `/` of the target is
        #    spelled `${S}` so that the payload stays free of literal slashes.
        target = remote.replace("/", "${S}")
        inner = self._layer2(
            "S=@S@;"
            "mv@IFS@$(ls@IFS@${S}user${S}WiFi*${S}" + base +
            "|head@IFS@-1)@IFS@" + target + ";"
            "md5sum@IFS@" + target + ">${S}user${S}" + marker)
        self._inject(inner)

        try:
            try:
                text = self._ftp_get(marker).decode("utf-8", "replace")
            except ftplib.error_perm:
                raise BackendError(
                    "no md5 came back -- the push did not land")
        finally:
            self._ftp_del(marker)
            self._ftp_del(f"{UPLOAD_DIR}/x.txt")
            self._ftp_del(f"{UPLOAD_DIR}/{base}")
        m = re.search(r"([0-9a-f]{32})", text)
        if not m:
            raise BackendError(f"could not parse an md5 out of {text!r}")
        return m.group(1)

    def push_many(self, items, settle=None):
        """Push several files, one at a time; return {remote: md5}.

        ⚠️ **This method used to be missing** (2026-12-07) -- and that broke
        the **documented new-user path**.  The README tells a new user to
        run ``r7s_install.py --stock``, which uses *this* backend, and the
        installer pushes its 64-file staging batch through ``push_many`` ⇒
        ``AttributeError: 'HttpBackend' object has no attribute 'push_many'``
        on a stock device, where the public CI cannot see it (the CI has no
        device and no vendor web server).

        The telnet backend can put a whole batch into one session; this one
        cannot (every file needs its own upload + injection), so it loops
        over the verified single-file ``push()``.  It is slower, but it is
        the same primitive that was verified on the real device.

        ``items`` is ``[(data, remote), ...]`` -- the same contract as
        ``TelnetBackend.push_many``.
        """
        result = {}
        for data, remote in items:
            result[remote] = self.push(data, remote, settle=settle)
        return result

    def pull(self, remote):
        """Read a file back over FTP (paths are relative to the FTP root)."""
        if remote.startswith("/user/"):
            remote = remote[len("/user/"):]
        return self._ftp_get(remote)


# --------------------------------------------------------------------------- #
def pick_backend(args):
    if args.backend == "http":
        return HttpBackend(host=args.host, port=args.port)
    return TelnetBackend(host=args.host, settle=args.settle,
                         timeout=args.timeout)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--backend", choices=("telnet", "http"), default="telnet")
    ap.add_argument("--host", default=None, help="device IP (default: by MAC)")
    ap.add_argument("--port", type=int, default=80, help="http backend port")
    ap.add_argument("--settle", type=float, default=8.0)
    ap.add_argument("--timeout", type=float, default=30.0)
    ap.add_argument("--exec", dest="onecmd", default=None,
                    help="run one command and print its output")
    ap.add_argument("--script", default=None,
                    help="run a local script file verbatim (or - for stdin)")
    ap.add_argument("--push", nargs=2, metavar=("LOCAL", "REMOTE"), default=None)
    ap.add_argument("--pull", default=None, metavar="REMOTE")
    ap.add_argument("-o", "--out", default=None, help="where --pull writes")
    args = ap.parse_args()

    if not any((args.onecmd, args.script, args.push, args.pull)):
        ap.error("nothing to do: pass --exec / --script / --push / --pull")

    be = pick_backend(args)

    if args.onecmd:
        sys.stdout.write(be.run(args.onecmd + "\n"))
        return 0

    if args.script:
        if args.script == "-":
            script = sys.stdin.read()
        else:
            with open(args.script, "r") as fh:
                script = fh.read()
        sys.stdout.write(be.run(script))
        return 0

    if args.push:
        local, remote = args.push
        with open(local, "rb") as fh:
            data = fh.read()
        digest = be.push(data, remote)
        print(digest)
        return 0

    if args.pull:
        data = be.pull(args.pull)
        if args.out:
            with open(args.out, "wb") as fh:
                fh.write(data)
            print(f"{len(data)} B -> {args.out}")
        else:
            sys.stdout.buffer.write(data)
        return 0

    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except BackendError as e:
        sys.stderr.write(f"r7s_shell: {e}\n")
        sys.exit(2)
