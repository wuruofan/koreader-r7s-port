#!/usr/bin/env python3
"""量「按下电源键 → PMIC 切电」的真实时延（Mac 侧测，设备零改动）。

为什么需要这个工具（2026-10-27）
--------------------------------
关机时序里有一个数**从来没被实测过**，而它恰恰是时序设计的**输入**：

    设备树 `pmu_powkey_off_time = 0x1770 = 6000 ms`
    —— 这 6000 ms 从**什么时候**起算，只有两种可能：
        A. 从**按下**起算       ⇒ 切电 ≈ 按下后 6.0 s
        B. 从**长按判定**起算   ⇒ 切电 ≈ 按下后 7.5 s（长按判定在 +1.5 s）

    「终态帧（『已关机』）」该排在多晚，完全取决于这个数：
        排太早 ⇒ 用户看到「已关机」就松手 ⇒ PMIC **取消**切电 ⇒ 画面弹回
                （用户 2026-10-27 的原话：「松手又会展示到 koreader 界面」）；
        排太晚 ⇒ e-ink 波形还没跑完就断电 ⇒ 屏上留半张图。

    ⇒ 在拿到实测值之前，只能取一个**两种可能都还留得住余量**的保守值。

怎么测（只看设备什么时候消失，不碰设备内部）
----------------------------------------------
    · 先从设备读一次 `/proc/uptime`（**单调**时钟，不受墙钟跳变影响），
      同时记下 Mac 侧时刻 ⇒ 得到「Mac 墙钟 ↔ 设备 up」的对齐关系；
    · 然后每 `--interval` 秒探一次活：
        **ICMP（系统 ping）做高频探测** + **TCP 只在 ICMP 失败时才连**做交叉验证
        ⇒ 判定「断电」要**两个信号同时不通**（ICMP 历史上单独用过，不可靠）；
    · 设备彻底消失的时刻就是**切电时刻**；
    · 切电时刻换算回设备 up，再与设备日志里「电源键：按下 up=…」相减
      ⇒ 得到**按下 → 切电**的真实时延。

⚠️ 为什么 TCP 只在 ICMP 失败时才连（2026-10-27 实测踩到）：
   telnetd **一次只接一个连接**；探活用的 RST 连接让服务端子进程要一会儿才退出
   ⇒ 探得太快（0.25~0.5 s/次）会把它的 accept 队列塞满 ⇒ **探活自己制造假失败**
   （实测：失败后又连上了 78 s；第一版工具把「第一次失败」当成切电 ⇒ 算错几十秒）。
   ⇒ 现在 ICMP 负责高频（不碰 telnetd），TCP 只做低频交叉验证。

⚠️ 这台设备只有一条生命通道（telnet 2323 @ wlan0）⇒ 本工具**只读不写**：
   探活用的是「连上就 RST 掉」，不登录、不执行任何命令、不碰 wlan0。

用法
----
    # 1) 起工具（它会先打印设备 up，然后一直探到设备消失）
    python3 tools/r7s_cut_watch.py

    # 2) 用户长按电源键直到屏幕熄灭（设备断电）
    # 3) 设备重新开机后，从 /user/ko_r7s.log 里取「电源键：按下 up=…」
    #    （那一行会在终态帧时被镜像进 /user，断电后仍在）
    #    再算：Δ = up_切电 − up_按下
    python3 tools/r7s_cut_watch.py --press-up 5184.24     # 直接算 Δ
"""

import argparse
import json
import os
import re
import socket
import struct
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import r7s_verify  # noqa: E402

PORT = int(os.environ.get("R7S_PORT", "2323"))


def icmp_probe(host, deadline=1):
    """ICMP 探活（走系统 `ping`；不发任何会话 ⇒ 不会碰 telnetd 的 accept 队列）。

    ⚠️ 2026-10-27 实测：本机**会回 ICMP**（系统 ping 8/8 成功，每次 ~20 ms；
    第一次 ~0.7 s 是 WiFi 省电态的唤醒延迟）。
    但历史上出现过「telnet 正常、ping 连续 60 秒不可达」⇒ **ICMP 单独用不可靠**
    ⇒ 只用它做**高频探测**，判定断电要**再由 TCP 交叉验证**（见 `main`）。

    ⚠️ 不用 raw ICMP socket：macOS 的 `SOCK_DGRAM/IPPROTO_ICMP` 在本机**收不到回应**
    （实测 2 次都超时，而系统 ping 同地址 8/8 通）⇒ 直接调 `ping`。
    """
    try:
        p = subprocess.run(["ping", "-c", "1", "-t", str(deadline), host],
                           capture_output=True, text=True)
        return p.returncode == 0
    except Exception:
        return None                     # 调不动 ping ⇒ 交给调用方退化成 TCP


