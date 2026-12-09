#!/usr/bin/env python3
"""Recover a raw kernel image from an ARM zImage.

An ARM zImage is a self-decompressor stub followed by a compressed payload.  It
is not an ELF and has no section table, so the only way in is to scan for a
known compression magic and try to decompress from there -- this is what the
kernel's own scripts/extract-vmlinux does, reimplemented here for macOS.

Only gzip and xz payloads are handled; that covers every Allwinner BSP kernel
seen so far.  The scan is deliberately brute force: the payload starts at a
16-byte-aligned offset past the stub, and trying every candidate costs a few
hundred milliseconds.
"""
import bz2
import gzip
import io
import lzma
import sys
import zlib

MAGICS = [
    (b"\x1f\x8b\x08", "gzip"),
    (b"\xfd7zXZ\x00", "xz"),
    (b"BZh", "bzip2"),
]


def try_zlib(buf, off):
    """Some BSPs wrap the payload in a bare zlib stream, not gzip."""
    try:
        return zlib.decompress(buf[off:], 15 + 32)
    except zlib.error:
        return None


def extract(blob):
    best = b""
    best_desc = None
    for magic, name in MAGICS:
        start = 0
        while True:
            i = blob.find(magic, start)
            if i < 0:
                break
            start = i + 1
            chunk = blob[i:]
            try:
                if name == "gzip":
                    out = gzip.GzipFile(fileobj=io.BytesIO(chunk)).read()
                elif name == "xz":
                    out = lzma.LZMADecompressor().decompress(chunk)
                else:
                    out = bz2.BZ2Decompressor().decompress(chunk)
            except Exception:
                continue
            if len(out) > len(best):
                best, best_desc = out, (name, i)
    if not best:
        for i in range(0, min(len(blob) - 4, 0x200000), 4):
            out = try_zlib(blob, i)
            if out and len(out) > len(best):
                best, best_desc = out, ("zlib", i)
    return best, best_desc


def main():
    src = sys.argv[1]
    dest = sys.argv[2] if len(sys.argv) > 2 else "vmlinux.bin"
    blob = open(src, "rb").read()
    print(f"input {src}: {len(blob):,} B")
    out, desc = extract(blob)
    if not out:
        sys.exit("no decompressible payload found")
    print(f"found {desc[0]} payload at offset {desc[1]:#x} -> {len(out):,} B")
    with open(dest, "wb") as fh:
        fh.write(out)
    print(f"wrote {dest}")
    head = out[:64]
    print("head:", head[:16].hex())
    if out[:4] == b"\x7fELF":
        print("=> ELF, can be disassembled directly with llvm-objdump")


if __name__ == "__main__":
    main()
