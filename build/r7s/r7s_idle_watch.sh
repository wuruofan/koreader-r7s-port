#!/bin/sh
# r7s 空闲/挂起观察器 v2（2026-11-29）
#
# 为什么需要它：`dmesg` 的环形缓冲太小（约 440 行，往往只剩最近 2 分钟），
#   `grep "Suspended for"` 返回 0 **不代表没挂起**；冷启动探针只跑开机那一段。
#   ⇒ 判断"链路能不能一直连着"，只能靠**持续采样 uptime 并检测跳变**。
#
# 原理：`sleep` 用的是 MONOTONIC（不含挂起），`/proc/uptime` 是 BOOTTIME（含挂起）。
#   若两次采样之间 uptime 的增量明显大于 sleep 的 5s，多出来的就是挂起时长。
#
# 写盘策略：只在**事件**（挂起 / AC 变化 / 闸门变化）和每 5 分钟心跳时写一行，
#   避免每 5s 一次把 flash 磨坏。
#
# ─────────────────────────────────────────────────────────────────────────
# ★ v2（2026-11-29）：**加耗电计量** ⇒ 日常使用中直接看真实数据，不用再靠离线推算
#
# 背景（SPEC 第 76/77 条）：纯挂起电流实测 ≈ **27 mA** ⇒ 3000 mAh ≈ **4.6 天**。
#   那个数是四次受控实验算出来的；用户要的是**日常使用里自己长出来的数据**。
#   ⇒ 本版每次挂起→恢复都记一行「这一觉吃掉多少电」，每次拔插电记一行
#     「这一轮离电总共掉了多少」⇒ 续航、清醒耗电、深睡电流都能直接读。
#
# 为什么用 `charge_counter`（µAh）而不用 `capacity`（%）：
#   `capacity` 是驱动用电压估的、会跳 ⇒ 不可用；`charge_counter` 是**唯一真实的耗电量计量**
#   （SPEC 第 17 条）。⚠ 单位是 **µAh**，换 mA 要 **×3.6**（第 78 条订正过的坑；
#   这里的文字曾写成 ×3600，差 1000 倍 —— 下面 ma() 里的因子是对的）。
#
# 两条账：
#   SLEEP 行 = 一次挂起→恢复的**纯睡眠**账（Δcc ÷ Δt × 3.6 = 睡眠电流 mA）
#   CYCLE 行 = 一次「拔电→插电」的**整轮离电**账（睡 + 清醒）
#              ⇒ 这就是用户日常最关心的「一天掉多少电、还能撑几天」
#
# 用法：setsid /user/r7s_idle_watch.sh >/dev/null 2>&1 &
#   也可以只跑一段：`WATCH_MAX=120 /user/r7s_idle_watch.sh`（分钟数上限）

LOG=${R7S_WATCH_LOG:-/user/r7s_idle.log}
# ★ v2：睡眠耗电台账（**单独一个小文件** ⇒ 日常要看续航时 cat 它就够，
#   不用去翻 500 KB 的 r7s_idle.log）。追加式，一天几行 ⇒ 不用轮转。
PWRLOG=${R7S_WATCH_PWRLOG:-/user/r7s_sleep_power.log}
GATE=/tmp/ignorepowerbutton
AW=/user/r7s_keepawake
ACN=/sys/class/power_supply/ac/online
USBN=/sys/class/power_supply/usb/online
BST=/sys/class/power_supply/battery/status
BAT=/sys/class/power_supply/battery/capacity
# ★ v2：电荷计数器（µAh）—— 唯一真实的耗电量计量
CCN=${R7S_WATCH_CCN:-/sys/class/power_supply/battery/charge_counter}

