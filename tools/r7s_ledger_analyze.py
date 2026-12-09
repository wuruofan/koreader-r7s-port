#!/usr/bin/env python3
"""账本分析器：把设备上的 `/user/ko_submit.log` 拆成「谁发的闪、什么时候发的」。

用法：
    python3 tools/r7s_ledger_analyze.py /tmp/r7s_pull/ko_submit.log
    python3 tools/r7s_ledger_analyze.py --boot <boot_start_epoch_ms> <file>

背景（2026-10-30 写这台工具的原因 —— **别再用一次性脚本重做这些坑**）：

1. **一份账本里混着好几次开机的数据。**
   `ko_submit.log` 是追加写的，设备重启后继续写 ⇒ 文件里有 N 次开机。
   分段靠 `up=`（`/proc/uptime`，单调）与账本墙钟的差：
       boot_start ≈ epoch_ms − up × 1000
   用它把每行归属到某次开机。**光按 epoch 窗口切会切错**：
   这台机器的墙钟会跳 8 小时，不同次开机的 epoch 可能差好几年。

2. **S 行没有 `up=`**，只有 epoch 毫秒；P 行两个都有。
   ⇒ 对齐时**一律用 epoch**，不要用 `up=` 去 grep S 行（会一条都找不到）。

3. **波形编号**（真值来自设备上 `/user/koreader/ffi/sunxi_kobo_h.lua`，
   ⚠️ **2026-10-30 订正：这里原先写反了**，害我把整屏 GL16 误读成 DU）：
       EINK_DU_MODE   = 2   → `wfm=2`  = DU    （2 色抖动，不闪）
       EINK_GC16_MODE = 4   → `wfm=4`  = GC16  （**黑白闪**）
       EINK_A2_MODE   = 16  → `wfm=16` = A2
       EINK_GL16_MODE = 32  → `wfm=32` = GL16  （16 级灰，不闪）
       EINK_GLR16_MODE= 64  → `wfm=64` = GLR16 （⚠️ 本机楔死驱动，禁用）
   **只有 `wfm=4` 是黑白闪。**

4. **UI 坐标 → 内存坐标**（面板是横屏画布 + `bb:setRotation(3)`）：
       memory = (UI_y, 1404 − (UI_x + UI_w), UI_h, UI_w)
   用来判断「我们那次 polish 的区域」和「实际那一帧的区域」是不是同一个。

5. **`action=input` 在 v8 之前指的是「主循环迭代」**，不是「一次用户输入」
   （`UIManager:handleInput` 是主循环本身，uimanager.lua:1459）。
   ⇒ 用它判断「用户是否在操作」会**严重高估**活动密度。
   v8 起补丁改用 `action=loop`，交互活动改由 `handleInputEvent` 计数。

6. **切「哪次开机」用 `up=`，不要用 epoch 反推**（2026-11-02 踩过）：
   墙钟会跳 ⇒ `epoch − up×1000` 的聚类会把不同开机混成一簇，
   实测直接切到了 **36 小时前**的那次开机，把 v10.1 的旧行为当成了 v10.2 的回归。
   ⇒ 用 `--uptime <当前 /proc/uptime 秒数>`：P 行自带的 `up=` 是设备自己写的，可信。
   S 行没有 `up=`，按**日志行序**归属到它前面最近的那条 P 行。
"""

import argparse
import collections
import re
import sys

S_RE = re.compile(
    r"([\d.]+) S#(\d+) mode=(\S+) wfm=(\d+) .*?xywh=(\S+) .*?flash=(\w+) nomerge=(\w+)")
P_RE = re.compile(r"([\d.]+) P#(\d+) up=([\d.]+) action=(\w+)(.*)$")

GC16_WFM = 4
MEM_ROWS = 1404          # UI 的宽 == 内存的行数
MEM_COLS = 1872          # UI 的高 == 内存的列数


def parse(path):
    S, P = [], []
    for order, line in enumerate(open(path, errors="replace")):
        m = S_RE.match(line)
        if m:
            S.append(dict(ord=order, t=float(m.group(1)), n=int(m.group(2)), mode=m.group(3),
                          wfm=int(m.group(4)), xywh=m.group(5),
                          flash=m.group(6) == "true"))
            continue
        m = P_RE.match(line)
        if m:
            P.append(dict(ord=order, t=float(m.group(1)), n=int(m.group(2)), up=float(m.group(3)),
                          action=m.group(4), rest=m.group(5)))
    return S, P


def in_current_boot(S, P, uptime):
    """按**日志行序**把 S 行归属到「最近的前一条 P 行」的 `up=`，再按 uptime 过滤。

    为什么不能只靠 epoch：设备墙钟会跳，不同次开机的 epoch 可能差好几年
    （见模块 docstring 第 6 条）。`up=` 是设备自己写的，可信。
    """
    # P 行按行序建索引；S 行向前找最近的那条 P 行
    by_ord = sorted(P, key=lambda p: p["ord"])
    picked = []
    idx = -1
    for s in sorted(S, key=lambda s: s["ord"]):
        while idx + 1 < len(by_ord) and by_ord[idx + 1]["ord"] < s["ord"]:
            idx += 1
        if idx < 0:
            continue
        p = by_ord[idx]
        if p["up"] is None or p["up"] > uptime:
            continue
        picked.append(s)
    return picked, [p for p in by_ord if p["up"] <= uptime]


