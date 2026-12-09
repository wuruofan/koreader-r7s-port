#!/usr/bin/env python3
"""Offline tests for the **stock-device** path (the vendor's HTTP + FTP).

⛔ The public CI has neither a device nor a vendor web server ⇒ everything
   about the ``--stock`` path used to be untested until a *user* hit it on
   their device (2026-12-07: ``HttpBackend.push_many`` simply did not
   exist, and the documented command died with an ``AttributeError``).

These tests run the real ``HttpBackend`` against a **fake stock device**
(``tools/r7s_fake_vendor.py``) that speaks the vendor's two protocols:

  * the **upload handler** -- the uploaded file's *name* is the command
    channel (the vendor drops it into a double-quoted ``mv``, and nginx
    runs as root ⇒ ``$( )`` inside the name is executed);
  * the **anonymous FTP** server (the vendor's pure-ftpd), rooted at
    ``/user``.

**What they prove**: the transport round trips; the payload obeys the
vendor's parser rules; the installer's staging batch (the step that broke)
really lands; the maintenance-channel password is written byte for byte.

**What they do not prove**: that the vendor's real handler behaves exactly
like the fake.  The fake implements the rules that were *measured* on a
real box (2026-12-06) and written down in the pitfall ledger -- it is not
the vendor's source.
"""

import hashlib
import os
import shutil
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import r7s_fake_vendor as fake          # noqa: E402
import r7s_install as inst              # noqa: E402
import r7s_shell as sh                  # noqa: E402


class _FakeCase(unittest.TestCase):
    """Every test gets a fresh fake device."""

    def setUp(self):
        # The big-file path has the "device" pull from **this** Mac, and the
        # installer derives that address from the device's /24 => point it at
        # the loopback, which is the fake device's address too.
        self._old_host = os.environ.get("R7S_HOST")
        os.environ["R7S_HOST"] = "127.0.0.1"
        self.addCleanup(self._restore_host)
        self.dev = fake.FakeStockDevice().start()
        self.addCleanup(self.dev.stop)
        self.backend = sh.HttpBackend(host="127.0.0.1",
                                       port=self.dev.http_port,
                                       ftp_port=self.dev.ftp_port)

    def _restore_host(self):
        if self._old_host is None:
            os.environ.pop("R7S_HOST", None)
        else:
            os.environ["R7S_HOST"] = self._old_host

    def device_file(self, name):
        """Read a file out of the fake device's /user."""
        with open(self.dev.ftp_path(name), "rb") as fh:
            return fh.read()

    def device_path(self, path):
        """Where a device path (e.g. /tmp/ko-port/x) lives in the fake."""
        return self.dev.device_path(path)


# --------------------------------------------------------------------------- #
class TestVendorRules(_FakeCase):
    """The upload handler's rules (measured on a real box, 2026-12-06)."""

    def test_only_the_basename_survives(self):
        status, _ = self.dev.upload("dir/evil.sh", b"x")
        self.assertEqual(status, 200)
        self.assertTrue(os.path.isfile(
            self.dev.ftp_path(fake.UPLOAD_DIR + "/evil.sh")))

    def test_whitespace_is_trimmed_away(self):
        """The handler's Lua trim() deletes every whitespace run."""
        status, _ = self.dev.upload("a b.sh", b"x")
        self.assertEqual(status, 200)
        self.assertTrue(os.path.isfile(
            self.dev.ftp_path(fake.UPLOAD_DIR + "/ab.sh")))

    def test_ampersand_kills_the_handler(self):
        """`&` makes the vendor's handler die with HTTP 500."""
        status, _ = self.dev.upload("x&y.sh", b"x")
        self.assertEqual(status, 500)

    def test_a_backtick_kills_the_handler(self):
        status, _ = self.dev.upload("x`y.sh", b"x")
        self.assertEqual(status, 500)

    def test_the_backend_refuses_a_payload_the_handler_would_mangle(self):
        """The backend checks the payload *before* it goes out."""
        with self.assertRaises(sh.BackendError):
            self.backend._post("bad name&.sh", b"x")

    # -- T-19: the one vendor rule the fake device does NOT emulate ---------
    #
    #   `\` `%` `"` `+` get rewritten or truncated by the vendor's parser
    #   (measured 2026-12-06, one example each -- see docs/traps-and-pitfalls.md
    #   T-19).  The general rule is unknown, so the fake device does not
    #   pretend to reproduce it.
    #
    #   What keeps that honest is the **client**: `HttpBackend.BAD` refuses
    #   every one of those characters, so no payload we actually send can be
    #   mangled.  These tests are the proof of that -- the gap is bounded by
    #   a test instead of by a comment.
    UNSAFE = '\\%"+ \t\r\n&`'

    def test_every_mangled_character_is_refused_by_the_backend(self):
        for ch in self.UNSAFE:
            with self.subTest(ch=ch):
                with self.assertRaises(sh.BackendError):
                    self.backend._post(f"x{ch}y.sh", b"x")

    def test_the_characters_the_vendor_keeps_intact_still_go_through(self):
        """T-19's "kept as is" group must not be blocked by the client."""
        for ch in ";'$(){}|*?#=:,[]^<>~!@":
            with self.subTest(ch=ch):
                self.backend._check(f"x{ch}y.sh")     # must not raise


