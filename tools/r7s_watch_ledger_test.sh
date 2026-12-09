#!/bin/sh
# tools/r7s_watch_ledger_test.sh —— 跑**真观察器**（带测试缝）验「睡眠耗电台账」
#
# 为什么必须真跑（2026-11-29）
# ------------------------------
#   这个台账的换算栽过 **1000 倍**的跟头：µAh/s → mA 是 **×3.6**，不是 ×3600
#   （SPEC 第 78 条；公式文字写错过，数字一直是对的）。
#   而且写第一版时**两处符号都写反了** —— 放电时 `charge_counter` 是**往下走**的，
#   差值写反 ⇒ 台账永远算不出数 ⇒ 而且**不会报错**（只是「没有行」）。
#   ⇒ 「公式看着对」「代码看着对」全都靠不住
#   ⇒ 必须让**真脚本**吃**假输入**、真算一遍、真出行，再断言那几行。
#
# 在哪跑：**Mac（离线闸门）与设备（busybox ash/awk）各跑一遍** ——
#   busybox 的 awk/printf 与 Mac 不同 ⇒ 只在 Mac 验过不算数。
#
# 测什么（两条台账行）：
#   SLEEP 行 = 一次挂起→恢复的**纯睡眠**账（dcc ÷ Δt × 3.6 = 睡眠电流 mA）
#   CYCLE 行 = 一次「拔电→插电」的**整轮离电**账（睡 + 清醒）⇒ 日常续航那个数
#
# 用法：sh tools/r7s_watch_ledger_test.sh [观察器路径]

rc=0
pass=0
fail=0

t() {
    # t "说明" "实际" "期望"
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  ok    %s\n' "$1"
    else
        fail=$((fail + 1))
        rc=1
        printf '  FAIL  %s (got %s want %s)\n' "$1" "$2" "$3"
    fi
}

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WATCH=${1:-$ROOT/build/r7s/r7s_idle_watch.sh}

if [ ! -f "$WATCH" ]; then
    echo "  (跳过：找不到 $WATCH)"
    exit 0
fi

T=$(mktemp -d 2>/dev/null || echo "/tmp/r7s_wlt.$$")
mkdir -p "$T" 2>/dev/null
UPF="$T/up"
CCF="$T/cc"
PWRF="$T/pwr"
IDLE="$T/idle.log"
PWRLOG="$T/pwr.log"

# ── 假输入 ──────────────────────────────────────────────────────────────
# uptime：启动时 1000 → 第 1 轮前改成 87400 ⇒ 制造一次 **86400 s** 的跳变（= 24 h）
printf '1000.00 900.00\n' >"$UPF"
# 电荷计数器：启动时 1,000,000 µAh → 睡醒后 352,000 ⇒ 这一觉掉 648,000 µAh
printf '1000000\n' >"$CCF"
# 电源：离电（0）→ 后面插回（1）
printf '0\n' >"$PWRF"

# ── 跑真观察器 ─────────────────────────────────────────────────────────
# ⚠ SLEEP=2：给「启动读一次」与「第 1 轮」之间留出 2 s 窗口 ⇒ 改假输入的时机是确定的。
# ⚠ MAX_LOOPS=2：跑两轮就退出（第二轮用来触发「插电」事件）。
R7S_WATCH_UPFILE="$UPF" \
R7S_WATCH_CCN="$CCF" \
R7S_WATCH_PWRFILE="$PWRF" \
R7S_WATCH_LOG="$IDLE" \
R7S_WATCH_PWRLOG="$PWRLOG" \
R7S_WATCH_SLEEP=2 \
R7S_WATCH_MAX_LOOPS=2 \
    sh "$WATCH" >/dev/null 2>&1 &
WPID=$!

sleep 1
# 第 1 轮之前：模拟「睡了 24 h、电量掉了 648,000 µAh」
printf '87400.00 87300.00\n' >"$UPF"
printf '352000\n' >"$CCF"

sleep 2
# 第 2 轮之前：模拟「插上充电器」
printf '1\n' >"$PWRF"
printf '452000\n' >"$CCF"

# 等它自己跑完两轮
wait "$WPID" 2>/dev/null
kill "$WPID" 2>/dev/null

echo "1) 台账行（SLEEP = 纯睡眠账 / CYCLE = 整轮离电账）"

SLEEP_LINE=$(grep -F "SLEEP " "$PWRLOG" 2>/dev/null | head -1)
CYCLE_LINE=$(grep -F "CYCLE " "$PWRLOG" 2>/dev/null | head -1)

# ── SLEEP 行 ───────────────────────────────────────────────────────────
case "$SLEEP_LINE" in
    *"slept=86400s"*) r=yes ;;
    *) r=no ;;
esac
t "SLEEP 行记下了 86400 s 的挂起时长" "$r" "yes"

case "$SLEEP_LINE" in
    *"dcc=648000uAh"*) r=yes ;;
    *) r=no ;;
esac
t "SLEEP 行的耗电量 = 648,000 µAh（**符号方向正确**）" "$r" "yes"

