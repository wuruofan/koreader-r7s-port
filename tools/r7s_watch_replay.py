#!/usr/bin/env python3
"""ko-watch 判据离线重放：旧 / 新(联合) / 阈值扫描。

时间轴用 `up`（单调），epoch 会跳不能用。

联合判据：**HIT = 卡在 ioctl 里 AND 主循环心跳停滞**
  * 合法但慢的整屏刷新（A2 清墨帧 ~600 ms）⇒ ioctl 命中，但主循环继续推进 ⇒ 不报
  * 真卡死（卡在 DISP_EINK_UPDATE2）⇒ ioctl 命中 + 心跳停 ⇒ 报
  * 闲置 / 整机挂起 ⇒ ioctl 不命中 ⇒ 不报（旧判据天然挡住挂起）
"""
import re, sys, collections

S_RE = re.compile(r"([\d.]+) S#(\d+) mode=(\S+) wfm=(\d+) .*?xywh=(\S+) .*?flash=(\w+) nomerge=(\w+)")
R_RE = re.compile(r"([\d.]+) R#(\d+) ret=(-?\d+) dt=(\d+)")
P_RE = re.compile(r"([\d.]+) P#(\d+) up=([\d.]+) action=(\w+)(.*)$")

LOG = sys.argv[1] if len(sys.argv) > 2 else '/tmp/r7s_pull2/ko_submit.log'
LO = float(sys.argv[2]) if len(sys.argv) > 2 else 87151.0
HI = float(sys.argv[3]) if len(sys.argv) > 3 else 89690.0
GAP, HITS = 3.0, 3

ioctl_windows, beats, allev = [], [], []
lines = open(LOG, errors='replace').read().split('\n')
cur = None
for i, l in enumerate(lines):
    m = P_RE.match(l)
    if m:
        u = float(m.group(3))
        cur = u if LO <= u <= HI else None
        if cur is None:
            continue
        allev.append(cur)
        beats.append(cur)          # 任意 P 行都说明主线程在推进
        continue
    m = S_RE.match(l)
    if m and cur is not None:
        allev.append(cur)
        for j in range(i + 1, min(i + 4, len(lines))):
            r = R_RE.match(lines[j])
            if r:
                ioctl_windows.append((cur, cur + int(r.group(4)) / 1000.0))
                break

ioctl_windows.sort()
beats.sort()
t0, t1 = min(allev), max(allev)
print("窗口 up ∈ [%.0f, %.0f] 跨度 %.0f s | ioctl 窗口 %d | 心跳(任意 P 行) %d"
      % (LO, HI, t1 - t0, len(ioctl_windows), len(beats)))

ws = sorted((e - s) * 1000 for s, e in ioctl_windows)
print("  ioctl 耗时(ms): 中位 %d  p95 %d  max %d  ≥100ms 的 %d 笔"
      % (ws[len(ws)//2], ws[int(len(ws)*0.95)], ws[-1], sum(1 for x in ws if x >= 100)))
bg = sorted(beats[i+1] - beats[i] for i in range(len(beats)-1))
print("  心跳间隔(s): 中位 %.2f  p95 %.2f  max %.2f" % (bg[len(bg)//2], bg[int(len(bg)*0.95)], bg[-1]))


def in_ioctl(t):
    for s, e in ioctl_windows:
        if s <= t <= e:
            return True
    return False


def last_beat(t):
    lo, hi, ans = 0, len(beats) - 1, None
    while lo <= hi:
        mid = (lo + hi) // 2
        if beats[mid] <= t:
            ans = beats[mid]; lo = mid + 1
        else:
            hi = mid - 1
    return ans


def replay(pred):
    hit = 0; mx = 0; acts = 0
    t = t0
    while t <= t1:
        if pred(t):
            hit += 1; mx = max(mx, hit)
            if hit >= HITS:
                acts += 1; hit = 0
        else:
            hit = 0
        t += GAP
    return mx, acts


print("\n%-28s %-14s %s" % ("判据", "最长连续命中", "触发动作次数"))
mx, a = replay(in_ioctl)
print("%-28s %-14d %d" % ("旧（只看在 ioctl 里）", mx, a))
for stale in (3, 6, 9, 12, 18, 30):
    mx2, a2 = replay(lambda t, s=stale: in_ioctl(t) and
                      (last_beat(t) is None or (t - last_beat(t)) > s))
    print("%-28s %-14d %d   %s" % ("联合(ioctl + 心跳停滞>%ds)" % stale, mx2, a2,
                                   "✅不误报" if a2 == 0 else "❌误报"))

print("\n=== 窗口内 gap > 30 s 的空洞（闲置 or 真卡死？）===")
for i in range(len(beats) - 1):
    g = beats[i+1] - beats[i]
    if g > 30:
        # gap 期间是否停在 ioctl 里？
        covered = any(s <= beats[i] and e >= beats[i+1] for s, e in ioctl_windows)
        print("  up %.0f → %.0f  gap=%.0f s   期间停在ioctl里=%s  ⇒ %s"
              % (beats[i], beats[i+1], g, covered,
                 "真卡死形态" if covered else "只是没动作（闲置/挂起）"))
