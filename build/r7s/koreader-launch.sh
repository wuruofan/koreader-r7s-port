#!/bin/sh
# R7s 上 customized 的 KOReader 引导脚本（替代原厂 /opt/script/koreader.sh）
#
# 与原厂脚本的差异（都是必须的，不是优化）：
#   1. 不挂载 /user/koreader.img —— 官方包本身就是目录，直接原地运行
#   2. 不设 LD_PRELOAD=tcmalloc —— 2019 年的 KOReader 才需要，新版用 LuaJIT 自带 allocator
#   3. 支持无参数启动 —— 原厂脚本 `if [ !-f "$*" ]; then doExit; fi` 会直接退出，
#      这里沿用官方 koreader.sh 的做法 `./reader.lua "$@"`，无参数即进文件管理器（书架）
#
# 官方 koreader.sh 里与平台无关、对我们有效的部分已保留（cpufreq governor、
# HOME 隔离、目录准备）。Kobo 专属逻辑（nickel.sh / kbmenu / USBMS）已剔除。

set -u

# ---------------------------------------------------------------- KOReader 日志落盘
#
# 2026-11-06 实测：开机路径（/opt/script/startqpe 直接调本脚本）里 KOReader 的
# fd1/fd2 都指向 /dev/console ⇒ logger.info、插件日志与**崩溃栈**全都读不到，
# /tmp/ko.out 根本不存在（只有手动 reload 路径才有 —— 那是**调用方**做的重定向）。
#
# 这里把 fd1/fd2 统一落到 /tmp/ko.out（tmpfs ⇒ 重启即丢，只留本次运行）。
#
# 为什么改本脚本、而不是改 /opt/script/startqpe（引导链）：
#   后者是**引导链文件**，解析期失败 = 一个字节都不执行 = 整机变砖，
#   唯一出路是人到设备跟前物理重启（AGENTS.md §0.1 铁律）。
#   本脚本在 /user 上，改坏了最坏是"这次没起成 KOReader"（wrapper 会落回原厂 UI），
#   仍然能用 telnet 救 ⇒ 风险面小一个量级，效果完全一样。
#
# 为什么先 touch 再 exec：
#   `exec` 是 POSIX **特殊内建**，重定向失败会**直接退出 shell** ⇒ 日志目标不可写时
#   会把"启动"这件事一起干掉（KOReader 起不来 → 开机落回原厂）。
#   所以先用普通命令探可写性；探不到就退回 /dev/null —— 宁可丢日志，不能丢启动。
#
# 覆盖方式：R7S_KO_LOG=/tmp/other ./koreader-launch.sh
R7S_KO_LOG="${R7S_KO_LOG:-/tmp/ko.out}"
if touch "$R7S_KO_LOG" 2>/dev/null; then
    # ⚠️ 公告必须写在 `exec` **之后**：写在之前它走的是 stderr，而调用方
    #    （/opt/script/startqpe 第 180 行）没有重定向 stderr ⇒ 那行会流到
    #    开机 console，日志里反而看不到「日志在哪」（2026-12-05 真机实测）。
    exec >>"$R7S_KO_LOG" 2>&1
    echo "KOReader: log -> $R7S_KO_LOG (stdout/stderr redirected)"
else
    echo "KOReader: $R7S_KO_LOG is not writable -- stdout/stderr fall back to /dev/null" >&2
    exec >>/dev/null 2>&1
fi

# NOTE: busybox dirname does not grok "--", hence the bare form.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
KOREADER_DIR="${KOREADER_DIR:-$SCRIPT_DIR}"
cd "$KOREADER_DIR" || exit 1

# KOReader 数据目录：默认放在 koreader 同级的 data 目录，不污染系统分区
DATA_DIR="${KO_DATA_DIR:-$KOREADER_DIR/data}"

# ---------------------------------------------------------------- 环境准备

# CPU 调频：有 interactive 就用，EPD 刷新期间更稳
cpufreq=""
if [ -d "/sys/devices/system/cpu/cpufreq/policy0" ]; then
    cpufreq="/sys/devices/system/cpu/cpufreq/policy0"
elif [ -d "/sys/devices/system/cpu/cpu0/cpufreq" ]; then
    cpufreq="/sys/devices/system/cpu/cpu0/cpufreq"
