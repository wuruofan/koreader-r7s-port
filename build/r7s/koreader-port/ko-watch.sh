#!/bin/sh
# ko-watch.sh -- 盯住 reader.lua，卡死时取证并（可选）自动重启。
#
# 判据：/proc/<pid>/syscall 的三个字段为 "0 <fd> 0x406"。
#   0      = ARM restart_syscall（ioctl 被信号打断后重入，所以 kill -9 无效）
#   0x406  = 1030 = DISP_EINK_UPDATE2
# 连续 HITS 次命中才动作（默认 3 次 × 3s = 至少 9s 窗口），避免把一次合法的
# 全屏刷新当成卡死 —— 误判的代价是读者读到一半被重启。
#
# == 2026-11-02：加了第二条件（心跳）==
#   「卡在 ioctl 里」**不足以**判定卡死：实测（2026-11-02 10:3x 读微信读书）
#   我们补丁层的 A2 清墨帧 ioctl 中位 366 ms / 最大 606 ms ⇒ 3 秒一次的采样
#   会撞上它 ⇒ 误报。**真卡死与「合法但慢」只差一点：卡着的时候主循环还在不在推进。**
#   ⇒ 命中 = 「卡在 ioctl 里」**且**「主循环心跳停滞」。
#   心跳由补丁层每轮主循环写 /tmp/r7s_ko_beat（内容 = /proc/uptime 秒数，单调）。
#   ⚠️ 心跳文件不存在（KOReader 没起 / 补丁没装 / 解析失败）⇒ **退回旧判据**，
#      绝不因为「读不到心跳」就放过真卡死。
#
# 为什么默认动作是 reboot 而不是 kill：
#   2026-10-17 实测的卡死形态就是 D 状态卡在 DISP_EINK_UPDATE2 里，进程处于
#   不可中断睡眠，SIGKILL 排着队递不进去 —— "telnet 还在就能 kill"这个前提在
#   最可能遇到的那种卡死面前不成立。设备上能落地的恢复动作只有重启。
#
# 重启熔断（重要）：
#   如果 KOReader 每次启动都立刻卡死，无条件 reboot 会变成无限重启。所以：
#     /user/r7s_ko_reboot_count  记录"因卡死重启"的次数
#     达到 MAX_REBOOT（默认 3）后不再重启，只记日志并退出
#   KOReader 正常运行时 wrapper 会把这个计数清零，所以偶发卡死不影响下次。
#
# 用法：
#   sh ko-watch.sh <reader_pid> [轮数] [间隔秒] [动作] [连中次数]
#     动作 = snapshot（默认，只取证）| reboot（取证后重启）
#     连中次数默认 3，也可用环境变量 R7S_KO_HITS 覆盖
#
# 文件：
#   /tmp/ko_watch.log        本次运行的日志（tmpfs，重启丢失）
#   /user/r7s_ko_reboot_count 重启计数（持久）

PD=$1
N=${2:-400}
GAP=${3:-3}
ACTION=${4:-snapshot}
# 连中几次才算卡死。2 次（默认间隔 3s = 6s 窗口）在真实翻页时太容易撞上：
# 一次 e-ink 全刷本身就可能占住 DISP_EINK_UPDATE2 一两秒，加上局部刷新的排队，
# 正常读书也能凑出两次连续命中。3 次 = 至少 9s 完全停在同一个 ioctl 上，
# 这个时长读者不可能感觉不到，也远超过任何一次合法刷新的耗时。
HITS=${5:-${R7S_KO_HITS:-3}}

LOG=/tmp/ko_watch.log
CNT=/user/r7s_ko_reboot_count
MAX_REBOOT=${R7S_MAX_REBOOT:-3}
# 心跳文件（补丁层每轮主循环写，内容 = /proc/uptime 秒数）。
BEAT=${R7S_KO_BEAT_FILE:-/tmp/r7s_ko_beat}
# 心跳超过多少秒算「主循环停了」。
#   心跳节流 2 s + 容忍 2 轮采样间隔（3 s）= 6 s；
#   连续 3 次命中需要 9 s 窗口 ⇒ 时序上正好卡在第 3 次采样时成立。
BEAT_STALE=${R7S_KO_BEAT_STALE:-6}

