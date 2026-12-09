#!/usr/bin/env python3
"""Offline tests for tools/r7s_backup.py.

The contract this file protects:

  * a *stock* device is reported as ``factory`` and an already-installed one
    as ``modified`` -- the difference is the only thing that tells a new user
    whether the snapshot they just took is "the original";
  * the restore recipe says ``rm /overlay/system/script/startqpe`` (delete the
    overlay's upper copy) and never the merged path, because deleting
    *through* /opt leaves a whiteout that keeps hiding the factory file
    (T-59) -- a recipe that looks right and does not work is worse than none;
  * a copy that does not match the device's md5 is called out, not saved
    quietly;
  * the probe keeps every line under 80 columns (T-48: a device-side fold
    tail is executed as a new command).
"""

import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_backup as bk                                   # noqa: E402

FAC = "77a8bc13dfec138cea1088c71df6cd31"      # startqpe_guowen_v6 (real)
OLD = "781682c4615efb6be7ecaa2298d6dc8d"      # previous shim
NEW = "24427acc8cbf62c2b3ea0a93178258a5"      # current shim
WRAP = "65cc24ffb3f39c6b5ac973dea289c4df"


def device(current=NEW, bak=OLD, factory=FAC):
    """Probe output the way the device prints it."""
    def m(h, path):
        return ("%s  %s" % (h, path)) if h else (
            "md5sum: %s: No such file or directory" % path)

    return "\n".join([
        "S:model", "Guowen R7s", "S:uptime", "24962.11 90123.44",
        "S:overlay",
        "/dev/mmcblk0p10 /overlay ext4 rw,noatime,data=ordered 0 0",
        "overlay /opt overlay ro,relatime,lowerdir=/opt_orig,"
        "upperdir=/overlay/system,workdir=/overlay/system_work 0 0",
        "S:factory_link", "startqpe_guowen_v6" if factory else "",
        "S:factory_md5", m(factory, bk.FACTORY),
        "S:factory_size", "6549" if factory else "0",
        "S:current_ls",
        "-rwxr-xr-x    1 root     root          5524 Dec  8 21:35 "
        "/opt/script/startqpe",
        "S:current_md5", m(current, bk.CURRENT),
        "S:bak_md5", m(bak, bk.BAK),
        "S:wrapper_md5", m(WRAP, bk.WRAPPER),
        "S:parts",
        " 179        10     499712 mmcblk0p10",
        "S:staged", m(factory, bk.FACTORY_STAGED),
        "S:factory_size", "6549" if factory else "0",
        "S:end",
    ]) + "\n"


class Stub:
    """Just enough backend: one script in, one pull out."""

    def __init__(self, out, pulled=b"startqpe-body"):
        self.out = out
        self.pulled = pulled
        self.pulls = []

    def run(self, script, **kw):
        return self.out

    def pull(self, remote):
        self.pulls.append(remote)
        if self.pulled is None:
            raise RuntimeError("no channel")
        return self.pulled


class TestVerdict(unittest.TestCase):
    def _state(self, **kw):
        return bk.verdict(bk.parse(device(**kw)))[0]

    def test_stock_device_is_factory(self):
        self.assertEqual(self._state(current=FAC), "factory")

    def test_installed_device_is_modified(self):
        self.assertEqual(self._state(), "modified")

    def test_unreadable_factory_is_unknown(self):
        self.assertEqual(self._state(factory=""), "unknown")

    def test_missing_live_file_is_missing(self):
        self.assertEqual(self._state(current=""), "missing")


class TestRecipe(unittest.TestCase):
    def _text(self, **kw):
        return bk.recipe(bk.parse(device(**kw)))

    def test_deletes_the_upper_copy(self):
        self.assertIn("rm /overlay/system/script/startqpe", self._text())

    def test_never_tells_the_user_to_delete_the_merged_path(self):
        # The path may appear in prose (the "do not" paragraph) but never as
        # an executable line: those start with two spaces and `rm`.
        for line in self._text().splitlines():
            self.assertNotEqual(line.strip(), "rm /opt/script/startqpe",
                                "the merged path would leave a whiteout")

    def test_mentions_the_previous_file_when_there_is_one(self):
        t = self._text()
        self.assertIn("cp /opt/script/startqpe.bak /opt/script/startqpe", t)
        self.assertIn(OLD, t)

    def test_says_so_when_there_is_no_rollback_slot(self):
        self.assertIn("THERE IS NO", self._text(bak=""))


class TestSnapshot(unittest.TestCase):
    def test_writes_the_manifest_and_the_copy(self):
        with tempfile.TemporaryDirectory() as out:
            st = Stub(device())
            state, text = bk.snapshot(st, out)
            self.assertEqual(state, "modified")
            self.assertTrue(os.path.exists(os.path.join(out, "manifest.txt")))
            self.assertEqual(st.pulls, [bk.FACTORY_STAGED])
            self.assertIn("startqpe_factory", text)

    def test_no_channel_still_writes_a_manifest(self):
        with tempfile.TemporaryDirectory() as out:
            st = Stub(device(), pulled=None)
            state, text = bk.snapshot(st, out)
            self.assertEqual(state, "modified")
            self.assertIn("the copy failed", text)
            self.assertFalse(os.path.exists(os.path.join(out,
                                                         "startqpe_factory")))

    def test_a_copy_that_does_not_match_is_not_trusted(self):
        with tempfile.TemporaryDirectory() as out:
            st = Stub(device(), pulled=b"something else entirely")
            state, text = bk.snapshot(st, out)
            self.assertIn("MD5 MISMATCH", text)
            self.assertIn("DO NOT TRUST IT", text)

    def test_unfinished_probe_is_an_error(self):
        with tempfile.TemporaryDirectory() as out:
            st = Stub("S:model\nGuowen R7s\n")        # no S:end
            with self.assertRaises(Exception):
                bk.snapshot(st, out)


class TestProbePayload(unittest.TestCase):
    def test_every_line_fits_the_device_screen(self):
        for line in bk.PROBE.splitlines():
            self.assertLess(len(line), 80, "T-48: " + line)


def with_session(current=NEW, bak=OLD, factory=FAC):
    """Probe output the way a *telnet* run really looks.

    The session prints the whole payload once before executing it, prefixes
    every command with ``/ # `` and leaves ``ls -l`` color codes behind
    (``tr`` ate the ESC byte).
    """
    out = [bk.PROBE.rstrip("\n")]
    for line in device(current=current, bak=bak, factory=factory).splitlines():
        if line.startswith("S:"):
            out.append("/ # echo " + line)
            out.append(line)
        elif line:
            out.append("/ # " + line.replace("/opt/script/startqpe",
                                             "[1;32m/opt/script/startqpe"
                                             "[1;0m"))
    return "\n".join(out) + "\n"


class TestEchoStripping(unittest.TestCase):
    def test_command_echo_and_color_codes_never_reach_the_manifest(self):
        sec = bk.parse(with_session())
        self.assertEqual(sec["model"], "Guowen R7s")
        self.assertTrue(sec["current_md5"].startswith(NEW))
        self.assertIn("5524", sec["current_ls"])
        for k, v in sec.items():
            self.assertNotIn("/ #", v, k)
            self.assertNotIn("[1;32m", v, k)

    def test_the_payload_echo_alone_is_not_mistaken_for_a_value(self):
        # Only the echo, nothing executed: there are markers but no values.
        sec = bk.parse(bk.PROBE)
        self.assertEqual(sec.get("model", ""), "")
        self.assertEqual(bk.verdict(sec)[0], "unknown")


if __name__ == "__main__":
    unittest.main(verbosity=2)
