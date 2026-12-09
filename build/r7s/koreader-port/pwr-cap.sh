#!/bin/sh
# pwr-cap.sh -- 抓住"长按电源键"那一刻的内核现场。
#
# 为什么必须抓内核日志，而不是看屏幕：
#   e-ink 断电后保留最后一帧。长按断电成功、长按没反应、PMIC 只切了电池 ——
#   这三种情况的屏幕**完全一样**（都没变化）。2026-10-20 的现场就卡在这里：
#   只能靠"还得再短按一次才开机"反推是断电，没有任何内核侧证据。
#
# 判据（看 kmsg 日志的最后几行）：
#   "Power down" / "System halted"     -> PMIC 执行了 off_func=0（断电）
#   "Restarting system" / "reboot"     -> 复位（会自己起来，不用再按）
#   什么都没有，日志在正常运行中戛然而止 -> 电被硬切，内核没来得及说话（也是断电）
#
# 还有一个形态只有插电时才会出现，而这个脚本本身就能证明它：
#   state 文件**还在被写**，说明 SoC 没死 -> 长按虽然触发了 poweroff，但 VBus
#   继续供电，PMIC 只切了电池。这正是"必须拔线才能断电"这个传言的物理机理。
#   （DT 里 powerkey 节点没有 VBUS 条件，所以不是软件在挡，是硬件旁路。）
#
# 用法：
#   sh pwr-cap.sh [秒数]      # 默认 300 秒，1 秒一次采样
#
# 产出（都在 /user/pwr_cap/，持久分区，断电不丢）：
#   kmsg.<tag>.log    内核日志，断电前最后一条就是现场
#   state.<tag>.log   每秒一行：时间/uptime/供电/电量
#   latest            最近一次的 tag（重启后按这个找文件）
#
# 注意：/proc/kmsg 同一时刻只能有一个读者，且读走的消息 dmesg 里仍然在
# （读 kmsg 不清 ring buffer）。设备上没有 syslogd，所以这里不会抢谁的。

SECS=${1:-300}
OUT=/user/pwr_cap
mkdir -p "$OUT" 2>/dev/null || exit 1

TAG="$(cut -c1-8 /proc/sys/kernel/random/boot_id)-$(date +%Y%m%d-%H%M%S)"
K="$OUT/kmsg.$TAG.log"
S="$OUT/state.$TAG.log"
echo "$TAG" >"$OUT/latest"

# 内核日志：cat 是逐行 read/write，没有用户态缓冲，断电前写进去的都在盘上。
# setsid 让它脱离 telnet 会话 —— 否则会话一断 SIGHUP 就把它带走，
# 而"我以为还在抓"和"其实早就不抓了"在现场是不可分辨的。
#
# 还要忽略 TERM：关机流程会把所有进程挨个 TERM 掉（2026-10-20 那次就是这样，
# 日志停在内核 remount 那一行之后，`Power down` 还没来得及打印就没人读了）。
# POSIX 规定被忽略的信号在 exec 后保持忽略，所以先 trap 再 exec 有效。
setsid sh -c "trap '' TERM HUP INT; exec cat /proc/kmsg" >"$K" 2>/dev/null &
KPID=$!

echo "# tag=$TAG kmsg_pid=$KPID secs=$SECS" >"$S"
echo "# boot=$(cat /proc/sys/kernel/random/boot_id) start=$(date '+%Y-%m-%d %H:%M:%S')" >>"$S"

i=0
while [ "$i" -lt "$SECS" ]; do
    printf '%s up=%s ac=%s usb=%s st=%s cap=%s\n' \
        "$(date +%H:%M:%S)" \
        "$(cut -d' ' -f1 /proc/uptime)" \
        "$(cat /sys/class/power_supply/ac/online 2>/dev/null)" \
        "$(cat /sys/class/power_supply/usb/online 2>/dev/null)" \
        "$(cat /sys/class/power_supply/battery/status 2>/dev/null)" \
        "$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)" >>"$S"
    i=$((i + 1))
    sleep 1
done

kill "$KPID" 2>/dev/null
echo "# end $(date '+%Y-%m-%d %H:%M:%S') survived=yes (if you are reading this line, the device did NOT lose power)" >>"$S"