def probe(host, port, timeout=0.8):
    """连一下就断（发 RST），只用来判断「设备还在不在」。

    ⚠️ 必须用 RST 而不是正常 close：telnetd **一次只接一个连接**，
       正常 close 时服务端的子 shell 还活着（等登录超时）
       ⇒ 会把后面真正要用的命令通道堵住。
       `SO_LINGER(0)` ⇒ close() 直接发 RST ⇒ 服务端那条会话立刻死掉。

    ⚠️⚠️ **探得太快会自己制造假失败**（2026-10-27 实测）：
       RST 之后服务端的子进程要一会儿才退出 ⇒ 4 次/秒的探活会把
       telnetd 的 accept 队列塞满 ⇒ 出现**连不上**的瞬时失败，
       而设备其实活得好好的（实测：失败后 78 s 又连上了；0.5 s 间隔仍有）。
       ⇒ **TCP 只在 ICMP 失败时才连**（低频）⇒ 不会自己制造假失败。
    """
    try:
        s = socket.create_connection((host, port), timeout=timeout)
    except OSError:
        return False
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    except OSError:
        pass
    try:
        s.close()
    except OSError:
        pass
    return True


def read_uptime(host):
    """读一次设备的 /proc/uptime，返回 (up, t_seen)。

    `t_seen` = **收到那一行的时刻**（不是一个事后补的时间戳）。

    ⚠️⚠️ 为什么不用 `r7s_verify.send_raw`（2026-10-27 实测踩到）：
       `send_raw` 要等 `settle`（3 s）才返回 ⇒ 在它返回后才取时间戳
       ⇒ 时间戳比设备真实读数**晚 ~3.2 s** ⇒ 换算出来的 up 偏小 3.2 s
       ⇒ Δ 算出来是「1 秒级」的荒谬值，还把「按下的时刻」推到了切电之后。
    ⇒ 这里自己拿 socket 读：**读到那一行立刻打戳**（误差 ≈ 一个网络来回 ~20 ms）。
    """
    s = socket.create_connection((host, PORT), timeout=5)
    try:
        s.settimeout(1.5)
        s.sendall(b"\n")
        time.sleep(0.15)
        s.sendall(b"cat /proc/uptime\n")
        buf = b""
        deadline = time.time() + 8.0
        while time.time() < deadline:
            try:
                chunk = s.recv(4096)
            except socket.timeout:
                continue
            if not chunk:
                break
            buf += chunk
            # 只留可打印 ASCII（滤掉 telnet 协商字节与 shell 提示符）
            txt = "".join(chr(c) if 32 <= c < 127 else "\n" for c in buf)
            m = re.search(r"(?m)^\s*([0-9]+\.[0-9]+)\s+([0-9]+\.[0-9]+)\s*$", txt)
            if m:
                return float(m.group(1)), time.time()
    finally:
        try:
            s.close()
        except OSError:
            pass
    raise RuntimeError("读不到设备的 /proc/uptime（收到的内容：%r）" % buf[-200:])


