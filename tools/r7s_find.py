#!/usr/bin/env python3
"""Locate the R7s on the current LAN by its WiFi MAC and print the address.

Why this exists: the device gets its address over DHCP, so 192.168.1.8 is only
valid at home. At the office it is whatever the AP handed out, and both
r7s_cmd.py and r7s_verify.py read the target from R7S_HOST. Hard-coding an
address in notes/scripts is how a session gets spent debugging the wrong host.

Method: ping-sweep the local /24 (which populates the ARP cache), then match the
MAC. A ping sweep is used instead of mDNS/hostname because the vendor image runs
no avahi and the hostname is not distinctive.

Why there is a second method (2026-10-22): on this LAN the router answers ARP
**for the WiFi client** (proxy ARP). Evidence: `arp -an` shows 192.168.1.8,
.74, .133 and .203 all pointing at one MAC (<ROUTER_MAC>), the device
itself sees .74 as <ROUTER_MAC> (same vendor), and the R7s' own
<DEVICE_MAC> appears in the Mac's ARP table **nowhere** -- while telnet on
192.168.1.8:2323 answers with the R7s' own uptime, wlan0 MAC and
/user/r7s_net.status. So a MAC-only lookup reports "device not found" for a
device that is plainly there, and that false negative has already cost a
session (the 2026-10-19 note below). The fallback therefore asks the host
itself: connect to telnet 2323 and read back /sys/class/net/wlan0/address.

Usage:
    python3 tools/r7s_find.py                     # print the export line
    python3 tools/r7s_find.py --json              # machine readable
    eval "$(python3 tools/r7s_find.py --export)"  # set R7S_HOST in this shell
    python3 tools/r7s_find.py --subnet 10.0.5.0/24
"""

import argparse
import json
import os
import re
import socket
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

DEFAULT_MAC = os.environ.get("R7S_MAC", "<DEVICE_MAC>")
PORT = int(os.environ.get("R7S_PORT", "2323"))
# The **model** of the device: every R7s reports this (SPEC 12.2 uses the
# same field to name the vendor firmware images).  It is a product
# identity, not a device identity, so it is safe to publish -- unlike the
# MAC, which identifies one machine and is scrubbed in the public repo.
MODEL = os.environ.get("R7S_MODEL", "epd78a")


def local_ipv4():
    """Local address of the interface that would reach the internet."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        s.connect(("8.8.8.8", 80))  # no packet is sent for UDP
        return s.getsockname()[0]
    finally:
        s.close()


def default_iface():
    """Interface of the default route, e.g. en0."""
    try:
        out = subprocess.run(["route", "-n", "get", "default"],
                             capture_output=True, text=True).stdout
    except OSError:
        return None
    m = re.search(r"interface:\s*(\S+)", out)
    return m.group(1) if m else None


def iface_ipv4(iface):
    try:
        out = subprocess.run(["ifconfig", iface],
                             capture_output=True, text=True).stdout
    except OSError:
        return None
    m = re.search(r"inet (\d+\.\d+\.\d+\.\d+)", out)
    return m.group(1) if m else None


def candidate_subnets():
    """Ordered /24 prefixes worth sweeping.

    Do not trust the UDP-connect trick here: with a VPN or a proxy in the path
    it answers with the tunnel address (198.18.x.x was observed), which sweeps
    a network that has nothing to do with the LAN. The ARP cache is the honest
    source, because the device talks to this Mac on the same broadcast domain.
    """
    seen = []
    for ip in arp_table().values():
        if ip.startswith("224.") or ip.startswith("239."):
            continue
        prefix = ip.rsplit(".", 1)[0]
        if prefix not in seen:
            seen.append(prefix)
    for iface in (default_iface(), "en0"):
        if not iface:
            continue
        ip = iface_ipv4(iface)
        if ip and not ip.startswith(("127.", "169.254.", "198.18.", "198.19.")):
            prefix = ip.rsplit(".", 1)[0]
            if prefix not in seen:
                seen.append(prefix)
    try:
        ip = local_ipv4()
        if not ip.startswith(("127.", "169.254.", "198.18.", "198.19.")):
            prefix = ip.rsplit(".", 1)[0]
            if prefix not in seen:
                seen.append(prefix)
    except OSError:
        pass
    return seen


def ping(ip, timeout=2):
    # 2s, not 1s: the R7s is a power-saving WiFi client and its first reply
    # after an idle period measures 48-249 ms, with the very first packet
    # sometimes dropped while the radio wakes. At -t 1 that first packet loss
    # is enough for the kernel to mark the ARP entry `incomplete`, and the
    # single sweep then reports "device not found" for a device that is plainly
    # there (2026-10-19: cost a wrong conclusion, `--no-sweep` found it at once).
    subprocess.run(["ping", "-c", "1", "-t", str(timeout), ip],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def arp_table():
    """mac -> ip map from the kernel's view. macOS and Linux print differently."""
    out = subprocess.run(["arp", "-an"], capture_output=True, text=True).stdout
    table = {}
    for line in out.splitlines():
        ip = re.search(r"\((\d+\.\d+\.\d+\.\d+)\)", line)
        mac = re.search(r"(([0-9a-f]{1,2}:){5}[0-9a-f]{1,2})", line, re.I)
        if ip and mac and "incomplete" not in line:
            # macOS prints unpadded octets for entries it did not learn itself
            # (e.g. 1:0:5e:0:0:fb), so pad each field before comparing.
            octets = mac.group(1).lower().split(":")
            table[":".join(o.zfill(2) for o in octets)] = ip.group(1)
    return table