# ─────────────────────────────────────────────────────────────────────────
# ★ v2 测试缝（离线闸门 + 设备自检用；**不设这些变量 ⇒ 生产路径行为一字不变**）
#
#   为什么要有：台账的**换算**栽过 1000 倍的跟头（SPEC 第 78 条）⇒
#   光靠「肉眼看公式」不够 ⇒ 必须有**真函数级**的回归。
#   做法与 guard 的 `R7S_GUARD_LIB=1` 同款：**只换输入源，其余逻辑一字不改**。
#   · R7S_WATCH_UPFILE   = uptime 的来源（默认 /proc/uptime）
#   · R7S_WATCH_CCN      = 电荷计数器的来源（默认 sysfs）
#   · R7S_WATCH_PWRFILE  = 电源状态的来源（默认空 = 读真 sysfs 三源合一）
#   · R7S_WATCH_LOG      = 观察日志的落点（默认 /user/r7s_idle.log）
#   · R7S_WATCH_PWRLOG   = 台账的落点（默认 /user/r7s_sleep_power.log）
#   · R7S_WATCH_SLEEP    = 采样间隔秒（默认 5）
#   · R7S_WATCH_MAX_LOOPS= 跑多少轮就退出（默认 0 = 不限）
# ⛔ **不许**用它改「判据」本身 —— 它只提供输入。
R7S_WATCH_SLEEP=${R7S_WATCH_SLEEP:-5}
R7S_WATCH_MAX_LOOPS=${R7S_WATCH_MAX_LOOPS:-0}

# v6.1（2026-10-19 10:36）：外接供电不能只看 ac/online。10:33 实测插着 USB-C
#   充电线时 ac=0 而 usb=1、battery=Charging ⇒ 只读 ac 会让日志永久写 "ac=0"，
#   与"闸门为什么一直被保着"直接矛盾，把判断方向带偏。改成三源合一。
pwr() {
    # ★ v2 测试缝：给了 PWRFILE 就直接读它（默认空 ⇒ 读真 sysfs）
    if [ -n "${R7S_WATCH_PWRFILE:-}" ]; then
        cat "$R7S_WATCH_PWRFILE" 2>/dev/null
        return
    fi
    [ "$(cat "$ACN" 2>/dev/null)" = "1" ] && { echo 1; return; }
    [ "$(cat "$USBN" 2>/dev/null)" = "1" ] && { echo 1; return; }
    case "$(cat "$BST" 2>/dev/null)" in
        Charging|Full) echo 1 ;;
        *) echo 0 ;;
    esac
}
# 运行时长上限（分钟）。0 = 不限。默认 0，由调用方用环境变量覆盖。
WATCH_MAX=${WATCH_MAX:-0}

up() { read u rest <"${R7S_WATCH_UPFILE:-/proc/uptime}" 2>/dev/null; echo "${u%.*}"; }
amode() { tr -d '\r\n ' <"$AW" 2>/dev/null; }
log() { echo "[$(date '+%F %T')] up=$(up)s $*" >>"$LOG"; }
# ★ v2：台账行（同一时刻戳格式，便于和 r7s_idle.log 对齐）
plog() { echo "[$(date '+%F %T')] up=$(up)s $*" >>"$PWRLOG"; }

# ★ v2：读电荷计数器（µAh）。
#   ⚠ 只认「纯十进制整数」：读不到 / 内容坏了 ⇒ 返回空 ⇒ 调用方当「本轮没数据」，
#     **绝不猜、绝不用 0 顶替**（0 会让 Δcc 变成一个假的巨大值）。
cc() {
    _c=$(cat "$CCN" 2>/dev/null | tr -d ' \t\r\n')
    case "$_c" in ''|*[!0-9]*) _c='' ;; esac
    echo "$_c"
}