fi
if [ -n "$cpufreq" ] && [ -r "$cpufreq/scaling_governor" ]; then
    current="$(cat "$cpufreq/scaling_governor" 2>/dev/null)"
    if [ "$current" != "interactive" ] && [ -r "$cpufreq/scaling_available_governors" ]; then
        if grep -qw interactive "$cpufreq/scaling_available_governors" 2>/dev/null; then
            ORIG_CPUFREQ_GOV="$current"
            echo interactive >"$cpufreq/scaling_governor" 2>/dev/null
        fi
    fi
fi

restore_cpufreq() {
    if [ -n "${ORIG_CPUFREQ_GOV:-}" ] && [ -n "$cpufreq" ]; then
        echo "$ORIG_CPUFREQ_GOV" >"$cpufreq/scaling_governor" 2>/dev/null
    fi
}
trap 'restore_cpufreq; exit 0' INT TERM

# HOME 隔离：原厂脚本也这么做，避免污染 /root
export HOME=/user/
[ -d "$HOME" ] || export HOME="$KOREADER_DIR"

export LC_ALL="${LC_ALL:-C.UTF-8}"

# stardict 词典目录（若有）
[ -d "data/dict" ] && export STARDICT_DATA_DIR="data/dict"

# ---------------------------------------------------------------- 前置检查

if [ ! -x "$KOREADER_DIR/luajit" ]; then
    echo "KOReader: luajit is missing or not executable ($KOREADER_DIR/luajit)" >&2
    exit 1
fi
if [ ! -f "$KOREADER_DIR/reader.lua" ]; then
    echo "KOReader: reader.lua is missing" >&2
    exit 1
fi

# ------------------------------------------------- 独占输入 / 单实例（安全阀）

# 1) 独占输入（EVIOCGRAB）。
#    机制在 libkoreader-input.so 里：它 open 每个 evdev 节点时就 grab，除非环境变量
#    KO_DONT_GRAB_INPUT 非空。也就是说「grab 从来没缺过实现」，缺的只是一个开关。
#
#    为什么**默认关**：产品路径（--no-qpe）下没有第二个读者，grab 换不来任何东西；
#    而代价是 D 状态卡死时独占永不释放（进程杀不掉，fd 也就关不掉），之后每次启动
#    都表现成「触摸 + 按键全死」且不报错。
#
#    什么时候开：**qpe 还活着的时候**（从原厂界面进 KOReader 的入口、或手动 harness
#    里 qpe 只是被 SIGSTOP 冻住）。这时 qpe 仍持有 event3 的 fd，解冻瞬间会把冻结
#    期间的触摸全部重放；grab 是唯一能彻底阻断它的手段（AGENTS.md §0.3 两条实测）。
#    开法（三选一，优先级从高到低）：
#      KO_DONT_GRAB_INPUT=1 显式关（保留上游语义，给 evdump/标定用）
#      R7S_GRAB_INPUT=1     显式开
#      /user/r7s_grab_input 存在则开（手动跑时用，不用记环境变量）
#    注意 C 层是**按 open 到的每个节点**grab，不是只挑 event3 ⇒ 开了之后 event0(电源键)
#    与 event2(侧键) 也只有 KOReader 收得到。qpe 冻着时这正是想要的。
#
#    ⚠️ 2026-10-21 补（别再问「grab 抓的是不是只有屏幕」）：
#    上游语义是 `if (getenv("KO_DONT_GRAB_INPUT") == NULL) ioctl(fd, EVIOCGRAB, 1);`
#    ⇒ **变量只要存在（哪怕空串）就完全不抓**；我们默认导出了它 ⇒ **默认一个节点都不抓**。
#    所以「grab 没开时屏幕点击还有效」不是矛盾，是本来就没人抓。
#    我们 open 了三个节点（device-r7s.lua:304-306）：event3 触摸 / event0 电源键 /
#    event2 侧键 ⇒ **三个要么全抓、要么全不抓**，上游没有"只抓触摸"的开关。
#    证据：上游 koreader-base/input/input.c 的 openInputDevice/openInputFD；
#    本机 .so 反汇编见 docs/06-koreader-port/2026-10-21-grab-is-per-node-and-why-touch-still-works.md
if [ -n "${KO_DONT_GRAB_INPUT:-}" ]; then
    grab=off; grab_why="KO_DONT_GRAB_INPUT=${KO_DONT_GRAB_INPUT}"
elif [ "${R7S_GRAB_INPUT:-0}" = "1" ]; then
    grab=on;  grab_why="R7S_GRAB_INPUT=1"
    unset KO_DONT_GRAB_INPUT
