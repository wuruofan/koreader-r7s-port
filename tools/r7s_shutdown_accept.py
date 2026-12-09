#!/usr/bin/env python3
"""关机终态验收器 —— 判定「已关机」那一帧到底有没有上过面板。

为什么需要这个工具（2026-10-27）
--------------------------------
e-ink 是双稳态屏、**断电保留最后一帧** ⇒ 断电后屏上留的是哪一帧，
完全取决于「断电前最后一笔提交给了面板什么」。而面板**读不回来**
（fb0 恒零）⇒ 只能靠 `/user/ko_submit.log`（每次 DISP_EINK_UPDATE2 提交
都记一行）反推。

麻烦在于：关机序列里有**两次全屏闪刷** —— 阶段1「正在关机…」提示屏、
终态「已关机」—— 在提交日志里它们**长得一模一样**（同样
`xywh=0,0,1872,1404 flash=true nomerge=true`）⇒ 数次数、看时序都判不了。
⇒ 所以我们在显示层的 trace 里加了一个 `tag=` 字段：终态那一笔带
`tag=shutdown_final` ⇒ 一次 grep 就能判定。

判定项（全部来自设备自己的日志，不靠推理）
------------------------------------------
  1. 有没有 `tag=shutdown_final` 的提交       ⇒ 终态帧交给过驱动
  2. 它是不是**整屏闪刷**（全屏 + flash）        ⇒ 屏上整帧都被换掉
  3. 它是不是**最后一笔提交**                    ⇒ 断电后屏上留的就是它
  4. 两次带标记的提交间隔 ≈ 1.0 s               ⇒ 阶段1 → 终态的时序符合预期
  5. 日志里有没有 >60 s 的空档                  ⇒ 设备**真的掉过电**（不是画面卡住）

⚠️⚠️ **一切判断都按「文件顺序」，不按时间戳**（2026-10-27 两次踩坑）
------------------------------------------------------------------
设备的墙钟会**跳变**（当天反复出现 +8 h / 回拨 8 h）⇒
**文件顺序 ≠ 时间顺序**：实测有一批帧的**时间戳更早**、却写在另一批帧**之后**。

  · 划「同一个 KOReader 实例」只能用**文件顺序** + `S#` 编号单调递增
    （编号不增 = 新实例 = 设备重启过）。
  · 「空档」只在**时间戳单调前进**的那一段里算；跨跳变点的空档一律不算。
  · ⇒ **锚点 `--before` 是按时间戳切窗的，在时钟跳变后不可靠**
    （会把后来的另一次长按也框进窗口）。要精确隔离某一次长按，
    按**字节位置**截日志更稳。

退出码：0 = 通过（断电场景：终态是断电前最后一帧）
        1 = 不通过
        2 = 判不了（设备上的 fb trace 还是旧版、没有 tag；或形状推断模式无法定论）
        3 = 取消场景（长按被松手取消 ⇒ 设备没断电 ⇒ 「断电后屏上留『已关机』」仍未验收）

用法
----
    # 在线：从设备拉日志（走 telnet hex 通道，带 md5 校验）后判定
    python3 tools/r7s_shutdown_accept.py

    # 离线：判定一份已经拉回来的日志
    python3 tools/r7s_shutdown_accept.py /tmp/f_ko_submit.log

    # 判定**旧版本**的日志（SHUTDOWN_FINAL_STATE_DELAY_S = 1.0）：
    python3 tools/r7s_shutdown_accept.py --expect-gap 1.0 /tmp/f_ko_submit.log
"""

import os
import re
import sys

# S# 行的格式（fb_sunxi.device.lua 的 trace_write）：
#   <epoch_ms> S#N mode=0x.. wfm=.. info=0x.. xywh=x,y,w,h area=.. layers=..
#              flash=true nomerge=true marker=.. rot=.. y8fd=.. win=.. len=.. tag=..
# tag= 是 2026-10-27 加的；旧版日志没有这个字段 ⇒ 判不了。
S_RE = re.compile(
    r"^\s*(?P<ts>\d+\.\d+)\s+S#(?P<n>\d+)\s+(?P<rest>.*)$"
)
R_RE = re.compile(
    r"^\s*(?P<ts>\d+\.\d+)\s+R#(?P<n>\d+)\s+(?P<rest>.*)$"
)