# ★ v2：µAh/s → mA。
#   ⛔⛔ **换算因子是 ×3.6，不是 ×3600** —— 这是本项目栽过的坑（SPEC 第 76 条）。
#     推导：1 µAh/s = 1e-6 A·h/s = 1e-6 A × 3600 s/h = 3.6e-3 A = **3.6 mA**。
#     ⇒ **µAh/s × 3.6 = mA**。
#     ⚠ 为什么用 awk 而不是 `$(( ))`：busybox ash 的算术是 **32 位**，
#     而 `dcc × 3.6` 虽然不溢出，但 `dcc/d` 是小数 ⇒ 仍需双精度 ⇒ 交给 awk。
#     ⚠ SPEC 第 76 条的文字曾写成「×3600」（差 1000 倍），**数字是对的、公式写错了**
#     ⇒ 已在 SPEC 第 78 条订正；这里写对，且下面有离线闸门守住（别再改回去）。
ma() { awk -v a="$1" -v b="$2" 'BEGIN{ if (b+0 <= 0) { print "0.00" } else { printf "%.2f", a/b*3.6 } }'; }

last=$(up)
last_ac=$(pwr)
last_gate=$([ -f "$GATE" ] && echo 1 || echo 0)
last_cc=$(cc)
# ★ v2：离电周期的起点（uptime + 电量）。观察器启动时若已经离电 ⇒ 以此刻为起点。
unplug_up=""
unplug_cc=""
[ "$last_ac" = "0" ] && { unplug_up=$last; unplug_cc=$last_cc; }
log "watch start pwr=${last_ac} (ac=$(cat "$ACN" 2>/dev/null) usb=$(cat "$USBN" 2>/dev/null) batt=$(cat "$BST" 2>/dev/null)) gate=${last_gate} mode=$(amode) flag=$([ -f "$AW" ] && echo yes || echo no) cap=${WATCH_MAX}min cc=${last_cc}"
# ★ v2：台账的**起点锚**（cc）—— 让台账从一开始就存在（不是等第一次睡眠才有文件），
#   也给「清醒段的耗电」一个可对齐的起点。
plog "START pwr=${last_ac} cc=${last_cc}"

