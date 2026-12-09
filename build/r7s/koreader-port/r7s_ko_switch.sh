#!/bin/sh
# 在 厂商 UI(Qtopia) 与 KOReader 之间切换显示所有权。
#
# 为什么不用 kill：
#   停掉 Qtopia 进程族会连带杀死 wpa_supplicant，芯片随即被 Qtopia 的
#   disable 路径断电（dmesg: wl_android_wifi_off -> dhd_bus_devreset:
#   WLAN OFF DONE -> wifi_platform_set_power = 0），wlan0 消失，
#   telnet 通道和 UI 一起断。2026-10-17 已实测踩过两次，每次都要人工重连
#   （而 qpe 已死时连重连界面都没有），只能重启设备。
#   （未确证：supplicant 的直接父进程是 qpe 还是 wifidevicecontroller；
#     两次现象一致，但没有逐次核对 ppid。结论只依赖"别杀"这一点。）
#
#   SIGSTOP 只冻结进程，不触发任何清理/disable 逻辑：supplicant 继续活着，
#   wlan0 与 IP 都保留，调试通道不断。
#
# 用法：
#   r7s_ko_switch.sh stop-qpe     # 冻结 Qtopia（保留 WiFi）
#   r7s_ko_switch.sh ko [env...]  # 启动 KOReader（前提：Qtopia 已冻结）
#   r7s_ko_switch.sh reload [env...]  # 只重启 KOReader，不碰 Qtopia
#   r7s_ko_switch.sh restore      # 停 KOReader，解冻 Qtopia（会让 WiFi 掉！）
#   r7s_ko_switch.sh status

QPE_WAIT=0

find_pids() {
    # $1 = comm 名
    for p in /proc/[0-9]*; do
        [ "$(cat "$p/comm" 2>/dev/null)" = "$1" ] && echo "${p#/proc/}"
    done
}

qpe_pids() {
    # ⚠️ comm 名要写**内核截断后的**样子（上限 15 字符）——
    #    `wifidevicecontroller` 是 19 字符，内核里实际是 `wifidevicecontr`（正好 15）。
    #    写全名 ⇒ 这一项**从来没匹配成功过** ⇒ stop-qpe 至今只冻了
    #    qpe/bookreader/quicklauncher，**没冻 wifidevicecontr**
    #    ⇒ 它一直在跑、一直在动网络（会调 disablewifi 拆链）。
    #    实测 comm 值见 docs/07-hardware/2026-10-22-guard-network-identity-and-lease-verdict.md
    #    §5.5.2（`6487 wifidevicecontr`）。
    for c in qpe bookreader quicklauncher wifidevicecontr; do
        find_pids "$c"
    done
}

ko_pids() {
    for p in /proc/[0-9]*; do
        # ⚠️ 必须先判可读再读：重定向失败发生在命令执行**之前** ⇒ shell 直接把
        # "can't open /proc/<pid>/cmdline" 打到 stderr（2026-10-26 真机实测：
        # status 输出里刷了两行这种噪音）。
        #
        # 而且 `2>/dev/null` 必须写在**输入重定向之前**：重定向按序生效，
        # `<file 2>/dev/null` 里那句报错在 2>/dev/null 生效前就打到 stderr 了
        # （2026-12-05 真机实测：换成 `2>/dev/null <file` 后噪音消失）。
        [ -r "$p/cmdline" ] || continue
        case "$(tr '\0' ' ' 2>/dev/null <"$p/cmdline")" in
            *reader.lua*) echo "${p#/proc/}" ;;
        esac
    done
}