elif [ -e "${R7S_GRAB_MARKER:-/user/r7s_grab_input}" ]; then
    grab=on;  grab_why="${R7S_GRAB_MARKER:-/user/r7s_grab_input}"
    unset KO_DONT_GRAB_INPUT
else
    grab=off; grab_why="default"
    export KO_DONT_GRAB_INPUT=true
fi
# 留一行证据：grab 成功与否没有日志（C 层静默），只能从这里和外部 EBUSY 探针看
printf '%s input grab=%s (%s) pid=%s\n' \
    "$(date +%H:%M:%S)" "$grab" "$grab_why" "$$" >>/user/r7s_ko_input.log 2>/dev/null
echo "KOReader: input grab=${grab} (${grab_why})" >&2

# 2) 同一时刻只允许一个实例。两个实例会同时往 disp 图层提交图像，实测会把
#    内核的 e-ink worker 卡进死循环（dmesg 每 104 ms 刷一行 "Has image to be
#    processed"，两个进程双双掉进 D 状态），只能重启恢复。
#    KO_ALLOW_MULTI=1 可强行绕过（调试用）。
if [ "${KO_ALLOW_MULTI:-0}" != "1" ]; then
    running=""
    for p in /proc/[0-9]*; do
        # ⚠️ 重定向**按序生效**：`2>/dev/null` 写在前面，进程在读之前退出时
        #    shell 那句 "can't open /proc/<pid>/cmdline" 才会被吞掉；写成
        #    `<file 2>/dev/null` 时，那句报错在 2>/dev/null 生效前就打到
        #    stderr 了（2026-12-05 真机实测：ko.out 每次开机留一行噪音）。
        [ -r "$p/cmdline" ] || continue
        cmd="$(tr '\0' ' ' 2>/dev/null <"$p/cmdline")"
        case "$cmd" in
            *reader.lua*) running="$running ${p#/proc/}" ;;
        esac
    done
    if [ -n "$running" ]; then
        echo "KOReader is already running (pid:${running}) -- refusing to start a second instance." >&2
        echo "  stop the old one first: killall -9 luajit" >&2
        echo "  if kill -9 does not work (process stuck in D state), reboot the device." >&2
        exit 1
    fi
fi

# 3) 独占触摸节点：**原厂 UI 还活着、且没被冻住时，不许起 KOReader**。
#
#    为什么（2026-10-23 实测）：
#    KOReader 默认**不抓**输入（KO_DONT_GRAB_INPUT，见上面 grab 段）⇒
#    /dev/input/event3 会同时喂给 qpe 和 reader.lua ⇒ 同一个点击两边都响应。
#    实测症状：用户在原厂界面点右上角，**原厂的菜单和 KOReader 的菜单一起弹出来**。
#    更糟的是两个进程会同时往 disp 图层提交图像（koreader-launch.sh 自己的注释
#    说过两个实例同提交会把 e-ink worker 卡进死循环）。
#
#    为什么"冻住 qpe"就可以放行：SIGSTOP 的 qpe 不会重放冻结期间的触摸事件
#    （AGENTS.md §0.3），而活着的 qpe 会。冻住 = 原厂不再抢触摸。
#
#    唯一豁免：--r7s-chooser。选择器就是要盖在原厂界面上弹框的，
#    那一刻两边同时存在是**设计如此**（AGENTS.md §3.4 B 路径）。
#
#    失败方式选"拒绝"而不是"自动冻结"：解冻 qpe 家族会让 wifidevicecontr
#    跑一次 disablewifi，可能拆掉 wlan0 ⇒ 断掉唯一命令通道
#    （r7s_ko_switch.sh 的 restore 分支写明「会让 WiFi 掉！」）。
#    ⇒ 拒绝 ⇒ 退出码非 0 ⇒ wrapper 不区分退出码、直接把屏交回原厂
#    ⇒ 设备不会落在"两个界面抢一个屏"的状态。
if [ "${1:-}" != "--r7s-chooser" ] && [ "${R7S_ALLOW_WITH_QPE:-0}" != "1" ]; then
    for _p in /proc/[0-9]*; do
        [ -f "$_p/comm" ] || continue   # glob 没匹配到时 shell 会留下模式本身
        [ "$(cat "$_p/comm" 2>/dev/null)" = "qpe" ] || continue
        _st=$(awk '{print $3}' "$_p/stat" 2>/dev/null)
        [ -n "$_st" ] || continue   # 读不到就当没这个进程，别误拒
        case "$_st" in
            T|Z) ;;   # T=已冻住(可接受)  Z=僵尸(忽略)
            *)
                echo "KOReader: the factory UI is still alive (qpe pid ${_p#/proc/}, state=${_st}, not frozen)." >&2
                echo "  the touch node /dev/input/event3 would be read by both" >&2
                echo "  => one tap would be handled by both the factory and KOReader (measured 2026-10-23)." >&2
                echo "  freeze the factory first: sh /user/r7s_ko_switch.sh stop-qpe" >&2
                echo "  stop KOReader instead:  sh /user/r7s_ko_switch.sh restore" >&2
                echo "  to really run both:     R7S_ALLOW_WITH_QPE=1" >&2
                exit 79
                ;;
        esac
    done
