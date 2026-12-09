#!/bin/sh
# r7s 墙钟校准 —— 设备没有可持久化的 RTC，开机纪元是陈旧的（实测 2017-06-08）
#
# 为什么需要它（2026-10-31 真机查清，证据见
#   docs/handoff/2026-10-31-device-clock-epoch-rootcause.md）
# ---------------------------------------------------------------------------
# 1) 这台机器**没有可持久化的 RTC**：
#    · /dev/rtc0 是 sunxi 的 always-on 域，**不接电池** ⇒ 整机断电后纪元丢失；
#    · 开机时引导器把墙钟塞成一个**陈旧纪元**（长期是 2017-06-08），
#      只有「时分秒」是当下的 ⇒ 设备显示的**日期可以差 9 年多**；
#    · 实测偏差 = **3431 天 + 2h43m22s**（用厂商 HTTP 时间源配对量出来的）。
# 2) 原厂**唯一**的校时路径是 /opt/script/get_private_time（HTTP 取时间 +
#    settimeofday），而它**只在 Qtopia 路径里跑** ⇒ 走「记住 koreader」这条路时
#    Qtopia 整场不启动 ⇒ **时钟从来没被校过** ⇒ KOReader 里看到的时钟、
#    guard 日志里的时间戳，全是错的（2026-10-30 那一整场都是 2017）。
# 3) 所以由**拿到网络的人**（guard）顺手校一次。guard 已经在管链路与租约，
#    它是唯一知道「网通了」的角色。
#
# 校时源（真机逐个实测过，只剩这一个可用）
# ---------------------------------------------------------------------------
#   http://e.dangdang.com/media/api.go
#     → {"data":{"systemDate":"<epoch 毫秒>","currentDate":"<本地时间>"}, ...}
#   这正是原厂 get_private_time 自己用的那个端点（我们没有引入新依赖）。
#
#   ⛔ NTP 这条路走不通（都实测过）：
#      · 设备**没有** ntpd / ntpdate（busybox --list 只有 date/rdate/wget/setsid）；
#      · busybox 1.18.3 的 rdate **只用 UDP/37**：ntp.aliyun.com → Connection refused，
#        time.cloudflare.com → timeout（它的 -p 是「打印」不是「换端口」）；
#      · busybox wget **没有 -S** ⇒ 读不到 HTTP 的 Date: 头；
#      · 设备上**没有 nc** ⇒ 也没法用裸 socket 去读 Date: 头。
#   ⛔ 第三方 JSON 时间服务也不行：worldtimeapi.org → "no response from server"；
#      ip-api.com → 无响应（超时）。
#
# 动作序列
# ---------------------------------------------------------------------------
#   1. 取服务器 epoch（毫秒 → 秒）；
#   2. 与本机 `date +%s` 比；偏差 > THRESH 秒才动手
#      （顺带修原厂 `hwclock -s` 造成的 **+8h**：busybox hwclock 默认按 localtime
#        读 RTC，而这台机器的 RTC 存的是 UTC ⇒ SPEC 里「since_epoch 比 date +%s
#        大 28801 秒」就是这么来的）；
#   3. 设置墙钟：优先原厂的 /opt/script/setsystemtime（内部就是 settimeofday），
#      兜底 busybox `date -u -d @<epoch>`；
#   4. 写回 RTC：`hwclock -u -w` —— **必须带 -u**（UTC 模式），见上。
#
# ⛔ 全程不碰网卡：只发一个 HTTP GET 走默认路由，
#    不 ifconfig / 不 ifup / 不 rmmod ⇒ 不会切断唯一生命通道（AGENTS.md §0.1）。
#
# 用法：
#   /user/r7s_time_sync.sh            # 校一次（偏差小于阈值就什么都不做）
#   R7S_TIME_THRESH=0 /user/r7s_time_sync.sh   # 强制校（忽略阈值，测试用）
#
# 退出码：0 = 已同步或本来就对；1 = 没同步成（网络/源的问题）

MARK=/user/r7s_time.log
LOCK=/var/run/r7s_time_sync.pid
OKFLAG=/var/run/r7s_time_ok

# 阈值：偏差超过它才动手。5 分钟足够抓住「日期错 9 年」和「+8h」两类问题，
# 又不会因为秒级抖动去反复改钟（改钟会让日志时间戳跳，不好看也没必要）。
THRESH=${R7S_TIME_THRESH:-300}

