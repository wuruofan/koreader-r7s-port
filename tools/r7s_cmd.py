#!/usr/bin/env python3
"""Run a shell script on the R7s over telnet, verbatim.

Why this exists: every ad-hoc probe used to go through ``python -c "..."``,
which means the *local* shell eats the quotes before the device ever sees them.
Two rounds of debugging were lost to that. Here the script comes from a file or
stdin, so nothing on the Mac side interprets it.

Usage:
    python3 tools/r7s_cmd.py script.sh          # run a local script file
    python3 tools/r7s_cmd.py - <<'EOF' ... EOF  # run stdin
    python3 tools/r7s_cmd.py --settle 12 script.sh
"""

import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_verify as v  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("path", help="script file, or - for stdin")
    ap.add_argument("--settle", type=float, default=8.0,
                    help="seconds to hold stdin open after the script (default 8)")
    ap.add_argument("--timeout", type=float, default=30.0)
    args = ap.parse_args()

    if args.path == "-":
        script = sys.stdin.read()
    else:
        with open(args.path, "r") as fh:
            script = fh.read()

    out = v.send_raw(script, settle=args.settle, timeout=args.timeout)
    sys.stdout.write(out)


if __name__ == "__main__":
    main()