def boot_starts(P):
    """按 (epoch − up×1000) 聚类 ⇒ 每次开机一个簇。"""
    c = collections.Counter()
    for p in P:
        c[round((p["t"] - p["up"] * 1000) / 10000) * 10000] += 1
    return c


def ui_to_mem(x, y, w, h):
    px0, px1 = y, y + h - 1
    py1 = MEM_ROWS - 1 - x
    py0 = py1 - w + 1
    return "%d,%d,%d,%d" % (px0, py0, px1 - px0 + 1, py1 - py0 + 1)


def region_of(p):
    m = re.search(r"region=(\d+),(\d+),(\d+),(\d+)", p["rest"])
    return tuple(int(v) for v in m.groups()) if m else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("log")
    ap.add_argument("--boot", type=float, default=None,
                    help="指定 boot_start 的 epoch 毫秒；不给就取最大的那个簇")
    ap.add_argument("--polish", action="store_true",
                    help="核对 polish 请求的区域与实际那一帧的区域是否吻合")
    ap.add_argument("--uptime", type=float, default=None,
                    help="设备当前 /proc/uptime 秒数。给了就按 P 行自带的 up= 切「本次开机」"
                         "——墙钟跳过时唯一可靠的做法（不给则退回 epoch 聚类，会切错）")
    args = ap.parse_args()

    S, P = parse(args.log)
    if not P:
        print("账本里没有 P 行（补丁没写过？）")
        return 1

    if args.uptime is not None:
        Sc, Pc = in_current_boot(S, P, args.uptime)
        if not Pc:
            print("没有 up<=uptime 的 P 行（uptime 取小了？）")
            return 1
        # 用 (t − up×1000) 的**中位数**估 boot_start：墙钟跳变会把同一次开机
        # 散布到多个 epoch 簇上（most_common 会挑错），但中位数仍落在主体区间。
        est = sorted(p["t"] - p["up"] * 1000 for p in Pc)
        boot = est[len(est) // 2]
        print("按 up= 过滤（uptime=%.0f s）：本次开机 %d 个 P 事件"
              % (args.uptime, len(Pc)))
    else:
        starts = boot_starts(P)
        if args.boot is None:
            args.boot = starts.most_common(1)[0][0]
            print("开机簇（按 epoch − up×1000 聚类，top 5）：%s" % starts.most_common(5))
        boot = args.boot
        Sc = [s for s in S if 0 <= (s["t"] - boot) / 1000.0 <= 99999]
        Pc = [p for p in P if 0 <= (p["t"] - boot) / 1000.0 <= 99999]

    print("选定开机窗口：boot_start = %d（up = (t − boot)/1000）" % boot)

    # up 范围用**设备自己写的** up=，不用 (t − boot)/1000：
    # 墙钟在运行期间会跳 ⇒ 由 epoch 反推出来的 up 不可信。
    print("本次开机：S 帧 %d，P 事件 %d，up 范围 0..%.0f s\n"
          % (len(Sc), len(Pc), max([p["up"] for p in Pc], default=0)))

    print("P action 分布：", dict(collections.Counter(p["action"] for p in Pc)))
    print("S 波形分布：  ", dict(collections.Counter(s["wfm"] for s in Sc)),
          "（wfm=4 才是黑白闪）")

    gc = [s for s in Sc if s["wfm"] == GC16_WFM]
    full = [s for s in gc if s["xywh"] == "0,0,1872,1404"]
    loc = [s for s in gc if s["xywh"] != "0,0,1872,1404"]
    print("\nGC16 共 %d：全屏 %d，局部 %d" % (len(gc), len(full), len(loc)))

    pol = [p for p in Pc if p["action"] == "polish_flash"]
    sk = [p for p in Pc if p["action"] == "polish_skipped"]
    reasons = collections.Counter(
        (re.search(r"note=(\S+)", p["rest"]).group(1) if re.search(r"note=(\S+)", p["rest"]) else "?")
        for p in sk)
    print("polish_flash=%d  polish_skipped=%d  跳过原因=%s"
          % (len(pol), len(sk), dict(reasons)))

    # polish 的区域 vs 实际帧
    exact = expanded = other = 0
    for p in pol:
        r = region_of(p)
        if not r:
            continue
        want = ui_to_mem(*r)
        nxt = [s for s in Sc if s["t"] >= p["t"] and s["t"] - p["t"] < 5 and s["wfm"] == GC16_WFM]
        if not nxt:
            other += 1
        elif nxt[0]["xywh"] == want:
            exact += 1
        elif nxt[0]["xywh"] == "0,0,1872,1404":
            expanded += 1
        else:
            other += 1
    print("polish 区域核对：精确吻合 %d，被扩成全屏 %d，其它 %d" % (exact, expanded, other))

    # 全屏 GC16 前面紧邻的事件
    cnt = collections.Counter()
    for s in full:
        prev = [p for p in Pc if p["t"] < s["t"]]
        if not prev:
            cnt["(no P)"] += 1
            continue
        p = prev[-1]
        m = re.search(r"note=(\S+)", p["rest"])
        cnt[(p["action"], m.group(1) if m else "-")] += 1
    print("\n全屏 GC16 前面紧邻的 P 事件：")
    for k, v in cnt.most_common(8):
        print("   %-28s %d" % (str(k), v))

    if args.polish:
        print("\npolish 明细：")
        for p in pol:
            r = region_of(p)
            print("   up=%8.2f  region=%s → mem=%s"
                  % (p["up"], r, ui_to_mem(*r) if r else "?"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
