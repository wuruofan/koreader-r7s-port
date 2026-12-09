#!/usr/bin/env python3
"""Disassemble a function out of a raw ARM kernel image.

The R7s kernel is a raw binary: `scripts/extract-vmlinux` on the board's
zImage yields a flat image loaded at `_text` (0xc0008000 on this box), with no
ELF headers to tell us where anything lives.  Function boundaries therefore
have to come from `/proc/kallsyms`, which is readable and unredacted here.

Every branch target is annotated with its symbol name, which is what turns a
wall of ARM into something readable: you can see at a glance which function
`disp_ioctl` calls inside its wait loop.
"""
import argparse
import bisect
import re
import sys

from capstone import Cs, CS_ARCH_ARM, CS_MODE_ARM, CS_MODE_LITTLE_ENDIAN
from capstone.arm import ARM_OP_IMM, ARM_OP_MEM, ARM_INS_BL, ARM_INS_BLX


def load_symbols(path):
    """Parse `/proc/kallsyms` into (sorted addresses, names, type)."""
    addrs, names, types = [], [], []
    pat = re.compile(r"^([0-9a-f]{8,16})\s+(\S)\s+(\S+)")
    for line in open(path):
        m = pat.match(line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        if addr == 0:
            continue
        addrs.append(addr)
        types.append(m.group(2))
        names.append(m.group(3))
    order = sorted(range(len(addrs)), key=lambda i: addrs[i])
    return [addrs[i] for i in order], [names[i] for i in order], [types[i] for i in order]


def nearest(addrs, names, addr):
    i = bisect.bisect_right(addrs, addr) - 1
    if i < 0:
        return None, 0
    return names[i], addr - addrs[i]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", required=True)
    ap.add_argument("--load", default="0xc0008000")
    ap.add_argument("--symbols", required=True)
    ap.add_argument("--func", required=True)
    ap.add_argument("--bytes", type=int, default=0, help="override length")
    args = ap.parse_args()

    addrs, names, types = load_symbols(args.symbols)
    try:
        idx = names.index(args.func)
    except ValueError:
        sys.exit(f"symbol {args.func} not in kallsyms")
    start = addrs[idx]
    # Next symbol of any type marks the end of this function closely enough for
    # a first look; the real end is usually just before it.
    nxt = addrs[idx + 1] if idx + 1 < len(addrs) else start + 4096
    length = args.bytes or max(4, nxt - start)

    load = int(args.load, 16)
    off = start - load
    blob = open(args.image, "rb").read()
    code = blob[off:off + length]
    if len(code) < 4:
        sys.exit(f"image too short: need offset {off:#x}, have {len(blob):#x}")

    md = Cs(CS_ARCH_ARM, CS_MODE_ARM | CS_MODE_LITTLE_ENDIAN)
    md.detail = True
    # disp_ioctl embeds a jump table (0xcccccccc filler) in the middle of its
    # switch. Without skipdata capstone stops dead at the first data word and
    # silently truncates the function, which hides everything past it -- that
    # is exactly where the msleep wait loop lives.
    md.skipdata = True
    print(f"=== {args.func} @ {start:#010x} (+{off:#x} in image), {length} B ===")
    for ins in md.disasm(code, start):
        note = ""
        if ins.id in (ARM_INS_BL, ARM_INS_BLX):
            for op in ins.operands:
                if op.type == ARM_OP_IMM:
                    nm, delta = nearest(addrs, names, op.imm)
                    note = f"   ; -> {nm}+{delta:#x}" if nm else ""
        elif ins.mnemonic.startswith("b") and ins.operands:
            for op in ins.operands:
                if op.type == ARM_OP_IMM:
                    nm, delta = nearest(addrs, names, op.imm)
                    note = f"   ; -> {nm}+{delta:#x}" if nm else ""
        print(f"  {ins.address:#010x}  {ins.bytes.hex():<8} {ins.mnemonic:<8} {ins.op_str}{note}")


if __name__ == "__main__":
    main()
