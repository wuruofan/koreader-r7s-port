#!/bin/sh
# r7s_guard_watchdog.sh —— 常驻运行时看门狗：guard 卡死 ⇒ 杀掉 ⇒ 由 wrapper 的监督循环拉起
#
# 为什么必须有它（2026-11-17 隔夜尸检，SPEC 第 60 条）：
#   深睡后设备异常醒来（11-17 07:35）⇒ **guard 活着但卡住**（全程零日志）
#   ⇒ 网络空了 11.5 h ⇒ 19:00 耗光电 ⇒ 19:08 插电才重新开机。
#   而 guard 是**唯一的自动修复者** ⇒ 它卡住 = 没人兜底 = 设备只能人到跟前物理断电。
#   ⇒ 这里补的就是「**有人看着唯一的修复者**」这一环。
#
# 判据：/user/r7s_net.status 的 **mtime 新鲜度**（不是内容）。
#   · 内容判据会误杀：guard 有相当长时间处于「不健康但正确」的状态
#     （开机让位期 snapshot yield / 等 qpe 期 snapshot wait-qpe）
#     ⇒ 按「内容必须是 healthy」判，一次正常开机就会被误判成死亡。
#   · mtime 判据证明的是「主循环还在跑」—— 这才是要看的东西。
#     （与装机回滚看门狗 r7s_net_rollback.sh 同源判据，那套已在真机验过。）
#
# 阈值依据（2026-11-18 实测 + 读 guard 源码）：
#   · 稳态刷新间隔 **20 s**（完整检查每 4 轮 × 5 s）—— 实测 status mtime 就是 20 s 一跳。
#   · 让位期 / 等 qpe 期**每轮都刷新**（snapshot coexist-wait / wait-qpe）⇒ 不停更。
#   · 最长空档 = 重建链（ins_wifi_mod + 建链 + DHCP）≈ 60~90 s。
#   ⇒ 阈值 180 s（≈2× 最坏空档）+ 连续 3 轮判定失败（30 s 一轮）⇒ 3~5 分钟才动手。
#   ⇒ 开机宽限 300 s：guard 可能正在等 qpe（≤120 s）/ 让位（≤180 s）/ 重建链。
#
# ⛔ 铁律（AGENTS §0.1：唯一生命通道 = wlan0 上的 telnet 2323）：
#   **只在链路已经不健康时才动手。**
#   杀一个链路健康的 guard ⇒ 监督循环拉起新实例 ⇒ 新实例可能重建链路
#   ⇒ **唯一的命令通道被掐断**（这类误杀在 2026-10-18 付过一次设备报废的代价）。
#   ⇒ 链路健康时**只记日志、不动手**（那不是失联场景，人能过去处理）。
#
# 熔断：一次故障周期内最多重启 MAX_RESTART 次 ⇒ 仍不恢复就停手并记日志，
#   避免「guard 起不来 → 看门狗反复杀 → 重启风暴」。
#   计数只在**连续 10 轮（5 分钟）status 都新鲜**后才清零 ⇒ 反复卡死不会把熔断绕过去。
#
# 用法（由 guard 在启动时拉起，setsid 后台）：
#   setsid /user/r7s_guard_watchdog.sh &
#
# 文件：
#   /var/run/r7s_guard_watch.pid  单实例锁（tmpfs，重启即清）
#   /user/r7s_guard_watch.log     日志（eMMC，持久）
#   /user/r7s_guard_watch.count   本次故障周期的重启次数（持久）

STATUS=${R7S_GUARD_WATCH_STATUS:-/user/r7s_net.status}
LOCK=/var/run/r7s_net_guard.pid
WLOCK=/var/run/r7s_guard_watch.pid
LOG=/user/r7s_guard_watch.log
CNT=/user/r7s_guard_watch.count
IFACE=${R7S_GUARD_WATCH_IFACE:-wlan0}
SYS_NET=/sys/class/net