def parse(path):
    """把提交日志解析成 (submits, returns) 两个列表。"""
    submits, returns = [], []
    with open(path, "rb") as fh:
        raw = fh.read()
    # 日志里可能有 NUL 空洞（掉电时写了一半的行）
    text = raw.replace(b"\x00", b"").decode("utf-8", "replace")
    for line in text.splitlines():
        m = S_RE.match(line)
        if m:
            fields = dict(re.findall(r"(\w+)=(\S+)", m.group("rest")))
            xywh = fields.get("xywh", "")
            try:
                x, y, w, h = (int(v) for v in xywh.split(","))
            except ValueError:
                x = y = w = h = -1
            submits.append({
                "ts": float(m.group("ts")) / 1000.0,   # epoch 秒
                "n": int(m.group("n")),
                "tag": fields.get("tag", None),
                "x": x, "y": y, "w": w, "h": h,
                "flash": fields.get("flash") == "true",
                "nomerge": fields.get("nomerge") == "true",
                "raw": line,
            })
            continue
        m = R_RE.match(line)
        if m:
            fields = dict(re.findall(r"(\w+)=(\S+)", m.group("rest")))
            try:
                dt = float(fields.get("dt", "0"))
            except ValueError:
                dt = 0.0
            returns.append({
                "ts": float(m.group("ts")) / 1000.0,
                "n": int(m.group("n")),
                "dt": dt,
                "ret": fields.get("ret"),
                "tag": fields.get("tag", None),
            })
    return submits, returns


def full_screen(s):
    """整屏闪刷？（面板是横屏 1872x1404）"""
    return s["x"] == 0 and s["y"] == 0 and s["w"] == 1872 and s["h"] == 1404


# 多久算「一次会话的边界」？提交日志跨掉电/跨开机是连续的，
# 靠**空档**切分：中间空这么久 ⇒ 设备那会儿没在画（掉电、或长时间无重绘）。
GAP_SECONDS = 60.0

# 阶段1 → 终态 的**实测间隔**预期（秒）。
#
# ⚠️ 这个数跟着**装机版本**走：`SHUTDOWN_FINAL_STATE_DELAY_S`
#    2026-10-27 晚从 1.0 改成 **2.0**（终态更贴近真正的切电时刻）。
#    判定**旧日志**时用 `--expect-gap 1.0` 覆盖。
EXPECTED_FINAL_GAP_S = 2.0


def split_sessions(submits):
    """按空档把提交列表切成若干「会话」（一次开机内 = 一段连续提交）。"""
    sessions = []
    cur = []
    for s in submits:
        if cur and s["ts"] - cur[-1]["ts"] > GAP_SECONDS:
            sessions.append(cur)
            cur = []
        cur.append(s)
    if cur:
        sessions.append(cur)
    return sessions


def fmt_epoch(sec):
    import datetime
    return datetime.datetime.fromtimestamp(sec).strftime("%m-%d %H:%M:%S.%f")[:-3]


