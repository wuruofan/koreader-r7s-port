#!/usr/bin/env python3
"""Unattended verification loop for the Guowen R7s (KOReader bring-up).

Why this exists
---------------
The device has no SSH, but it *does* have two things that make geometry
verifiable without a human watching the panel:

  * ``bb:writePNG()`` dumps the KOReader framebuffer, and gzip + telnet hex
    pullback reproduces it byte-for-byte (md5 verified). So we know exactly what
    KOReader believes it drew.
  * ``/dev/uinput`` accepts writes, so touch events can be injected.

Given those, questions like "is the rotation right", "does the layer cover the
whole panel", "does tap coordinate X light up Y" are decidable by assertion.
Only e-ink waveform quality and touch *feel* genuinely need a person.

What it does
------------
  pull   fetch /tmp/ko-dump.png (or any file) from the device, verify md5
  geom   pull the dump and assert its geometry (frame coverage, top-left block,
         arrow direction). Defaults to calib-marker.lua's cue; --orient checks
         the older orient-marker.lua glyph set. Buffer truth, not the panel.
  rota   run the marker at KO_ROTA=0..3 and report each dump's geometry, so the
         right value can be picked from data instead of guessed
  calib  sweep KO_ROTA with a cue that reads in one glance (needs human eyes)
  touchprobe  read the digitizer's own axis ranges via EVIOCGABS

Design rules learned the hard way (see the project manual):
  * Never ``wget -q`` while debugging: it swallows errors and silently produces
    no file.
  * ``printf`` runs on the Mac, so ``%`` must be doubled and ``$`` escaped.
    ``send_raw``/``push_file`` sidestep that entirely by piping a temp file.
  * Always md5-verify anything coming back from -- or going to -- the device.

Usage:
    python3 tools/r7s_verify.py geom
    python3 tools/r7s_verify.py rota
    python3 tools/r7s_verify.py calib
    python3 tools/r7s_verify.py touchprobe
"""

import argparse
import gzip
import hashlib
import io
import os
import re
import socket
import subprocess
import sys
import time

PORT = int(os.environ.get("R7S_PORT", "2323"))
_RESOLVED = None      # memo for device_host(); see there for why


def device_host():
    """Where the device is *right now*, or exit with instructions.

    This used to default to ``192.168.1.8``, which is worse than having no
    default at all: that address is only valid behind the home router, so every
    tool launched without ``R7S_HOST`` quietly talked to a host that is not
    there -- or, worse, to some *other* host that is. On 2026-10-21 that cost
    two rounds of "the device is offline" while it sat on the hotspot at
    .214, reachable the whole time.

    The MAC is the only stable identity here (the lease follows the AP), so
    ``r7s_find.locate`` is asked for it: ARP cache first, sweep when the cache
    has gone cold. Resolved per call, not at import, and memoised per process
    so a sweep costs at most one sweep.
    """
    host = os.environ.get("R7S_HOST")
    if host:
        return host
    global _RESOLVED
    if _RESOLVED:
        return _RESOLVED
    mac = os.environ.get("R7S_MAC", "<DEVICE_MAC>")
    try:
        import r7s_find
        # `locate` falls back to identifying the device by its **model**
        # when the MAC does not match -- which is the only path that can
        # work in the published repo, where the MAC is the placeholder
        # ``<DEVICE_MAC>``.
        ip = r7s_find.locate(mac, port=PORT, model=r7s_find.MODEL)
    except Exception:
        ip = None
    if ip:
        _RESOLVED = ip
        return ip
    raise SystemExit(
        "r7s_verify: no address for the device.\n"
        f"  R7S_HOST is unset and {mac} was not found by MAC (ARP cache + sweep).\n"
        "  Is the device on the same AP as this Mac? It only joins a known SSID.\n"
        "  If it just rebooted the guard needs ~35s before wlan0 associates.\n"
        "  **Easiest: the device shows its IP on the 'WiFi 传输' screen ⇒\n"
        "  run with R7S_HOST=<that IP>.**"
    )
