#!/bin/sh
# R7s 自动休眠观察器 v1（2026-11-02）
#
# 目的：把 KOReader 设置里那个「**仅插电保活**」开关的语义**补完** ——
#   插电时不挂起（现状已有）；**拔电 + 空闲 ⇒ 自动睡过去**（本脚本）。
#
# 为什么用「厂商链」而不是自己写 suspend-to-RAM（决策依据见
# docs/plans/2026-11-02-auto-suspend-on-battery-plan.md）：
#   ① 厂商链的唤醒路径**已被真机验证过**（2026-10-25：`PM: suspend entry/exit`
#      + `gpio_keys_resume @@@ PL11`，睡了 34 分 30 秒后被电源键正常唤醒）；
#   ② 自己写 suspend 的失败模式是「跨挂起恢复失败 ⇒ 设备变砖，只能物理断电」；
#   ③ **关键**：guard 会自愈任何断链 —— 若我们自己 `ifconfig wlan0 down`，
#      guard 5 秒内就把链拉回来 ⇒ 等于没睡。厂商链是「整机冻结 ⇒ guard 也停摆 ⇒
#      唤醒后 guard 才重建链路」，这个协调**免费拿到**，自己写就得去改 guard 的自愈逻辑。
#
# 触发条件（全部满足才睡）：
#   ① 开关文件 /user/r7s_autosuspend 存在（不存在 = 本脚本完全不动作，默认关）
#      —— 内容 = 空闲分钟数（0 = 拔电即睡）
#   ② 没有外接供电（ac/online、usb/online、battery/status 三源合一，同 guard 的 ext_power）
#   ③ 保活档位不是 `debug`（一直保活 = 永不睡）
#   ④ KOReader 在前台（`pidof luajit`）—— 原厂模式交给原厂自己管
#   ⑤ 活动戳 /tmp/r7s_last_activity 存在且已超过空闲阈值
#      —— **文件不存在 = 判据缺失 = 不睡**（fail-safe：宁可醒着，不误睡）
#   ⑥ 闸门 /tmp/ignorepowerbutton 不在（厂商 gotosleep_suspend 第 3 行认它；
#      ac 档下 guard 会在拔电 20~30 s 后自动撤掉）
#
# 唤醒后：**必须有人再操作一次**（活动戳变新）或重新插电，才允许再次挂起
# ⇒ 否则唤醒的瞬间就会被立刻再睡回去。
#
# 日志：先写 /tmp（tmpfs，不受 SD 卡 RTO 影响），再抄一份到 /user（跨重启留证）。
# ⚠️ /user 是正在变坏的卡（一次 append 约 1 s）⇒ 只在状态变化时写，不刷屏。
LOG=/user/r7s_sleep.log
LOG_TMP=/tmp/r7s_sleep.log
#
# 用法：
#   setsid /user/r7s_sleep_watch.sh >/dev/null 2>&1 &
#   # 打开（空闲 15 分钟后睡）：
#   echo 15 > /user/r7s_autosuspend
#   # 关闭：
#   rm -f /user/r7s_autosuspend

LOG=/user/r7s_sleep.log
FLAG=/user/r7s_autosuspend      # 存在 = 开；内容 = 空闲分钟数
ACT=/tmp/r7s_last_activity       # 端口写的活动戳（BOOTTIME 秒）
KAW=/user/r7s_keepawake         # debug / ac / 不存在
GATE=/tmp/ignorepowerbutton     # 厂商挂起链的闸门
POLL=5

up() { read u rest </proc/uptime 2>/dev/null; echo "${u%.*}"; }

# 外接供电三源合一（与 guard 的 ext_power() 同口径）。
# ⚠️ 本机 `ac/online` 恒 0、插线时是 `usb/online` 变 1 ⇒ 只读 ac 会把「插着」判成「离电」。
ext_power() {
    [ "$(cat /sys/class/power_supply/ac/online 2>/dev/null)" = "1" ] && { echo 1; return; }
    [ "$(cat /sys/class/power_supply/usb/online 2>/dev/null)" = "1" ] && { echo 1; return; }
    case "$(cat /sys/class/power_supply/battery/status 2>/dev/null)" in
        Charging|Full) echo 1 ;;
        *) echo 0 ;;
    esac
}

