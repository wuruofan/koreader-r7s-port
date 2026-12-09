#!/bin/sh
# R7s 唤醒取证助手 v6（2026-11-19）
#
# 为什么必须有它（这是「设备睡 5~7 h 就自己醒」的取证工具）
# --------------------------------------------------------------
#   现象：深睡被**非闹钟**的原因唤醒（11-19 14:12，睡了 6.54 h，
#         而 24 h 闹钟是准的 ⇒ 唤醒源另有其人）。
#   障碍：**dmesg 环形缓冲只有 442 行**，而这块 eMMC 正在刷 RTO 错误
#         （实测**每秒一条**）⇒ 缓冲只撑 **~7 分钟** ⇒ 事后去看已经滚掉了
#         （11-19 那次的 wakesource 就是这样丢的）。
#   ⇒ 唯一可行的办法：**在唤醒后几秒内**把证据抓下来。
#
# 三个触发器
# ----------
#   ① **uptime 跳变 > GAP（默认 60 s）** ⇒ 设备睡过 ⇒ 抓「醒来」证据。
#      判据用 /proc/uptime（BOOTTIME，含挂起）⇒ 睡多久都跳得出来；
#      墙钟被拨过（SPEC §10）⇒ 不能用。
#      ⚠⚠ 2026-11-24 修：**阈值从 300 s 降到 60 s**。
#         为什么：11-24 20:38:55 那次**只睡了 189.6 s** 就自己醒了
#         （**人不在场** ⇒ 「设备自己醒」的第一次实证），而 300 s 阈值
#         **把它整个漏掉** ⇒ 连 wake 快照都没有 ⇒ 只剩 dmesg 滚动日志里
#         那两行（`standby wakesource is:0x800000` + `Suspended for 189.596`）。
#         ⇒ 任何一次「睡 → 醒」都必须留下**完整快照**（含 wakesource + 差分）。
#         （60 s 远大于轮询间隔 5 s ⇒ 不会误触发；/proc/uptime 单调 ⇒ 无抖动。）
#   ② **/tmp/r7s_deepsleep_hold 出现** ⇒ 端口准备深睡 ⇒ 抓「入睡前」证据。
#      这是**唯一**能抓到「厂商还没写 RTC 闹钟」的时刻 ⇒ 那时看到的是
#      「我们请求的时长」+「厂商的钳制来源（alarm.conf）」的**真相**。
#      醒来时再抓一次 RTC 闹钟 ⇒ 两者相减 = 厂商**实际采用**的时长
#      ⇒ 能直接判定「是不是被 alarm.conf 里的 check_low_power 压成 4 h」。
#   ③ 兜底：每 60 s 追加一条 dmesg 尾部摘要 ⇒ 即使唤醒源被滚掉，
#      也能从摘要看出「缓冲滚到了哪里」、以及醒来前后各有什么。
#
# ⛔ 绝不碰的东西（否则就不是在「观测」，而是在「改变被观测的行为」）
#   · `/user/r7s_suspend_confirm` —— 端口每次武装时**现读**它
#     （上限 3600 s）⇒ 碰它会把入睡推迟最多 1 h（就白等一轮了）。
#   · `/user/r7s_suspend`、`/user/r7s_idle_seconds` —— 主开关与空闲阈值。
#   · `/tmp/keypadlocked` —— 厂商链靠它决定要不要跑 `alarm_check_low_power`
#     （跑了就写 `check_low_power=now+4h` ⇒ 会把深睡钳成 4 h）。
#   · `/home/Settings/*` —— 厂商的时长/闹钟配置（只读，绝不写）。
#   · 任何会 down/删 `wlan0` 的动作（AGENTS §0.1 铁律）。
#   ⇒ 本脚本**只读**这些文件，**只往 /tmp 写**（tmpfs ⇒ 快、不磨损 eMMC）。
#
# 用法：setsid sh /user/r7s_wake_forensics.sh >/dev/null 2>&1 &
#       （由 guard 拉起 ⇒ 重启后仍在；也可手工起）
#
# 产物：/tmp/r7s_forensics/
#   · wake_<uptime>/    醒来快照（dmesg 全文+尾部、rtc、ps、厂商配置、元信息）
#   · sleep_<uptime>/   入睡前快照（同上）
#   · dmesg_tail.log    每分钟的 dmesg 尾部摘要
#   · events.log        事件流水（睡/醒时刻）

DIR=/tmp/r7s_forensics
PIDLOCK=/var/run/r7s_forensics.pid
POLL=${R7S_FORENSICS_POLL:-5}
GAP=${R7S_FORENSICS_GAP:-60}
TAIL_EVERY=${R7S_FORENSICS_TAIL_EVERY:-60}
DURABLE=/user/r7s_forensics.log