def report_legacy(path, submits, anchor=None):
    """**旧版 fb trace**（没有 tag= 字段）下的**形状推断**模式。

    什么时候会走到这里：设备上装的还是没打 tag 的 `fb_sunxi.device.lua`
    ⇒ 提交记录里分不出「阶段1 提示屏」和「终态「已关机」」——
    两笔都是整屏闪刷（同样 `xywh=0,0,1872,1404 flash=true nomerge=true`）。

    ⚠️⚠️⚠️ **这一段是我自己踩的坑，务必读**（2026-10-27）：
      第一版推断模式把「2026-10-27 06:28 那次**失败**的运行」判成了 **PASS** ——
      因为它同样是「两笔整屏闪刷相隔 0.77 s」，后面也跟着一段 88.5 s 的空档。
      ⇒ **空档不能当掉电的证据**：`trace_seq` 每次 **KOReader 启动**都重置
        （日志里能看到 S# 编号从头再来），所以「一段空档」有三种同样可能的解释：
          ① 设备掉电了；② 只重启了 KOReader；③ 设备闲着没人操作。
      ⇒ 提交日志**只能**判「形状」，**判不了掉电**；也**不能**自己认领
        「哪一段是关机窗口」—— 设备重新开机后，日志末尾就是新会话了。
      ⇒ **必须用 anchor 定位**：拿设备重启的 boot marker 当锚点
        （`--before <epoch 秒>`，从 `/user/r7s_boot.log` 的 `wrapper start` 取），
        把窗口切到那次重启**之前**。
      ⇒ 掉电本身要看 `/user/r7s_boot.log` 里有没有**晚于**最后一笔提交的
        boot marker（提交日志给不了这个证据）。
    """
    print()
    print("=== 判定（旧版 trace：只能推断形状，没有 tag 硬判据） ===")
    if anchor is not None:
        print(f"    窗口锚点：只分析 epoch {anchor:.3f} 之前的提交"
              f"（= 设备那次重启之前）")
    sessions = split_sessions(submits)
    print(f"    共 {len(sessions)} 段活动（按 >{GAP_SECONDS:.0f}s 空档切分；"
          f"⚠️ 空档 ≠ 掉电，见下）")

    # 关机窗口 = **窗口内最后一段活动**的末尾
    sess = sessions[-1]
    fulls = [s for s in sess if full_screen(s) and s["flash"]]
    print(f"    窗口内最后一段活动：{len(sess)} 笔提交，其中整屏闪刷 {len(fulls)} 笔")

    if len(fulls) < 2:
        print("[ ?? ] 整屏闪刷不足两笔 ⇒ 判不了")
        return 2
    a, b = fulls[-2], fulls[-1]
    gap = b["ts"] - a["ts"]
    print(f"       S#{a['n']} @ {fmt_epoch(a['ts'])}   整屏闪刷")
    print(f"       S#{b['n']} @ {fmt_epoch(b['ts'])}   整屏闪刷（相隔 {gap:.3f} s）")

    after = [s for s in sess if s["ts"] > b["ts"]]
    if after:
        print(f"[ 注意 ] 这两笔之后还有 {len(after)} 笔提交（最后一笔 S#{after[-1]['n']} "
              f"@ {fmt_epoch(after[-1]['ts'])}）⇒ 断电前最后一帧不是这两笔之一")
        # ⚠️ 仍然**判不了**：没有 tag 就不知道这两笔里哪一笔才是终态
        #    （「阶段1 + 终态」与「阶段1 + 松手撤除」形状几乎一样）。
        return 2
    print("[ OK ] 这两笔之后**没有任何提交** ⇒ 符合「用户一直按着 ⇒ 没有松手撤除」")

    if 0.6 <= gap <= 1.6:
        print(f"[ OK ] 两笔相隔 {gap:.3f} s ⇒ 与「阶段1 → ~1 s 后终态」一致")
    else:
        print(f"[ ?? ] 两笔相隔 {gap:.3f} s（预期 ≈1.0 s）—— 形状不符，需人判")

    print()
    print("=== 结论 ===")
    print("⚠️ **这不是判定，是一致性检查** —— 原因说清楚：")
    print("   「阶段1 + 终态」（成功，相隔 ≈1.0 s）与「阶段1 + 松手撤除」（失败，"
          "相隔 0.77 s）")
    print("   在提交记录里**形状几乎一样** ⇒ **光看这份日志分不出成败**。")
    print()
    print("   本次检查说明的是：断电前最后的画面确实来自关机序列，")
    print("   而不是别的 UI 交互 ⇒ 与「屏上最后是『已关机』」**不矛盾**。")
    print()
    print("⇒ **硬证据仍然是那两条**：")
    print("   ① **人眼**：断电后屏上（e-ink 保留最后一帧）显示「已关机」；")
    print("   ② **设备确实停了**：从 LAN 上消失，且 `/user/r7s_boot.log` 里"
          "有**晚于**最后一笔提交的 boot marker。")
    print("⇒ **硬判据（哪一笔是终态）要等带 tag 的 fb trace 装上**"
          "（那时日志自带 `tag=shutdown_final`）。")
    # ⚠️ 旧版 trace **判不了**（不是「通过」）⇒ 退出码必须是 2。
    #    2026-10-27 订正：这里原来返回 0，会让「没判」被当成「判过了」。
    return 2


