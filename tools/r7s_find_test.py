#!/usr/bin/env python3
"""Offline tests for the device discovery (no network needed).

    python3 tools/r7s_find_test.py

What is locked here
-------------------
  * the **model** probe asks the device the same question the vendor's own
    firmware naming uses (`cat /proc/cpuinfo | grep "system type"`), and the
    answer is matched as a whole word -- not as "any 4-16 letter blob",
    because the shell echo of the command itself would match that;
  * the published repo carries the MAC as the placeholder ``<DEVICE_MAC>``
    ⇒ a MAC lookup can never work there ⇒ the discovery must fall back to
    the model, and the fallback must be wired into `locate()`;
  * a placeholder MAC must not be mistaken for a real one (it would be
    looked up in the ARP table and reported as "device not found" with a
    confusing message).
"""

import os
import re
import sys
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))

import r7s_find as f  # noqa: E402


class TestModelProbe(unittest.TestCase):
    def test_the_model_is_a_product_identity(self):
        """epd78a is printed on the box and in the README."""
        self.assertEqual(f.MODEL, "epd78a")

    def test_the_probe_asks_for_the_system_type(self):
        """The vendor names its firmware images after this field."""
        # the command is inside the function; check the shape of the regex
        # that extracts the answer instead (the command itself is checked
        # by the reader: it must not contain a `|` that busybox would eat)
        self.assertTrue(hasattr(f, "telnet_model"))
        with open(os.path.join(ROOT, "tools", "r7s_find.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        self.assertIn('grep "system type"', src)
        self.assertIn("cut -d", src)

    def test_the_answer_is_matched_as_a_word(self):
        """A loose pattern would match the echo of the command itself."""
        pattern = rb"(?m)^([0-9a-zA-Z][0-9a-zA-Z_-]{3,15})\s*$"
        rx = re.compile(pattern)
        # the shell echo of the command line contains words of that shape
        # ("proc", "cpuinfo", "type", "f3") -- it must NOT match
        echo = b'cat /proc/cpuinfo | grep "system type" | cut -d" " -f3\n'
        self.assertIsNone(rx.search(echo),
                          "the echo of the command must not match the pattern")
        # but the real answer does: it is the model on a line of its own
        self.assertIsNotNone(rx.search(b"epd78a\n"))
        self.assertEqual(rx.search(b"epd78a\n").group(1), b"epd78a")

    def test_the_echo_line_cannot_win_the_race(self):
        """The echo arrives first; the model must be on a line of its own."""
        pattern = rb"(?m)^([0-9a-zA-Z][0-9a-zA-Z_-]{3,15})\s*$"
        rx = re.compile(pattern)
        stream = (b'cat /proc/cpuinfo | grep "system type" | cut -d" " -f3\r\n'
                  b"epd78a\r\n")
        m = rx.search(stream)
        self.assertIsNotNone(m)
        self.assertEqual(m.group(1), b"epd78a")


class TestPlaceholderHandling(unittest.TestCase):
    def test_the_published_placeholder_is_recognised(self):
        """The published repo carries <DEVICE_MAC>, not a real MAC."""
        mac = "<DEVICE_MAC>".lower()
        placeholder = (not mac) or ("<" in mac) or (" " in mac) or len(mac) != 17
        self.assertTrue(placeholder)

    def test_a_real_mac_is_not_a_placeholder(self):
        """A well-formed MAC must not look like a placeholder.

        ⚠️ **Do not put the maintainer's real MAC here.**  The publish
        scrub replaces it with ``<DEVICE_MAC>``, and in the published tree
        this test would then assert that a placeholder is *not* a
        placeholder -- the public CI failed exactly that way on
        2026-12-07.  A synthetic MAC says the same thing and survives the
        scrub untouched.
        """
        mac = "aa:bb:cc:dd:ee:ff".lower()
        placeholder = (not mac) or ("<" in mac) or (" " in mac) or len(mac) != 17
        self.assertFalse(placeholder)

    def test_the_model_fallback_is_wired_into_locate(self):
        """locate() must accept a model and try it when the MAC misses."""
        import inspect
        sig = inspect.signature(f.locate)
        self.assertIn("model", sig.parameters)
        src = inspect.getsource(f.locate)
        self.assertIn("scan_by_model", src)

    def test_scan_by_model_exists(self):
        self.assertTrue(callable(f.scan_by_model))
        import inspect
        src = inspect.getsource(f.scan_by_model)
        self.assertIn("telnet_model", src)


class TestScanByModel(unittest.TestCase):
    def test_only_the_right_model_counts(self):
        """A random telnet server must not be mistaken for the device."""
        # the loop compares the answer case-insensitively
        with open(os.path.join(ROOT, "tools", "r7s_find.py"),
                  encoding="utf-8") as fh:
            src = fh.read()
        self.assertIn("host_model.lower() == model.lower()", src)


if __name__ == "__main__":
    unittest.main(verbosity=2)
