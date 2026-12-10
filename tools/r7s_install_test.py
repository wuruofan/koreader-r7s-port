#!/usr/bin/env python3
"""Offline tests for the one-click installer (no device needed).

    python3 tools/r7s_install_test.py

What is locked here
-------------------
  * the manifest parses -- including the rows that have **seven** columns
    (the userpatch rows carry an extra sub-column) and the TSV header row;
  * every row lands in exactly one bucket: file / fonts / stage / marker /
    manual, so the installer never pushes something it does not carry;
  * the md5 expectations are right: the wired reader.lua has its own
    expectation, the fonts are checked file by file, the markers are not
    files at all;
  * a dry run must **not** need the device to be reachable;
  * the **batch push** (2026-11-13): one telnet session carries many files,
    each with its own md5 marker; the big files travel as detached HTTP
    downloads; and a font the device already has byte for byte is not
    carried again.
"""

import hashlib
import os
import re
import subprocess
import sys
import tempfile
import unittest
import contextlib
import io

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import r7s_install as inst  # noqa: E402
import r7s_shell as sh  # noqa: E402


class FakeBackend:
    """A channel that never touches the network.

    It knows the md5 of the files it "has" and answers md5sum queries
    accordingly -- enough for the installer's planning logic.
    """

    def __init__(self, files=None):
        self.files = dict(files or {})      # path -> md5
        self.scripts = []                   # every script that was run
        self.push_many_calls = []           # [[(remote, bytes), ...], ...]

    def describe(self):
        return "fake"

    def run(self, script, **kw):
        self.scripts.append(script)
        out = []
        # Answer every `md5sum '...'` in the script -- both the batch form
        # (`md5sum 'a' 'b'`) and the chained form the installer uses for
        # the atomic replace (`... && md5sum 'a'`).
        for group in re.finditer(r"md5sum ((?:'[^']*'\s*)+)", script):
            for path in re.findall(r"'([^']*)'", group.group(1)):
                if path in self.files:
                    out.append(f"{self.files[path]}  {path}")
        # The device echoes the rc of the command before it: `touch X; echo rc=$?`
        # prints "rc=0".  The fake has to answer that too, or every call that
        # checks its own rc (the boot markers, the remount) looks like a
        # failure.
        if "echo rc=$?" in script:
            out.append("rc=0")
        return "\n".join(out) + "\n"

    def push(self, data, remote, settle=None):
        self.push_many_calls.append([(data, remote)])
        return self.files.get(remote, hashlib.md5(data).hexdigest())

    def push_many(self, items, settle=None):
        self.push_many_calls.append(list(items))
        return {remote: self.files.get(remote, hashlib.md5(data).hexdigest())
                for data, remote in items}


class TestManifest(unittest.TestCase):
    def setUp(self):
        self.rows = inst.read_manifest()

    def test_manifest_is_not_empty(self):
        self.assertGreater(len(self.rows), 30)

    def test_header_row_is_not_a_row(self):
        for r in self.rows:
            self.assertNotEqual(r["kind"], "类别")

    def test_every_row_has_the_fields(self):
        for r in self.rows:
            self.assertTrue(r["dst"], r)
            self.assertTrue(r["how"], r)
            self.assertTrue(r["state"], r)

    def test_state_is_the_last_column(self):
        """The userpatch rows have 7 columns; the state is the last one."""
        by_dst = {r["dst"]: r for r in self.rows}
        row = by_dst.get("/user/koreader/patches/2-r7s-settings.lua")
        self.assertIsNotNone(row)
        self.assertEqual(row["state"], "ok")
        self.assertEqual(row["how"], "apply")
        self.assertEqual(row["kind"], "deploy")

    def test_chooser_patch_is_skipped_with_a_reason(self):
        by_dst = {r["dst"]: r for r in self.rows}
        row = by_dst.get("/user/koreader/patches/2-r7s-chooser.lua")
        self.assertIsNotNone(row)
        self.assertEqual(row["state"], "skip")
        self.assertIn("弹两次", row["state_note"])


class TestClassification(unittest.TestCase):
    def setUp(self):
        self.rows = inst.read_manifest()
        self.by_dst = {r["dst"]: r for r in self.rows}

    def test_repo_files_are_files(self):
        row = self.by_dst["/user/koreader/frontend/device/r7s/device.lua"]
        self.assertEqual(inst.row_class(row), "file")
        self.assertTrue(inst.repo_path(row["src"]))

    def test_fonts_are_their_own_bucket(self):
        row = self.by_dst["/user/koreader/fonts/"]
        self.assertEqual(inst.row_class(row), "fonts")

    def test_markers_are_not_files(self):
        row = self.by_dst["/user/r7s_wave_policy"]
        self.assertEqual(inst.row_class(row), "marker")

    def test_the_runtime_tree_is_the_tree_bucket(self):
        """The official package is no longer "manual".

        It used to be, because the installer never touched it -- the user
        had to run make-dist.sh by hand and then push the tree themselves.
        Since 2026-12-06 the installer builds it, pushes it and audits it,
        so it has its own bucket.
        """
        row = self.by_dst["/user/koreader/"]
        self.assertEqual(inst.row_class(row), "tree")

    def test_wired_reader_lua_is_manual_but_audited(self):
        row = self.by_dst["/user/koreader/reader.lua"]
        self.assertEqual(inst.row_class(row), "manual")
        # ... and it still has an md5 expectation of its own
        self.assertEqual(
            inst.SPECIAL_EXPECT["/user/koreader/reader.lua"],
            "adc3e7c6eacf6f624599d2c8457c1fc1")