def arp_entries(prefix=None):
    """ip -> mac map (the inverse of :func:`arp_table`).

    Needed for the "the device is up but this Mac cannot reach it" case: the
    ARP cache may hold a **wrong** MAC for the device's address (this LAN's
    router answers ARP on the wireless client's behalf), in which case the
    table looks perfectly healthy while every SYN goes to the wrong place.
    """
    out = subprocess.run(["arp", "-an"], capture_output=True, text=True).stdout
    entries = {}
    for line in out.splitlines():
        ip = re.search(r"\((\d+\.\d+\.\d+\.\d+)\)", line)
        mac = re.search(r"(([0-9a-f]{1,2}:){5}[0-9a-f]{1,2})", line, re.I)
        if ip and mac and "incomplete" not in line:
            octets = mac.group(1).lower().split(":")
            entries[ip.group(1)] = ":".join(o.zfill(2) for o in octets)
    if prefix:
        entries = {ip: m for ip, m in entries.items() if ip.startswith(prefix + ".")}
    return entries


def flush_arp(ip):
    """Drop one host's ARP entry. Returns (ok, message).

    ``arp -d`` needs root on macOS ("writing to routing socket: Operation not
    permitted"), so try it plainly first and then with a non-interactive sudo
    (``-n`` never waits for a password).
    """
    r = subprocess.run(["arp", "-d", ip], capture_output=True, text=True)
    if r.returncode == 0:
        return True, f"arp -d {ip}: ok"
    try:
        r2 = subprocess.run(["sudo", "-n", "arp", "-d", ip],
                            capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return False, f"arp -d {ip}: {r.stderr.strip() or r.returncode}; sudo: {exc}"
    if r2.returncode == 0:
        return True, f"sudo arp -d {ip}: ok"
    return False, (f"arp -d {ip}: {r.stderr.strip() or r.returncode}"
                   f"  (需要 root：sudo arp -d {ip})")


def port_open(ip, port, timeout=1.5):
    try:
        with socket.create_connection((ip, port), timeout=timeout):
            return True
    except OSError:
        return False


def telnet_ask(ip, port, cmd_bytes, pattern, timeout=6.0):
    """Ask the host at ``ip`` one question over telnet and match the answer.

    The device's telnetd hands out a root shell, so one command is enough.

    Two details that cost a debug round: the server opens with IAC option
    negotiation (0xff 0xfd/0xfb ...) and a raw socket that ignores it leaves
    the command sitting in the negotiation buffer -- nc answers the options,
    which is why nc works and a plain socket does not. So every option is
    refused here, and the command is sent again after the first read in case
    the first copy was swallowed.
    """
    rx = re.compile(pattern)
    buf = b""
    try:
        with socket.create_connection((ip, port), timeout=timeout) as s:
            s.settimeout(timeout)
            deadline = time.time() + timeout
            sent = 0
            while time.time() < deadline:
                try:
                    chunk = s.recv(4096)
                except socket.timeout:
                    break
                if not chunk:
                    break
                buf += chunk
                m = rx.search(buf)
                if m:
                    return m.group(1).decode().lower()
                # Refuse what the server offers: WONT for its DO options,
                # DONT for its WILL options. That ends the negotiation and
                # lets the shell start.
                for verb, opt in ((b"\xfc", b"\x01"), (b"\xfc", b"\x1f"),
                                  (b"\xfe", b"\x01"), (b"\xfe", b"\x03")):
                    s.sendall(b"\xff" + verb + opt)
                if sent < 2:
                    time.sleep(0.5)
                    s.sendall(cmd_bytes)
                    sent += 1
    except OSError:
        return None
    m = rx.search(buf)
    return m.group(1).decode().lower() if m else None


def telnet_wlan0_mac(ip, port, timeout=6.0):
    """Ask the host for its wlan0 MAC over telnet.

    This is the identity check the ARP cache cannot provide when the router
    answers ARP on the client's behalf.
    """
    return telnet_ask(ip, port,
                      b"cat /sys/class/net/wlan0/address\n",
                      rb"((?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2})",
                      timeout=timeout)


def telnet_model(ip, port, timeout=6.0):
    """Ask the host for its **model** (``epd78a`` for the R7s).

    ⚠️ **This is the discovery path that works in the public repo.**

    The MAC is a *device* identity: it belongs to one machine and must
    never be published (it is in ``publish-scrub.tsv`` as
    ``<DEVICE_MAC>``).  The model is a *product* identity: every R7s
    reports ``epd78a``, it is printed on the box, and it is in the public
    README already.  So a public user can find their device by asking
    "who is on the other end of telnet 2323?" and checking that it says
    ``epd78a`` -- no private identifier needed.

    The command is the one the vendor's own firmware naming uses
    (SPEC 12.2): ``cat /proc/cpuinfo | grep "system type"``.

    ⚠️ **The pattern must not match the echo of the command.**  The device
    echoes what it is told, so the line
    ``cat /proc/cpuinfo | grep "system type" | cut -d" " -f3`` comes back
    too -- and any pattern that merely looks for "system type" matches
    that echo (and captures ``f3`` from it).  The real answer is the
    model **on a line of its own** (the ``cut`` reduced it to one field),
    so the pattern demands a whole line that is nothing but the model.
    """
    return telnet_ask(ip, port,
                      b'cat /proc/cpuinfo | grep "system type" | cut -d" " -f3\n',
                      rb"(?m)^([0-9a-zA-Z][0-9a-zA-Z_-]{3,15})\s*$",
                      timeout=timeout)


def scan_by_identity(prefix, mac, port=PORT, workers=32, exhaustive=False,
                     connect_timeout=0.8, probe_timeout=6.0):
    """Find the device by asking the hosts on the telnet port who they are.

    Proxy ARP hides the device's MAC from the ARP cache; the device still
    answers on its own telnet port. The ARP table is only a hint about which
    hosts are alive, so every candidate's identity is confirmed before it
    counts -- a random telnet server on the LAN must not be mistaken for the
    R7s.

    ``exhaustive=False`` trusts the ARP table for the candidate list (12
    hosts here, 1.6s); ``exhaustive=True`` sweeps the whole /24 (6.5s) for
    the case where the device is not in the cache at all.
    """
    live = sorted({ip for ip in arp_table().values() if ip.startswith(prefix + ".")})
    candidates = live if (live and not exhaustive) else \
        [f"{prefix}.{i}" for i in range(1, 255)]
    with ThreadPoolExecutor(max_workers=workers) as pool:
        opened = [h for h in pool.map(
            lambda h: h if port_open(h, port, timeout=connect_timeout) else None,
            candidates) if h]
    if not opened:
        return None
    with ThreadPoolExecutor(max_workers=min(8, len(opened))) as pool:
        seen = list(pool.map(
            lambda h: telnet_wlan0_mac(h, port, timeout=probe_timeout), opened))
    for host, host_mac in zip(opened, seen):
        if host_mac == mac:
            return host
    return None


def scan_by_model(prefix, model=MODEL, port=PORT, workers=32, exhaustive=False,
                  connect_timeout=0.8, probe_timeout=6.0):
    """Find the device by its **model**, with no private identifier involved.

    This is the path the **public repo** can use: the MAC of the
    maintainer's machine is scrubbed to ``<DEVICE_MAC>`` there, so
    matching by MAC can only ever fail.  The model (``epd78a``) is a
    product identity -- it is printed on the box and in the README -- so
    asking every host on the telnet port "what are you?" is enough.

    Same shape as :func:`scan_by_identity`, but the question is the model
    instead of the MAC.
    """
    live = sorted({ip for ip in arp_table().values() if ip.startswith(prefix + ".")})
    candidates = live if (live and not exhaustive) else \
        [f"{prefix}.{i}" for i in range(1, 255)]
    with ThreadPoolExecutor(max_workers=workers) as pool:
        opened = [h for h in pool.map(
            lambda h: h if port_open(h, port, timeout=connect_timeout) else None,
            candidates) if h]
    if not opened:
        return None
    with ThreadPoolExecutor(max_workers=min(8, len(opened))) as pool:
        seen = list(pool.map(
            lambda h: telnet_model(h, port, timeout=probe_timeout), opened))
    for host, host_model in zip(opened, seen):
        if host_model and host_model.lower() == model.lower():
            return host
    return None


def locate(mac, subnet=None, sweep=True, port=PORT, model=None):
    """Return the device's current IPv4, or None.

    The single place that answers "where is it". ``main()`` below is the CLI
    around it; ``r7s_verify`` imports it so that every tool resolves the same
    way instead of each carrying its own default address.

    The ARP cache is tried first because it is free and usually warm. It is
    *not* trusted on its own: entries expire in ~20 min, so a cold cache looks
    exactly like "the device is gone" -- which is why the sweep is the fallback
    rather than an optional extra. ``main()`` still reports whether the socket
    actually answers, so a warm-but-wrong entry surfaces as "telnet CLOSED"
    instead of passing silently.

    ⚠️ **The model fallback is what makes this work in the public repo.**
    There the MAC is scrubbed to the placeholder ``<DEVICE_MAC>``, so a
    MAC lookup can never match.  The model (``epd78a``) is a *product*
    identity and is safe to publish, so when the MAC path finds nothing the
    device is identified by asking the telnet port what model it is.
    """
    mac = mac.lower()

    hit = arp_table().get(mac)
    if hit:
        return hit

    if not sweep:
        return None

    prefixes = [subnet.rsplit(".", 1)[0]] if subnet else candidate_subnets()
    for prefix in prefixes:
        # Cheap path first: ask the hosts that are on the telnet port who they
        # are. On a LAN whose router answers ARP for its wireless clients the
        # MAC never reaches the ARP cache, so this is the only way there.
        found = scan_by_identity(prefix, mac, port)
        if found:
            return found
        hosts = [f"{prefix}.{i}" for i in range(1, 255)]
        # Two passes per subnet. The first one wakes a power-saving client
        # and can lose the packet whose reply would have populated the ARP
        # cache; the second, now that the radio is awake, resolves it.
        for _ in range(2):
            with ThreadPoolExecutor(max_workers=64) as pool:
                list(pool.map(ping, hosts))
            found = arp_table().get(mac)
            if found:
                return found
        # The sweep did not produce the MAC either: ask every host on the
        # subnet, not only the ones the ARP cache knows about.
        found = scan_by_identity(prefix, mac, port, exhaustive=True)
        if found:
            return found
        # Last resort, and the **only** path that works in the public repo:
        # identify the device by its model instead of its MAC.
        if model:
            found = scan_by_model(prefix, model, port)
            if found:
                return found
            found = scan_by_model(prefix, model, port, exhaustive=True)
            if found:
                return found
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mac", default=DEFAULT_MAC, help="target MAC (default R7S_MAC)")
    ap.add_argument("--model", default=MODEL,
                    help=f"device model to fall back on (default {MODEL})")
    ap.add_argument("--subnet", help="CIDR to sweep, e.g. 192.168.1.0/24")
    ap.add_argument("--port", type=int, default=PORT, help="telnet port to confirm")
    ap.add_argument("--no-sweep", action="store_true",
                    help="only read the ARP cache, do not ping the subnet")
    ap.add_argument("--export", action="store_true", help="print an export line for eval")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--flush-arp", metavar="IP",
                    help="drop this host's ARP entry before looking (needs root: "
                         "sudo arp -d). Use it when the device is known to be up "
                         "but this Mac still cannot reach it.")
    args = ap.parse_args()

    if args.flush_arp:
        ok, msg = flush_arp(args.flush_arp)
        print(f"flush-arp {args.flush_arp}: {msg}", file=sys.stderr)
        if not ok:
            print("  → 没清掉也没关系：ARP 缓存最长 ~20 min，过期后自己会重查；",
                  file=sys.stderr)
            print("    但**设备侧要先确认它是开着的**（telnet 2323 / /proc/uptime）。",
                  file=sys.stderr)

    mac = args.mac.lower()
    # In the published repo the MAC is the placeholder ``<DEVICE_MAC>`` --
    # it identifies the maintainer's machine and must not be published.
    # A placeholder can never match, so the lookup falls back to the
    # model, which is a product identity and is safe to publish.
    placeholder = (not mac) or ("<" in mac) or (" " in mac) or len(mac) != 17
    if placeholder:
        print(f"note: the MAC in this tree is a placeholder ({mac}); "
              f"identifying the device by model ({args.model}) instead",
              file=sys.stderr)
    hit = locate(mac, subnet=args.subnet, sweep=not args.no_sweep,
                 port=args.port, model=args.model)

    if hit:
        ok = port_open(hit, args.port)
        result = {"ip": hit, "mac": mac, "port": args.port, "telnet": ok,
                  "R7S_HOST": hit}
        if args.json:
            print(json.dumps(result))
        elif args.export:
            print(f'export R7S_HOST={hit}')
        else:
            if placeholder:
                print(f"device   {hit}  (model {args.model})")
            else:
                print(f"device   {hit}  ({mac})")
            print(f"telnet   {args.port}: {'open' if ok else 'CLOSED'}")
            if not ok:
                print("         ARP answered but the port is not listening: the guard")
                print("         may still be bringing the link up, or wpa_supplicant is")
                print("         down. Retry in ~20s before assuming a wrong host.")
            print(r'         eval "$(python3 tools/r7s_find.py --export)"')
        sys.exit(0 if ok else 3)

    if args.json:
        print(json.dumps({"ip": None, "mac": mac, "telnet": False}))
    else:
        print(f"device not found on this LAN (looked for {mac})", file=sys.stderr)
        print("  - is the device on the same AP as this Mac?", file=sys.stderr)
        print("  - it only stores the home SSID; it must be joined in Qtopia", file=sys.stderr)
        print("  - if it just booted, the guard needs ~35s before wlan0 associates",
              file=sys.stderr)
        print("  - this LAN's router answers ARP for its clients, so the device's MAC"
              " never enters the ARP cache; the telnet-port fallback was tried too",
              file=sys.stderr)
        print(f"  - the model fallback ({args.model}) was tried as well", file=sys.stderr)
        print("  - **最快的办法：屏幕上「WiFi 传输」直接显示 IP ⇒ "
              "R7S_HOST=<IP> 传给每条命令**", file=sys.stderr)
        # --- ARP 状态：这一段是 2026-11-07 那两次「设备明明开着却连不上」的教训 ---
        prefixes = [args.subnet.rsplit(".", 1)[0]] if args.subnet else candidate_subnets()
        for p in prefixes:
            ent = arp_entries(p)
            if not ent:
                continue
            print(f"  - ARP cache in {p}.0/24 (ip -> mac):", file=sys.stderr)
            for ip, m in sorted(ent.items(), key=lambda kv: int(kv[0].split(".")[-1])):
                mark = "   <= 设备 MAC" if m == mac else ""
                print(f"      {ip:16s} {m}{mark}", file=sys.stderr)
        print("  - ⚠️ **「Mac 连不上」≠「设备没起来」**：本 LAN 的路由器会代答 ARP，",
              file=sys.stderr)
        print("    所以 ARP 缓存里 设备的IP 可能指向**别的 MAC** ⇒ 你的 SYN 送不到设备；",
              file=sys.stderr)
        print("    macOS 的 ARP 缓存 TTL ≈ 20 min ⇒ 过期重查才通（2026-11-07 实测两次：",
              file=sys.stderr)
        print("    一次 11 min、一次 19 min，而设备那边一直好着 —— telnetd 从开机起就在听）。",
              file=sys.stderr)
        print("    解除办法：`sudo arp -d <ip>`（需要 root；本工具的 --flush-arp 也能试），",
              file=sys.stderr)
        print("    或者直接等过期。**先在设备侧确认它开着**：telnet 2323 / `cat /proc/uptime`",
              file=sys.stderr)
        print("    / `netstat -ltn | grep 2323` / `tail /user/r7s_coldboot.log`"
              "（探针每 5 s 记一行 ip/sp/cr/ko）。", file=sys.stderr)
    sys.exit(1)


if __name__ == "__main__":
    main()
