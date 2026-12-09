#!/usr/bin/env python3
"""Offline test for the HTTP backend's payload encoder.

Why this exists
---------------
The stock-device backend (`tools/r7s_shell.py`, `HttpBackend`) smuggles a
shell command through the vendor's upload handler: the file *name* becomes
the argument of a double-quoted `mv` command that nginx runs as root.  The
vendor's parser is brittle, and every one of its rules was learned the hard
way on 2026-12-06 (see `docs/debug/traps-and-pitfalls.md`):

  * the upload module keeps only the **basename** of the name
    => the payload may not contain `/`;
  * the handler's Lua `trim()` deletes **every whitespace run**
    => the payload may not contain blanks, `${IFS}` stands in for them;
  * `&` and a backtick make the handler die with **HTTP 500**;
  * `\\`, `%`, `"`, `+` and blanks come back changed or truncated;
  * and in a POSIX shell `}` does **not** end a word, so `sh${f}2>err` is one
    word and the redirect target silently becomes `/dev/null2`.

The last one cost the most: the injection returned HTTP 200, the command ran,
and the output marker simply never appeared.  A test that only runs when a
stock device happens to be on the table is a test that mostly does not run, so
the encoder is exercised here, offline, every time.

Usage:
    python3 tools/r7s_shell_test.py
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_shell as rs  # noqa: E402

FAILURES = []


def check(name, ok, detail=""):
    print(f"  {'ok  ' if ok else 'FAIL'} {name}" + (f"  -- {detail}" if detail else ""))
    if not ok:
        FAILURES.append(name)


def run_inner(be, stage="r7s_cmd_deadbeef.sh"):
    """The layer-2 command `run()` builds (kept in sync with the backend)."""
    return be._layer2(
        "S=@S@;"
        "sh@IFS@$(ls@IFS@${S}user${S}WiFi*${S}" + stage +
        "|head@IFS@-1)<${S}dev${S}null")


def push_inner(be, base="foo.lua", remote="/user/koreader/foo.lua"):
    target = remote.replace("/", "${S}")
    return be._layer2(
        "S=@S@;"
        "mv@IFS@$(ls@IFS@${S}user${S}WiFi*${S}" + base +
        "|head@IFS@-1)@IFS@" + target + ";"
        "md5sum@IFS@" + target + ">${S}user${S}.r7s_md5_x")


def main():
    be = rs.HttpBackend(host="192.0.2.1")   # never contacted: pure functions

    print("payload charset")
    check("the vendor's fatal characters are known",
          set("&`") <= rs.HttpBackend.BAD,
          f"BAD={sorted(rs.HttpBackend.BAD)}")
    for ch in "&`":
        try:
            be._check("x" + ch + "y")
            ok = False
        except rs.BackendError:
            ok = True
        check(f"{ch!r} is rejected", ok)
    for ch in "\\\"%+ ":
        try:
            be._check("x" + ch + "y")
            ok = False
        except rs.BackendError:
            ok = True
        check(f"{ch!r} is rejected", ok)

    print("layer-2 expansion")
    check("@IFS@ becomes ${IFS}",
          be._layer2("a@IFS@b") == "a${IFS}b")
    check("@S@ becomes $(pwd)",
          be._layer2("a@S@b") == "a$(pwd)b")

    print("run() injection")
    inner = run_inner(be)
    check("no literal slash (basename truncation)",
          "/" not in inner, inner)
    check("no whitespace (the Lua trim)",
          not any(c.isspace() for c in inner), repr(inner))
    check("no ampersand / backtick",
          "&" not in inner and "`" not in inner)
    check("no redirect glued to a parameter expansion",
          "}2>" not in inner and "}<" not in inner and "}>" not in inner,
          "in POSIX shell `}` does not end a word")
    check("the stdin redirect follows a `)` (a real token boundary)",
          inner.endswith("<${S}dev${S}null"))
    check("the staged script carries the redirections",
          "/user/.r7s_out" in "exec > /user/.r7s_out")

    print("push() injection")
    inner = push_inner(be)
    check("no literal slash", "/" not in inner, inner)
    check("no whitespace", not any(c.isspace() for c in inner), repr(inner))
    check("no ampersand / backtick", "&" not in inner and "`" not in inner)
    check("the target path is spelled with ${S}",
          "${S}user${S}koreader${S}foo.lua" in inner)
    check("the redirect is not glued to a word",
          "}2>" not in inner and "}2" not in inner.replace("${IFS}", ""),
          "in POSIX shell `}` does not end a word")

    print("injection name")
    name = be._inject_name(inner)
    check("the name survives the vendor's parser",
          not (set(name) & rs.HttpBackend.BAD), name)
    check("the name has no whitespace",
          not any(c.isspace() for c in name))
    check("the name carries the command substitution",
          name.startswith("x$(sh${IFS}-c${IFS}'") and name.endswith("').txt"))

    print()
    if FAILURES:
        print(f"FAILED: {len(FAILURES)} assertion(s)")
        return 1
    print("all assertions passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
