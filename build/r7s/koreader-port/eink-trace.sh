#!/bin/sh
# 追踪 sunxi eink 驱动的函数调用树，用于定位 "一交互就卡死" 的阻塞点。
#
# 背景：本机内核 4.9.56 没有 CONFIG_KPROBE_EVENTS，但有 function_graph，
# 且 eink 相关函数全部在 available_filter_functions 里。
# 用 set_graph_function 以 bsp_disp_eink_update 为根，可以拿到一次刷新的
# **完整**调用树（不受 set_ftrace_filter 限制）。卡死时最后那棵树必然缺
# 配对的花括号，缺的那个函数就是它等的地方。
#
# 本机踩过的三个坑（改动前请读）：
#   1. 直接 `tail /sys/kernel/debug/tracing/trace` 会**永远不返回**
#      （seq_file 不是普通文件，busybox tail 读不到 EOF）。必须先 cp 成普通文件。
#   2. `grep ... | head` 在这台机器的 shell 上会挂住。用 sed -n '1,Np'。
#   3. 没有 options/max_graph_depth（新内核才有）。限深只能靠 set_ftrace_notrace。
#      一次刷新 ≈ 8 万行，几乎全是调度器内部函数，缓冲区一眨眼就绕回。
#      ⇒ 已把调度器噪声写进 notrace，同一棵树缩到千行量级。
#
# 用法：
#   sh eink-trace.sh start [bufKB]  # 开始追踪（默认 8192 KB/CPU）
#   sh eink-trace.sh mark 文字      # 在 trace 里插标记，分隔阶段
#   sh eink-trace.sh snap [名字]    # 【卡死后用这个】停止 + 落盘 + 打印只进不出的链
#   sh eink-trace.sh chain 文件     # 只跑分析：打印该 trace 末尾仍未返回的调用链
#   sh eink-trace.sh stop           # 停止追踪（不动缓冲）
#   sh eink-trace.sh tail [行数]    # 打印尾部（先 cp，故不会挂）
#   sh eink-trace.sh dump [行数]    # 打印头部
#   sh eink-trace.sh stats          # 每个函数出现次数
#   sh eink-trace.sh save /tmp/x    # 落盘并报行数
#   sh eink-trace.sh off            # 彻底关掉，恢复正常

T=/sys/kernel/debug/tracing
WORK=/tmp/eink.trace

# 重启后 debugfs 不会自动挂载（本机实测：开机 2 分钟内 $T 不存在，过一会儿
# 厂商的某个服务才把它挂上）。脚本必须自己兜底，否则 start/off 全部写空文件名，
# 而且 busybox ash 只在末尾报 "line 201: can't create ..."，看不出真正原因。
if [ ! -d "$T" ]; then
    mount -t debugfs none /sys/kernel/debug 2>/dev/null
fi
if [ ! -d "$T" ]; then
    echo "FATAL: $T not present; debugfs mount failed"
    exit 1
fi

ROOTS="disp_ioctl bsp_disp_eink_update eink_wait_for_complete eink_pixel_process_thread"

# 噪声函数：只出现在 msleep/schedule 的内部，每帧几十行，与阻塞原因无关。
# 注意**不要**把 msleep/schedule 本身排除，它们是"在睡"的直接证据。
NOISE="preempt_count_add preempt_count_sub __compute_runnable_contrib
cpufreq_scale_freq_capacity cpufreq_scale_max_freq_capacity smp_send_reschedule
gic_raise_softirq smp_cross_call resched_curr check_preempt_curr
account_entity_enqueue __enqueue_entity __dequeue_entity update_cfs_shares
hrtick_update ttwu_stat ttwu_do_wakeup ttwu_do_activate activate_task
_raw_spin_lock _raw_spin_unlock _raw_spin_lock_irq _raw_spin_unlock_irq
_raw_spin_lock_irqsave _raw_spin_unlock_irqrestore __mutex_lock_slowpath
__mutex_unlock_slowpath mutex_unlock wake_up_q page_address kmap_high_get
__kunmap_atomic kmap_atomic arch_counter_read arch_counter_read_cc
__getnstimeofday64 getnstimeofday64 do_gettimeofday"