log() {
    line="[$(date '+%F %T')] up=$(up)s $*"
    echo "$line" >>"$LOG_TMP" 2>/dev/null
    echo "$line" >>"$LOG" 2>/dev/null
}

# 只在状态变化时写日志（避免每 5 s 刷爆 SD 卡）。
note() {
    if [ "$2" != "$last_note" ]; then
        log "$1"
        last_note="$2"
    fi
}

armed=1          # 1 = 允许触发；0 = 刚睡过，必须先有人操作
suspend_at=0
last_note=""

log "watch start (poll=${POLL}s, flag=${FLAG})"

while :; do
    sleep "$POLL"

    # ① 开关：不存在 = 本脚本不动作（默认关）。
    if [ ! -f "$FLAG" ]; then
        note "flag absent -> idle" "off"
        armed=1
        continue
    fi
    idle_min=$(tr -cd '0-9' <"$FLAG" 2>/dev/null)
    # 默认 5 分钟（跟原厂 autolockkey.conf length=5 一致；2026-11-02 用户定）
    [ -n "$idle_min" ] || idle_min=5

    # ② 插电 ⇒ 永不睡。
    if [ "$(ext_power)" = "1" ]; then
        note "ext power ON -> never sleep" "power"
        armed=1
        continue
    fi

    # ③ 保活档位 `debug`（一直保活）⇒ 永不睡。
    mode=$(tr -d '\r\n ' <"$KAW" 2>/dev/null)
    if [ "$mode" = "debug" ]; then
        note "keepawake=debug -> never sleep" "debug"
        continue
    fi
    # 「允许挂起」档（文件不存在）⇒ 拔电即睡（阈值 0）；
    # 「仅插电保活」档（ac）⇒ 按阈值睡。
    if [ -z "$mode" ]; then
        idle_min=0
    fi

    # ④ KOReader 不在前台 ⇒ 不管（原厂模式由原厂自己管）。
    if ! pidof luajit >/dev/null 2>&1; then
        note "KOReader not in foreground -> skip" "noko"
        continue
    fi

    # ⑤ 活动戳：缺失 = 判据缺失 = 不睡（fail-safe）。
    act=$(cat "$ACT" 2>/dev/null)
    if [ -z "$act" ]; then
        note "activity stamp missing -> skip (fail-safe)" "noact"
        continue
    fi
    now=$(up)
    age=$((now - act))

    # 唤醒后必须先有人操作过（或重新插电），否则会立刻再睡回去。
    if [ "$armed" != "1" ]; then
        if [ "$act" -gt "$suspend_at" ]; then
            armed=1
            log "re-armed (activity after suspend: act=$act > suspend_at=$suspend_at)"
        fi
        continue
    fi

    if [ "$age" -lt $((idle_min * 60)) ]; then
        note "idle ${age}s (< ${idle_min}min) -> wait" "wait"
        continue
    fi

    # 触发前的最后确认（避免在临界点误睡）。
    [ "$(ext_power)" = "0" ] || continue
    [ -f "$GATE" ] && { note "gate present -> gotosleep would exit 0" "gate"; continue; }
    pidof luajit >/dev/null 2>&1 || continue

    # 触发：走厂商链（先拆网卡 → 再真挂起），唤醒靠电源键。
    log "TRIGGER suspend: idle=${age}s idle_min=${idle_min} mode=${mode:-allow} act=$act now=$now"
    suspend_at=$now
    armed=0
    /opt/script/gotosleep >>"$LOG_TMP" 2>&1
    log "resumed (gotosleep returned) up=$(up)s cc=$(cat /sys/class/power_supply/battery/charge_counter 2>/dev/null)"
    last_note=""
done