# ---------------------------------------------------------------------------
# 单实例锁：guard 被重拉时会重复拉本脚本（guard 是唯一的自动重拉者）。
# 判「是不是另一个实例」看**命令行**而不是只看 pid（pid 会被回收给别人）。
# ---------------------------------------------------------------------------
if [ -f "$PIDLOCK" ]; then
    _fp=$(cat "$PIDLOCK" 2>/dev/null)
    if [ -n "$_fp" ] && kill -0 "$_fp" 2>/dev/null; then
        case "$(tr '\0' ' ' 2>/dev/null <"/proc/$_fp/cmdline")" in
            *r7s_wake_forensics*)
                exit 0
                ;;
        esac
    fi
fi
echo $$ >"$PIDLOCK"

mkdir -p "$DIR" 2>/dev/null

uptime_s() {
    read _fu _fr </proc/uptime 2>/dev/null
    echo "${_fu%.*}"
}

# 唤醒源的可读提示。
# ⚠ 已知映射来自本项目真机实测（SPEC 第 43/64/73 条），**不是**内核文档：
#   0x100000 = ALM0（RTC 闹钟）——我们**想要**的唤醒
#   0x10000  = DESCEND —— **真人按键**走这条（11-21/11-22 三次确证）
#   0x800000 = bit 23。⚠⚠ 2026-11-24 **两次订正**（推翻 11-22 的写法）：
#   旧注释写「设备自醒走这条」—— 先被推翻（人按的键也给这个位）；
#   修成「人按的键」之后**又**被推翻：**11-24 20:38:55 那次自醒（人不在场）也是这个位**。
#   ⇒ 现在的结论：**bit 23 = CPUS/PMU 层的唤醒位**，
#     **触摸 / 被吞掉的电源键 / 设备自醒，三种都可能是它**
#     ⇒ **它判不了「是不是人碰过」** ⇒ 判据只能看「输入事件有没有到用户态」。
# ⇒ 原始值以 dmesg 为准，这里只是给人看的提示。
ws_hint() {
    case "$1" in
        *0x100000) echo "ALM0 = RTC 闹钟（我们想要的唤醒）" ;;
        *0x10000)  echo "DESCEND = 真人按键走这条（11-21/11-22 三次确证）" ;;
        *0x800000) echo "0x800000 = bit 23：CPUS 层唤醒位（触摸 / 被吞的按键 / 自醒都可能是它）⇒ 判不了「有没有人碰」" ;;
        "")         echo "（本次没有 wakesource 行）" ;;
        *)         echo "未识别的唤醒源（原始值见 dmesg）" ;;
    esac
}

# 选「最近一次入睡前快照」的 wakeup_probe.txt。
# ⚠⚠ 2026-11-24 修：**必须按 uptime 的数值取最大**，不能靠 glob 的字典序。
#   为什么：shell 的 glob 展开是**字典序** ⇒ "sleep_143180" < "sleep_89463"
#   （'1' < '9'）⇒ 旧写法（取循环里的最后一个）会把**旧一轮**的快照当成基线
#   ⇒ 差集里多出**一整轮睡眠**的累计增量（真机实测：某个源虚报 +1328）
#   ⇒ 差集里出现「其实没涨」的源 ⇒ 结论被带偏。
# ⚠ 抽成独立函数：离线回归要能**直接跑这段真代码**（spec §6.1：不另写一份模型）。
# @param $1 取证根目录（下面找 sleep_*/wakeup_probe.txt）
# @return 选中的文件路径；没有则空
pick_baseline_probe() {
    _pbest=-1
    _ppick=""
    for _p in "$1"/sleep_*/wakeup_probe.txt; do
        [ -f "$_p" ] || continue
        _n=${_p%/wakeup_probe.txt}
        _n=${_n##*/sleep_}
        # 只认纯十进制的 uptime 整秒（目录名 = 入睡那刻的 /proc/uptime 整秒）
        case "$_n" in ''|*[!0-9]*) continue ;; esac
        if [ "$_n" -gt "$_pbest" ]; then
            _pbest=$_n
            _ppick=$_p
        fi
    done
    echo "$_ppick"
}