# KOReader 是不是**开机 wrapper 的子进程**？
#
# 2026-11-06 真机实测（这是本文件里最贵的一个坑）：
#   开机路径（/opt/script/startqpe → koreader-launch.sh → exec luajit）里，
#   KOReader 的**父进程就是 wrapper** ⇒ kill 它 ⇒ wrapper 记
#   "KOReader returned rc=137, handing over to factory" ⇒ wrapper 继续往下走 ⇒
#   exec /opt/script/startqpe_guowen_v6 ⇒ **原厂 Qtopia 整个起来**
#   （qpe / qpeservice / wifidevicecontr，pid 384/385/498，starttime=开机后 1616.3s）
#   ⇒ 之后 koreader-launch.sh 的 qpe 闸会以「原厂 UI 还活着」挡住 KOReader
#   ⇒ **KOReader 起不来** ⇒ 必须重启设备才能回到产品状态。
#   （guard 同时从 solo 切成 coexist：`mode: solo -> coexist (qtopia_run=2 qpe=1)`。）
#
# 判据用 ppid，不用「脚本名/路径」猜：
#   · wrapper 拉起的 ⇒ ppid = wrapper 的 pid ≠ 1
#   · setsid 拉起的（手动 / B 路径）⇒ 脱离会话后被 init 收养 ⇒ ppid 恒为 1
#   · wrapper 已经交棒给原厂、自己也退了 ⇒ ppid 也变回 1 ⇒ 此时 reload 是安全的
ko_boot_child_ppid() {
    _p="$(ko_pids)"
    [ -n "$_p" ] || return 1
    _pp="$(awk '{print $4}' "/proc/${_p%% *}/stat" 2>/dev/null)"
    [ -n "$_pp" ] || return 1
    echo "$_pp"
}

# 只含「画界面的」原厂进程，**不含 wifidevicecontr**。
#
# 为什么单独分出来（2026-10-24）：
#   `restore` 的 SIGCONT 范围里带着 wifidevicecontr ⇒ 它解冻后会跑一次
#   disablewifi ⇒ wlan0 消失 ⇒ telnet 断（2026-10-18 实测，要到设备跟前断电重启）。
#   而「从原厂进 KOReader」这条链**不需要**动网卡管理器：
#   冻 UI 就够（touch 的唯一读者变成 KOReader），WiFi 相关的进程照常跑。
#   ⇒ stop-ui / restore-ui 只碰画界面的那几个。
ui_pids() {
    # ⚠️ `obooktrackdrawer` 是 16 字符 ⇒ 内核 comm 截断成 `obooktrackdrawe`。
    #    写全名这一项永远匹配不上（2026-10-25 实测发现）。
    for c in qpe bookreader quicklauncher obooktrackdrawe qpeentry qpeservice; do
        find_pids "$c"
    done
}

# 只含**真正在画东西的进程**。
#
# ⚠️ 2026-10-25 订正（真机实测，推翻了上一版结论）：
#   上一版说「不能冻 qpe，冻了会断网」—— **归因错了**。
#   真正的元凶是旧 `stop-ui` 把 **qpeservice / qpeentry 一起冻了**：
#   Qtopia 的网络服务住在 service 层，service 没人应答 ⇒ 网络栈半死。
#   只冻 qpe（qpeservice / qpeentry / wifidevicecontr 照常活着）实测：
#     · Mac → 设备 ping **30/30 全通**，RTT 37~90 ms（与不冻时同量级）
#     · telnet 2323 始终 OPEN
#     · 整个冻结窗口内 wifidevicecontr **一次 disablewifi 都没触发**
#       （此前担心的「QPE 无应答 ⇒ disablewifi 拆链」从来没有发生过）
#
#   而 **qpe 必须冻**：qpe 是 Qtopia 的合成器，它有一块 54.5 MB 的 dmabuf
#   （`/proc/<qpe>/maps`），每 ~60 s 把整个原厂界面重刷一帧提交给 disp。
#   ⇒ 实测：qpe 冻住后，dmesg 里那条每 60 s 一次的 e-ink 刷屏节律
#     **完全停止**（171 s 窗口内新增刷屏对 = 0）⇒
#     **那正是覆盖 KOReader 画面的凶手**
#     （KOReader 自己只在启动时提交 2 帧全屏，之后不重绘）。
#
#   ⚠️ comm 名按**内核截断后的 15 字符**写：
#     `obooktrackdrawer` 是 16 字符，内核里实际是 `obooktrackdrawe`；
#     写全名 ⇒ 这一项**从来没匹配成功过** ⇒ 它一直活着、一直握着 /dev/disp。
painter_pids() {
    for c in qpe bookreader quicklauncher obooktrackdrawe; do
        find_pids "$c"
    done
}