# 分析：从 trace 里找出**只进了没出**的函数链。
#
# trace 可能以两种格式出现，取决于 options/display-graph：
#   树状（display-graph=1）：
#     " 2)   qpe-13946    |   9.459 us    |        }"
#     取最后一个 '|' 之后的部分，缩进 2 空格一级：depth = 缩进/2 - 1。
#     开行（"name() {"）压栈，闭行（"}"）截栈。
#   原始（display-graph=0）：
#     "luajit-28416 [003] ....  2746.824435: graph_ent: func=xxx"
#     graph_ent 压栈 / graph_ret 出栈，按 pid 分栈（任务可能迁移 CPU，不能按 CPU 分）。
# 两种格式都会在文件末尾留下没配对的 ent —— 那就是阻塞链。
# 原始格式**不依赖缩进**，配对是内核自己打的，遇到它优先用。
analyze() {
    if grep -q "graph_ent:" "$1" 2>/dev/null; then
        awk '
        {
            if (match($0, /graph_ent: func=/)) {
                pid = $1; sub(/.*-/, "", pid)
                f = substr($0, RSTART + 15)
                sub(/[ \t\r]+$/, "", f)
                stack[pid, depth[pid]] = f
                depth[pid]++
            } else if (match($0, /graph_ret: func=/)) {
                pid = $1; sub(/.*-/, "", pid)
                if (depth[pid] > 0) depth[pid]--
            }
        }
        END {
            any = 0
            for (p in depth) {
                if (depth[p] > 0) {
                    any = 1
                    printf "--- pid %s: %d frames never returned ---\n", p, depth[p]
                    for (i = depth[p] - 1; i >= 0; i--) printf "  [%d] %s\n", i, stack[p, i]
                }
            }
            if (!any) print "STACK EMPTY - every graph_ent has a graph_ret (no blocking call in window)"
        }' "$1"
        return
    fi
    awk '
    {
        n = split($0, parts, "|")
        if (n < 2) next
        body = parts[n]
        if (index(body, "() {") == 0 && index(body, "}") == 0) next
        match(body, /^ */)
        ind = RLENGTH
        if (ind < 2) next
        depth = ind / 2 - 1
        if (depth < 0) next
        if (index(body, "}") > 0) {
            if (depth == 0) sp = 0
            else sp = depth
            next
        }
        name = body
        sub(/^[ ]+/, "", name)
        sub(/\(\).*/, "", name)
        if (depth == 0) sp = 0
        stack[depth] = name
        sp = depth + 1
    }
    END {
        # ASCII only: the device-side busybox awk drops non-ASCII bytes in string
        # literals, so a Chinese message arrives as "(trace )".
        if (sp == 0) { print "STACK EMPTY - trace tail is balanced (no blocking call)"; exit }
        print "=== UNRETURNED CALL CHAIN (deep -> shallow, last line = block point) ==="
        for (i = sp - 1; i >= 0; i--) printf "  [%d] %s\n", i, stack[i]
        print "=== " sp " frames never returned ==="
    }' "$1"
}