# 从探针文件里抽出「IRQ 号 → 计数总和」（**只取 /proc/interrupts 那一段**）。
# 为什么单独抽：探针文件里还有 wakeup_sources 表和 dmesg 片段 ⇒ 不加段标记会串行。
# ⚠ 计数 = 该 IRQ 各 CPU 列的**和**（列数随机器的 CPU 数变 ⇒ 只取第一列会漏）。
irq_counts() {
    awk '
        /^--- \/proc\/interrupts/ { inint=1; next }
        /^--- / { inint=0 }
        inint && /^[ ]*[0-9]+:/ {
            irq=$1; sub(/:$/,"",irq); tot=0
            for (i=2;i<=NF;i++) { if ($i ~ /^[0-9]+$/) tot+=$i; else break }
            print irq, tot
        }
    ' "$1" 2>/dev/null
}

# 落一个快照。
# @param $1 标签（pre-sleep / wake）
# @param $2 目录名
snap() {
    _sdir="$DIR/$2"
    mkdir -p "$_sdir" 2>/dev/null

    {
        echo "tag=$1"
        echo "uptime=$(uptime_s)"
        echo "date=$(date '+%F %T')"
        echo "date_epoch=$(date +%s)"
    } >"$_sdir/meta.txt" 2>/dev/null

    dmesg >"$_sdir/dmesg.txt" 2>/dev/null
    dmesg 2>/dev/null | tail -n 150 >"$_sdir/dmesg_tail.txt"

    cp /proc/driver/rtc "$_sdir/rtc.txt" 2>/dev/null
    ps >"$_sdir/ps.txt" 2>/dev/null

    # ---- 唤醒源「看见名字」探针（2026-11-22 深夜新增）--------------------
    # 为什么加：wakesource 位表在 Allwinner 公开资料里只到 ALM0=0x100000
    #   ⇒ bit 23（0x800000）**没有名字** ⇒ 要给它名字只能看内核自己的账本。
    # ⚠ 2026-11-24 订正：旧注释写「已定性『设备自醒』走 0x800000、真人按键走
    #   0x10000 DESCEND ⇒ 两条不同的路」—— **这条已被实测推翻**（见上面 ws_hint）：
    #   bit 23 **也是人按的**，只是按键事件被内核吞了 ⇒ 两条路**都是按键**，
    #   区别只在「事件有没有进用户态」。
    # 为什么必须「自动」采：设备醒着的时间窗很短（醒来后几分钟就自动再睡），
    #   而它**自己醒**的时刻更不是我们能在场的时刻 ⇒ 只能挂在那儿自动抓。
    #
    # ⛔⛔ **绝对不碰 `/sys/power/wakeup_count`** —— 本机实测**永久阻塞**
    #   （2026-11-02，两次独立复现，其中一次直接卡死 telnet shell）⇒
    #   **读它会挂死本脚本 ⇒ 丢掉唯一取证通道** ⇒ 宁可少一条信息也不能碰。
    # ⛔ 每个读都带超时兜底：即使某个节点异常，也不许把取证助手拖住。
    {
        echo "--- wakeup_sources（debugfs；本机 debugfs 已挂载：/sys/kernel/debug/pwm 可读）---"
        if [ -r /sys/kernel/debug/wakeup_sources ]; then
            cat /sys/kernel/debug/wakeup_sources 2>/dev/null
        else
            echo "(不可读或不存在)"
        fi
        echo
        echo "--- /proc/interrupts（看哪个 IRQ 计数在涨）---"
        cat /proc/interrupts 2>/dev/null
        echo
        echo "--- sunxi_pm 的 power status（内核里有这串打印，但它至今没在 dmesg 出现过）---"
        dmesg 2>/dev/null | grep -A4 -F "power status as follow"
        echo
        echo "--- dmesg 里所有 wakeup 相关行（名字化的最后一次活跃唤醒源）---"
        dmesg 2>/dev/null | grep -iE "active wakeup source|wakeup_sources|Pending Wakeup"
    } >"$_sdir/wakeup_probe.txt" 2>/dev/null

    # ---- ⭐ 自动对比：哪个唤醒源的计数在这次睡眠期间涨了？（2026-11-23 加）----
    # 为什么要有这一步：`wakeup_sources` 里**每个源都有名字**（gpio-keys / pmu1736 /
    #   bmu1760 / alarm / rtc …）⇒ 比「位掩码猜名字」强得多 ⇒
    #   只要拿「入睡前」和「醒来后」两份表**逐行对比**，**涨了的那一行就是它**。
    # 判据：**event_count**（唤醒事件数）—— 它在每次唤醒事件时 +1，
    #   而 active_count / total_time 在普通运行时也会动 ⇒ 只看 event_count。
    # 基线来源：入睡前那次快照（tag=pre-sleep）里的 wakeup_probe.txt。
    # ⛔ 找不到基线就跳过（不报错、不拖慢）⇒ 第一次跑必然没有基线。
    # ⚠⚠ 2026-11-24 修：**基线必须按「数值」取最新的那个**，不能靠 glob 的字典序
    #   （2026-11-24 真机实测踩过：基线被取成旧一轮 ⇒ 差集虚报一个源 +1328）。
    #   详细理由见 `pick_baseline_probe` 的注释。
    _prev_probe=$(pick_baseline_probe "$DIR")
    if [ -n "$_prev_probe" ] && [ -f "$_sdir/wakeup_probe.txt" ]; then
        {
            echo "=== 唤醒源 event_count 增量对比（基线 = 入睡前快照）==="
            echo "基线文件: $_prev_probe"
            echo "--- event_count 变了的源（涨了 ⇒ 它就是本次的唤醒源）---"
            # ⚠ 列号：表头是 `name active_count event_count wakeup_count ...`
            #   ⇒ **event_count 是第 3 列**（$3），不是 $4（$4 是 wakeup_count）。
            awk 'NR>1 && NF>=10 {print $1, $3}' "$_prev_probe" 2>/dev/null \
                | while read _nm _ev; do
                    _now=$(awk -v n="$_nm" '$1==n {print $3; exit}' "$_sdir/wakeup_probe.txt" 2>/dev/null)
                    [ -z "$_now" ] && continue
                    [ "$_now" -gt "$_ev" ] 2>/dev/null && \
                        echo "  涨了: $_nm  event_count $_ev -> $_now  (+$((_now - _ev)))"
                done
            echo "--- 对比结束 ---"
        } >"$_sdir/wakeup_diff.txt" 2>/dev/null

        # ---- ⭐⭐ 2026-11-24 加：/proc/interrupts 也要差分（**触摸判定**）----
        # 为什么必须加：`wakeup_sources` 的 event_count **只在「唤醒事件」时 +1**
        #   ⇒ **触摸若不是唤醒源（bit 23 是 CPUS 层的位，不在 Linux 名册里），
        #   它一个数都不涨** ⇒ 11-24 20:28 那次就是触摸唤醒：
        #   `wakeup_sources` 全 0，而 `36: Goodix-TS` 的 IRQ 确实涨了。
        # ⇒ 判「这次睡眠期间有没有人碰过」必须**同时看 IRQ 计数**。
        #   （本机触摸 IRQ = **36: Goodix-TS**；PMIC 中断 = **222: axp**）
        {
            echo
            echo "=== /proc/interrupts 增量对比（同一基线；触摸判定看 36: Goodix-TS）==="
            echo "--- 计数变了的 IRQ（涨了 ⇒ 睡眠期间发生过这个硬件事件）---"
            irq_counts "$_prev_probe" | while read _irq _cnt; do
                _n=$(irq_counts "$_sdir/wakeup_probe.txt" | awk -v n="$_irq" '$1==n {print $2; exit}')
                [ -z "$_n" ] && continue
                [ "$_n" -gt "$_cnt" ] 2>/dev/null && \
                    echo "  涨了: IRQ $_irq  $_cnt -> $_n  (+$((_n - _cnt)))"
            done
            echo "--- 对比结束 ---"
        } >>"$_sdir/wakeup_diff.txt" 2>/dev/null
    fi

    {
        echo "--- /home/Settings/alarm.conf（钳制来源；check_low_power=now+4h）---"
        cat /home/Settings/alarm.conf 2>/dev/null
        echo "--- /home/Settings/autolockkey.conf（第 0 档 = 我们写的时长）---"
        cat /home/Settings/autolockkey.conf 2>/dev/null
        echo "--- /home/Settings/autopoweroff.conf（第 1 档 = 48 h 自动关机）---"
        cat /home/Settings/autopoweroff.conf 2>/dev/null
        echo "--- /tmp/alarm_suspend_step（厂商阶梯）---"
        cat /tmp/alarm_suspend_step 2>/dev/null
        echo
        echo "--- /tmp/wakeup_time（厂商链醒来时写的墙钟秒）---"
        cat /tmp/wakeup_time 2>/dev/null
        echo "--- /tmp/r7s_deepsleep_hold（保持闸门；内容=到期 uptime）---"
        cat /tmp/r7s_deepsleep_hold 2>/dev/null
        echo
    } >"$_sdir/vendor_state.txt" 2>/dev/null

    # 端口的电源日志（挂起/恢复的时间线就在这里）
    cp /tmp/ko_r7s.log "$_sdir/ko_r7s.log" 2>/dev/null
    tail -n 60 /tmp/ko_r7s.log >"$_sdir/ko_r7s_tail.log" 2>/dev/null
    tail -n 40 /user/r7s_idle.log >"$_sdir/idle_tail.log" 2>/dev/null

    # 唤醒源
    _ws=$(grep -F 'wakesource' "$_sdir/dmesg.txt" 2>/dev/null | tail -n 1)
    _pm=$(grep -F 'PM: suspend' "$_sdir/dmesg.txt" 2>/dev/null | tail -n 2)
    _sf=$(grep -F 'Suspended for' "$_sdir/dmesg.txt" 2>/dev/null | tail -n 1)
    {
        echo "wakesource_raw : $_ws"
        echo "wakesource_hint : $(ws_hint "$_ws")"
        echo "suspend_marks   :"
        echo "$_pm"
        echo "suspended_for   : $_sf"
    } >"$_sdir/wake_source.txt" 2>/dev/null

    # ⚠ 2026-11-22 深夜：`0x800000` 的**位名**仍未解码 ⇒ 把「内核自己说的名字」
    #   单独摘出来（`Last active Wakeup Source: <名字>` 这行带**真正的名字**）。
    #   ⚠ 只摘 dmesg 里**已存在**的行（不额外触发任何读）⇒ 零额外风险。
    _named=$(grep -iE "active wakeup source|Pending Wakeup" "$_sdir/dmesg.txt" 2>/dev/null | tail -n 4)
    {
        echo "--- 内核给出的唤醒源**名字**（若为空 ⇒ 内核这次没打这行）---"
        echo "$_named"
    } >"$_sdir/wakeup_names.txt" 2>/dev/null

    # 持久副本（/tmp 随断电消失 ⇒ 追加一份到 /user）。
    # ⚠ 写成**追加**而不是目录树：/user 是正在变坏的 eMMC（写一次 ≈1 s）
    #   ⇒ 只写关键几行，别在唤醒瞬间狂写。
    {
        echo "===== $(date '+%F %T') up=$(uptime_s) tag=$1 ====="
        echo "wakesource: $_ws  [$(ws_hint "$_ws")]"
        echo "suspended_for: $_sf"
        echo "pm: $_pm"
        echo "rtc: $(tr '\n' ' ' </proc/driver/rtc 2>/dev/null)"
        echo "vendor: $(tr '\n' ' ' <"$_sdir/vendor_state.txt" 2>/dev/null)"
        echo "ko_r7s: $(tail -n 3 /tmp/ko_r7s.log 2>/dev/null | tr '\n' ' ')"
        # ⭐ 2026-11-22 深夜：内核报出的**唤醒源名字**（若有）——这是给 `0x800000`
        #   （bit 23）取名的唯一途径 ⇒ 即使为空也要记「空」，好知道「没拿到」。
        echo "wakeup_names: $(tr '\n' ' ' <"$_sdir/wakeup_names.txt" 2>/dev/null)"
        echo
    } >>"$DURABLE" 2>/dev/null

    echo "[$(date '+%F %T')] snapshot $1 -> $_sdir" >>"$DIR/events.log" 2>/dev/null
}