# 数字比较守卫：文件被写过非数字时不能当成 0，否则熔断形同虚设。
read_count() {
    c=$(cat "$CNT" 2>/dev/null)
    case "$c" in
        ''|*[!0-9]*) echo 0 ;;
        *) echo "$c" ;;
    esac
}

# 判据函数（2026-11-02）：**真卡死** = 卡在 ioctl 里 **且** 主循环心跳停滞。
#
#   输入：$1 = /proc/<pid>/syscall 的内容（省略则自己读）
#   注入（仅供离线自检，设备上不用）：
#     R7S_KO_FAKE_SYSCALL  代替 /proc/<pid>/syscall
#     R7S_KO_NOW           代替「当前 /proc/uptime 秒数」
#     R7S_KO_BEAT_FILE     心跳文件路径
#   返回 0 = 命中（卡死），1 = 不命中
judge_hit() {
    S=${1:-${R7S_KO_FAKE_SYSCALL:-$(cat /proc/$PD/syscall 2>/dev/null)}}
    B=$(echo "$S" | awk '{ if ($1 == "0" && $3 == "0x406") print "yes" }')
    # 第二条件：心跳还在推进 ⇒ 这是「合法但慢的刷新」，不是卡死。
    #   ⚠️ 只有**明确判定 ok** 才取消命中；读不到/解析失败 ⇒ 保持命中（退回旧行为），
    #      绝不因为「读不到心跳」就放过真卡死。
    if [ "$B" = "yes" ]; then
        bt=$(cat $BEAT 2>/dev/null)
        if [ -n "$bt" ]; then
            NOW=${R7S_KO_NOW:-$(awk '{print $1}' /proc/uptime 2>/dev/null)}
            st=$(awk -v n="$NOW" -v b="$bt" -v s="$BEAT_STALE" \
                 'BEGIN { if (n - b > s) print "stale"; else print "ok" }')
            if [ "$st" = "ok" ]; then B=no; fi
        fi
    fi
    [ "$B" = "yes" ]
}

snapshot() {
    # 这里**不能**用 snap：function_graph 只在函数入口挂钩，进程已经卡在
    # disp_ioctl 内部时它永远不会再"进入"一次，trace 会是空的（实测 2 秒 0 条）。
    # follow 用扁平 function 追踪 + set_ftrace_pid，能看到那段 100ms 轮询里
    # 实际调了谁：2026-10-17 23:33 靠它确认等的是
    # __is_ring_queue_empty / query_used_pipe / query_used_soft_pipe。
    sh /user/eink-trace.sh follow "$PD" 1 >>$LOG 2>&1
    echo "--- SUBMIT LOG ---" >>$LOG
    # submit trace 留在 /user（2026-10-25 23:3x 订正：它必须扛住原厂 clearqpe
    # 的 `rm -rf /tmp/*`；而 sdc1 的 RTO 风暴只是整机挂起的副作用，不是写压力）。
    cat /user/ko_submit.log >>$LOG 2>&1
    # SysRq 't' 让内核自己打印每个任务的内核栈。
    # 这是本机唯一能拿到"函数内部偏移"的手段（没有 CONFIG_STACKTRACE，
    # /proc/<pid>/stack 是空的），2026-10-17 靠它把阻塞点定位到
    # disp_ioctl+0x19a0 —— 树状 trace 看不到内联代码，只有这里能看见。
    echo t > /proc/sysrq-trigger
    sleep 2
    dmesg > /tmp/dmesg.sysrq 2>/dev/null
    LN=$(grep -n " D .* $PD " /tmp/dmesg.sysrq | sed -n '1p' | cut -d: -f1)
    echo "--- KERNEL STACK (sysrq t, line $LN) ---" >>$LOG
    if [ -n "$LN" ]; then
        sed -n "${LN},$((LN + 13))p" /tmp/dmesg.sysrq >>$LOG
    else
        echo "not found in sysrq output" >>$LOG
    fi
    echo "--- DMESG MODE/EINK ---" >>$LOG
    grep -E "mode=0x|eink" /tmp/dmesg.sysrq | tail -20 >>$LOG
    echo "--- DMESG TAIL (Has-image spam filtered) ---" >>$LOG
    grep -v "Has image to be processed" /tmp/dmesg.sysrq | tail -20 >>$LOG
    # 重启后 /tmp 会清空，而这几份是事后唯一的现场，所以复制到 /user。
    # /user 有 27 GB 空闲，而一次 dump 只有几 MB。
    mkdir -p /user/ko_crash 2>/dev/null
    for f in /tmp/ko_watch.log /tmp/dmesg.sysrq /tmp/ko_ko.log /user/ko_submit.log; do
        [ -f "$f" ] && cp "$f" /user/ko_crash/"$(basename $f).$(date +%Y%m%d-%H%M%S)" 2>/dev/null
    done
    echo "--- copied to /user/ko_crash ---" >>$LOG
}