case "$1" in
stop-qpe)
    pids=$(qpe_pids)
    if [ -z "$pids" ]; then
        echo "qpe 未运行"
        exit 0
    fi
    echo "SIGSTOP: $pids"
    kill -STOP $pids 2>/dev/null
    sleep 1
    for p in $pids; do
        printf "%s %s state=%s\n" "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
            "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
    done
    echo "注意：state=T 表示已冻结"
    ;;
ko)
    shift
    if [ -n "$(ko_pids)" ]; then
        echo "KOReader 已在运行: $(ko_pids)" >&2
        exit 1
    fi
    cd /user/koreader || exit 1
    # 额外 env 通过参数传，例如：ko R7S_INPUT_TRACE=1
    # setsid：KOReader 必须脱离 telnet 会话，否则会话一断 SIGHUP 就把
    # reader.lua 带走（2026-10-17 实测过一次：日志停在启动完成，进程消失）。
    setsid env "$@" ./koreader-launch.sh >/tmp/ko.out 2>&1 </dev/null &
    sleep 12
    echo "ko pid: $(ko_pids)"
    tail -n 6 /tmp/ko.out 2>/dev/null
    ;;
restore)
    pids=$(ko_pids)
    [ -n "$pids" ] && { echo "kill KOReader: $pids"; kill -9 $pids 2>/dev/null; }
    sleep 2
    pids=$(qpe_pids)
    # ⚠️ 解冻范围随上面的 comm 修复**变大了**：现在会一并 SIGCONT
    #    wifidevicecontr（以前压根没冻住、也就没被 CONT 过）。
    #    ⇒ 解冻后它可能立刻跑一次 disablewifi 拆链 ⇒ wlan0 消失 ⇒ telnet 断。
    #    ⇒ **restore 必须在设备旁做**；这是它一直标注「会让 WiFi 掉！」的原因之一。
    [ -n "$pids" ] && { echo "SIGCONT: $pids"; kill -CONT $pids 2>/dev/null; }
    sleep 1
    echo "qpe 状态: $(ps | grep -E ' qpe$' | head -1)"
    ;;
reload)
    # Restart KOReader only. Never touch Qtopia here: SIGCONT lets its
    # wifidevicecontroller run again, and on 2026-10-18 that dropped wlan0 and
    # took the telnet channel with it (had to power-cycle the device). While
    # Qtopia is stopped it cannot draw over us anyway, so leave it stopped.
    shift
    # ⚠️ 开机路径下**拒绝**（2026-11-06 实测，见 ko_boot_child_ppid 的注释）：
    #    开机 wrapper 拉起的 KOReader 是 wrapper 的子进程 ⇒ 杀它 = 主动交棒给原厂
    #    ⇒ Qtopia 整个起来 ⇒ 之后 KOReader 被 qpe 闸挡住起不来 ⇒ 只能重启设备。
    #    开机路径装新版本的正道是：**写文件 → 重启设备**（wrapper 会用新文件起 KOReader）。
    _pp="$(ko_boot_child_ppid)"
    if [ -n "$_pp" ] && [ "$_pp" != "1" ]; then
        echo "❌ 拒绝 reload：KOReader 是**开机 wrapper 的子进程**（ppid=$_pp）。" >&2
        echo "   重启它 ⇒ wrapper 落回原厂（Qtopia 起来）⇒ KOReader 之后起不来。" >&2
        echo "   开机路径装新版本：**写文件 → 重启设备**。" >&2
        exit 3
    fi
    pids=$(ko_pids)
    [ -n "$pids" ] && { echo "kill KOReader: $pids"; kill -9 $pids 2>/dev/null; }
    sleep 2
    cd /user/koreader || exit 1
    setsid env "$@" ./koreader-launch.sh >/tmp/ko.out 2>&1 </dev/null &
    sleep 12
    # qpe 闸挡住了？⇒ 带 R7S_ALLOW_WITH_QPE=1 重试一次。
    #   起因：qpe 活着（Qtopia 服务栈在跑）时，koreader-launch.sh 的「原厂 UI 还活着」
    #   闸会拒绝启动 ⇒ 光 kill 不重启 = KOReader 就此死掉（2026-11-06 实测踩过）。
    #   标志用 ASCII 的 "qpe pid"（那条拒绝消息里唯一稳定的英文片段），不依赖中文 grep。
    #   为什么允许：这里只**放行启动**，不冻结/不杀 qpe ⇒ 不碰网卡 ⇒ 不拆链
    #   （对比 stop-qpe：冻 qpe ⇒ QPE IPC 无人应答 ⇒ wifidevicecontr 跑 disablewifi ⇒ 断链）。
    if [ -z "$(ko_pids)" ] && grep -q 'qpe pid' /tmp/ko.out 2>/dev/null; then
        echo "qpe 闸挡住了（qpe 活着）⇒ 带 R7S_ALLOW_WITH_QPE=1 重试一次" >&2
        setsid env R7S_ALLOW_WITH_QPE=1 "$@" ./koreader-launch.sh >>/tmp/ko.out 2>&1 </dev/null &
        sleep 12
    fi
    echo "ko pid: $(ko_pids)"
    tail -n 6 /tmp/ko.out 2>/dev/null
    ;;