fi

# 被熔断过的设备不要自动进 KOReader。
# ko-watch 连续重启 3 次后会 touch /user/r7s_ko_wedged；那个标记必须有人读，
# 否则"熔断"只是不再重启，下次开机照样进一个起不来的 KOReader，用户连原厂
# 界面都回不去 —— 等于把设备锁死在黑屏上。这里读它，落在原厂 UI。
#
# 顺序要求：这个检查必须排在武装 watcher **之前**。反过来的话，被拒绝的这次
# 启动也已经拉起了一个 watcher（2026-10-20 实机就是这么先打印 "ko-watch armed"
# 再打印拒绝的），虽然它随后会因为 process gone 自行退出，但那是靠运气收尾，
# 不是靠设计 —— 拒绝路径就不该有副作用。
if [ -f /user/r7s_ko_wedged ] && [ "${KO_IGNORE_WEDGED:-0}" != "1" ]; then
    echo "KOReader: /user/r7s_ko_wedged is present (3 consecutive hangs last time)." >&2
    echo "  refusing to start. Once it is fixed: rm /user/r7s_ko_wedged" >&2
    echo "  force it anyway: KO_IGNORE_WEDGED=1" >&2
    exit 78
fi

# ------------------------------------------------ 卡死看护（ko-watch）
#
# 这一段存在的理由：KOReader 有一种卡死是**不能被杀**的。进程陷在
# DISP_EINK_UPDATE2 的 ioctl 里（/proc/<pid>/syscall 恒为 "0 <fd> 0x406"，
# wchan 在 disp_ioctl 内部），处于不可中断睡眠，SIGKILL 只会排队不生效。
# 2026-10-17 实测：telnet 还在、qpe 还在，但触摸和按键全死，只有重启能恢复。
# 所以"看到卡死就自动恢复"在本设备上等价于"自动重启"，没有别的选项。
#
# 为什么盯 $$ 而不是另找 pid：下面这行 exec 换的是进程映像，pid 不变。
# 也就是说 $$ 在 exec 前后就是 reader.lua 的 pid，watcher 不需要去猜。
#
# 为什么必须 setsid：watcher 要活得比 telnet 会话久。会话一断 SIGHUP 会把
# 普通后台进程带走，于是"有看护"和"没看护"在现象上完全一样（都是设备卡死
# 没人管），而这种失效是最坏的一种 —— 它只在需要看护的那一刻才暴露。
if [ "${KO_NO_WATCH:-0}" != "1" ] && [ -f /user/ko-watch.sh ]; then
    setsid sh /user/ko-watch.sh "$$" \
        "${KO_WATCH_ROUNDS:-86400}" "${KO_WATCH_GAP:-3}" \
        "${KO_WATCH_ACTION:-reboot}" "${KO_WATCH_HITS:-3}" \
        >/dev/null 2>&1 </dev/null &
    echo "KOReader: ko-watch armed (action=${KO_WATCH_ACTION:-reboot} hits=${KO_WATCH_HITS:-3})" >&2

    # 启动宽限期：活过 KO_WATCH_GRACE 秒就说明这次不是"一启动就死"，把熔断
    # 计数清零，让下一次偶发卡死仍然值得救一次。
    # 与重启路径不冲突：真卡死会在宽限期内 reboot，这个 sleep 随断电一起消失。
    if [ -f /user/r7s_ko_reboot_count ]; then
        setsid sh -c "sleep ${KO_WATCH_GRACE:-180}; echo 0 >/user/r7s_ko_reboot_count" \
            >/dev/null 2>&1 </dev/null &
    fi
fi

# ---------------------------------------------------------------- 启动

# 无参数 → 直接进书架；有参数 → 官方行为，打开指定文件
exec "$KOREADER_DIR/luajit" "$KOREADER_DIR/reader.lua" "$@"