def http_host(port=8123):
    """This Mac's address on the device's subnet, for `wget http://...` pulls.

    Used to be a hard-coded 192.168.1.153, which was only ever right on one
    network -- and, because the device has to reach *this* Mac, a wrong value
    here fails as a hang rather than as an error. The address that matters is
    whichever local interface shares the device's /24.
    """
    override = os.environ.get("R7S_HTTP")
    if override:
        return override
    dev = device_host()
    prefix = dev.rsplit(".", 1)[0]
    out = subprocess.run(["ifconfig"], capture_output=True, text=True).stdout
    iface = None
    for line in out.splitlines():
        if not line[:1].isspace() and line[:1]:
            iface = line.split(":")[0]
        m = re.search(r"\binet (\d+\.\d+\.\d+\.\d+)", line)
        if m and m.group(1).rsplit(".", 1)[0] == prefix:
            return f"{m.group(1)}:{port}"
    raise SystemExit(
        f"r7s_verify: no local interface shares the device's /24 ({prefix}.0/24)."
    )

# One canonical dump path for every marker. Both marker scripts write here and
# every assertion reads here, so `calib` can never leave a stale file that
# `geom` then happily validates (that exact bug existed: calib wrote
# /tmp/calib-marker.png while geom pulled /tmp/orient-marker.png).
REMOTE_PNG = "/tmp/ko-dump.png"
PORT_SRC = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                        "..", "build", "r7s", "koreader-port")

# Marker geometry, mirroring build/r7s/koreader-port/orient-marker.lua.
# Kept here so the assertions fail loudly if the Lua side is edited.
MARKER = {
    "size": (1404, 1872),          # buffer w x h
    "frame": 20,                   # frame thickness, all four edges
    "margin": 100,
    "glyph": 320,
    "offset": 120,                 # frame + margin
    # name -> centre in buffer coords
    "centres": {
        "square": (280, 280),      # top-left
        "tri":    (1124, 280),     # top-right, apex up
        "plus":   (280, 1592),     # bottom-left
        "circle": (1124, 1592),    # bottom-right
        "arrow":  (702, 936),      # centre, points UP
    },
    "regions": {
        "square": (120, 120, 440, 440),
        "tri":    (964, 120, 1284, 440),
        "circle": (964, 1432, 1284, 1752),
        "plus":   (120, 1432, 440, 1752),
        "arrow":  (402, 496, 1002, 1376),
    },
}

# calib-marker.lua draws a different cue (solid block in the buffer's top-left
# quarter + white up-arrow, thin 12 px frame, three glyphs). Mirroring its
# geometry separately is the whole point: one assertion set cannot describe two
# different drawings, and silently applying the wrong one is how a stale dump
# got reported as "GEOMETRY OK".
CALIB = {
    "size": (1404, 1872),
    "frame": 12,
    "quarter": (589, 636),          # floor(w*0.42), floor(h*0.34)
    "regions": {
        "tri":    (1096, 84, 1320, 308),
        "circle": (1080, 1548, 1336, 1804),
        "plus":   (84, 1564, 308, 1788),
    },
    "blank": (700, 300, 1060, 1500),  # right of the block, clear of all glyphs
}


# --------------------------------------------------------------------------- #
# device channel
# --------------------------------------------------------------------------- #