_prev=$(uptime_s)
_hold_seen=0
_last_tail=0

while true; do
    sleep "$POLL"
    _now=$(uptime_s)
    [ -z "$_now" ] && continue

    # ② 入睡前：端口写了保持闸门 ⇒ 立刻抓（此刻厂商还没写 RTC 闹钟）。
    if [ -f /tmp/r7s_deepsleep_hold ]; then
        if [ "$_hold_seen" = 0 ]; then
            _hold_seen=1
            snap "pre-sleep" "sleep_${_now}"
        fi
    else
        _hold_seen=0
    fi

    # ① 醒来：uptime 跳变 ⇒ 设备睡过。
    if [ "$_prev" -gt 0 ] 2>/dev/null; then
        _jump=$((_now - _prev))
        if [ "$_jump" -gt "$GAP" ]; then
            echo "[$(date '+%F %T')] woke: uptime jump ${_jump}s" >>"$DIR/events.log" 2>/dev/null
            snap "wake" "wake_${_now}"
        fi
    fi
    _prev=$_now

    # ③ 兜底：每分钟一条 dmesg 尾部摘要。
    if [ $((_now - _last_tail)) -ge "$TAIL_EVERY" ]; then
        _last_tail=$_now
        {
            echo "=== up=$_now $(date '+%F %T') ==="
            dmesg 2>/dev/null | tail -n 40
        } >>"$DIR/dmesg_tail.log" 2>/dev/null
    fi
done