def report(path, anchor=None, expect_gap=EXPECTED_FINAL_GAP_S):
    submits, returns = parse(path)
    # `full` = **全量**提交（不含锚点裁剪）——
    # 「设备后来断没断电」这个问题**只能**在全量上看：
    # 锚点正是用来裁掉「重启之后」那段的，而那段的**存在**恰恰是断电的证据。
    full = list(submits)
    print(f"=== 提交日志：{path} ===")
    print(f"    提交 {len(submits)} 笔，返回 {len(returns)} 笔")

    if anchor is not None:
        # 只看 anchor 之前（= 那次设备重启之前）的提交
        submits = [s for s in submits if s["ts"] < anchor]
        print(f"    ★ 窗口锚点：只看 epoch {anchor:.3f} 之前的 {len(submits)} 笔")

    if not submits:
        print("!! 窗口里没有提交记录 —— 判不了")
        return 2

    tagged = [s for s in submits if s["tag"] and s["tag"] != "-"]
    has_tag_field = any("tag=" in s["raw"] for s in submits)

    if not has_tag_field:
        print("!! 这份日志里**没有 tag= 字段** ⇒ 设备上的 fb trace 还是旧版")
        print("   ⇒ 改走**形状推断模式**（强度不如 tag 硬判据）")
        rc = report_legacy(path, submits, anchor)
        print()
        print("=== 窗口末尾的时间线（最后 12 笔提交） ===")
        for s in submits[-12:]:
            print(f"  {fmt_epoch(s['ts'])}  S#{s['n']:<3} flash={str(s['flash']):<5} "
                  f"xywh={s['x']},{s['y']},{s['w']},{s['h']}")
        return rc

    sessions = split_sessions(submits)

    # ---- 1. 终态帧在不在 ----
    finals = [s for s in submits if s["tag"] == "shutdown_final"]
    notices = [s for s in submits if s["tag"] == "shutdown_notice"]
    ok = True
    verdict = None

    print()
    print("=== 判定 ===")
    if not finals:
        print("[FAIL] 没有 `tag=shutdown_final` 的提交 ⇒ 终态「已关机」从未交给驱动")
        ok = False
    else:
        f = finals[-1]
        print(f"[ OK ] 终态帧存在：S#{f['n']} @ {fmt_epoch(f['ts'])} "
              f"xywh={f['x']},{f['y']},{f['w']},{f['h']} flash={f['flash']}")

        # ---- 2. 是不是整屏闪刷 ----
        if not (full_screen(f) and f["flash"]):
            print(f"[FAIL] 终态那一笔不是整屏闪刷（full_screen={full_screen(f)} "
                  f"flash={f['flash']}）⇒ 屏上不会整帧换成「已关机」")
            ok = False
        else:
            print("[ OK ] 整屏闪刷 ⇒ 屏上整帧被换成终态")

        # ---- 3. 终态是不是「断电前最后一笔」？----
        #    ⚠️ 2026-10-27 订正：**必须先分清这次长按的结局**，否则会把
        #    「用户松手取消」误判成「失败」（2026-10-27 11:0x 那次就是这么误报的）。
        #      A. **断电/重启**了 —— 证据：终态之后出现了**新的 KOReader 会话**
        #         （`S#` 编号重置为 1）或出现了 **>60 s 的空档**
        #         ⇒ 屏上留的是最后一帧 ⇒ 终态必须是最后一笔，否则 FAIL。
        #      B. **松手取消了** —— 设备还活着（既没有新会话也没有大空档）
        #         ⇒ 撤除帧把画面刷回原界面是**正确行为**，不是缺陷
        #         ⇒ 「终态不是最后一笔」在这里**不算失败**；
        #           但「断电后屏上留『已关机』」这一项**本次没验到**。
        #
        # ⚠️⚠️ 2026-10-27 再订正：**「终态之后的提交」必须限定在同一个 KOReader 实例内，
        #   而且必须用「文件顺序」而不是时间戳来划。**
        #
        #   两个坑叠在一起：
        #   ① 原来这里取的是「时间在终态之后的**所有**提交」⇒ **把设备重启后新会话的
        #      提交（S#1/S#2…）也算成了「终态之后的提交」** ⇒ 2026-10-27 22:48 那次
        #      **真 PASS 被误报成 FAIL**（终态 S#15 之后是新会话的 S#1/S#2）。
        #   ② **墙钟会跳变**（设备当天回拨过 8 h）⇒ **文件顺序 ≠ 时间顺序**：
        #      实测 10:41 那批帧的**时间戳更早**、却写在 17:04 那批帧**之后**。
        #      ⇒ 任何按时间戳排序/比较的判断都会被打穿。
        #      ⇒ 唯一可信的顺序是**文件顺序**（= 真正的写入顺序）。
        #
        #   划会话的判据：同一个 KOReader 实例里 `S#` 编号**单调递增**
        #   ⇒ 编号不增 = **新实例**（设备重启过）⇒ 到此为止。
        fi = submits.index(f)
        after = []
        prev = f
        for s in submits[fi + 1:]:
            if s["n"] <= prev["n"]:
                break
            after.append(s)
            prev = s
        # 「终态之后有没有新的 KOReader 实例」——同样用**文件顺序**找。
        later_first = next((s for s in submits[fi + 1:] if s["n"] == 1), None)
        # 空档（次要证据）：**也必须按文件顺序**算 —— 墙钟跳变会让「按时间戳找空档」
        # 把那次 8 h 的回拨当成一个巨大的空档 ⇒ 误判成断电。
        # 只认**正**的空档（时间戳单调前进的那一段），跳变处一律不算。
        gap_after = None
        fidx_full = next((i for i, s in enumerate(full) if s is f), None)
        if fidx_full is not None:
            for a, b in zip(full[fidx_full:], full[fidx_full + 1:]):
                g = b["ts"] - a["ts"]
                if g > GAP_SECONDS:
                    gap_after = (a, b, g)
                    break
                if g < 0:
                    break          # 墙钟在这里跳变 ⇒ 之后的空档不可信
        if later_first is not None:
            cut = True
            cut_why = (f"终态之后出现了**新的 KOReader 会话**"
                       f"（S#{later_first['n']} @ {fmt_epoch(later_first['ts'])}）"
                       f" ⇒ 设备重启过 ⇒ 断过电")
        elif gap_after is not None:
            a, b, g = gap_after
            cut = True
            cut_why = (f"终态之后有 {g:.1f} s 的空档"
                       f"（S#{a['n']} → S#{b['n']}）⇒ 设备那会儿不在画")
        else:
            cut = False
            cut_why = ""

        if cut:
            print(f"[ OK ] 这次长按**以断电收场**：{cut_why}")
            if after:
                print(f"[FAIL] 终态之后（同一会话内）还有 {len(after)} 笔提交"
                      f"（最后一笔 S#{after[-1]['n']} @ {fmt_epoch(after[-1]['ts'])}）"
                      f"⇒ 断电后屏上留的**不是**终态")
                for s in after:
                    print(f"        S#{s['n']} tag={s['tag']} flash={s['flash']} "
                          f"xywh={s['x']},{s['y']},{s['w']},{s['h']}")
                ok = False
            else:
                print("[ OK ] 它是**断电前最后一笔**提交 ⇒ 断电后屏上保留的就是「已关机」")
        else:
            print("[ OK ] 这次长按**没有以断电收场**（终态之后既没有新会话也没有大空档）")
            if after:
                print("       ⇒ 这是**松手取消**的场景：撤除帧把画面刷回原界面是**正确行为**，")
                print("         「终态不是最后一笔」**不是缺陷**。")
                print("       ⇒ 「终态帧确实上过面板」这一条算数；")
                print("          但「断电后屏上留『已关机』」这一项**本次没验到**。")
                verdict = "CANCELLED"
            else:
                print("[ ?? ] 终态之后既没有提交、也没有断电痕迹 ⇒ 设备状态不明")

        # ---- 4. 阶段1 → 终态 的间隔 ----
        #
        # ⚠️ 2026-10-27 晚：期望值跟着**装机版本**走 ——
        #    `SHUTDOWN_FINAL_STATE_DELAY_S` 从 1.0 改成 **2.0**
        #    （终态更贴近真正的切电时刻；见 device-r7s.lua 的预算注释）。
        #
        #    实测间隔 = 延迟 **+ ~0.1 s**（不是 −0.2）：
        #    阶段1 那一帧是在 `show()` 之后的**下一次 repaint** 才提交的
        #    （实测 2026-10-27 22:47 那次：延迟 1.0 ⇒ 实测 1.084 s）
        #    ⇒ 终态是 `forceRePaint` 同步提交，比「任务到期」晚一点点。
        #    ⚠️ 拿**旧日志**（延迟 1.0 的那次）判定时要 `--expect-gap 1.0`。
        if notices:
            gap = f["ts"] - notices[-1]["ts"]
            target = expect_gap + 0.1
            flag = "OK " if abs(gap - target) <= 0.6 else "?? "
            print(f"[{flag}] 阶段1(S#{notices[-1]['n']}) → 终态(S#{f['n']}) 间隔 {gap:.3f} s"
                  f"（预期 ≈{target:.1f} s = SHUTDOWN_FINAL_STATE_DELAY_S {expect_gap:.1f} + 0.1）")
        else:
            print("[ ?? ] 没找到 `tag=shutdown_notice`（阶段1 可能没打上标记）")

    # ---- 5. 有没有真的掉过电（旁证，不是硬判据）----
    gaps = []
    for a, b in zip(submits, submits[1:]):
        if b["ts"] - a["ts"] > GAP_SECONDS:
            gaps.append((a, b, b["ts"] - a["ts"]))
    if gaps:
        a, b, g = gaps[-1]
        print(f"[ ?? ] 提交日志里有 {g:.1f} s 的空档"
              f"（S#{a['n']} @ {fmt_epoch(a['ts'])} → S#{b['n']} @ {fmt_epoch(b['ts'])}）"
              f" ⇒ 设备那会儿没在画（掉电 / KOReader 重启 / 空闲，**三者在这份日志里分不出**"
              f"——`S#` 编号每次 KOReader 启动都会重置）")
    else:
        print("[ ?? ] 提交日志里没有 >60 s 的空档 ⇒ 看不到掉电的痕迹")

    # ---- 附：关机窗口的时间线 ----
    print()
    print("=== 最后 12 笔提交（时间线） ===")
    for s in submits[-12:]:
        print(f"  {fmt_epoch(s['ts'])}  S#{s['n']:<3} tag={str(s['tag']):<16} "
              f"flash={str(s['flash']):<5} xywh={s['x']},{s['y']},{s['w']},{s['h']}")

    print()
    print("=== 结论 ===")
    if verdict == "CANCELLED":
        print("CANCELLED：终态帧确实上过面板，但这次长按被松手取消了（设备没断电）。")
        print("          ⇒ 「屏上留『已关机』**且**设备真的断电」这一项**仍未验收**。")
        return 3
    if ok:
        print("PASS：终态「已关机」确实上过面板，且是断电前最后一帧。")
        return 0
    print("FAIL：终态没有可靠地上过面板（详见上面标 FAIL 的条目）。")
    return 1


