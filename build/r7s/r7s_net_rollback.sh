#!/bin/sh
# r7s WiFi 守护装机回滚看门狗（一次性，用完即退）
#
# 为什么必须有它：改 guard = 动我们**唯一通道所依赖的那条链路**。
# 新 guard 若起不来 ⇒ WiFi 掉 ⇒ telnet（网络服务）同时掉 ⇒ 人不在设备边上就彻底失联。
# 所以装机必须成对下发这个脚本：它独立于 guard，自己判定"新 guard 是否活着"，
# 不合格就自动还原 .bak 并重启，全程不需要人。
#
# 判据 = **status 文件的新鲜度**，不是它的内容。这一点是评审 S3 的直接结论：
#   guard 在正常开机里有相当长时间处于「不健康但正确」的状态 ——
#   开机让位期（snapshot yield）、等待 qpe 期（snapshot wait-qpe）。
#   若按"内容必须是 healthy"判据，一次正常的 Qtopia 开机就会被误回滚。
#   而"文件在 N 秒内被刷新过"证明的是**循环还在跑**，这才是要看的东西。
#
# 为什么阈值取 90s：稳态下最慢的刷新间隔是 20s（完整检查每 4 轮 × 5s）。
#   90s = 4.5× 余量。误回滚的代价（丢掉改进、回到 v3，但设备照常可用）
#   远小于漏回滚的代价（设备失联）⇒ 阈值宁可放宽。
#
# 用法（**必须在改 guard 之前**先起它）：
#   sh /user/r7s_net_rollback.sh            # 前台跑，看得到输出
#   或 setsid ... &                          # 后台跑
#
# 实测依赖（2026-10-18 在设备上验过）：
#   - `stat` **不存在**；取 mtime 要用 `date -r FILE +%s`
#   - `date +%s`、`/bin/date`、`/usr/bin/setsid`、`kill -0`、`/proc/<pid>/cmdline` 均可用
#   - 不依赖 pgrep（扫描 /proc 找 guard 进程）

WATCH_SECS=300          # 总观察窗；窗内任何一次判定失败都立刻回滚
POLL_SECS=15            # 轮询间隔
FRESH_SECS=90           # status 超过这么久没刷新 ⇒ 判定守护已死
GUARD=/user/r7s_net_guard.sh
BAK=/user/r7s_net_guard.sh.bak
STATUS=/user/r7s_net.status
LOCK=/var/run/r7s_net_guard.pid
LOG=/user/r7s_rollback.log

log() { echo "[$(date '+%F %T')] $*" >>"$LOG"; }

# 用 /proc 扫（无 pgrep）。取 cmdline 里的 NUL 换成空格再匹配。
# 排除自己：若本脚本是被一个 cmdline 里含 r7s_net_guard 的 shell 拉起的
# （例如 telnet 里 sh -c '... r7s_net_guard ...'），不加这行会在回滚时先杀掉自己。
guard_pids() {
    for p in /proc/[0-9]*; do
        [ "${p#/proc/}" = "$$" ] && continue
        case "$(tr '\0' ' ' 2>/dev/null <"$p/cmdline")" in
            *r7s_net_guard*) echo "${p#/proc/}" ;;
        esac
    done
}

# 回滚后用哪个 mode 起 guard？
#   - 首选：调用方（部署工具）传进来的第 1 个参数 —— 它是从**被替换掉的旧实例**
#     的 cmdline 里读出来的，最准确（wrapper 才知道本次开机走的是 Qtopia 还是
#     KOReader 路径）。
#   - 没传参（人手直接跑这个脚本）：按 wrapper 的同一套判据从 marker 推。
#     记住的选择 = koreader ⇒ 本次开机不起 Qtopia ⇒ --no-qpe。
GUARD_MODE="$1"
if [ -z "$GUARD_MODE" ]; then
    if [ -f /user/r7s_chooser_on ] && [ "$(cat /user/r7s_last_reader 2>/dev/null)" = "koreader" ]; then
        GUARD_MODE=--no-qpe
    else
        GUARD_MODE=--expect-qpe
    fi
fi

start_guard() {
    # 必须起**监督链**（while true 循环），不能起裸 guard：
    # 裸 guard 一死就没人重启它 ⇒ 回滚反而把设备变成"再也不会自愈"的状态，
    # 而 AGENTS.md §0.0 的出发点恰恰是「无人值守下每次重启都必须自动有网」。
    # 形式与 wrapper（/opt/script/startqpe）**完全同款**：mode 作为 argv[1]
    # 字面传入（单引号块**外面**的 "$GUARD_MODE" 由外层展开）。
    /usr/bin/setsid /bin/sh -c '
      mode="$1"; shift
      n=0; b=1
      while true; do
        /bin/sh /user/r7s_net_guard.sh "$mode" "$@"
        rc=$?
        [ "$rc" = 0 ] && break
        n=$((n + 1))
        sleep $b
        b=$((b * 2))
        [ $b -gt 300 ] && b=300
      done
    ' _ "$GUARD_MODE" </dev/null >/dev/null 2>&1 &
    sleep 2
}

log "watchdog start: watch=${WATCH_SECS}s fresh=${FRESH_SECS}s mode=${GUARD_MODE} bak=$BAK"
if [ ! -f "$BAK" ]; then
    log "ABORT: no backup at $BAK - refusing to touch $GUARD (nothing to roll back to)"
    exit 1
fi

elapsed=0
while [ "$elapsed" -lt "$WATCH_SECS" ]; do
    # 锁文件可能是旧 pid（pid 会被系统回收）。判"锁里的进程真是本守护"，
    # 与 guard 自身的单实例锁用同一套判据。
    locked=0
    if [ -f "$LOCK" ]; then
        lpid=$(cat "$LOCK" 2>/dev/null)
        if [ -n "$lpid" ] && kill -0 "$lpid" 2>/dev/null; then
            case "$(tr '\0' ' ' 2>/dev/null <"/proc/$lpid/cmdline")" in
                *r7s_net_guard*) locked=1 ;;
            esac
        fi
    fi

    # 新鲜度：文件不存在 ⇒ 还没写过；存在 ⇒ 用 mtime 算 age。
    age=-1
    if [ -f "$STATUS" ]; then
        mt=$(date -r "$STATUS" +%s 2>/dev/null)
        [ -n "$mt" ] && age=$(( $(date +%s) - mt ))
    fi

    if [ "$locked" = 1 ] && [ "$age" -ge 0 ] && [ "$age" -le "$FRESH_SECS" ]; then
        log "OK at ${elapsed}s: guard alive (pid $lpid), status age ${age}s -> keeping new guard"
        log "watchdog done: no rollback needed"
        exit 0
    fi

    log "wait ${elapsed}s: locked=$locked age=${age}s"
    sleep "$POLL_SECS"
    elapsed=$((elapsed + POLL_SECS))
done

# 走到这里 = 观察窗内始终没看到"活着且新鲜"的 guard ⇒ 回滚。
log "ROLLBACK: no healthy guard within ${WATCH_SECS}s (locked=0 or status stale) -> restoring $BAK"
for p in $(guard_pids); do
    log "kill guard pid $p"
    kill -9 "$p" 2>/dev/null
done
sleep 1
rm -f "$LOCK"                       # 锁在 tmpfs，但删掉避免残留 pid 干扰
cp "$BAK" "$GUARD"
chmod +x "$GUARD"
log "restored $GUARD from $BAK (md5 $(md5sum "$GUARD" 2>/dev/null | cut -d' ' -f1))"
start_guard "$GUARD"
log "watchdog done: rollback complete"
exit 1