# 仅供离线自检：跑一次判据就退出（不循环、不动作、不清日志）。
#   设备上永远不会用到 —— 由 tools/r7s_kowatch_check.sh 调用，
#   好处是**行为级**测试跑的是真代码，而不是 grep 断言。
if [ -n "$R7S_KO_JUDGE_ONLY" ]; then
    if judge_hit "$R7S_KO_FAKE_SYSCALL"; then echo HIT; else echo MISS; fi
    exit 0
fi

: >$LOG
i=0
hit=0
echo "[$(date)] watch start pid=$PD rounds=$N gap=${GAP}s action=$ACTION hits=$HITS" >>$LOG
echo "[$(date)] reboot_count=$(read_count)/$MAX_REBOOT" >>$LOG

while [ $i -lt $N ]; do
    if [ ! -d /proc/$PD ]; then
        echo "[$(date)] process gone" >>$LOG
        exit 0
    fi
    S=$(cat /proc/$PD/syscall 2>/dev/null)
    if judge_hit "$S"; then
        hit=$((hit + 1))
        echo "[$(date)] HIT $hit: $S" >>$LOG
        if [ $hit -ge "$HITS" ]; then
            echo "[$(date)] CONFIRMED_BLOCK state=$(awk '{print $3}' /proc/$PD/stat) wchan=$(cat /proc/$PD/wchan 2>/dev/null)" >>$LOG
            snapshot
            echo "=== SNAP DONE ===" >>$LOG

            if [ "$ACTION" = "reboot" ]; then
                c=$(read_count)
                if [ "$c" -ge "$MAX_REBOOT" ]; then
                    echo "[$(date)] FUSE OPEN, not rebooting (count $c >= $MAX_REBOOT). KOReader is very likely wedging on every start." >>$LOG
                    # 熔断后留一个明显标记，方便下次开机就认出"KOReader 起不来"。
                    touch /user/r7s_ko_wedged 2>/dev/null
                    exit 0
                fi
                c=$((c + 1))
                echo "$c" >$CNT 2>/dev/null
                echo "[$(date)] reboot #$c/$MAX_REBOOT in 5s" >>$LOG
                # 先把日志落到持久分区再重启，否则 tmpfs 一清就什么都没有了。
                cp $LOG /user/ko_crash/reboot_$(date +%Y%m%d-%H%M%S).log 2>/dev/null
                sync 2>/dev/null
                sleep 5
                /sbin/reboot 2>/dev/null || reboot 2>/dev/null
                # reboot 若失败（某些 busybox 需要 -f），记录下来而不是静默退出。
                echo "[$(date)] reboot returned rc=$?" >>$LOG
            fi
            exit 0
        fi
    else
        hit=0
    fi
    i=$((i + 1))
    sleep $GAP
done
echo "[$(date)] timeout, no block detected" >>$LOG