def decode_device_output(raw: bytes) -> str:
    """Decode a device-side stream **without eating its UTF-8**.

    Measured on the real box (2026-12-05): the device keeps every byte it
    is handed -- ``echo "中文ABC" > /tmp/x`` produced a 10-byte file and
    ``cat`` showed the Chinese intact, on all three paths (tty, variable,
    ``sh -c``).  What used to eat the Chinese was **this side**:
    ``decode("ascii", "ignore")`` silently dropped every non-ASCII byte, so
    the device looked like it had swallowed the text.  Two more traps live
    in the same place:

    * telnet IAC negotiation bytes (0xFF 0xFD ...) ride along with the
      payload -- strip them before decoding;
    * C0 control characters are noise, but tab/newline/carriage return
      carry the line structure every parser here depends on.
    """
    out = bytearray()
    i = 0
    while i < len(raw):
        b = raw[i]
        if b == 0xFF:                                  # IAC
            if i + 1 < len(raw) and 0xF0 <= raw[i + 1] <= 0xFF:
                cmd = raw[i + 1]
                i += 2
                if cmd == 0xFA:                        # SB ... IAC SE
                    while i + 1 < len(raw) and not (
                        raw[i] == 0xFF and raw[i + 1] == 0xF0
                    ):
                        i += 1
                    i += 2
                continue
            i += 1
            continue
        out.append(b)
        i += 1
    text = bytes(out).decode("utf-8", "replace")
    return "".join(ch for ch in text if ch in "\t\r\n" or ord(ch) >= 32)


def telnet(cmds, settle=6.0, timeout=20.0):
    """Run shell commands on the device, return cleaned output.

    The three load-bearing details are in the skill doc; do not "simplify" them:
    a sleep to hold stdin open, tr to strip telnet IAC + ANSI, LC_ALL=C for
    byte transparency.
    """
    payload = "".join(c + "\n" for c in cmds)
    cmd = (
        f"(printf {shell_quote(payload)}; sleep {settle}) "
        f"| LC_ALL=C nc -w {int(timeout)} {device_host()} {PORT} "
        f"| LC_ALL=C tr -cd '\\11\\12\\15\\40-\\377'"
    )
    proc = subprocess.run(["/bin/bash", "-c", cmd], capture_output=True, timeout=timeout + 15)
    return decode_device_output(proc.stdout)


def shell_quote(s):
    return "'" + s.replace("'", "'\\''") + "'"


def has_marker(out, marker):
    """True when the device printed `marker` **on a line of its own**.

    ⚠️ **The device echoes every command it runs**, so the *script text* is
    part of the output too.  A plain ``"MARKER" in out`` therefore matches
    the echo of ``echo MARKER`` -- and a check that is always true is
    worse than no check at all.

    That is not hypothetical: on 2026-12-07 the guard's supervisor check
    in ``r7s_install.py`` reported "no supervisor is alive" on a device
    whose supervisor was running the whole time (pid 1415) -- the echoed
    script line contained the word.  The install aborted even though
    everything was fine.

    ⇒ Match the marker **anchored to a line of its own**.  (Same rule as
    the rest of the project: the answer must own its line.)
    """
    return re.search(r"(?m)^" + re.escape(marker) + r"\s*$", out) is not None


def send_raw(script, settle=6.0, timeout=25.0):
    """Send a script to the device shell with *no escaping at all*.

    ``telnet()`` above has to push its commands through a local ``printf``, so
    ``%`` and ``$`` and backslashes all need hand-escaping -- two bugs came out
    of that. Here the script goes into a temp file and is piped to ``nc`` as raw
    bytes, which means heredocs and arbitrary file content work verbatim. Use
    this whenever the payload is more than a one-liner.

    A trailing ``sleep`` holds stdin open so the device shell does not exit
    before it has drained the heredoc.
    """
    import tempfile
    with tempfile.NamedTemporaryFile("wb", suffix=".sh", delete=False) as fh:
        fh.write(script.encode() if isinstance(script, str) else script)
        path = fh.name
    try:
        # `cat file; sleep settle` rather than `nc < file`: macOS nc tears the
        # connection down the moment stdin hits EOF, so the reply never arrives.
        # The trailing sleep is what keeps the socket open long enough to read.
        cmd = (
            f"( cat {shell_quote(path)}; sleep {settle} ) "
            f"| LC_ALL=C nc -w {int(timeout)} {device_host()} {PORT} "
            f"| LC_ALL=C tr -cd '\\11\\12\\15\\40-\\377'"
        )
        proc = subprocess.run(["/bin/bash", "-c", cmd], capture_output=True, timeout=timeout + 15)
        return decode_device_output(proc.stdout)
    finally:
        os.unlink(path)