FRESH_SECS=${R7S_GUARD_WATCH_FRESH:-180}   # status 超过这么久没刷新 = 守护疑似卡死
POLL_SECS=${R7S_GUARD_WATCH_POLL:-30}     # 判定轮询间隔
NEED=${R7S_GUARD_WATCH_NEED:-3}           # 连续几轮判定失败才动手
MAX_RESTART=${R7S_GUARD_WATCH_MAX:-3}     # 一次故障周期最多重启几次
GRACE_SECS=${R7S_GUARD_WATCH_GRACE:-300}  # 开机宽限
RESET_AFTER=${R7S_GUARD_WATCH_RESET:-10}  # 连续几轮 status 新鲜才清零熔断
SUSPEND_GAP=${R7S_GUARD_WATCH_SUSPEND_GAP:-300}  # uptime 跳这么多秒 = 设备睡过

log() { echo "[$(date '+%F %T')] $*" >>"$LOG"; }
now() { date +%s; }

# ---- 开机后过了多久（BOOTTIME，**含挂起**）--------------------------------
# ⚠ 为什么不能只看墙钟：看门狗自己的 `sleep 30` 在挂起期间是**冻结**的
#   ⇒ 醒来后墙钟差值只有 ~30 s ⇒ **测不出「睡过」**。
#   而 `/proc/uptime` 是 BOOTTIME ⇒ 它**不冻结** ⇒ 睡过 24 h 它就跳 24 h。
# ⚠ UPFILE 可被环境变量改写 ⇒ 离线测试能喂假 uptime（真机上永远是 /proc/uptime）。
UPFILE=${R7S_GUARD_WATCH_UPFILE:-/proc/uptime}
up() { read u rest <"$UPFILE" 2>/dev/null; echo "${u%.*}"; }

# ---- 「设备睡过没有？」----------------------------------------------------
# ⚠ 判据只能看 **`/proc/uptime` 的值跳变**（BOOTTIME，含挂起）：
#   看门狗自己的 `sleep 30` 在挂起期间是**冻结**的 ⇒ 醒来后墙钟差值只有 ~30 s
#   ⇒ 用墙钟**测不出**「睡过」（这是 2026-11-18 差点让看门狗误杀 guard 的坑）。
#   而 uptime 不冻结 ⇒ 睡过 24 h 它就跳 24 h ⇒ 一眼可辨。
# @param last_up 上一次记下的 uptime（整数秒）
# @return 0 = 睡过（uptime 跳变 > SUSPEND_GAP）
suspend_jump() {
    _su=$(up)
    [ -n "$_su" ] || return 1
    [ -n "${1:-}" ] || return 1
    [ $((_su - $1)) -gt "$SUSPEND_GAP" ]
}

# ---- 链路结构层健康？（只做「要不要动手」的粗判据）----------------------
# ⚠ 不用 ping 当判据（SPEC §5：ping 会骗人 —— 实测连续 60 秒不可达而 telnet 正常）。
link_ok() {
    [ -d "$SYS_NET/$IFACE" ] || return 1
    read -r fl <"$SYS_NET/$IFACE/flags" 2>/dev/null || return 1
    [ $((fl & 1)) -eq 1 ] || return 1
    [ "$(cat "$SYS_NET/$IFACE/carrier" 2>/dev/null)" = "1" ] || return 1
    _ip=$(ifconfig "$IFACE" 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1)
    [ -n "$_ip" ] || return 1
    return 0
}

# ---- status 是否不新鲜？-------------------------------------------------
# ⚠ 取 mtime 用 `date -r FILE +%s`：设备上**没有 stat**（装机回滚看门狗已实测）。
stale() {
    _mt=$(date -r "$STATUS" +%s 2>/dev/null)
    [ -n "$_mt" ] || return 0        # status 根本不存在 ⇒ 算「不新鲜」
    _n=$(now)
    [ $((_n - _mt)) -gt "$FRESH_SECS" ]
}