class TestExpectations(unittest.TestCase):
    def test_special_expect_matches_the_device_copy(self):
        dev = os.path.join(ROOT, "artifacts", "logs",
                           "r7s-reader-lua-device-20261104.lua")
        if not os.path.exists(dev):
            self.skipTest("device留证不在仓库里")
        self.assertEqual(inst.md5_file(dev),
                         inst.SPECIAL_EXPECT["/user/koreader/reader.lua"])


class TestBatchPush(unittest.TestCase):
    """The batch push (2026-11-13).

    One telnet round trip costs 6-12 s on this link, and the first real
    install pushed ~60 files one by one: ten minutes of round trips before
    it even reached the files that needed changing.
    """

    @staticmethod
    def _fake_device(answer=True):
        """Stand in for the device: echo the payload, then answer the markers."""
        def send_raw(script, settle=6.0, timeout=25.0):
            text = script.decode("latin-1")
            token = re.search(r"R7SEOF_(\w+)", text).group(1)
            out = [text]                      # the device echoes the payload
            if answer:
                for m in re.finditer(r"R7SMD5:" + token + r":(\S+):", text):
                    out.append(f"R7SMD5:{token}:{m.group(1)}:" + "0" * 32)
            return "\n".join(out)
        return send_raw

    def test_one_heredoc_and_one_marker_per_file(self):
        captured = {}

        def send_raw(script, settle=6.0, timeout=25.0):
            captured["script"] = script
            return self._fake_device()(script, settle, timeout)

        original = sh.v.send_raw
        sh.v.send_raw = send_raw
        try:
            be = sh.TelnetBackend(host="192.0.2.1")
            got = be.push_many([(b"alpha\n", "/tmp/ko-port/a.lua"),
                                (b"beta\n", "/tmp/ko-port/b.lua")])
        finally:
            sh.v.send_raw = original

        text = captured["script"].decode("latin-1")
        self.assertIn("cat > '/tmp/ko-port/a.lua' <<'", text)
        self.assertIn("cat > '/tmp/ko-port/b.lua' <<'", text)
        self.assertIn("alpha", text)
        self.assertIn("beta", text)
        # both files come back with their own md5
        self.assertEqual(sorted(got), ["/tmp/ko-port/a.lua", "/tmp/ko-port/b.lua"])
        for digest in got.values():
            self.assertRegex(digest, r"^[0-9a-f]{32}$")

    def test_a_file_that_did_not_land_is_an_error(self):
        original = sh.v.send_raw
        sh.v.send_raw = self._fake_device(answer=False)
        try:
            be = sh.TelnetBackend(host="192.0.2.1")
            with self.assertRaises(sh.BackendError):
                be.push_many([(b"alpha\n", "/tmp/ko-port/a.lua")])
        finally:
            sh.v.send_raw = original

    def test_the_payload_is_bytes_not_utf8_text(self):
        """A latin-1 file must not be mangled by a utf-8 round trip."""
        captured = {}

        def send_raw(script, settle=6.0, timeout=25.0):
            captured["script"] = script
            return self._fake_device()(script, settle, timeout)

        original = sh.v.send_raw
        sh.v.send_raw = send_raw
        try:
            be = sh.TelnetBackend(host="192.0.2.1")
            be.push_many([(b"\xe4\xb8\xad\xe6\x96\x87\n", "/tmp/ko-port/c.lua")])
        finally:
            sh.v.send_raw = original
        self.assertIn("中文".encode("utf-8"), captured["script"])

    def test_small_files_go_in_one_session_and_big_ones_over_http(self):
        be = FakeBackend()
        pusher = inst.Pusher(be)
        http_calls = []
        pusher._push_http_batch = lambda items: (http_calls.append(items), {})[1]
        with tempfile.TemporaryDirectory() as d:
            small = os.path.join(d, "a.lua")
            big = os.path.join(d, "b.lua")
            with open(small, "wb") as fh:
                fh.write(b"x" * 100)
            with open(big, "wb") as fh:
                fh.write(b"x" * (9 * 1024))
            pusher.push_batch([(small, "/tmp/ko-port/a.lua", None),
                               (big, "/tmp/ko-port/b.lua", None)])
        # one telnet session for the small file ...
        self.assertEqual(len(be.push_many_calls), 1)
        self.assertEqual(len(be.push_many_calls[0]), 1)
        self.assertEqual(be.push_many_calls[0][0][1], "/tmp/ko-port/a.lua")
        # ... and one HTTP batch for the big one
        self.assertEqual(len(http_calls), 1)
        self.assertEqual(http_calls[0][0][1], "/tmp/ko-port/b.lua")


