#!/bin/sh
# 冷启动自证探针 v5 —— 开机自动跑，不依赖 telnet；回答四个问题：
#   ① 开机后每一秒 wlan0 / IP / supplicant 分别是什么状态（谁先到、差多少）
#   ② 墙钟（ep）与 /proc/uptime（up）是否同步 —— 不同步就证明时钟被改写过
#   ③ 链路是谁建的：qpe 出现后 sp/ip 才动 ⇒ Qtopia 在建；qpe 一直没动而 sp 起来
#      ⇒ 是 guard 建的
#   ④ ⭐ **屏归谁**（2026-10-28 新增）：`own=` 四取值
#        koreader = 只有 KOReader 在跑（纯 KOReader 路径，屏归它）
#        factory  = 只有原厂在跑（屏归原厂）
#        mixed    = ★ 两者都在 ⇒ 抢屏 + 抢电（原厂 udev 链会看长按不看松手）
#        none     = 都没在跑（屏停在最后一帧）
#      ⇒ 为什么加它：10-27 连续两次把「屏上是谁」判错（一次以为在测 KOReader
#        其实原厂在前台、一次以为设备关机了其实它活着）⇒ 这类误判必须有机器判据。
#      原料：`ko=` = comm 为 `luajit` 的进程数（KOReader 的可执行文件名）、
#            `qp=` = comm 为 `qpe` 的进程数（原厂合成器）。
# ⚠️ 本探针只跑 ROUNDS×INTERVAL（默认 240×5s = 20 分钟）⇒ `own=` 只覆盖开机后 20 分钟；
#    要长期判「屏归谁」看 `/user/r7s_net.status`（guard 每轮刷新）⇒ 那是下一件事。
#
# v4（2026-10-18 深夜）新增 **④ 挂起记录**：
#   为什么必须自己做：`dmesg` 的环形缓冲会把开机早期的 `Suspended for Ns` 挤掉
#   （实测同一开机，两小时后只剩 435 行、最早一行是 `[45.6]`，两条挂起记录全没了）。
#   判据：/proc/uptime 是 CLOCK_BOOTTIME（**含**挂起时间），而本探针的 sleep 用的是
#   CLOCK_MONOTONIC（不含）⇒ 两者差出一大截 = 中间发生过挂起。正常轮次差 5~6s，
#   超过 INTERVAL+10 就判定为挂起，并把累计次数写进 /user/r7s_suspend.count。
#   这条判据不依赖任何内核日志，也不会被日志轮转吃掉。
#
# 用法：由 /opt/script/startqpe（wrapper）在起守护**之前**拉起，所以它比 guard 更早，
#       也就能看到 guard 之前的状态。日志 /user/r7s_coldboot.log。
#
# 为什么所有计时都用 up：本机开机早期墙钟会被改写（实测 4 秒内差 8 小时），
#   用 date 无法对时。ep 仍然采样，但只是用来比对它和 up 的漂移。

P=/user/r7s_coldboot.log
SUS=/user/r7s_suspend.count
ROUNDS=${ROUNDS:-240}      # 240 × 5s = 20 分钟
INTERVAL=${INTERVAL:-5}
GAP_MIN=$((INTERVAL + 10))

upnow() { read u rest </proc/uptime 2>/dev/null; echo "${u%.*}"; }

echo "==== probe v5 start up=$(upnow)s ep=$(date +%s) ====" >>"$P"

prev=0
i=0
while [ $i -lt "$ROUNDS" ]; do
    i=$((i + 1))

    u=$(upnow)
    ep=$(date +%s)

    # ---- ④ 挂起检测（必须在最前面：紧邻上一次采样，差值才有意义）----
    if [ "$prev" -gt 0 ]; then
        gap=$((u - prev))
        if [ "$gap" -gt "$GAP_MIN" ]; then
            n=$(cat "$SUS" 2>/dev/null)
            case "$n" in ''|*[!0-9]*) n=0 ;; esac
            n=$((n + 1))
            echo "$n" >"$SUS"
            echo "==== SUSPECT suspend #$n: uptime jumped ${gap}s (prev=$prev now=$u) ====" >>"$P"
        fi
    fi
    prev=$u

    # 以下全部用 shell 内建（globbing + read），不 fork —— 开机早期 CPU 很紧，
    # 探针自己不能成为负载。唯一的外部命令是 wlan0 有地址时的那次 ifconfig。
    if [ -d /sys/class/net/wlan0 ]; then
        w=1
        read fl </sys/class/net/wlan0/flags 2>/dev/null
        read cr </sys/class/net/wlan0/carrier 2>/dev/null
        ip=$(ifconfig wlan0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)
        [ -z "$ip" ] && ip=none
    else
        w=0; fl=-; cr=-; ip=none
    fi

    sp=0; qp=0; ko=0
    for p in /proc/[0-9]*; do
        read c 2>/dev/null <"$p/comm" || continue
        case "$c" in
            wpa_supplicant) sp=$((sp + 1)) ;;
            qpe)            qp=$((qp + 1)) ;;
            # KOReader 的进程名 = 可执行文件名 `luajit`（comm 取 basename，不是 cmdline）
            # ⇒ 加上这一项就能判定「屏归谁」：见下面 own=。
            luajit)        ko=$((ko + 1)) ;;
        esac
    done

    # ---- 「屏归谁」（2026-10-28 新增）----
    #   为什么需要：10-27 连续两次把「屏上是谁」判错 ——
    #     ① 通勤那次以为在测 KOReader，其实 KOReader 已被杀、原厂在前台；
    #     ② 另一次以为设备关机了，其实设备活着、只是我这边链路断了。
    #   ⇒ 判定只用「谁在跑」，不看屏：
    #     ko>0 且 qp>0 ⇒ mixed  = ★ 混合态（原厂与 KOReader 并存 ⇒ 抢屏 + 抢电）
    #     ko>0 且 qp=0 ⇒ koreader = 屏归 KOReader（纯 KOReader 路径）
    #     ko=0 且 qp>0 ⇒ factory  = 屏归原厂
    #     都没有         ⇒ none    = 无主（屏停在最后一帧）
    if   [ "$ko" -gt 0 ] && [ "$qp" -gt 0 ]; then own=mixed
    elif [ "$ko" -gt 0 ]; then own=koreader
    elif [ "$qp" -gt 0 ]; then own=factory
    else own=none
    fi

    gp=$(cat /var/run/r7s_net_guard.pid 2>/dev/null)
    [ -z "$gp" ] && gp=none

    echo "up=$u ep=$ep w=$w fl=${fl:-?} cr=${cr:-?} ip=$ip sp=$sp qp=$qp ko=$ko own=$own g=$gp" >>"$P"

    sleep "$INTERVAL"
done

echo "==== probe v5 end up=$(upnow)s ep=$(date +%s) suspends=$(cat "$SUS" 2>/dev/null || echo 0) ====" >>"$P"