def push_file(remote, data, settle=4.0, timeout=30.0):
    """Copy bytes to the device verbatim (heredoc, no encoding step).

    Return the device's own md5 of the result so the caller can prove the file
    arrived intact -- every transfer in this project has needed that check.

    ``timeout``/``settle`` are pass-throughs for big payloads: the device echoes
    the whole heredoc back, so a 44 KB guard needs far more than the default
    30 s on this power-saving link (2026-10-21: the one-command deploy's first
    run aborted here with "push returned no md5" -- nothing was replaced).
    """
    text = data.decode() if isinstance(data, bytes) else data
    if "\nKOEOF" in text:
        raise ValueError("payload contains the heredoc terminator")
    # A heredoc terminates with a newline, so appending one unconditionally
    # silently adds a blank line and changes the md5. Only add it if missing.
    body = text if text.endswith("\n") else text + "\n"
    script = (
        f"cat > {remote} << 'KOEOF'\n"
        f"{body}"
        "KOEOF\n"
        f"wc -c < {remote}; md5sum {remote}\n"
        "sleep 2\n"
    )
    out = send_raw(script, settle=settle, timeout=timeout)
    m = re.search(r"([0-9a-f]{32})", out)
    return m.group(1) if m else None


def pull_gzip(remote):
    """Pull a file off the device as gzip+hex and return the raw bytes."""
    out = telnet([f"gzip -c {remote} | od -An -v -tx1 | tr -d ' \\n'; echo"], settle=8.0, timeout=25.0)
    runs = sorted(re.findall(r"[0-9a-fA-F]{500,}", out), key=len, reverse=True)
    if not runs:
        raise RuntimeError("no hex payload came back; device command produced nothing")
    h = runs[0]
    if len(h) % 2:
        h = h[:-1]
    blob = bytes.fromhex(h)
    try:
        return gzip.decompress(blob)
    except OSError as e:
        raise RuntimeError(f"gzip payload corrupt ({len(blob)} B): {e}")


def md5(b):
    return hashlib.md5(b).hexdigest()


# --------------------------------------------------------------------------- #
# geometry assertions
# --------------------------------------------------------------------------- #

def load_png(data):
    try:
        import numpy as np
        from PIL import Image
    except ImportError:
        sys.exit("need pillow + numpy: pip install pillow numpy")
    im = Image.open(io.BytesIO(data))
    g = np.asarray(im.convert("L"))
    return g < 128          # True == dark


