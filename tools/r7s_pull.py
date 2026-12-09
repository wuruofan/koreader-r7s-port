#!/usr/bin/env python3
"""Pull a byte range off the R7s over the telnet shell, with md5 verification.

The device has no nc/ftp/base64/uuencode; the only channel is the telnet
shell's stdout.  `od -An -v -tx1` keeps it 7-bit clean at 2 chars per byte.

Two hard-won constraints shape this code:

* the device telnetd accepts ONE connection at a time -- never call this
  concurrently with anything else that talks to the box;
* `tr -d ' \\n'` on the device did not actually join the hex lines into one
  contiguous run, so a "longest hex run" match silently returned nothing.
  Instead the payload is delimited by sentinels and every non-hex character
  inside is dropped on the host side.

Each chunk is also md5'd on the device *before* being sent, so a truncated
wire transfer is caught immediately instead of at the end of a 17 MB pull.
"""
import hashlib
import re
import sys

import r7s_verify as v

CHUNK = 1024 * 1024  # bytes per round trip; 2 MB of hex fits the socket


def pull_chunk(dev, off, length, timeout=180):
    """Return exactly `length` bytes from byte offset `off` of `dev`."""
    if off % 2048 or length % 2048:
        raise ValueError("off and length must be multiples of 2048")
    skip = off // 2048
    count = length // 2048
    return _pull_aligned(dev, skip, count, timeout)


def pull_bytes(dev, off, length, timeout=180):
    """Return `length` bytes from byte offset `off`, with no alignment need.

    `pull_chunk`'s 2048-multiple rule is only there so that busybox `dd`
    can seek with `skip=N bs=2048`. Anything else has to fall back to
    `bs=1 skip=off`, which is O(off) on this box and therefore only sane
    for offsets in the low megabytes -- but it is the only way to read, say,
    one 4212-byte BMP scanline out of a 7.8 MB file.

    Prefer staging the slice on the device first (`dd ... > /tmp/x.bin`)
    and then pulling the staged file, which is aligned and fast.
    """
    if off >= 64 * 1024 * 1024:
        raise ValueError("refusing bs=1 seek past 64 MiB; stage it on the device")
    script = (
        f"dd if={dev} bs=1 skip={off} count={length} 2>/dev/null > /tmp/kochunk.bin\n"
        "echo KOHEX_MD5 $(md5sum /tmp/kochunk.bin | cut -d' ' -f1) $(wc -c < /tmp/kochunk.bin)\n"
        "echo KOHEX_BEGIN\n"
        "od -An -v -tx1 /tmp/kochunk.bin\n"
        "echo KOHEX_END\n"
        "rm -f /tmp/kochunk.bin\n"
    )
    out = v.send_raw(script, settle=3.0, timeout=timeout)
    return _decode(out, f"{dev} off={off} len={length}")


def _decode(out, label=""):
    """Turn one KOHEX_BEGIN/END session back into bytes, verifying md5."""
    m = re.search(r"KOHEX_MD5 ([0-9a-f]{32}) (\d+)", out)
    if not m:
        raise RuntimeError(f"{label}: device never reported md5")
    want_md5, want_len = m.group(1), int(m.group(2))

    # The shell echoes every command line back at us, so the marker strings
    # appear twice (once echoed, once as real output) and the echoed copy of
    # "KOHEX_BEGIN" itself contributes hex letters (E, B, E). Splitting on the
    # *last* marker and then accepting only lines made purely of two-digit hex
    # tokens keeps the echo out of the payload.
    body = out.split("KOHEX_BEGIN")[-1].split("KOHEX_END")[0]
    tokens = []
    for line in body.splitlines():
        parts = line.split()
        if parts and all(len(p) == 2 and re.fullmatch(r"[0-9a-f]{2}", p) for p in parts):
            tokens.extend(parts)
    blob = bytes.fromhex("".join(tokens))

    if len(blob) != want_len:
        raise RuntimeError(f"{label}: device said {want_len} B, decoded {len(blob)} B")
    if hashlib.md5(blob).hexdigest() != want_md5:
        raise RuntimeError(f"{label}: md5 mismatch after decode")
    return blob


def _pull_aligned(dev, skip, count, timeout):
    script = (
        f"dd if={dev} bs=2048 skip={skip} count={count} 2>/dev/null > /tmp/kochunk.bin\n"
        "echo KOHEX_MD5 $(md5sum /tmp/kochunk.bin | cut -d' ' -f1) $(wc -c < /tmp/kochunk.bin)\n"
        "echo KOHEX_BEGIN\n"
        "od -An -v -tx1 /tmp/kochunk.bin\n"
        "echo KOHEX_END\n"
        "rm -f /tmp/kochunk.bin\n"
    )
    out = v.send_raw(script, settle=3.0, timeout=timeout)
    return _decode(out, f"{dev} skip={skip} count={count}")


def pull_command(cmd, dest, timeout=300):
    """Run a device-side command and pull its stdout back as a file.

    Same sentinel/md5 protocol as pull_chunk, but the payload is whatever the
    command printed, so a gzipped `/proc/kallsyms` or a text dump both work.
    """
    script = (
        f"{{ {cmd} ; }} > /tmp/kocmd.bin 2>/dev/null\n"
        "echo KOHEX_MD5 $(md5sum /tmp/kocmd.bin | cut -d' ' -f1) $(wc -c < /tmp/kocmd.bin)\n"
        "echo KOHEX_BEGIN\n"
        "od -An -v -tx1 /tmp/kocmd.bin\n"
        "echo KOHEX_END\n"
        "rm -f /tmp/kocmd.bin\n"
    )
    out = v.send_raw(script, settle=6.0, timeout=timeout)
    m = re.search(r"KOHEX_MD5 ([0-9a-f]{32}) (\d+)", out)
    if not m:
        raise RuntimeError("device never reported md5 for command output")
    want_md5, want_len = m.group(1), int(m.group(2))
    body = out.split("KOHEX_BEGIN")[-1].split("KOHEX_END")[0]
    tokens = []
    for line in body.splitlines():
        parts = line.split()
        if parts and all(len(x) == 2 and re.fullmatch(r"[0-9a-f]{2}", x) for x in parts):
            tokens.extend(parts)
    blob = bytes.fromhex("".join(tokens))
    if len(blob) != want_len:
        raise RuntimeError(f"decoded {len(blob)} B, device said {want_len} B")
    if hashlib.md5(blob).hexdigest() != want_md5:
        raise RuntimeError("md5 mismatch after decode")
    with open(dest, "wb") as fh:
        fh.write(blob)
    print(f"wrote {dest}: {len(blob)} B")
    return blob


def main():
    dev = sys.argv[1] if len(sys.argv) > 1 else "/dev/mmcblk0p6"
    off = int(sys.argv[2]) if len(sys.argv) > 2 else 0
    length = int(sys.argv[3]) if len(sys.argv) > 3 else 1024 * 1024
    dest = sys.argv[4] if len(sys.argv) > 4 else "/tmp/pull.bin"

    got = bytearray()
    while len(got) < length:
        n = min(CHUNK, length - len(got))
        blob = pull_chunk(dev, off + len(got), n)
        got += blob
        print(f"  {len(got)}/{length} B  chunk md5={hashlib.md5(blob).hexdigest()[:8]}", flush=True)

    with open(dest, "wb") as fh:
        fh.write(got)
    print(f"wrote {dest}: {len(got)} B md5={hashlib.md5(got).hexdigest()}")


if __name__ == "__main__":
    main()