def main():
    argv = sys.argv[1:]
    anchor = None
    expect_gap = EXPECTED_FINAL_GAP_S
    if "--before" in argv:
        i = argv.index("--before")
        try:
            anchor = float(argv[i + 1])
        except (IndexError, ValueError):
            print("!! --before 需要一个 epoch 秒数")
            return 2
        del argv[i:i + 2]
    if "--expect-gap" in argv:
        i = argv.index("--expect-gap")
        try:
            expect_gap = float(argv[i + 1])
        except (IndexError, ValueError):
            print("!! --expect-gap 需要一个秒数")
            return 2
        del argv[i:i + 2]
    args = [a for a in argv if not a.startswith("-")]
    if args:
        return report(args[0], anchor, expect_gap)

    # 在线模式：先按 MAC 找设备，再把 ko_submit.log 拉回来
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    import r7s_pull  # noqa: E402
    import r7s_verify  # noqa: E402

    try:
        host = r7s_verify.device_host()
    except Exception as exc:                      # 设备不在广播域 / 已断电
        print(f"!! 找不到设备：{exc}")
        return 2
    print(f"设备：{host}")
    dest = "/tmp/r7s_ko_submit_accept.log"
    r7s_pull.pull_command("cat /user/ko_submit.log", dest)
    return report(dest, anchor, expect_gap)


if __name__ == "__main__":
    sys.exit(main())