def main():
    ap = argparse.ArgumentParser(description="实测「按下 → PMIC 切电」的时延")
    ap.add_argument("--host", help="设备 IP（默认按 MAC 现查）")
    ap.add_argument("--interval", type=float, default=0.5, help="探活间隔（秒）")
    ap.add_argument("--timeout", type=float, default=180.0, help="最多等多久（秒）")
    ap.add_argument("--misses", type=int, default=4,
                    help="连续几次连不上才算断电（防瞬时抖动误判）")
    ap.add_argument("--press-up", type=float,
                    help="设备日志里「按下」那一行的 up=，给了就直接算 Δ")
    ap.add_argument("--json", help="把结果写到这个文件")
    args = ap.parse_args()

    if args.host:
        os.environ["R7S_HOST"] = args.host
    host = r7s_verify.device_host()
    print(f"设备：{host}")

    try:
        up0, t_base = read_uptime(host)
    except Exception as exc:
        print(f"!! {exc}")
        return 2
    print(f"对齐基准：设备 up={up0:.2f} @ Mac 墙钟 {time.strftime('%H:%M:%S', time.localtime(t_base))}"
          f"（此后任意时刻 t，设备 up ≈ {up0:.2f} + (t − {t_base:.3f})）")
    print("现在请长按电源键，直到屏幕熄灭（设备断电）……")
    print("（探活中；每 %.2f s 探一次，连续 %d 次连不上即判定断电）"
          % (args.interval, args.misses))
    sys.stdout.flush()

    last_ok = None
    streak_start = None     # 当前这一串失败的起点
    n_fail = 0
    n_transient = 0        # 中途又连上了 ⇒ 之前那些失败是探活自己制造的
    t_start = time.time()
    while True:
        now = time.time()
        if now - t_start > args.timeout:
            print("!! 超时：设备一直没消失（是没断电？还是长按时长不够？）")
            return 2
        alive = icmp_probe(host)
        if alive is None:                 # 调不动 ping ⇒ 退化成纯 TCP
            alive = probe(host, PORT)
        elif not alive:
            # ICMP 失败 ⇒ **用 TCP 交叉验证**（低频 ⇒ 不会堵 accept 队列）
            alive = probe(host, PORT)
            if alive:
                n_transient += 1
                alive = True
        if alive:
            if n_fail:
                n_transient += n_fail
            last_ok = now
            n_fail = 0
            streak_start = None
        else:
            if n_fail == 0:
                streak_start = now
            n_fail += 1
            if n_fail >= args.misses:
                break
        time.sleep(args.interval)

    # 切电时刻落在 **(最后一次连得上, 最终失败连段的起点]** 这个区间里：
    #   · 最后一次连得上 ⇒ 那一刻设备还活着；
    #   · 失败连段起点 ⇒ 那一刻已经连不上了。
    # ⚠️⚠️ **不能用「第一次连不上」**（2026-10-27 实测踩到）：
    #   那是探活自己制造的假失败（失败后 78 s 又连上了）⇒ 用它会把切电时刻
    #   算早几十秒 ⇒ Δ 偏大 ⇒ 余量看起来比实际宽。
    up_cut_early = up0 + ((last_ok or t_base) - t_base)
    up_cut_late = up0 + ((streak_start or last_ok or t_base) - t_base)

    print()
    print("=== 结果 ===")
    print(f"  最后一次连得上：{time.strftime('%H:%M:%S', time.localtime(last_ok))}"
          f"（相对基准 {last_ok - t_base:+.2f} s）")
    print(f"  失败连段起点：  {time.strftime('%H:%M:%S', time.localtime(streak_start))}"
          f"（相对基准 {streak_start - t_base:+.2f} s）")
    if n_transient:
        print(f"  ⚠️ 途中出现过 {n_transient} 次假失败"
              f"（ICMP 掉了但 TCP 还通 ⇒ ICMP 在本机不可靠，已由 TCP 兜住）")
    print(f"  设备 up（切电时刻）：{up_cut_early:.2f} … {up_cut_late:.2f}")
    print(f"  ⇒ **按下 → 切电** = up_切电 − up_按下")
    print(f"    DT 里 `pmu_powkey_off_time` = 6000 ms ⇒ 若它从「按下」起算 ⇒ ≈6.0 s；")
    print(f"    若它从「长按判定」（+1.5 s）起算 ⇒ ≈7.5 s。")

    result = {
        "host": host,
        "up0": up0,
        "t_base": t_base,
        "last_ok": last_ok,
        "streak_start": streak_start,
        "up_cut_early": up_cut_early,
        "up_cut_late": up_cut_late,
        "transient_failures": n_transient,
    }

    if args.press_up is not None:
        d1 = up_cut_early - args.press_up
        d2 = up_cut_late - args.press_up
        print()
        print(f"  按下 up={args.press_up:.2f} ⇒ **Δ = {d1:.2f} … {d2:.2f} s**")
        print(f"  ⇒ 终态帧（含 ~0.46 s 波形）必须在这个时刻之前跑完 ⇒ 可用余量 = Δ − 波形时间")
        result["press_up"] = args.press_up
        result["delta_cut_s"] = [d1, d2]

    if args.json:
        with open(args.json, "w") as fh:
            json.dump(result, fh, indent=2)
        print(f"  结果已写入 {args.json}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