stop-ui)
    # 冻结**画界面的**原厂进程（不含 wifidevicecontr ⇒ 不碰网卡）。
    # 用途：原厂界面 → KOReader 的入口。冻住之后 event3(触摸) 的唯一读者
    # 就是 KOReader ⇒ 不会出现「同一个点击两边都响应」。
    # ⚠️ **但这条路会拆链**（2026-10-25 真机）：冻 qpe ⇒ QPE IPC 无人应答
    #    ⇒ wifidevicecontroller 跑 disablewifi ⇒ wlan0 消失；guard 又因
    #    PS_QRUN=1 保持 coexist 不重建 ⇒ 链接永久断掉。
    #    ⇒ **入口脚本请改用 `stop-painters`**（只冻会画画的 app）。
    pids=$(ui_pids)
    [ -z "$pids" ] && { echo "qpe 未运行"; exit 0; }
    echo "SIGSTOP(ui): $pids"
    kill -STOP $pids 2>/dev/null
    sleep 1
    for p in $pids; do
        printf "%s %s state=%s\n" "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
            "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
    done
    echo "注意：state=T 表示已冻结；wifidevicecontr **没有**被冻"
    ;;
stop-painters)
    # 冻结**所有在画东西的进程**：qpe（Qtopia 合成器，每 ~60 s 把整个原厂
    #   界面重刷一帧提交给 disp ⇒ 会盖掉 KOReader 的画面）
    #   + bookreader / quicklauncher / obooktrackdrawe。
    #
    #   **qpeservice / qpeentry / wifidevicecontr 继续活着** ——
    #   Qtopia 的网络服务住在 service 层，冻掉它才会让网络栈半死
    #   （2026-10-25 旧 `stop-ui` 的真正病灶，不是 qpe）。
    #   ⇒ 触摸独占交给 KOReader 的 EVIOCGRAB（不靠冻结）；
    #   ⇒ guard 的 PS_QRUN 仍为 1 ⇒ 保持 coexist ⇒ 链路不会被 guard 动。
    pids=$(painter_pids)
    [ -z "$pids" ] && { echo "没有在画的 app"; exit 0; }
    echo "SIGSTOP(painters): $pids"
    kill -STOP $pids 2>/dev/null
    sleep 1
    for p in $pids; do
        printf "%s %s state=%s\n" "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
            "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
    done
    echo "注意：qpeservice / qpeentry / wifidevicecontr **没有**被冻"
    ;;