def assert_geometry(dark, verbose=True):
    """Check the dump against what orient-marker.lua was told to draw."""
    import numpy as np

    W, H = MARKER["size"]
    h, w = dark.shape
    fails = []

    if (w, h) != (W, H):
        fails.append(f"dump is {w}x{h}, expected {W}x{H}")

    t = MARKER["frame"]
    edges = {
        "top":    dark[:t, :].mean(),
        "bottom": dark[H - t:, :].mean(),
        "left":   dark[:, :t].mean(),
        "right":  dark[:, W - t:].mean(),
    }
    for name, frac in edges.items():
        if frac < 0.98:
            fails.append(f"frame edge '{name}' only {frac:.3f} dark (want >=0.98)")

    found = {}
    for name, (x0, y0, x1, y1) in MARKER["regions"].items():
        sub = dark[y0:y1, x0:x1]
        ys, xs = np.where(sub)
        if len(xs) == 0:
            fails.append(f"glyph '{name}' absent from its expected region")
            continue
        found[name] = (x0 + xs.mean(), y0 + ys.mean(), int(len(xs)))
        want = MARKER["centres"][name]
        # centroid of a triangle/arrow is not its box centre, so only sanity-check
        # that the ink is inside the box we drew it in.
        if not (x0 <= found[name][0] <= x1 and y0 <= found[name][1] <= y1):
            fails.append(f"glyph '{name}' centroid {found[name][:2]} outside {name} region")

    if verbose:
        print(f"  dump {w}x{h}, dark fraction {dark.mean():.4f}")
        print("  frame coverage:")
        for name, frac in edges.items():
            print(f"    {name:7s} {frac:.4f}  {'ok' if frac >= 0.98 else 'FAIL'}")
        print("  glyph centroids (buffer coords):")
        for name in ("square", "tri", "arrow", "plus", "circle"):
            if name in found:
                c = found[name]
                print(f"    {name:7s} ({c[0]:7.1f}, {c[1]:7.1f})  area={c[2]}")
            else:
                print(f"    {name:7s} MISSING")

    # The arrow is asymmetric vertically; use it as an orientation check.
    if "arrow" in found:
        x0, y0, x1, y1 = MARKER["regions"]["arrow"]
        sub = dark[y0:y1, x0:x1]
        top_ink = sub[: sub.shape[0] // 3].mean()
        bot_ink = sub[-sub.shape[0] // 3:].mean()
        head = "top" if top_ink > bot_ink else "bottom"
        if verbose:
            print(f"  arrow: heavier end is the {head} (top_ink={top_ink:.3f} bot_ink={bot_ink:.3f})")
            print("  => in BUFFER space the arrow points UP; panel mapping is applied by the driver")

    return fails, found


def assert_calib(dark, verbose=True):
    """Check the dump against what calib-marker.lua was told to draw.

    This is the marker we actually use, so this is the assertion set `geom`
    applies by default.
    """
    import numpy as np

    W, H = CALIB["size"]
    h, w = dark.shape
    fails = []
    if (w, h) != (W, H):
        fails.append(f"dump is {w}x{h}, expected {W}x{H}")

    t = CALIB["frame"]
    edges = {
        "top":    dark[:t, :].mean(),
        "bottom": dark[H - t:, :].mean(),
        "left":   dark[:, :t].mean(),
        "right":  dark[:, W - t:].mean(),
    }
    for name, frac in edges.items():
        if frac < 0.98:
            fails.append(f"frame edge '{name}' only {frac:.3f} dark (want >=0.98)")

    qw, qh = CALIB["quarter"]
    block = dark[:qh, :qw]
    block_dark = block.mean()
    # The white arrow carves a measurable notch out of the block.
    if not (0.55 <= block_dark <= 0.92):
        fails.append(f"top-left block only {block_dark:.3f} dark (want 0.55..0.92)")

    x0, y0, x1, y1 = CALIB["blank"]
    blank_dark = dark[y0:y1, x0:x1].mean()
    if blank_dark > 0.02:
        fails.append(f"area right of the block is {blank_dark:.3f} dark (want <=0.02)")

    found = {}
    for name, (gx0, gy0, gx1, gy1) in CALIB["regions"].items():
        sub = dark[gy0:gy1, gx0:gx1]
        ys, xs = np.where(sub)
        if len(xs) == 0:
            fails.append(f"glyph '{name}' absent from its expected region")
            continue
        found[name] = (gx0 + xs.mean(), gy0 + ys.mean(), int(len(xs)))

    # The arrow inside the shifted-vs-unshifted test: the wide head sits in the
    # upper part of the block, the thin shaft below it, so an upright arrow has
    # strictly more white in the top half than the bottom half.
    white = ~block
    top_white = int(white[: qh // 2].sum())
    bot_white = int(white[qh // 2:].sum())
    if top_white <= bot_white:
        fails.append(
            f"arrow is not pointing at the block's top edge "
            f"(white pixels top={top_white} bottom={bot_white})"
        )

    if verbose:
        print(f"  dump {w}x{h}, dark fraction {dark.mean():.4f}")
        print(f"  frame coverage (t={t}):")
        for name, frac in edges.items():
            print(f"    {name:7s} {frac:.4f}  {'ok' if frac >= 0.98 else 'FAIL'}")
        print(f"  top-left block {qw}x{qh} dark {block_dark:.3f}  "
              f"(white is the arrow)")
        print(f"  arrow white pixels: top {top_white} > bottom {bot_white} "
              f"-> points {'UP' if top_white > bot_white else 'DOWN'}")
        print(f"  blank area right of block: {blank_dark:.4f} dark")
        for name in ("tri", "circle", "plus"):
            if name in found:
                c = found[name]
                print(f"    {name:7s} ({c[0]:7.1f}, {c[1]:7.1f})  area={c[2]}")
            else:
                print(f"    {name:7s} MISSING")

    return fails, found


def cmd_geom(args):
    data = pull_gzip(REMOTE_PNG)
    print(f"pulled {len(data)} B, md5 {md5(data)}")
    # cross-check against the device's own md5
    out = telnet([f"md5sum {REMOTE_PNG}", f"ls -l {REMOTE_PNG}"])
    m = re.search(r"([0-9a-f]{32})", out)
    if m and m.group(1) != md5(data):
        print(f"FAIL md5 mismatch: device {m.group(1)} vs pulled {md5(data)}")
        return 1
    print("md5 matches device")
    # Staleness is the failure mode that used to pass silently: report the file
    # mtime so a dump from an earlier run cannot masquerade as a fresh one.
    t = re.search(r"\b(\w{3}\s+\d+\s+\d\d:\d\d)\b", out)
    if t:
        print(f"device mtime: {t.group(1)}")
    dark = load_png(data)
    fails, _ = (assert_geometry if getattr(args, "orient", False) else assert_calib)(dark)
    if fails:
        print("\nGEOMETRY FAIL:")
        for f in fails:
            print("  - " + f)
        return 1
    print("\nGEOMETRY OK: frame covers all four edges, block and arrow as drawn")
    return 0


def cmd_rota(args):
    """Run the marker at each KO_ROTA and report the buffer geometry of each.

    Note this inspects the BUFFER, so every value is expected to look identical;
    what differs is only what the driver does with it. The point is to confirm
    the driver does not transform our buffer before we hand it over, and to have
    a reproducible artefact per rotation for comparing against the panel later.
    """
    for rota in (0, 1, 2, 3):
        print(f"\n=== KO_ROTA={rota} ===")
        # Legacy path: orient-marker.lua is no longer deployed by apply.sh, so
        # push it here or this loop silently runs whatever stale copy is on the
        # device (or nothing at all).
        src = os.path.join(PORT_SRC, "orient-marker.lua")
        with open(src, "rb") as fh:
            push_file("/tmp/ko-port/orient-marker.lua", fh.read())
        out = telnet(
            [
                f"cd /user/koreader && KO_ROTA={rota} ./luajit /tmp/ko-port/orient-marker.lua",
                "grep -E 'geom|refreshFull' /tmp/orient-marker.log | tail -3",
            ],
            settle=22.0,
            timeout=40.0,
        )
        for line in out.splitlines():
            if "geom" in line or "refreshFull done" in line or "png dump" in line:
                print("   " + line.strip())
    print(
        "\nAll four should report geom 1404x1872 with a different effective g2d_rota.\n"
        "Use `geom` after any run to assert the buffer itself."
    )
    return 0


def cmd_calib(args):
    """Sweep KO_ROTA and leave the panel on a cue a human can read in one glance.

    This is the one thing that cannot be automated: the panel's pixels are not
    readable through any channel on this device, so the rotation needs a glance
    from a person. Everything else about the loop is automated, including the
    part that makes the glance cheap and unambiguous.
    """
    src = os.path.join(PORT_SRC, "calib-marker.lua")
    with open(src, "rb") as fh:
        data = fh.read()
    got = push_file("/tmp/ko-port/calib-marker.lua", data)
    want = md5(data)
    print(f"pushed calib-marker.lua  {len(data)} B  md5 {want}")
    if got and got != want:
        print(f"FAIL push md5 mismatch: device {got}")
        return 1

    rotas = [args.only] if args.only is not None else [0, 1, 2, 3]
    for rota in rotas:
        print(f"\n=== showing KO_ROTA={rota} (g2d_rota {rota * 90} deg) ===", flush=True)
        # Remove the dump first. If the run dies before writePNG, `geom` must
        # fail rather than validate the previous rotation's file.
        out = send_raw(
            "rm -f %s\n"
            "cd /user/koreader && KO_ROTA=%d ./luajit /tmp/ko-port/calib-marker.lua %d "
            ">/tmp/calib.out 2>&1; grep -E 'geom|clear refresh|png dump' /tmp/calib-marker.log\n"
            % (REMOTE_PNG, rota, rota),
            settle=14.0,
            timeout=40.0,
        )
        for line in out.splitlines():
            if re.search(r"geom|clear refresh|png dump|cue refresh", line):
                print("   " + line.strip())
        # Verify the buffer side immediately, while we know this run produced it.
        try:
            fails, _ = assert_calib(load_png(pull_gzip(REMOTE_PNG)), verbose=False)
            print("   buffer: " + ("OK" if not fails else "FAIL " + "; ".join(fails)))
        except Exception as exc:  # noqa: BLE001 - a failed verify must not hide the cue
            print(f"   buffer: could not verify ({exc})")
        if rota != rotas[-1]:
            time.sleep(1.0)

    print(
        "\nOn the panel you should now be looking at the LAST rotation shown.\n"
        "The one question worth asking: where is the solid black block?\n"
        "  block at the top-left of the device -> that KO_ROTA is correct\n"
        "  block at another corner             -> the arrow inside it still shows\n"
        "                                         which edge it thinks is 'up'"
    )
    return 0


def cmd_touchprobe(args):
    """Read the digitizer's own axis ranges -- the ground truth for mapping."""
    src = os.path.join(PORT_SRC, "touch-probe.lua")
    with open(src, "rb") as fh:
        data = fh.read()
    got = push_file("/tmp/ko-port/touch-probe.lua", data)
    if got and got != md5(data):
        print(f"FAIL push md5 mismatch: device {got} vs {md5(data)}")
        return 1
    out = send_raw(
        "cd /user/koreader && ./luajit /tmp/ko-port/touch-probe.lua %s 2>&1\n" % args.dev,
        settle=8.0,
        timeout=30.0,
    )
    for line in out.splitlines():
        s = line.strip()
        if s and not s.startswith("cd ") and "luajit" not in s:
            print(s)
    return 0



def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    g = sub.add_parser("geom", help="pull the dump and assert its geometry")
    g.add_argument("--orient", action="store_true",
                   help="assert orient-marker.lua's glyph set instead of calib's")
    sub.add_parser("rota", help="run the marker at KO_ROTA=0..3")
    c = sub.add_parser("calib", help="sweep rotations with a one-glance cue")
    c.add_argument("--only", type=int, choices=(0, 1, 2, 3),
                   help="show a single rotation instead of sweeping all four")
    t = sub.add_parser("touchprobe", help="read the digitizer's axis ranges")
    t.add_argument("--dev", default="/dev/input/event3")

    args = ap.parse_args()
    if args.cmd == "geom":
        return cmd_geom(args)
    if args.cmd == "rota":
        return cmd_rota(args)
    if args.cmd == "calib":
        return cmd_calib(args)
    if args.cmd == "touchprobe":
        return cmd_touchprobe(args)


if __name__ == "__main__":
    sys.exit(main())