class TestFontStaging(unittest.TestCase):
    """The four CJK fonts are 31.4 MB -- they must not travel every time."""

    def setUp(self):
        self.font_dir = os.path.join(ROOT, "build", "r7s", "koreader-port", "fonts")
        self.names = sorted(f for f in os.listdir(self.font_dir)
                            if f.endswith(".ttf"))
        self.digests = {f: inst.md5_file(os.path.join(self.font_dir, f))
                        for f in self.names}

    def test_the_device_has_every_font_byte_for_byte(self):
        be = FakeBackend({inst.FONT_DIR + f: d for f, d in self.digests.items()})
        need, skipped = inst.fonts_to_stage(be)
        self.assertEqual(need, [])
        self.assertEqual(skipped, len(self.names))

    def test_a_missing_font_is_staged(self):
        be = FakeBackend()
        need, skipped = inst.fonts_to_stage(be)
        self.assertEqual(need, self.names)
        self.assertEqual(skipped, 0)

    def test_a_differing_font_is_staged(self):
        be = FakeBackend({inst.FONT_DIR + f: "0" * 32 for f in self.names})
        need, skipped = inst.fonts_to_stage(be)
        self.assertEqual(need, self.names)
        self.assertEqual(skipped, 0)

    def test_the_stage_has_no_font_dir_when_none_are_needed(self):
        with tempfile.TemporaryDirectory() as d:
            staged = inst.stage_port_files(d, [])
            self.assertNotIn("fonts/", staged)
            self.assertFalse(os.path.exists(os.path.join(d, "fonts")))

    def test_the_stage_carries_only_the_needed_fonts(self):
        with tempfile.TemporaryDirectory() as d:
            staged = inst.stage_port_files(d, self.names[:1])
            self.assertIn("fonts/", staged)
            got = sorted(os.listdir(os.path.join(d, "fonts")))
            self.assertEqual(got, self.names[:1])


class TestScriptReplace(unittest.TestCase):
    """The guard is the life channel (AGENTS.md 0.1) -- replacing it is the
    most dangerous thing the installer does."""

    def test_a_big_script_does_not_go_through_the_heredoc(self):
        """The 134 KB guard never made it through the telnet heredoc."""
        be = FakeBackend()
        pusher = inst.Pusher(be)
        http_calls = []
        pusher._push_http_batch = lambda items: (http_calls.append(items), {})[1]
        with tempfile.TemporaryDirectory() as d:
            big = os.path.join(d, "guard.sh")
            with open(big, "wb") as fh:
                fh.write(b"x" * (64 * 1024))
            try:
                pusher.push_script(big, "/user/r7s_net_guard.sh")
            except sh.BackendError:
                pass          # the fake device cannot replace anything
        # the payload went over HTTP, not through the heredoc
        self.assertEqual(len(http_calls), 1)
        self.assertEqual(http_calls[0][0][1], "/user/r7s_net_guard.sh.new")
        self.assertEqual(len(be.push_many_calls), 0)

    def test_a_small_script_uses_the_heredoc(self):
        be = FakeBackend()
        pusher = inst.Pusher(be)
        http_calls = []
        pusher._push_http_batch = lambda items: (http_calls.append(items), {})[1]
        with tempfile.TemporaryDirectory() as d:
            small = os.path.join(d, "probe.sh")
            with open(small, "wb") as fh:
                fh.write(b"#!/bin/sh\n")
            try:
                pusher.push_script(small, "/user/r7s_pwr_probe.sh")
            except sh.BackendError:
                pass
        self.assertEqual(len(http_calls), 0)
        self.assertEqual(len(be.push_many_calls), 1)
        self.assertEqual(be.push_many_calls[0][0][1],
                         "/user/r7s_pwr_probe.sh.new")

    def test_the_replace_is_one_round_trip_and_keeps_the_order(self):
        """`sh -n` first: a syntax error must replace nothing."""
        be = FakeBackend()
        pusher = inst.Pusher(be)
        with tempfile.TemporaryDirectory() as d:
            small = os.path.join(d, "probe.sh")
            with open(small, "wb") as fh:
                fh.write(b"#!/bin/sh\n")
            try:
                pusher.push_script(small, "/user/r7s_pwr_probe.sh")
            except sh.BackendError:
                pass
        # one run() for the replace (the fake device cannot replace anything,
        # so a rollback run may follow -- the replace itself is the first)
        self.assertGreaterEqual(len(be.scripts), 1)
        script = be.scripts[0]
        self.assertLess(script.index("sh -n"), script.index("mv "))
        self.assertLess(script.index("mv "), script.index("md5sum"))
        self.assertIn("chmod 755", script)
        self.assertIn(".bak-", script)