restore-painters)
    pids=$(painter_pids)
    [ -n "$pids" ] && { echo "SIGCONT(painters): $pids"; kill -CONT $pids 2>/dev/null; }
    sleep 1
    for p in $pids; do
        printf "%s %s state=%s\n" "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
            "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
    done
    ;;
restore-painters-if-idle)
    # 只在「屏上已经没有 KOReader」时才把原厂界面还回去。
    #
    # 为什么要有这个变体（2026-10-26 真机实测）：
    #   `restore-painters` 会被入口脚本的 EXIT trap 调用。入口脚本**可能同时有两个
    #   实例**（旧的还没退干净，新的已经起来了）⇒ 旧实例退出时的 trap 会在**新实例
    #   冻结之后**把原厂进程解冻 ⇒ 原厂 qpe 每 60 s 抢刷一帧盖掉 KOReader，
    #   而 KOReader 又抓着 event0/event3 ⇒ 屏幕变成「原厂界面 + 点一下闪出 KOReader
    #   局部界面」的混合态。
    #   真机证据（/tmp/ko_entry.out，2026-10-26 00:16）：
    #     SIGSTOP(painters): 11010 11550 11565 11566 11583 → 5 个全是 state=T（冻住了）
    #     SIGCONT(painters): … 5 个全 S    ← 紧接着两次 restore-painters
    #   ⇒ 冻结是**生效过**的，是被自动还屏路径推翻了。
    #
    #   不变量：**屏上只要还有 KOReader，原厂就不许抢画。**
    #   ⇒ 于是让「退出即还屏」这条**自动**路径在 KOReader 还在时**什么都不做**；
    #     真正想手动交还屏幕（AGENTS §5 的「临时把屏交还 Qtopia」）仍然用
    #     `restore-painters`（那个是显式动作，不受此约束）。
    kopids=$(ko_pids)
    if [ -n "$kopids" ]; then
        echo "KOReader 仍在运行 (pids=$kopids) ⇒ 不解冻原厂（屏归 KOReader）"
        exit 0
    fi
    pids=$(painter_pids)
    [ -n "$pids" ] && { echo "SIGCONT(painters): $pids"; kill -CONT $pids 2>/dev/null; }
    sleep 1
    for p in $pids; do
        printf "%s %s state=%s\n" "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
            "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
    done
    ;;
restore-ui)
    # 解冻画界面的原厂进程（**不含 wifidevicecontr** ⇒ 不会触发 disablewifi 拆链）。
    # 这是「KOReader → 原厂」的回程；与 `restore` 的区别就在这一条。
    pids=$(ui_pids)
    [ -n "$pids" ] && { echo "SIGCONT(ui): $pids"; kill -CONT $pids 2>/dev/null; }
    sleep 1
    for p in $pids; do
        printf "%s %s state=%s\n" "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
            "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
    done
    echo "提示：qpe 的 QProcess 会看到我们的入口进程退出 ⇒ 它自己把显示交还"
    echo "      bookreader 并重绘；这里再 CONT 一次只是确保解冻。"
    ;;
status)
    echo "=== qpe 家族 ==="
    for p in $(qpe_pids); do
        printf "%s %s state=%s\n" "$p" "$(cat /proc/$p/comm 2>/dev/null)" \
            "$(awk '{print $3}' /proc/$p/stat 2>/dev/null)"
    done
    echo "=== KOReader ==="
    echo "pids: $(ko_pids)"
    echo "=== WiFi ==="
    echo "carrier=$(cat /sys/class/net/wlan0/carrier 2>/dev/null) ip=$(ifconfig wlan0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p') supp=$(for p in /proc/[0-9]*; do case "$(tr '\0' ' ' 2>/dev/null <$p/cmdline)" in *wpa_supplicant*) echo x;; esac; done | wc -l)"
    ;;
*)
    echo "usage: $0 {stop-qpe|stop-ui|stop-painters|ko [ENV=VAL...]|reload [ENV=VAL...]|restore|restore-ui|restore-painters|status}"
    exit 1
    ;;
esac