# ---- 自检模式（不循环、不动作、不杀任何进程）--------------------------------
# 为什么需要：真机上**不能**为了验它而把链路拆了（AGENTS §0.1：唯一生命通道）
#   ⇒ 「杀掉卡死的 guard」这一步只能靠**离线/自检**验证判据，
#     真机只验「判据读数对不对」。
#   用法：
#     R7S_GUARD_WATCH_SELFTEST=1 sh r7s_guard_watchdog.sh
#     R7S_GUARD_WATCH_SELFTEST=1 R7S_GUARD_WATCH_STATUS=/tmp/fake sh r7s_guard_watchdog.sh
#   输出：STALE / FRESH 与 LINK_OK / LINK_DOWN 各一行。
if [ -n "$R7S_GUARD_WATCH_SELFTEST" ]; then
    if stale; then echo "STALE"; else echo "FRESH"; fi
    if link_ok; then echo "LINK_OK"; else echo "LINK_DOWN"; fi
    # 挂起判据：传一个「上一次的 uptime」进去 ⇒ 打印 SLEPT / AWAKE。
    #   用法：R7S_GUARD_WATCH_SELFTEST=1 R7S_GUARD_WATCH_PREV_UP=<秒> sh r7s_guard_watchdog.sh
    _pu=${R7S_GUARD_WATCH_PREV_UP:-}
    if [ -n "$_pu" ] && suspend_jump "$_pu"; then echo "SLEPT"; else echo "AWAKE"; fi
    exit 0
fi

# ---- 单实例锁 -------------------------------------------------------------
# ⚠⚠ **不能「看到锁就退出」**（2026-11-18 真机踩到）：
#   guard 在启动时 `setsid` 拉起看门狗 ⇒ **上一个实例可能还在退出中**：
#   它的 TERM trap 要等当前那条 `sleep 30` 返回才执行（POSIX：信号在等子进程时
#   延迟处理）⇒ **锁最长被占 30 s** ⇒ 这期间新实例看到锁还在 ⇒ **静默 exit 0**
#   （不报错！）⇒ 结果是「guard 起来了，但**没有看门狗**」，而且没有任何日志。
#   ⇒ 改成：**等它真的消失再接管**（最多 40 s）。
#   ⚠ 判「是不是另一个看门狗」要看**命令行**而不是只看 pid（pid 会被回收给别人）。
if [ -f "$WLOCK" ]; then
    wpid=$(cat "$WLOCK" 2>/dev/null)
    if [ -n "$wpid" ] && kill -0 "$wpid" 2>/dev/null; then
        case "$(tr '\0' ' ' 2>/dev/null <"/proc/$wpid/cmdline")" in
            *r7s_guard_watchdog*)
                log "another watchdog still alive (pid $wpid) -> waiting for it to exit"
                _wi=0
                while [ $_wi -lt 40 ] && kill -0 "$wpid" 2>/dev/null; do
                    sleep 1
                    _wi=$((_wi + 1))
                done
                if kill -0 "$wpid" 2>/dev/null; then
                    log "another watchdog is running (pid $wpid) -> exit"
                    exit 0
                fi
                log "previous watchdog (pid $wpid) has exited -> taking over"
                ;;
        esac
    fi
fi
echo $$ >"$WLOCK"

# ---- 释放锁：⚠ **只删自己持有的那一份** ---------------------------------
# ⚠⚠ 为什么不能无条件删（2026-11-18 真机复现）：
#   上一实例被 TERM 后，它的 trap 要等当前那条 `sleep 30` 返回才执行
#   ⇒ **它醒来的时候，锁可能已经交给新实例了** ⇒ 无条件删 ⇒ 把新主人的锁删掉
#   ⇒ 锁形同虚设 ⇒ 随时可能起第二个看门狗（两个看门狗重复杀 guard）。
#   ⇒ 只在「锁里写的还是我」时才删。
wd_unlock() {
    [ "$(cat "$WLOCK" 2>/dev/null)" = "$$" ] && rm -f "$WLOCK"
    return 0
}
trap 'wd_unlock' EXIT
trap 'wd_unlock; exit 143' INT TERM