URL=${R7S_TIME_URL:-http://e.dangdang.com/media/api.go}

up() { read u rest </proc/uptime 2>/dev/null; echo "${u%.*}"; }
log() { echo "[$(date '+%F %T')] up=$(up)s $*" >>"$MARK" 2>&1; }

# ---- 并发锁：同一时刻只跑一个（guard 每 30 分钟会叫一次，但要防重叠）--------
if [ -f "$LOCK" ]; then
    _lp=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$_lp" ] && [ -d "/proc/$_lp" ]; then
        log "another sync is running (pid=$_lp) -> skip"
        exit 0
    fi
fi
echo $$ >"$LOCK"
trap 'rm -f "$LOCK"' EXIT INT TERM

# ---- 1. 取服务器时间 --------------------------------------------------------
# ⚠️⚠️ **这台机器的 busybox ash 的 `$(( ))` 是 32 位的**（真机实测：
#      `X=1793377880000; echo $((X / 1000))` → **0**）⇒ epoch 毫秒这种 13 位数
#      在 `$(( ))` 里会**溢出成 0**。
#      ⇒ 这里所有 epoch 级别的算术一律走 `expr`（busybox expr 是 64 位的，
#         实测 `expr 1793376680764 / 1000` → 1793376680 ✓）。
#      ⇒ 这不是本脚本独有的坑：任何在这台机器上用 `$(( ))` 算 epoch 的代码都会踩。
_raw=$(wget -q -T 8 -O - "$URL" 2>/dev/null)
srv_ms=""
if [ -n "$_raw" ]; then
    srv_ms=$(echo "$_raw" | sed 's/.*systemDate[^0-9]*\([0-9][0-9]*\).*/\1/')
fi
# 只接受「纯数字且像个 epoch 毫秒」的值（13 位）
case "$srv_ms" in
    '' | *[!0-9]*) srv_ms="" ;;
esac
if [ -z "$srv_ms" ] || [ "${#srv_ms}" -ne 13 ]; then
    log "time source unreachable or unparsable (url=$URL) -> give up this round"
    exit 1
fi
srv=$(expr "$srv_ms" / 1000)
# 合理性闸门：一个像样的 epoch（2001～2033）⇒ 解析错位/溢出时立刻被挡下，
#   **绝不**把一个离谱的值喂给 settimeofday（那是唯一有破坏性的动作）。
if [ "$srv" -lt 1000000000 ] || [ "$srv" -gt 2000000000 ]; then
    log "parsed epoch out of range (srv=$srv) -> refuse to set the clock"
    exit 1
fi

# ---- 2. 比偏差 --------------------------------------------------------------
dev=$(date +%s)
diff=$(expr "$srv" - "$dev")
if [ "$diff" -lt 0 ]; then
    diff=$(expr 0 - "$diff")
fi

if [ "$diff" -le "$THRESH" ]; then
    # 「时钟是对的」这种常态**不写日志**（guard 每 30 分钟叫一次 ⇒ 一天 48 行，
    #   在 flash 上没必要）⇒ 只在每次开机第一次记一行，之后保持安静。
    #   真出问题时（漂移/源不可达）下面两条分支都会记 ⇒ 不会丢事件。
    if [ ! -f "$OKFLAG" ]; then
        log "clock ok (dev=$dev srv=$srv diff=${diff}s <= ${THRESH}s) -> no action"
        : >"$OKFLAG"
    fi
    exit 0
fi

# ---- 3. 改墙钟 --------------------------------------------------------------
#    注意顺序：先记「改之前」的值，再改，再验 —— 改失败要能从日志看出来。
log "clock drift ${diff}s (dev=$dev srv=$srv) -> correcting"
if [ -x /opt/script/setsystemtime ]; then
    /opt/script/setsystemtime "$srv" >>"$MARK" 2>&1
elif date -u -d "@$srv" >>"$MARK" 2>&1; then
    :
else
    log "failed to set clock via busybox date -d @$srv"
    exit 1
fi

now=$(date +%s)
diff2=$(expr "$srv" - "$now")
if [ "$diff2" -lt 0 ]; then
    diff2=$(expr 0 - "$diff2")
fi
if [ "$diff2" -gt "$THRESH" ]; then
    log "clock STILL off by ${diff2}s after set (now=$now) -> settimeofday did not take"
    exit 1
fi

# ---- 4. 写回 RTC（让下一次开机能直接对上）-----------------------------------
#    `hwclock -u -w`：-u = RTC 里存的是 UTC（本机就是这样），写回去也按 UTC。
#    少一个 -u 就是把本地时间当 UTC 存 ⇒ 下次开机 +8h（就是 SPEC 记的那个坑）。
if hwclock -u -w >>"$MARK" 2>&1; then
    log "rtc written (utc mode) -> next boot can restore from rtc"
else
    log "rtc write failed (rc=$?) -> clock is still correct this boot"
fi

log "clock corrected: $dev -> $now (target $srv, residual ${diff2}s)"
exit 0