class TestOneClick(unittest.TestCase):
    """What "one click" has to mean (2026-12-06).

    Three things used to be missing, and each of them broke a fresh
    install:

      * the KOReader runtime was never built or pushed -- the user had to
        run make-dist.sh by hand, and without it the port files landed on
        a device with no KOReader at all;
      * the WeRead plugin was never fetched -- apply.sh can install it, but
        only if the zip is staged, and nothing staged it;
      * the tree was pushed as ~1000 individual files, which is hopeless
        over telnet.
    """

    def test_ensure_dist_builds_when_the_tree_is_missing(self):
        """No tree -> make-dist.sh is called; its failure is not fatal."""
        calls = []
        dist = os.path.join(ROOT, "build", "r7s", "dist", "koreader")
        marker = os.path.join(dist, "luajit")
        had_tree = os.path.isfile(marker)
        saved = None
        if had_tree:
            # move the real tree aside so the "not built yet" path is taken
            import shutil
            saved = marker + ".r7s-test-saved"
            shutil.move(marker, saved)

        def fake_run(cmd, **kw):
            calls.append(cmd)
            os.makedirs(dist, exist_ok=True)
            open(marker, "w").close()
            return subprocess.CompletedProcess(cmd, 0, "ok", "")

        orig = subprocess.run
        subprocess.run = fake_run
        try:
            out = inst.ensure_dist(say=lambda *a: None)
        finally:
            subprocess.run = orig
            if os.path.isfile(marker):
                os.unlink(marker)
            if saved:
                import shutil
                shutil.move(saved, marker)
        self.assertTrue(any("make-dist.sh" in " ".join(c) for c in calls),
                        "make-dist.sh was not called")
        self.assertIsNotNone(out)

    def test_ensure_dist_does_not_rebuild_an_existing_tree(self):
        dist = os.path.join(ROOT, "build", "r7s", "dist", "koreader")
        if not os.path.isfile(os.path.join(dist, "luajit")):
            self.skipTest("the tree is not built in this checkout")
        calls = []
        orig = subprocess.run
        subprocess.run = lambda cmd, **kw: calls.append(cmd)
        try:
            inst.ensure_dist(say=lambda *a: None)
        finally:
            subprocess.run = orig
        self.assertEqual(calls, [], "an existing tree must not be rebuilt")

    def test_fetch_weread_stages_the_zip_and_the_pin(self):
        """The plugin fetch puts both files where apply.sh looks for them."""
        stage = tempfile.mkdtemp(prefix="r7s-test-stage.")
        try:
            ok = inst.fetch_weread(stage, say=lambda *a: None)
            names = os.listdir(stage)
        finally:
            import shutil
            shutil.rmtree(stage, ignore_errors=True)
        if not ok:
            self.skipTest("the plugin download failed (no network?)")
        self.assertTrue(any(n.startswith("weread.koplugin-v")
                            and n.endswith(".zip") for n in names), names)
        self.assertIn("weread.pin", names)

    def test_the_runtime_tree_is_pushed_as_one_archive(self):
        """~1000 files must not travel one by one over telnet.

        The tree goes out as **one tarball** whose archive holds a single
        top-level directory ("koreader/..."), so the device can unpack it
        with ``tar xzf /tmp/koreader.tgz -C /user`` and land it in
        /user/koreader.

        ⚠️ **The argv order is a trap.**  ``tar tzf -C DIR NAME`` makes
        ``-f`` swallow ``-C`` as the archive name and dies with
        "Error opening archive: Failed to open '-C'".  The archive name
        has to follow ``-f``; ``-C`` has to come *after* it.

        This test packs a tiny tree with the exact argv the installer
        uses, so a wrong order fails here instead of on the device.
        """
        tmp = tempfile.mkdtemp(prefix="r7s-test-tar.")
        try:
            src = os.path.join(tmp, "dist", "koreader")
            os.makedirs(os.path.join(src, "frontend"))
            luajit = os.path.join(src, "luajit")
            with open(luajit, "w") as fh:
                fh.write("#!/bin/sh\n")
            os.chmod(luajit, 0o755)
            with open(os.path.join(src, "frontend", "x.lua"), "w") as fh:
                fh.write("-- x\n")
            tgz = os.path.join(tmp, "koreader.tgz")
            # the very argv push_koreader_tree() builds
            proc = subprocess.run(["tar", "czf", tgz, "-C",
                                   os.path.join(tmp, "dist"), "koreader"],
                                  capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr[-300:])
            listing = subprocess.run(["tar", "tzf", tgz],
                                     capture_output=True, text=True)
            self.assertEqual(listing.returncode, 0, listing.stderr[-300:])
            verbose = subprocess.run(["tar", "tvzf", tgz],
                                     capture_output=True, text=True)
        finally:
            import shutil
            shutil.rmtree(tmp, ignore_errors=True)
        tops = {ln.split("/")[0] for ln in listing.stdout.splitlines() if ln}
        self.assertEqual(tops, {"koreader"},
                         "the archive must hold exactly one top-level dir")
        # the executable bit must survive -- that is the whole reason we
        # use tar and not zip (luajit / fbink / the .so files must run)
        self.assertIn("-rwxr-xr-x", verbose.stdout, verbose.stdout)

    def test_the_installer_packs_the_tree_with_that_exact_argv(self):
        """Lock the pack command to the argv the test above exercises."""
        with open(os.path.join(ROOT, "tools", "r7s_install.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        body = src.split("def push_koreader_tree", 1)[1]
        body = body.split("\ndef ", 1)[0]
        self.assertIn('"czf", tgz, "-C", os.path.dirname(dist), "koreader"',
                      body,
                      "the pack argv must stay: -f takes the archive name, "
                      "-C comes after it")

    def test_the_tree_is_never_wiped(self):
        """⛔ The install must not delete the user's own files.

        /user/koreader/data holds the **user-generated** files: the
        downloaded dictionaries (data/dict), the OCR models
        (data/tessdata), the user's own userpatches (data/patches) and
        cr3.ini.  On the real device that directory is 8.6 MB.
        A "replace the tree" implementation would delete them.

        The books live outside the tree (/user/书城下载, /user/BaiduNetDisk),
        so those were never at risk -- but the dictionaries were.
        """
        with open(os.path.join(ROOT, "tools", "r7s_install.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        body = src.split("def push_koreader_tree", 1)[1]
        body = body.split("\ndef ", 1)[0]
        self.assertNotIn("rm -rf /user/koreader", body,
                         "the install must not delete /user/koreader")
        self.assertNotIn("mv /user/koreader /user/koreader.old", body,
                         "the install must not swap the tree out")
        # it must unpack *over* the tree instead
        self.assertIn("tar xzf /tmp/koreader.tgz -C /user", body)

    def test_an_existing_version_is_not_pushed_again(self):
        """Same version on the device ⇒ nothing to do (re-install is cheap)."""
        with open(os.path.join(ROOT, "tools", "r7s_install.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        body = src.split("def push_koreader_tree", 1)[1]
        body = body.split("\ndef ", 1)[0]
        self.assertIn("git-rev", body,
                      "the version stamp must decide whether to push")
        self.assertIn("already on the device", body)


class TestMarkerAndRetry(unittest.TestCase):
    def test_the_echoed_command_is_not_an_answer(self):
        """⛔ The device echoes every command it runs.

        A plain ``"MARKER" in out`` matches the echo of ``echo MARKER``.
        On the real device (2026-12-07) that made the guard's supervisor
        check call a **live** supervisor "missing" (pid 1415) and the
        install aborted for no reason.
        """
        # the real answer: the marker owns its line
        self.assertTrue(
            inst.v.has_marker("/ # echo R7S_NOSUP\r\nR7S_NOSUP\r\n/ # ",
                              "R7S_NOSUP"))
        # the echo of the command that would print it: not an answer
        self.assertFalse(
            inst.v.has_marker(
                '/ # if [ "$SUP" = 0 ]; then echo R7S_NOSUP; exit 0; fi\r\n/ # ',
                "R7S_NOSUP"))
        self.assertFalse(
            inst.v.has_marker("/ # echo REPLACED\r\n/ # ", "REPLACED"))

    def test_a_lost_download_is_issued_again(self):
        """A download the server dropped must be re-issued, not waited for.

        Real device (2026-12-07): the Mac's HTTP server dropped 10 of 24
        parallel requests ("wget: no response from server" -- its listen
        backlog is 5).  Waiting longer never helps; asking again does.
        """
        digest = "a" * 32

        class FakeBackend:
            def __init__(self):
                self.landed = set()

            def run(self, script, settle=None):
                return "".join("%s  %s\n" % (digest, p)
                               for p in sorted(self.landed))

        backend = FakeBackend()
        reissued = []

        def reissue(missing):
            reissued.append(list(missing))
            backend.landed.update(missing)        # the retry works

        entries = [("/tmp/ko-port/x.zip", digest, 910252)]
        got = inst.Pusher(backend)._await_downloads(entries, reissue=reissue)
        self.assertEqual(len(reissued), 1, "the lost file was not re-issued")
        self.assertEqual(reissued[0], ["/tmp/ko-port/x.zip"])
        self.assertEqual(got["/tmp/ko-port/x.zip"], digest)

    def test_the_http_burst_stays_inside_the_servers_backlog(self):
        """⛔ 12 parallel downloads overflowed the server's backlog (5).

        The burst must stay small, and the server must have a backlog
        that can take it.
        """
        self.assertLessEqual(inst.Pusher.HTTP_CONCURRENCY, 4)
        httpd = os.path.join(ROOT, "tools", "r7s_httpd.py")
        with open(httpd, encoding="utf-8") as fh:
            src = fh.read()
        self.assertIn("request_queue_size", src,
                      "the server must raise the listen backlog")
        self.assertNotIn('"-m", "http.server"', src)


    def test_the_prune_deletes_the_old_backups_not_the_new_ones(self):
        """⛔ `ls | sed '3,$d' | while read; do rm` deletes the NEWEST two.

        ``sed '3,$d'`` *prints* lines 1..2 (it deletes 3..end from its own
        output) ⇒ the loop downstream deleted exactly the two newest
        backups, and every fresh backup was gone minutes later.
        Real device, 2026-12-07.
        """
        with open(os.path.join(ROOT, "tools", "r7s_install.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        body = src.split("def prune_old_backups", 1)[1]
        body = body.split("\ndef ", 1)[0]
        self.assertIn("sed -n '3,$p'", body,
                      "the prune must print (and delete) the OLD backups")
        self.assertNotIn("| sed '3,$d'", body,
                         "'3,$d' prints the two NEWEST -- the loop deletes "
                         "what it reads")

    def test_the_prune_covers_every_backup_spelling(self):
        """⛔ Three spellings pile up, and only one of them was pruned.

        ``<file>.bak-pre<stamp>`` is the installer's own rollback point,
        ``<file>.bak-<md5[:4]>`` comes from push_script, and
        ``<file>.bak.<something>`` are the older hand-made variants.
        Pruning only the first left the other two growing forever.

        ⚠️ The exact name ``<file>.bak`` must NOT be pruned: for the guard
        that is the restore point the rollback watchdog rewrites from.
        """
        with open(os.path.join(ROOT, "tools", "r7s_install.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        body = src.split("def prune_old_backups", 1)[1]
        body = body.split("\ndef ", 1)[0]
        self.assertIn('.bak-pre*', body)
        self.assertIn('.bak-*', body)
        self.assertIn('.bak.*', body)
        # the exact ".bak" must not be in any glob
        self.assertNotIn('.bak"', body)
        self.assertNotIn('.bak ', body)

    def test_a_missing_target_cannot_cancel_the_other_backups(self):
        """⛔ A line ending in `&&` chains into the next line.

        All 41 backup commands became ONE `&&` chain ⇒ a target that is
        not on the device silently cancelled every backup after it.
        The commands must not end with `&&`, and they must be fed by a
        heredoc (the device wraps at 80 columns, and a wrapped command
        line becomes two commands).
        """
        with open(os.path.join(ROOT, "tools", "r7s_install.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        body = src.split("def install(", 1)[1]
        body = body.split("\ndef ", 1)[0]
        self.assertIn("R7SBAK", body,
                      "each backup must say so, so the count can be checked")
        self.assertIn("done <<'R7SEOF'", body,
                      "the paths must be fed by a heredoc, one per line")
        self.assertNotIn("&& echo 'R7SBAK {dst}';", body,
                         "a line ending in `&&` continues into the next one")


class TestBackendInterface(unittest.TestCase):
    """⛔ 装机器用到的后端方法，**两个后端都得有**。

    2026-12-07: 公开文档教新用户跑 ``r7s_install.py --stock`` ⇒ 走
    **HTTP 后端**；而 ``HttpBackend`` **没有 ``push_many``** ⇒ 装机在
    「推 64 个暂存文件」那一步直接 AttributeError。
    公开 CI 抓不到：它没有设备，也没有厂商 web server。
    ⇒ 这条接口清单要写进单测，离线就能抓。
    """

    # 装机器（与工具链）在这两个后端上用到的全部方法
    NEEDED = ("describe", "run", "push", "push_many", "pull")

    def test_both_backends_expose_the_interface(self):
        import r7s_shell as sh
        for cls in (sh.TelnetBackend, sh.HttpBackend):
            for name in self.NEEDED:
                self.assertTrue(hasattr(cls, name),
                                f"{cls.__name__} has no {name}() -- the "
                                f"documented '--stock' path would die on it")

    def test_the_installer_only_calls_methods_that_exist(self):
        """Every ``backend.<method>(`` in the installer must be in NEEDED."""
        import re
        with open(os.path.join(ROOT, "tools", "r7s_install.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        used = set(re.findall(r"backend\.([a-z_]+)\(", src))
        for name in sorted(used):
            self.assertIn(name, self.NEEDED,
                          f"the installer calls backend.{name}() -- no "
                          f"backend is required to have it")


class TestBackdoorPassword(unittest.TestCase):
    """⚠️ The password has to be written **before the first boot**.

    The wrapper picks telnetd's login program at boot time ⇒ a password
    written after the install leaves a **passwordless root shell** on
    2323 until the next reboot.  The installer writes it during the
    install so the very first boot already asks for a password.

    Measured on the real device (2026-12-07): a password with a space, a
    single quote and a ``$`` is written byte for byte and the login
    program accepts it (and rejects a wrong one).
    """

    class _FakeBackend:
        def __init__(self):
            self.script = ""

        def run(self, script, settle=None):
            self.script = script
            return "7\n"

    def test_the_password_is_written_verbatim(self):
        backend = self._FakeBackend()
        pw = "a b'c$d"
        ok = inst.write_backdoor_pass(backend, pw, say=lambda m: None,
                                       path="/tmp/x.pass")
        self.assertTrue(ok)
        # the password is inside single quotes, with ' escaped the shell way
        self.assertIn("'a b'\\''c$d'", backend.script)
        # printf '%s' (no newline) -- the login program compares verbatim
        self.assertIn("printf '%s'", backend.script)
        self.assertIn("/tmp/x.pass", backend.script)

    def test_a_short_write_is_refused(self):
        """A half-written password file must not be left behind."""
        backend = self._FakeBackend()
        backend.run = lambda script, settle=None: "3\n"
        with self.assertRaises(Exception):
            inst.write_backdoor_pass(backend, "a b'c$d",
                                      say=lambda m: None,
                                      path="/tmp/x.pass")

    def test_the_password_never_lands_in_a_backup(self):
        """⛔ The password file must not be a backup target.

        A backup copy of the password would sit in /user in the clear.
        The install only backs up **manifest** targets, and the password
        file must not be one of them (it is only mentioned in a row's
        description).
        """
        targets = []
        with open(os.path.join(ROOT, "build", "r7s", "manifest.tsv"),
                  encoding="utf-8") as fh:
            for line in fh:
                line = line.rstrip("\n")
                if not line.strip() or line.lstrip().startswith("#"):
                    continue
                parts = line.split("\t")
                if len(parts) >= 2:
                    targets.append(parts[1])
        self.assertNotIn("/user/r7s_backdoor.pass", targets)


class FakeBootBackend:
    """A device that answers the boot-file install the way the real one does.

    ``takeover()`` asks the box three things: can /opt be made writable, is
    there a previous ``startqpe`` to back up, and did the shim land.  This
    fake answers each of them from a scriptable table, so the *installer*
    logic can be locked offline.  (The shell itself is still only proven on
    the real device -- this fake is about the decision logic.)
    """

    def __init__(self, backup=None, write=None, restore=None):
        self.scripts = []
        self.backup = backup if backup is not None else (
            "src=present\nmoved=0\nlive_md5=aaa\nbak_md5=aaa\nbackup_ok=1\n")
        self.write = write
        self.restore = restore if restore is not None else (
            "restore_rc=0\nbak_md5=aaa\nlive_md5=aaa\nrestore_ok=1\n")

    def describe(self):
        return "fakeboot"

    def push(self, data, remote, settle=None):
        return hashlib.md5(data).hexdigest()

    def push_many(self, items, settle=None):
        return {remote: hashlib.md5(data).hexdigest()
                for data, remote in items}

    def run(self, script, **kw):
        self.scripts.append(script)
        if "remount,rw" in script:
            return "rc=0\n"
        if "remount,ro" in script:
            return "rc=0\n"
        if "touch " in script and "echo rc=$?" in script:
            # The boot markers: `touch X 2>/dev/null; echo rc=$?` -- the device
            # answers with the rc of the touch.
            return "rc=0\n"
        if "src=present" in script or "src=absent" in script:
            return self.backup
        if ".startqpe.new" in script:
            if self.write is None:
                want = inst.md5_file(os.path.join(
                    ROOT, "build", "r7s", "startqpe-shim.sh"))
                return f"{want}  /opt/script/startqpe\n"
            return self.write
        if "restore_ok" in script:
            return self.restore
        if "md5sum '/user/r7s_startqpe.sh'" in script:
            path = os.path.join(ROOT, "build", "r7s", "startqpe-wrapper.sh")
            return f"{inst.md5_file(path)}  /user/r7s_startqpe.sh\n"
        return ""


class TestTakeover(unittest.TestCase):
    """The boot-file install -- the part that writes /opt/script/startqpe.

    Five things were still loose after the 2026-12-08/09 review rounds and
    are locked here:

      * the rollback slot holds **one** generation, so the old ``.bak`` is
        moved to /user *before* it is overwritten;
      * a failed backup is **not** a warning: on a device that *has* a
        startqpe it is fatal, because installing without a rollback slot
        leaves the box booting a file nobody can undo;
      * that verdict comes from the **device state** (``src_after``), not
        from the error text -- see
        ``test_error_text_the_device_prints_itself_...``;
      * whatever happens while /opt is writable, it ends up **read-only**
        again (the ``remount,ro`` is a ``finally``);
      * the restore after an md5 mismatch is **verified** (rc + md5 of the
        restored file), and a failed restore is loud.
    """

    def _run(self, be):
        buf = io.StringIO()
        err = None
        pusher = inst.Pusher(be)
        # the wrapper is > BIG_FILE, so it would travel over HTTP -- the
        # fake has no HTTP backend.  The heredoc/HTTP split is covered by
        # TestScriptReplace; here only the decision logic matters.
        pusher._push_http_batch = lambda items: {}
        with contextlib.redirect_stdout(buf):
            try:
                inst.takeover(be, pusher)
            except sh.BackendError as exc:
                err = exc
        return buf.getvalue(), err

    def _script(self, be, needle):
        for s in be.scripts:
            if needle in s:
                return s
        self.fail(f"no script containing {needle!r} was run")

    def test_the_old_rollback_slot_is_kept_before_it_is_overwritten(self):
        """``.bak`` holds one generation -- the previous one must survive."""
        be = FakeBootBackend()
        out, err = self._run(be)
        self.assertIsNone(err)
        script = self._script(be, "src=present")
        mv = script.index("mv /opt/script/startqpe.bak /user/r7s_startqpe.bak")
        cp = script.index("cp /opt/script/startqpe /opt/script/startqpe.bak")
        self.assertLess(mv, cp, "the old .bak must be moved away first")
        self.assertIn("/user/r7s_startqpe.bak", out)

    def test_a_device_without_a_startqpe_is_not_fatal(self):
        """Fresh device: nothing to back up, and the old .bak stays put."""
        be = FakeBootBackend(backup="src=absent\n")
        out, err = self._run(be)
        self.assertIsNone(err)
        self.assertIn("nothing to back up", out)
        self.assertNotIn("kept the previous rollback slot", out)
        # the .bak must NOT be moved when there is nothing to overwrite:
        # the move sits inside the "is there a startqpe?" branch.
        script = self._script(be, "src=absent")
        self.assertLess(script.index("if [ -f /opt/script/startqpe ]; then"),
                        script.index("mv /opt/script/startqpe.bak"))
        self.assertLess(script.index("mv /opt/script/startqpe.bak"),
                        script.index("echo src=absent"))

    def test_a_failed_backup_on_a_device_with_a_startqpe_is_fatal(self):
        """Installing without a rollback slot would be unrecoverable."""
        be = FakeBootBackend(backup=(
            "src=present\nmoved=none\ncp_rc=1\nsrc_after=present\n"
            "live_md5=aaa\nbak_md5=\n"
            "backup_ok=0\ncp: /opt/script/startqpe: Read-only file system\n"))
        out, err = self._run(be)
        self.assertIsNotNone(err)
        self.assertIn("rollback slot", str(err))
        # and the shim must NOT have been written
        self.assertNotIn(".startqpe.new", "\n".join(be.scripts))
        # ... and /opt must not be left writable (the remount,ro is a
        # `finally`, so it runs on this raise too)
        self.assertIn("remount,ro", be.scripts[-1])

    def test_error_text_the_device_prints_itself_is_not_a_verdict(self):
        """A failed copy must not be read as "the source vanished".

        After a failed ``cp``, the *next* command in the same script
        (``md5sum /opt/script/startqpe.bak``) prints "No such file or
        directory" **on its own**, because the .bak was never created.  So
        any check of the form ``"no such file" in out`` fires for every
        failure -- ENOSPC and EIO included -- and the installer used to walk
        on and put the shim in the boot slot with an empty rollback slot
        (reproduced 2026-12-09; the old stub omitted that line, so the two
        tests above stayed green while the real device failed the other way).
        """
        be = FakeBootBackend(backup=(
            "src=present\nmoved=none\n"
            "cp: write error: No space left on device\n"
            "cp_rc=1\nsrc_after=present\n"
            "md5sum: /opt/script/startqpe.bak: No such file or directory\n"
            "live_md5=aaa\nbak_md5=\nbackup_ok=0\n"))
        out, err = self._run(be)
        self.assertIsNotNone(err, out)
        self.assertIn("rollback slot", str(err))
        self.assertNotIn(".startqpe.new", "\n".join(be.scripts))

    def test_a_vanished_source_file_is_benign(self):
        """The source disappeared between the probe and the copy."""
        be = FakeBootBackend(backup=(
            "src=present\nmoved=none\ncp_rc=1\nsrc_after=absent\n"
            "live_md5=\nbak_md5=\n"
            "backup_ok=0\ncp: /opt/script/startqpe: No such file or "
            "directory\n"))
        out, err = self._run(be)
        self.assertIsNone(err)
        self.assertIn("disappeared", out)

    def test_an_md5_mismatch_restores_and_verifies(self):
        """The restore must be checked, not assumed."""
        be = FakeBootBackend(
            write="deadbeefdeadbeefdeadbeefdeadbeef  /opt/script/startqpe\n")
        out, err = self._run(be)
        self.assertIsNotNone(err)
        restore = self._script(be, "restore_ok")
        self.assertIn("md5sum /opt/script/startqpe.bak", restore)
        self.assertIn("md5sum /opt/script/startqpe", restore)
        self.assertIn("restore_rc=$rc", restore)
        # /opt must be put back to read-only after the restore
        idx_restore = be.scripts.index(restore)
        idx_ro = [i for i, s in enumerate(be.scripts) if "remount,ro" in s]
        self.assertTrue(idx_ro and idx_ro[-1] > idx_restore)

    def test_a_failed_restore_is_loud(self):
        """A silent restore failure = the device boots an unverified shim."""
        be = FakeBootBackend(
            write="deadbeefdeadbeefdeadbeefdeadbeef  /opt/script/startqpe\n",
            restore="restore_rc=1\nbak_md5=aaa\nlive_md5=bbb\nrestore_ok=0\n")
        out, err = self._run(be)
        self.assertIsNotNone(err)
        self.assertIn("UNVERIFIED", out)


class TestBootMarkers(unittest.TestCase):
    """The three marker files the boot chain reads once, at boot.

    Why they matter (2026-12-11): without `/user/r7s_chooser_on` the wrapper
    goes straight to the factory and KOReader never starts -- and the public
    install shipped exactly that way (traps T-64).  Without
    `/user/r7s_link_armed` the fuse can never count anything, so a new user
    cannot be tripped into a black screen by "I have not set up WiFi yet".
    """

    def _backend(self, ok=True):
        outer = self

        class B:
            def __init__(self):
                self.commands = []

            def run(self, script, **kw):
                self.commands.append(script)
                m = re.search(r"touch (\S+)", script)
                if m:
                    return "rc=0\n" if ok else "rc=1\n"
                return ""

        return B()

    def test_all_three_markers_are_created(self):
        b = self._backend()
        inst.write_boot_markers(b)
        touched = [re.search(r"touch (\S+)", c).group(1)
                   for c in b.commands if re.search(r"touch (\S+)", c)]
        self.assertEqual(touched, ["/user/r7s_chooser_on",
                                   "/user/r7s_link_fuse_on",
                                   "/user/r7s_link_armed"])

    def test_each_marker_is_its_own_short_command(self):
        """The device wraps at 80 columns: a wrapped line becomes TWO commands."""
        b = self._backend()
        inst.write_boot_markers(b)
        for c in b.commands:
            for line in c.splitlines():
                self.assertLess(len(line), 80,
                                f"too long for the device's line buffer: {line!r}")

    def test_every_command_checks_its_own_rc(self):
        b = self._backend()
        inst.write_boot_markers(b)
        for c in b.commands:
            self.assertIn("rc=$?", c)
            self.assertFalse(c.rstrip().endswith("&&"),
                             "a line ending in && is an incomplete command")

    def test_a_refused_marker_is_fatal(self):
        """Silently continuing would leave the device booting the old way."""
        b = self._backend(ok=False)
        with self.assertRaises(sh.BackendError):
            inst.write_boot_markers(b)


class TestDryRun(unittest.TestCase):
    def test_dry_run_needs_no_device(self):
        """No R7S_HOST, no reachable device -- the plan must still print."""
        env = dict(os.environ)
        env.pop("R7S_HOST", None)
        env["R7S_MAC"] = "00:00:00:00:00:00"     # a MAC that is not there
        proc = subprocess.run(
            [sys.executable, os.path.join(ROOT, "tools", "r7s_install.py"),
             "--dry-run"],
            capture_output=True, text=True, env=env, cwd=ROOT, timeout=60)
        self.assertEqual(proc.returncode, 0, proc.stderr[-500:])
        self.assertIn("would install", proc.stdout)
        self.assertIn("file", proc.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