fail=0
fresh=0
restarts=0
echo 0 >"$CNT"
started=$(now)
log "watchdog started (fresh=${FRESH_SECS}s poll=${POLL_SECS}s need=${NEED} max=${MAX_RESTART} grace=${GRACE_SECS}s)"

last_up=$(up)

while true; do
    sleep "$POLL_SECS"
    n=$(now)

    # ★ 2026-11-18：**刚睡醒** ⇒ 不把「status 很旧」当成「guard 卡死」。
    #   问题：深睡 24 h 后醒来，`status` 的 mtime 是 24 h 前 ⇒ `stale()` 判真
    #   ⇒ 而深睡期间链路**本来就该是断的**（`link_ok` 为假）
    #   ⇒ 看门狗会**杀掉 guard**（它以为 guard 卡死）⇒ 反而弄丢了自愈能力。
    #   判据：`/proc/uptime`（BOOTTIME）跳了一大段 ⇒ 设备睡过。
    #   ⇒ 这一轮**跳过**（不计入 fail/fresh），下一轮起正常判。
    u=$(up)
    if suspend_jump "$last_up"; then
        log "device was suspended (uptime jumped $((u - last_up))s) -> reset staleness counters (a fresh sleep is not a stuck guard)"
        fail=0
        fresh=0
        last_up=$u
        continue
    fi
    [ -n "$u" ] && last_up=$u

    # 开机宽限：guard 可能正在等 qpe / 让位 / 重建链 ⇒ 这段时间不动手。
    [ $((n - started)) -lt "$GRACE_SECS" ] && continue

    if ! stale; then
        fail=0
        fresh=$((fresh + 1))
        if [ "$fresh" -ge "$RESET_AFTER" ]; then
            [ "$restarts" -gt 0 ] && log "stable for $RESET_AFTER rounds -> reset fuse"
            restarts=0
            fresh=0
            echo 0 >"$CNT"
        fi
        continue
    fi
    fresh=0
    fail=$((fail + 1))
    log "status stale (fail $fail/$NEED)"
    [ "$fail" -lt "$NEED" ] && continue

    # 到这里 = 连续 NEED 轮都判定「守护不再刷新状态」
    if link_ok; then
        # ⛔ 链路还活着 ⇒ **不动手**：杀它可能掐断唯一通道。只记日志等人处理。
        log "guard looks stuck BUT link is alive -> NOT restarting (channel safety)"
        fail=0
        continue
    fi

    restarts=$(cat "$CNT" 2>/dev/null)
    [ -n "$restarts" ] || restarts=0
    if [ "$restarts" -ge "$MAX_RESTART" ]; then
        log "fuse blown ($restarts restarts already) -> stop acting, needs a human"
        fail=0
        continue
    fi

    pid=$(cat "$LOCK" 2>/dev/null)
    if [ -z "$pid" ]; then
        log "guard pid lock empty -> nothing to kill (supervisor is probably retrying)"
        fail=0
        continue
    fi

    restarts=$((restarts + 1))
    echo "$restarts" >"$CNT"
    log "guard pid $pid stuck (status stale, link down) -> TERM (restart #$restarts/$MAX_RESTART)"
    # ⚠ guard 的 trap：TERM ⇒ `rm -f "$AW_GATE"; exit 143`
    #   ⇒ 顺带把保活闸门撤掉（闸门留着 = 设备永远不睡 = 电池放干 ⇒ 物理风险）。
    kill -TERM "$pid" 2>/dev/null
    sleep 5
    if kill -0 "$pid" 2>/dev/null; then
        log "pid $pid survived TERM -> KILL"
        kill -KILL "$pid" 2>/dev/null
        sleep 3
    fi
    if kill -0 "$pid" 2>/dev/null; then
        log "pid $pid STILL alive after KILL (D state / uninterruptible) -> kill cannot fix it"
    else
        log "pid $pid gone -> wrapper supervisor should restart the guard"
    fi
    fail=0
    sleep 20
done
