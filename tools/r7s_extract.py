#!/usr/bin/env python3
"""Pull files out of an R7s partition image, or list a directory tree.

Why this exists: the board is unreachable most of the time (battery, WiFi, the
user is away), but every partition image is on local disk. The wallpaper
orientation question is answered by reading the vendor binaries rather than
guessing at them, and neither `debugfs` nor `e2ls` is installed on this Mac.

pyext4 quirks worth remembering, all found the hard way:
  * there is no Volume.get(); path resolution is `volume.inode_at(path)`.
  * a path returns a bare Inode, so the type test has to read `i_mode` --
    Inode.get_file_type() wants a (volume, offset) pair that only
    Directory/File carry.
  * a Directory yields DirectoryEntry objects via opendir(); each entry has
    `.name` and `.inode`, so walk children through `entry.inode`, not `entry`.

Usage:
    python3 tools/r7s_extract.py --image artifacts/images/p5_rootfs.bin --ls /opt/Qtopia/plugins/application
    python3 tools/r7s_extract.py --image ... --find wallpaper
    python3 tools/r7s_extract.py --image ... --get /opt/Qtopia/... -o /tmp/
"""
import argparse
import os
import sys

import ext4

S_IFMT = 0o170000
S_IFDIR = 0o040000
TYPE_NAME = {0o010000: "p", 0o020000: "c", S_IFDIR: "d", 0o060000: "b",
             0o100000: "-", 0o120000: "l", 0o140000: "s"}


def is_dir(node):
    return (node.i_mode & S_IFMT) == S_IFDIR


def type_char(node):
    return TYPE_NAME.get(node.i_mode & S_IFMT, "?")


def child_inode(dir_node, name):
    """Find one entry by name. htree directories make this a real lookup."""
    for entry in dir_node.opendir():
        if entry.name == name:
            return entry.inode
    raise KeyError(name)


def walk(volume, path, out=None):
    """Depth-first list of (path, inode) for everything under `path`."""
    out = [] if out is None else out
    node = volume.inode_at(path)
    if is_dir(node):
        out.append((path, node))
        for entry in node.opendir():
            if entry.name in (".", ".."):
                continue
            walk(volume, f"{path.rstrip('/')}/{entry.name}", out)
    else:
        out.append((path, node))
    return out


def cmd_ls(volume, path):
    entries = walk(volume, path)
    dirs = [e for e in entries if is_dir(e[1])]
    files = [e for e in entries if not is_dir(e[1])]
    print(f"{path}: {len(dirs)} dirs, {len(files)} files")
    for p, _ in sorted(dirs):
        print(f"  d {p}/")
    for p, n in sorted(files):
        print(f"  - {p}  {n.i_size} B")


def cmd_find(volume, path, needle):
    needle = needle.lower()
    hits = 0
    for p, n in walk(volume, path):
        if needle in p.lower():
            suffix = "" if is_dir(n) else f"  {n.i_size} B"
            print(f"  {type_char(n)} {p}{suffix}")
            hits += 1
    if not hits:
        print("  no match")


def cmd_get(volume, path, outdir):
    try:
        node = volume.inode_at(path)
    except (KeyError, ValueError, OSError) as exc:
        sys.exit(f"cannot open {path}: {exc}")
    if is_dir(node):
        sys.exit(f"{path} is a directory")
    blob = node.open().read()
    os.makedirs(outdir, exist_ok=True)
    dest = os.path.join(outdir, os.path.basename(path.rstrip("/")))
    with open(dest, "wb") as fh:
        fh.write(blob)
    print(f"{dest}  {len(blob)} B")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", required=True)
    ap.add_argument("--ls", metavar="DIR")
    ap.add_argument("--find", metavar="NEEDLE")
    ap.add_argument("--get", metavar="PATH")
    ap.add_argument("-o", "--outdir", default="/tmp/r7s-extract")
    args = ap.parse_args()

    volume = ext4.Volume(open(args.image, "rb"))
    if args.ls:
        cmd_ls(volume, args.ls)
    elif args.find:
        print(f"searching {args.image} for {args.find!r}:")
        cmd_find(volume, "/", args.find)
    elif args.get:
        cmd_get(volume, args.get, args.outdir)
    else:
        ap.error("one of --ls / --find / --get is required")


if __name__ == "__main__":
    main()