case "$1" in
start)
    BUF=${2:-8192}
    echo 0 > $T/tracing_on
    echo nop > $T/current_tracer
    echo > $T/trace
    echo > $T/set_graph_function
    echo > $T/set_ftrace_filter
    echo > $T/set_ftrace_notrace
    echo $BUF > $T/buffer_size_kb
    echo 1 > $T/options/funcgraph-proc
    # display-graph=0 ⇒ 原始 graph_ent/graph_ret 行。比树状格式更好用：
    # 进出是内核自己配对的（不靠缩进猜层级），任务迁移 CPU 也不会错位。
    # 注意这个开关会被 `echo nop > current_tracer` 重置，所以必须显式写。
    echo 0 > $T/options/display-graph
    echo 0 > $T/options/funcgraph-irqs
    echo 0 > $T/options/sleep-time          # 保留真实耗时，不要剔除睡眠
    # 一次写入全部名单：逐条 `echo >> set_ftrace_notrace` 在本机上每条要 ~1 秒，
    # 45 条会把 start 拖到 45 秒，之前误判成"卡住"就是这个原因。
    ROOT_LIST=""
    for f in $ROOTS; do ROOT_LIST="$ROOT_LIST$f "; done
    echo $ROOT_LIST > $T/set_graph_function
    # 不能直接写：内核遇到第一个不存在的名字就整串中止（实测 38 个只落 13 个）。
    # 先拿 available_filter_functions 过滤一遍，只写内核真有的名字。
    ALT=$(echo $NOISE | tr ' ' '|')
    VALID=$(grep -E "^($ALT)\$" $T/available_filter_functions | sort -u)
    echo $VALID > $T/set_ftrace_notrace
    echo function_graph > $T/current_tracer
    echo 1 > $T/tracing_on
    echo "tracing ON, buf=${BUF}KB/cpu"
    echo "roots: $(cat $T/set_graph_function)"
    echo "notrace: $(wc -l < $T/set_ftrace_notrace) of $(echo $NOISE | wc -w) names applied"
    ;;
mark)
    echo "===== $2 =====" > $T/trace_marker
    echo "marker: $2"
    ;;
stop)
    echo 0 > $T/tracing_on
    echo "tracing OFF"
    ;;
follow)
    # 卡死之后再抓，用这个，不要用 start/snap。
    # function_graph 只在**函数入口**挂钩：进程已经卡在 disp_ioctl 内部时，
    # 它永远不会再"进入"一次 disp_ioctl，trace 会一直是空的（实测 2 秒 0 条，
    # 还容易误读成"没在执行任何东西"）。改用扁平 function 追踪 + set_ftrace_pid
    # 只跟一个任务，就能看清那段轮询循环实际调了谁；`<-父函数` 是内核自己写的。
    PID=${2:?usage: follow PID [seconds]}
    SECS=${3:-2}
    echo 0 > $T/tracing_on
    echo > $T/set_graph_function
    echo > $T/set_ftrace_filter
    echo > $T/set_ftrace_notrace
    echo > $T/set_ftrace_pid
    echo function > $T/current_tracer
    echo $PID > $T/set_ftrace_pid
    echo 1 > $T/tracing_on
    sleep $SECS
    echo 0 > $T/tracing_on
    cp $T/trace $WORK
    echo "pid $PID over ${SECS}s -> $(wc -l < $WORK) lines ($WORK)"
    sed -n "1,160p" $WORK
    ;;
snap)
    echo 0 > $T/tracing_on
    SAVE=${2:-/tmp/eink.trace}
    cp $T/trace $SAVE
    echo "tracing OFF, saved $SAVE ($(wc -l < $SAVE) lines)"
    analyze $SAVE
    ;;
chain)
    analyze "${2:-$WORK}"
    ;;
dump)
    cp $T/trace $WORK
    sed -n "1,${2:-80}p" $WORK
    ;;
tail)
    cp $T/trace $WORK
    tail -"${2:-80}" $WORK
    ;;
stats)
    cp $T/trace $WORK
    awk -F'|' '/\|/ {gsub(/^[ ]+/,"",$2); split($2,a,"("); print a[1]}' $WORK \
        | sort | uniq -c | sort -rn | sed -n '1,30p'
    ;;
save)
    cp $T/trace "${2:-$WORK}"
    wc -l < "${2:-$WORK}"
    ;;
off)
    echo 0 > $T/tracing_on
    echo nop > $T/current_tracer
    echo > $T/set_graph_function
    echo > $T/set_ftrace_notrace
    echo > $T/set_ftrace_pid
    echo > $T/trace
    echo "tracing disabled"
    ;;
*)
    echo "usage: $0 {start [bufKB]|mark TEXT|snap [file]|follow PID [secs]|chain [file]|stop|dump|tail|stats|save|off}"
    exit 1
    ;;
esac