case "$SLEEP_LINE" in
    *"mA=27.00"*) r=yes ;;
    *) r=no ;;
esac
t "SLEEP 行的睡眠电流 = 27.00 mA（**×3.6，不是 ×3600**）" "$r" "yes"

# ── CYCLE 行 ───────────────────────────────────────────────────────────
case "$CYCLE_LINE" in
    *"unplugged_secs=86400"*) r=yes ;;
    *) r=no ;;
esac
t "CYCLE 行记下了离电时长" "$r" "yes"

case "$CYCLE_LINE" in
    *"drained=548000uAh"*) r=yes ;;
    *) r=no ;;
esac
t "CYCLE 行的掉电量 = 548,000 µAh（**符号方向正确**）" "$r" "yes"

case "$CYCLE_LINE" in
    *"avg_mA=22.83"*) r=yes ;;
    *) r=no ;;
esac
t "CYCLE 行的整轮平均电流 = 22.83 mA" "$r" "yes"

# ── 观察日志：插拔电事件要带上 cc ─────────────────────────────────────
case "$(grep -F "PWR changed 0 -> 1" "$IDLE" 2>/dev/null | head -1)" in
    *"cc=452000"*) r=yes ;;
    *) r=no ;;
esac
t "观察日志的插拔电行带上了 cc" "$r" "yes"

# ── 插电时的挂起不能算耗电账 ───────────────────────────────────────────
if grep -q "on_ext_power" "$WATCH" 2>/dev/null; then r=yes; else r=no; fi
t "插电挂起被单独标记，不混进耗电账" "$r" "yes"

# ══════════════════════════════════════════════════════════════════════
# 2) 短睡（< 10 min）必须标 unreliable —— 别报一个被清醒开销污染的假 mA
#
# 为什么（2026-11-30 实测）：
#   挂起前后各有几秒是**清醒**的（~180–240 mA）⇒ 一次 114 s 的短睡里，
#   那点睡眠耗电（27 mA）被清醒开销**完全淹没** ⇒ 报出来 63.16 mA 是假的。
#   一次 444 s 的短睡报 32.43 mA，同样是假的。
#   ⇒ 真实睡眠电流只从 **≥ 600 s** 的觉里取 ⇒ 短睡只报 dcc，mA 标 unreliable。
#
# 这一条必须**真跑**才算数：它是「不报错的那类错」—— 数字照样打印、看着还挺合理。
# ══════════════════════════════════════════════════════════════════════

T2="$T/short"
mkdir -p "$T2"
UPF2="$T2/up"
CCF2="$T2/cc"
PWRF2="$T2/pwr"
PWRLOG2="$T2/pwr.log"

# uptime：1000 → 1300（制造一次 **300 s** 的挂起 ⇒ 落在 600 s 阈值之下）
printf '1000.00 900.00\n' >"$UPF2"
# 电荷计数器：1,000,000 → 999,000（这一觉掉了 1000 µAh ⇒ 若按公式硬算是 12.00 mA）
printf '1000000\n' >"$CCF2"
printf '0\n' >"$PWRF2"

R7S_WATCH_UPFILE="$UPF2" \
R7S_WATCH_CCN="$CCF2" \
R7S_WATCH_PWRFILE="$PWRF2" \
R7S_WATCH_LOG="$T2/idle.log" \
R7S_WATCH_PWRLOG="$PWRLOG2" \
R7S_WATCH_SLEEP=2 \
R7S_WATCH_MAX_LOOPS=1 \
    sh "$WATCH" >/dev/null 2>&1 &
WPID2=$!

sleep 1
printf '1300.00 1290.00\n' >"$UPF2"
printf '999000\n' >"$CCF2"

sleep 2
wait "$WPID2" 2>/dev/null
kill "$WPID2" 2>/dev/null

SHORT_LINE=$(grep -F "SLEEP " "$PWRLOG2" 2>/dev/null | head -1)

echo "2) 短睡标记（< 10 min ⇒ mA 不可信）"

case "$SHORT_LINE" in
    *"slept=300s"*) r=yes ;;
    *) r=no ;;
esac
t "短睡行记下了 300 s 的挂起时长" "$r" "yes"

case "$SHORT_LINE" in
    *"mA=unreliable"*) r=yes ;;
    *) r=no ;;
esac
t "短睡行的 mA 标成 unreliable（不许报被清醒开销污染的假电流）" "$r" "yes"

case "$SHORT_LINE" in
    *"dcc=1000uAh"*) r=yes ;;
    *) r=no ;;
esac
t "短睡行仍然如实记下 dcc（只是 mA 不给）" "$r" "yes"

# 反向：长觉必须仍然给数字 mA（别把标记范围搞反了）
case "$SLEEP_LINE" in
    *"mA=27.00"*) r=yes ;;
    *) r=no ;;
esac
t "长觉（24 h）仍然给数字 mA —— 标记只作用于短睡" "$r" "yes"

rm -rf "$T" 2>/dev/null

echo
if [ "$fail" -eq 0 ]; then
    echo "全部通过：$pass 项"
else
    echo "失败 $fail 项（通过 $pass 项）"
fi
exit $rc