# --------------------------------------------------------------------------- #
class TestHttpRoundTrip(_FakeCase):
    """The four transport primitives, end to end."""

    def test_run_returns_stdout(self):
        self.assertEqual(self.backend.run("echo hello\n"), "hello\n")

    def test_run_keeps_stderr_separate(self):
        out = self.backend.run("echo out; echo err >&2\n")
        self.assertIn("out", out)
        self.assertIn("[stderr]", out)
        self.assertIn("err", out)

    def test_run_survives_a_script_that_fails(self):
        """A non-zero exit must not hang the channel."""
        out = self.backend.run("echo before; exit 3; echo after\n")
        self.assertIn("before", out)

    def test_push_reports_the_device_side_md5(self):
        data = b"payload-bytes\n"
        want = hashlib.md5(data).hexdigest()
        self.assertEqual(self.backend.push(data, "/user/hello.txt"), want)
        self.assertEqual(self.device_file("hello.txt"), data)

    def test_push_many_reports_every_file(self):
        """⛔ This method was missing until 2026-12-07 -- and the
        documented new-user command needs it."""
        items = [(b"one\n", "/user/a.txt"), (b"two\n", "/user/b.txt")]
        got = self.backend.push_many(items)
        self.assertEqual(set(got), {"/user/a.txt", "/user/b.txt"})
        for data, remote in items:
            self.assertEqual(got[remote],
                             hashlib.md5(data).hexdigest())
        self.assertEqual(self.device_file("a.txt"), b"one\n")

    def test_pull_reads_a_file_back(self):
        self.backend.push(b"round trip\n", "/user/rt.txt")
        self.assertEqual(self.backend.pull("/user/rt.txt"), b"round trip\n")

    def test_a_device_script_sees_the_devices_paths(self):
        """A staged script runs on the "device" and can write there."""
        out = self.backend.run(
            "echo x > /user/script-made-this; cat /user/script-made-this\n")
        self.assertIn("x", out)
        self.assertEqual(self.device_file("script-made-this"), b"x\n")


# --------------------------------------------------------------------------- #
class TestBackdoorPasswordOverHttp(_FakeCase):
    """The maintenance channel's password, over the **stock** backend.

    ⚠️ The password has to be written **before the first boot** (the
    wrapper picks telnetd's login program at boot time).  The stock path is
    the one every new user takes ⇒ this has to work over HTTP too.
    """

    def test_the_password_lands_byte_for_byte(self):
        pw = "a b'c$d"
        ok = inst.write_backdoor_pass(self.backend, pw,
                                       say=lambda m: None,
                                       path="/user/r7s_backdoor.pass")
        self.assertTrue(ok)
        self.assertEqual(self.device_file("r7s_backdoor.pass"),
                         pw.encode("utf-8"))

    def test_the_password_file_is_not_world_readable(self):
        inst.write_backdoor_pass(self.backend, "secret",
                                  say=lambda m: None,
                                  path="/user/r7s_backdoor.pass")
        mode = os.stat(self.dev.ftp_path("r7s_backdoor.pass")).st_mode
        self.assertEqual(mode & 0o077, 0, "the password file must be 0600")

    def test_a_short_write_is_refused(self):
        """A half-written password file must not be left behind."""
        broken = sh.HttpBackend(host="127.0.0.1", port=self.dev.http_port,
                                 ftp_port=self.dev.ftp_port)
        broken.run = lambda script, settle=None: "3\n"
        with self.assertRaises(sh.BackendError):
            inst.write_backdoor_pass(broken, "a b'c$d",
                                      say=lambda m: None,
                                      path="/user/r7s_backdoor.pass")


# --------------------------------------------------------------------------- #
class TestStagingBatch(_FakeCase):
    """The installer's staging batch -- the step that broke on 2026-12-07.

    It pushes the port layer (device adapter + scripts) and the fonts in
    **one batch**; on the stock backend that batch goes through
    ``HttpBackend.push_many``.
    """

    def test_the_port_layer_lands_as_one_batch(self):
        staged = tempfile.mkdtemp(prefix="r7s-fake-stage.")
        self.addCleanup(shutil.rmtree, staged, True)
        names = inst.stage_port_files(staged, [])
        self.assertGreater(len(names), 5, "the port layer should not be empty")
        items = []
        for name in names:
            if name.endswith("/"):
                continue
            local = os.path.join(staged, name)
            items.append((local, f"{inst.STAGE_DIR}/{name}",
                          inst.md5_file(local)))
        pusher = inst.Pusher(self.backend)
        self.addCleanup(pusher._stop_http)      # the Mac-side HTTP server
        # The installer creates the staging directory before it pushes into
        # it (the device's /tmp is a ramdisk) -- do the same here.
        self.backend.run(f"rm -rf {inst.STAGE_DIR}; "
                         f"mkdir -p {inst.STAGE_DIR}\n")
        pusher.push_batch(items)          # raises on any md5 mismatch
        for name in names:
            if name.endswith("/"):
                continue
            self.assertTrue(
                os.path.isfile(self.device_path(
                    f"{inst.STAGE_DIR}/{name}")),
                f"{name} did not land on the device")

    def test_a_wrong_expectation_is_caught(self):
        """A truncated payload must be caught here, not three steps later."""
        local = os.path.join(tempfile.mkdtemp(prefix="r7s-fake-one."),
                             "x.txt")
        with open(local, "wb") as fh:
            fh.write(b"hello\n")
        pusher = inst.Pusher(self.backend)
        with self.assertRaises(sh.BackendError):
            pusher.push_batch([(local, "/user/x.txt", "0" * 32)])


if __name__ == "__main__":
    unittest.main(verbosity=2)