n=0
while true; do
    sleep "$R7S_WATCH_SLEEP"
    now=$(up)
    [ -z "$now" ] && continue
    ccnow=$(cc)
    d=$((now - last))
    # 5s 采样 + 少量抖动 ⇒ 正常增量 5~6；> 8 就是被挂起过
    if [ "$d" -gt 8 ]; then
        # ★ v2：这一觉的耗电账。
        #   last_cc = 挂起前那一轮采样的读数（离挂起 ≤5 s ⇒ 误差可忽略：
        #   5 s × 165 mA ≈ 0.23 mAh，对 24 h 的一觉（≈650 mAh）是 0.04%）。
        #   ⚠ Δcc < 0 ⇒ 计数器被重置（重启过）⇒ 不记账，宁可没有也不要假数据。
        #   ⚠⚠ **插电时挂起不算耗电账**：那时 cc 在往上走 ⇒ 算出来的 mA 是假的
        #     （这在 Qtopia 模式下会发生：本观察器不区分谁挂的起）。
        #     ⇒ 只在**离电**时给 mA，其余只记「睡了多久 + 当时在不在电」。
        if [ "$last_ac" = "1" ]; then
            plog "SLEEP slept=${d}s on_ext_power cc=${ccnow} (not a battery-drain measurement)"
        elif [ -n "$ccnow" ] && [ -n "$last_cc" ]; then
            # ⚠⚠ **符号**：放电时 charge_counter 是**往下走**的 ⇒ 耗掉的量 = 前 − 后。
            #   （写反了 ⇒ dcc 永远是负数 ⇒ 这条账永远算不出来 —— 2026-11-29 推演时抓到）
            dcc=$((last_cc - ccnow))
            if [ "$dcc" -ge 0 ]; then
                # ⚠ **短睡的 mA 不可信**：挂起前后各有几秒是**清醒**的（~180–234 mA），
                #   短睡里那点睡眠耗电被清醒开销淹没 ⇒ 报出来的 mA 是假的。
                #   实测：睡 114 s 报 63.16 mA、睡 444 s 报 32.43 mA ⇒ 都不是睡眠电流。
                #   ⇒ 低于阈值（10 min）只报 dcc，mA 标成 unreliable。
                if [ "$d" -ge 600 ]; then
                    plog "SLEEP slept=${d}s cc0=${last_cc} cc1=${ccnow} dcc=${dcc}uAh mA=$(ma "$dcc" "$d")"
                else
                    plog "SLEEP slept=${d}s cc0=${last_cc} cc1=${ccnow} dcc=${dcc}uAh mA=unreliable(short sleep: awake overhead dominates)"
                fi
            else
                plog "SLEEP slept=${d}s cc0=${last_cc} cc1=${ccnow} dcc=skipped(counter went up)"
            fi
        else
            plog "SLEEP slept=${d}s cc=unavailable"
        fi
        log "SUSPEND DETECTED: uptime jumped +${d}s (prev=${last} now=${now}) cc=${ccnow}"
    fi
    last_cc=$ccnow
    ac=$(pwr)
    if [ "$ac" != "$last_ac" ]; then
        log "PWR changed ${last_ac} -> ${ac} (ac=$(cat "$ACN" 2>/dev/null) usb=$(cat "$USBN" 2>/dev/null) batt=$(cat "$BST" 2>/dev/null) cap=$(cat "$BAT" 2>/dev/null)% cc=${ccnow})"
        # ★ v2：**整轮离电账**。
        #   拔电 ⇒ 记起点；插电 ⇒ 结算「这一轮离电掉了多少电 / 多少小时 / 平均多少 mA」。
        #   ⇒ 这是用户日常最关心的那个数：一天掉多少电 ⇒ 还能撑几天。
        if [ "$ac" = "0" ]; then
            unplug_up=$now
            unplug_cc=$ccnow
        else
            if [ -n "$unplug_up" ] && [ -n "$unplug_cc" ] && [ -n "$ccnow" ]; then
                dsec=$((now - unplug_up))
                # ⚠⚠ **符号同上**：离电期间 cc 往下走 ⇒ 掉掉的量 = 拔线时 − 插线时
                dcyc=$((unplug_cc - ccnow))
                if [ "$dcyc" -ge 0 ] && [ "$dsec" -gt 0 ]; then
                    plog "CYCLE unplugged_secs=${dsec} cc0=${unplug_cc} cc1=${ccnow} drained=${dcyc}uAh avg_mA=$(ma "$dcyc" "$dsec")"
                else
                    plog "CYCLE unplugged_secs=${dsec} cc0=${unplug_cc} cc1=${ccnow} drained=skipped(counter went up or no time)"
                fi
            fi
            unplug_up=""
            unplug_cc=""
        fi
        last_ac=$ac
    fi
    gate=$([ -f "$GATE" ] && echo 1 || echo 0)
    if [ "$gate" != "$last_gate" ]; then
        log "GATE changed ${last_gate} -> ${gate} (mode=$(amode))"
        last_gate=$gate
    fi
    n=$((n + 1))
    # 每 5 分钟一行心跳：证明观察器自己还活着（否则"没记录"会被误读成"没挂起"）
    # ★ v2：心跳里带上 cc ⇒ 清醒段的耗电也能从这条时间序列里读出来
    [ $((n % 60)) -eq 0 ] && log "alive pwr=${ac} gate=${gate} mode=$(amode) cc=${ccnow}"
    last=$now
    if [ "$WATCH_MAX" -gt 0 ] && [ "$n" -ge $((WATCH_MAX * 12)) ]; then
        log "watch end (cap ${WATCH_MAX}min reached)"
        exit 0
    fi
    # ★ v2 测试缝：跑够轮数就退出（默认 0 = 不限 ⇒ 生产行为不变）
    if [ "$R7S_WATCH_MAX_LOOPS" -gt 0 ] && [ "$n" -ge "$R7S_WATCH_MAX_LOOPS" ]; then
        log "watch end (loops ${R7S_WATCH_MAX_LOOPS} reached)"
        exit 0
    fi
done
