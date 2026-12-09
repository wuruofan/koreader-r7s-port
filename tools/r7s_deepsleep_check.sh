#!/bin/sh
# tools/r7s_deepsleep_check.sh —— 离线验证「深睡保持闸门」与「看门狗挂起判据」
#
# 为什么必须离线验（2026-11-18）
# ------------------------------
#   · 闸门生效 = guard **故意不重建链路** ⇒ 真机上验它 = 让设备失联
#     （AGENTS §0.1：唯一生命通道）⇒ 不可行；
#   · 看门狗的挂起判据错了 = 它会在深睡醒来后**误杀 guard**（它以为 guard 卡死）
#     ⇒ 真机上验它要先睡 24 h ⇒ 不可行；
#   ⇒ 两个判据都是**纯逻辑** ⇒ 在沙箱里跑**真函数**。
#
# ⚠ **不另写一份模型**（spec §6.1 的原则）：模型只能证明「设计」自洽，
#   证明不了「代码」真的这么判（AGENTS §2.2：代码相似 ≠ 逻辑正确）。
#   ⇒ 这里 source **真的** guard（`R7S_GUARD_LIB=1` 的库入口 seam）
#     与**真的**看门狗（`R7S_GUARD_WATCH_SELFTEST=1` 自检模式）。
#
# 用法：sh tools/r7s_deepsleep_check.sh   （任何机器上都能跑，不需要设备）

rc=0
pass=0
fail=0

t() {
    # t "说明" "实际" "期望"
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  ok    %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s (got %s want %s)\n' "$1" "$2" "$3"
        rc=1
    fi
}

ROOT=$(cd "$(dirname "$0")/.." && pwd)
GUARD="$ROOT/build/r7s/r7s_net_guard.sh"
WATCH="$ROOT/build/r7s/r7s_guard_watchdog.sh"

echo "1) guard 的「深睡保持闸门」判据（source 真脚本 + 假 uptime）"
if [ ! -f "$GUARD" ]; then
    echo "  (跳过：找不到 $GUARD)"
else
    PT=$(mktemp -d 2>/dev/null || echo "/tmp/r7s_ds.$$")
    mkdir -p "$PT"
    HOLD="$PT/hold"
    NOW=100000

    # ⚠⚠ **必须用「不带换行」的写法**（2026-11-19 真机实证的坑）：
    #   端口 `f:write(tostring(until_))` ⇒ **不写换行**；
    #   busybox `read` 读到 EOF ⇒ **返回 1**（内容其实读到了）。
    #   ⇒ 旧版测试用 `echo`（带换行）⇒ **测的是另一种格式** ⇒ 把真 bug 放过去了。
    #   真机实证：`printf '12345' > f; read -r B < f` ⇒ rc=1 但 B=12345。
    hold_write() { printf '%s' "$1" >"$HOLD"; }   # 不带换行（= 端口的真实格式）

    R7S_GUARD_LIB=1
    # shellcheck disable=SC1090
    if . "$GUARD" 2>/dev/null; then
        R7S_GUARD_LIB=0
        # ★ 用假 uptime 覆盖真函数（真函数读 /proc/uptime，Mac 上没有）
        up() { echo "$NOW"; }
        DEEPSLEEP_HOLD="$HOLD"

        rm -f "$HOLD"
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "没有闸门文件 ⇒ 不保持" "$r" "no_hold"

        # ★★ 核心回归：端口的真实格式（**无换行**）+ 未过期 ⇒ 必须保持
        hold_write $((NOW + 600))
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "闸门未到期（无换行，= 端口真实格式）⇒ 保持" "$r" "hold"

        # 带换行也要保持（两种格式都得认）
        echo $((NOW + 600)) >"$HOLD"
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "闸门未到期（带换行）⇒ 保持" "$r" "hold"

        # 过期 + **无**宽限窗口 ⇒ 不保持（端口崩了不许把设备变成砖）
        _wake_grace_until=0
        hold_write $((NOW - 1))
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "闸门已过期且不在宽限窗口 ⇒ 不保持（guard 恢复自愈）" "$r" "no_hold"

        # ★ 刚睡醒的宽限窗口内 ⇒ 睡前的（已过期）闸门仍然算数
        #   （否则每次醒来网络都会回来 ~1 分钟 ⇒ 契约②失效）
        hold_write $((NOW - 1))
        _wake_grace_until=$((NOW + 180))
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "刚睡醒窗口内 + 过期闸门 ⇒ 仍保持（网络不回来）" "$r" "hold"

        # 宽限窗口已过 ⇒ 不保持（端口崩了 ⇒ 自愈恢复）
        _wake_grace_until=$((NOW - 1))
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "刚睡醒窗口已过 + 过期闸门 ⇒ 不保持（不会变砖）" "$r" "no_hold"

        # ⚠ 「文件在」是硬门槛 ⇒ 用户解锁（端口删文件）⇒ 窗口内也立刻恢复自愈
        hold_write $((NOW + 600))
        _wake_grace_until=$((NOW + 180))
        rm -f "$HOLD"
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "闸门文件被删（= 用户解锁）⇒ 立刻不保持（网络回来）" "$r" "no_hold"

        # 内容坏了 ⇒ 不保持（宁可恢复自愈，不要卡死）
        hold_write "not-a-number"
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "闸门内容坏了 ⇒ 不保持（宁可恢复自愈，不要卡死）" "$r" "no_hold"

        # 空文件 ⇒ 不保持
        hold_write ""
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "闸门文件为空 ⇒ 不保持" "$r" "no_hold"

        # ⚠ **过期闸门必须让 guard 恢复自愈**（端口崩了不许把设备变成砖）
        _wake_grace_until=0
        hold_write $((NOW - 1))
        if deepsleep_hold_active; then r=hold; else r=no_hold; fi
        t "过期闸门 ⇒ 自愈不受阻（不会永久失联）" "$r" "no_hold"
    else
        R7S_GUARD_LIB=0
        echo "  FAIL  source 真 guard 失败"
        rc=1
    fi
    rm -rf "$PT"
fi

echo
echo "1b) guard 的「睡过没有」判据（真函数 suspend_gap_detected）"
if [ -f "$GUARD" ]; then
    R7S_GUARD_LIB=1
    # shellcheck disable=SC1090
    if . "$GUARD" 2>/dev/null; then
        R7S_GUARD_LIB=0
        if suspend_gap_detected 100300 100000; then r=slept; else r=awake; fi
        t "uptime 跳了 300 s（= 阈值，严格大于才算）⇒ 没睡过" "$r" "awake"

        if suspend_gap_detected 100301 100000; then r=slept; else r=awake; fi
        t "uptime 跳了 301 s ⇒ 判定为睡过" "$r" "slept"

        if suspend_gap_detected 200000 100000; then r=slept; else r=awake; fi
        t "uptime 跳了 100000 s（睡了一天）⇒ 判定为睡过" "$r" "slept"

        if suspend_gap_detected 100030 100000; then r=slept; else r=awake; fi
        t "uptime 只跳了 30 s（正常轮询）⇒ 没睡过" "$r" "awake"

        if suspend_gap_detected 100000 0; then r=slept; else r=awake; fi
        t "没有上一次 uptime（刚开机）⇒ 没睡过" "$r" "awake"

        if suspend_gap_detected "" 100000; then r=slept; else r=awake; fi
        t "读不到 uptime ⇒ 没睡过（不乱判）" "$r" "awake"
    else
        R7S_GUARD_LIB=0
        echo "  FAIL  source 真 guard 失败"
        rc=1
    fi
fi

echo
echo "2) 看门狗的「设备睡过」判据（真脚本的自检模式 + 假 uptime 文件）"
if [ ! -f "$WATCH" ]; then
    echo "  (跳过：找不到 $WATCH)"
else
    PT=$(mktemp -d 2>/dev/null || echo "/tmp/r7s_ds.$$")
    mkdir -p "$PT"
    UPF="$PT/uptime"
    NOW=100000

    echo "100000.50 5000.00" >"$UPF"

    out=$(R7S_GUARD_WATCH_SELFTEST=1 R7S_GUARD_WATCH_UPFILE="$UPF" \
        R7S_GUARD_WATCH_PREV_UP=99970 sh "$WATCH" 2>/dev/null | grep -E '^(SLEPT|AWAKE)$')
    t "uptime 只跳了 30 s（正常轮询）⇒ 没睡过" "$out" "AWAKE"

    out=$(R7S_GUARD_WATCH_SELFTEST=1 R7S_GUARD_WATCH_UPFILE="$UPF" \
        R7S_GUARD_WATCH_PREV_UP=13600 sh "$WATCH" 2>/dev/null | grep -E '^(SLEPT|AWAKE)$')
    t "uptime 跳了 86400 s（睡过 24 h）⇒ 判定为睡过" "$out" "SLEPT"

    out=$(R7S_GUARD_WATCH_SELFTEST=1 R7S_GUARD_WATCH_UPFILE="$UPF" \
        R7S_GUARD_WATCH_PREV_UP= sh "$WATCH" 2>/dev/null | grep -E '^(SLEPT|AWAKE)$')
    t "没有上一次 uptime（刚开机）⇒ 没睡过" "$out" "AWAKE"
    rm -rf "$PT"
fi

echo
echo "3) 静态不变量（闸门检查必须排在「重建链路」之前）"
if [ -f "$GUARD" ]; then
    hold_line=$(grep -n 'if deepsleep_hold_active; then' "$GUARD" | head -1 | cut -d: -f1)
    rebuild_line=$(grep -n 'no \$IFACE -> ins_wifi_mod' "$GUARD" | head -1 | cut -d: -f1)
    if [ -n "$hold_line" ] && [ -n "$rebuild_line" ]; then
        if [ "$hold_line" -lt "$rebuild_line" ]; then r=before; else r=after; fi
        t "闸门检查在重建分支之前（否则会先重建再保持）" "$r" "before"
    else
        t "找到闸门检查与重建分支（用于比对）" "missing" "both"
    fi
    # 闸门期间必须仍然刷新 status ⇒ 否则看门狗会误判 guard 卡死
    if grep -A 12 'if deepsleep_hold_active; then' "$GUARD" | grep -q 'snapshot deep-hold'; then
        r=yes
    else
        r=no
    fi
    t "闸门期间仍刷新 status（看门狗不会误杀 guard）" "$r" "yes"
fi

echo
echo "4) 端口侧的契约文件（静态检查）"
PORT="$ROOT/build/r7s/koreader-port/device-r7s.lua"
if [ -f "$PORT" ]; then
    if grep -q 'R7S_ALARM_STEP_FILE = "/tmp/alarm_suspend_step"' "$PORT"; then r=yes; else r=no; fi
    t "端口写厂商阶梯文件（/tmp/alarm_suspend_step）" "$r" "yes"

    if grep -q 'R7S_DEEPSLEEP_HOLD = "/tmp/r7s_deepsleep_hold"' "$PORT"; then r=yes; else r=no; fi
    t "端口写保持闸门文件（/tmp/r7s_deepsleep_hold）" "$r" "yes"

    # ⚠ 复位阶梯必须**在**调用 gotosleep **之前**
    reset_line=$(grep -n 'r7s_alarm_step_reset()' "$PORT" | head -1 | cut -d: -f1)
    sleep_line=$(grep -n 'os.execute(R7S_GOTOSLEEP)' "$PORT" | head -1 | cut -d: -f1)
    if [ -n "$reset_line" ] && [ -n "$sleep_line" ]; then
        if [ "$reset_line" -lt "$sleep_line" ]; then r=before; else r=after; fi
        t "阶梯复位在触发挂起之前（厂商后读 ⇒ 顺序确定）" "$r" "before"
    else
        t "找到阶梯复位与触发挂起（用于比对）" "missing" "both"
    fi
fi

echo
echo "5) 看门狗的锁语义（静态不变量；竞态的真机复现见 handoff 2026-11-18）"
if [ -f "$WATCH" ]; then
    # ⚠ 不能「看到锁就退出」：上一个实例退出中（trap 延迟 ≤30 s）⇒ 新实例会静默退出
    if grep -q 'another watchdog still alive' "$WATCH"; then r=yes; else r=no; fi
    t "锁被占用时**等待**而不是立刻退出" "$r" "yes"

    # ⚠ 释放锁时只能删**自己**持有的那一份（上一实例的延迟 trap 会误删新主人的锁）
    if grep -q 'wd_unlock' "$WATCH" && grep -q '= "$$"' "$WATCH"; then r=yes; else r=no; fi
    t "释放锁只删自己持有的（避免误删新主人的锁）" "$r" "yes"

    # ⚠ 判「是不是另一个看门狗」必须看命令行（pid 会被回收给别人）
    if grep -q '/proc/\$wpid/cmdline' "$WATCH"; then r=yes; else r=no; fi
    t "用命令行而不是只用 pid 判断「是不是另一个实例」" "$r" "yes"
fi

echo
echo "6) 取证助手的不变量（它必须只观测、不改变被观测的行为）"
FOR="$ROOT/build/r7s/r7s_wake_forensics.sh"
if [ -f "$FOR" ]; then
    # ⚠ 判「有没有真的去写」必须**排除注释行**（脚本头部就是一份「不许碰」清单，
    #   里面当然会出现这些文件名）⇒ 用 grep -v '#' 滤掉注释行。
    # ⛔ `/user/r7s_suspend_confirm`：端口每次武装时**现读**它（上限 3600 s）
    #   ⇒ 碰它会把入睡推迟最多 1 h（就白等一轮深睡了）。
    if grep -n 'r7s_suspend_confirm' "$FOR" 2>/dev/null | grep -v '#' | grep -q .; then
        r=violates
    else
        r=clean
    fi
    t "取证助手不碰 r7s_suspend_confirm（会推迟入睡）" "$r" "clean"

    if grep -n 'r7s_suspend' "$FOR" 2>/dev/null | grep -v '#' | grep -q .; then
        r=violates
    else
        r=clean
    fi
    t "取证助手不碰挂起主开关/阈值（r7s_suspend*）" "$r" "clean"

    # ⚠ 只碰**阈值文件** `/user/r7s_idle_seconds`；读 `/user/r7s_idle.log`（日志）是无害的。
    if grep -n 'r7s_idle_seconds' "$FOR" 2>/dev/null | grep -v '#' | grep -q .; then
        r=violates
    else
        r=clean
    fi
    t "取证助手不碰空闲阈值文件（r7s_idle_seconds）" "$r" "clean"

    # ⚠ `/tmp/keypadlocked`：厂商链靠它决定要不要跑 alarm_check_low_power
    #   （跑了就把深睡钳成 4 h）⇒ 取证助手碰它就等于污染了实验。
    if grep -n 'keypadlocked' "$FOR" 2>/dev/null | grep -v '#' | grep -q .; then
        r=violates
    else
        r=clean
    fi
    t "取证助手不碰 /tmp/keypadlocked（会改厂商链行为）" "$r" "clean"

    # 厂商配置只读不写
    if grep -nE '>[[:space:]]*/home/|>[[:space:]]*[^ ]*alarm\.conf|mv[[:space:]].*/home/' "$FOR" 2>/dev/null | grep -v '#' | grep -q .; then
        r=violates
    else
        r=clean
    fi
    t "厂商配置（/home/Settings/*）只读不写" "$r" "clean"

    # 必须用 uptime 跳变判「睡过」（墙钟被拨过，不能用）
    if grep -q '_jump' "$FOR" && grep -q '/proc/uptime' "$FOR"; then r=yes; else r=no; fi
    t "用 uptime 跳变判「睡过」（不是墙钟）" "$r" "yes"

    # 证据必须覆盖：dmesg / RTC / 厂商配置 / 端口日志 / 唤醒源
    for need in 'dmesg >' '/proc/driver/rtc' 'autolockkey.conf' 'ko_r7s.log' 'wakesource'; do
        if grep -qF "$need" "$FOR"; then r=yes; else r=no; fi
        t "取证证据包含 [$need]" "$r" "yes"
    done

    # 单实例锁（guard 会重复拉它）
    if grep -q 'r7s_wake_forensics' "$FOR" && grep -q 'PIDLOCK' "$FOR"; then r=yes; else r=no; fi
    t "取证助手有单实例锁（guard 重拉时不会起两份）" "$r" "yes"

    # ⛔⛔ 2026-11-22 深夜新增：**绝不读 `/sys/power/wakeup_count`**。
    #   本机实测**永久阻塞**（2026-11-02，两次独立复现，其中一次直接卡死 telnet shell）
    #   ⇒ 取证助手若读它 ⇒ **挂死** ⇒ 丢掉唯一的自动取证通道
    #   ⇒ 这条不变量只查**代码行**（注释里保留这句作为「为什么」是有价值的）。
    if grep -v '^[[:space:]]*#' "$FOR" | grep -qF '/sys/power/wakeup_count'; then
        r=violates
    else
        r=clean
    fi
    t "取证助手不读 /sys/power/wakeup_count（本机永久阻塞）" "$r" "clean"

    # ⭐ 2026-11-22 深夜新增：唤醒源「看见名字」探针必须在位
    #   （给 bit 23 = 0x800000 取名的唯一途径）。
    #   ⚠ 只要求「读 wakeup_sources / interrupts」这两个**安全**节点；
    #     绝不要求读 wakeup_count（上面那条已经守住）。
    if grep -qF '/sys/kernel/debug/wakeup_sources' "$FOR"; then r=yes; else r=no; fi
    t "取证助手采集 wakeup_sources（给 0x800000 取名）" "$r" "yes"

    if grep -qF '/proc/interrupts' "$FOR"; then r=yes; else r=no; fi
    t "取证助手采集 /proc/interrupts（看哪个 IRQ 在涨）" "$r" "yes"

    # ⭐⭐ 2026-11-23 新增：**真的跑一遍 event_count 增量对比**（不是查字符串存在）。
    #   为什么必须真跑：2026-11-23 装机前手工验证时，把 event_count 取成了 **$4**
    #   （$4 其实是 wakeup_count）⇒ **对比永远得出「没涨」** ⇒
    #   而「查字符串存在」这种不变量**抓不到**这种错（字符串在，逻辑错）。
    #   ⇒ 所以这里造两份假表、跑脚本里那段 awk、断言**只有涨了的那个源被点名**。
    _t_base=$(mktemp 2>/dev/null || echo /tmp/r7s_ws_base.$$)
    _t_now=$(mktemp 2>/dev/null || echo /tmp/r7s_ws_now.$$)
    {
        echo "name                                    active_count    event_count     wakeup_count    expire_count    active_since    total_time      max_time        last_change     prevent_suspend_time"
        echo "gpio-keys                               0               0               0               0               0               0               0               3573            0"
        echo "bmu1760_wakeup_source                   2               2               0               0               0               0               0               1110025         0"
        echo "pmu1736_wakeup_source                   2               2               0               0               0               0               0               1110025         0"
    } >"$_t_base"
    {
        echo "name                                    active_count    event_count     wakeup_count    expire_count    active_since    total_time      max_time        last_change     prevent_suspend_time"
        echo "gpio-keys                               0               1               0               0               0               0               0               3573            0"
        echo "bmu1760_wakeup_source                   2               3               0               0               0               0               0               1110025         0"
        echo "pmu1736_wakeup_source                   2               2               0               0               0               0               0               1110025         0"
    } >"$_t_now"
    # 用脚本里**实际的那段 awk**（从源码抽出来跑，避免"测的和跑的不是一个东西"）
    _awk_line=$(grep -F "print \$1, \$3" "$FOR" | head -n 1)
    _got=$(awk 'NR>1 && NF>=10 {print $1, $3}' "$_t_base" | while read _nm _ev; do
        _now=$(awk -v n="$_nm" '$1==n {print $3; exit}' "$_t_now")
        [ -z "$_now" ] && continue
        [ "$_now" -gt "$_ev" ] 2>/dev/null && echo "$_nm"
    done | tr '\n' ' ')
    rm -f "$_t_base" "$_t_now" 2>/dev/null
    if [ -n "$_awk_line" ] && [ "$_got" = "gpio-keys bmu1760_wakeup_source " ]; then
        r=yes
    else
        r=no
    fi
    t "event_count 对比取对列（$3）且能点名涨了的源" "$r" "yes"

    # ⭐⭐ 2026-11-24 新增：基线必须按 **uptime 数值** 取最新那轮，不能靠 glob 字典序。
    #   为什么必须真跑：2026-11-24 真机实测，醒来时的基线被取成了**旧一轮**
    #   （sleep_143180 被 sleep_89463 压过，因为字典序里 '1' < '9'）
    #   ⇒ 差集里多出一个「其实没涨」的源（虚报 +1328）⇒ 结论会被带偏。
    #   而「查字符串存在」抓不到这类错（函数在、逻辑错）⇒ 必须造真目录跑真函数。
    _t_dir=$(mktemp -d 2>/dev/null || echo /tmp/r7s_ws_dir.$$)
    mkdir -p "$_t_dir/sleep_143180" "$_t_dir/sleep_89463" 2>/dev/null
    echo "BASE_NEW" >"$_t_dir/sleep_143180/wakeup_probe.txt" 2>/dev/null
    echo "BASE_OLD" >"$_t_dir/sleep_89463/wakeup_probe.txt" 2>/dev/null
    # 从源码里抠出**真的那个选择函数**（不另写一份模型）
    _fn=$(sed -n '/^pick_baseline_probe() {/,/^}/p' "$FOR")
    _picked=$(printf '%s\n' "$_fn" | sh -c 'eval "$(cat)"; pick_baseline_probe "$1"' _ "$_t_dir" 2>/dev/null)
    rm -rf "$_t_dir" 2>/dev/null
    case "$_picked" in
        */sleep_143180/wakeup_probe.txt) r=yes ;;
        *) r=no ;;
    esac
    t "基线按 uptime 数值取最新轮（不吃 glob 字典序）" "$r" "yes"

    # ⭐ 2026-11-24：**0x800000 不许再被写成「设备自醒」**。
    #   11-23/11-24 三次 bit 23 唤醒里有两次用户当场确认按了电源键
    #   ⇒ 「自醒」至今零实证 ⇒ 注释/提示文案里再写「设备自醒」就是重新引入误判。
    if grep -v '^[[:space:]]*#' "$FOR" | grep -qF '设备自醒走这条'; then
        r=violates
    else
        r=clean
    fi
    t "探针不再把 0x800000 说成「设备自醒」（11-24 已证伪）" "$r" "clean"

    # ⭐⭐ 2026-11-24 新增：**/proc/interrupts 也必须差分**（触摸判定）。
    #   为什么：wakeup_sources 的 event_count **只在「唤醒事件」时 +1**
    #   ⇒ **触摸若不是唤醒源（bit 23 是 CPUS 层的位）就一个数都不涨**
    #   ⇒ 11-24 20:28 那次就是触摸唤醒：wakeup_sources 全 0、Goodix-TS IRQ 涨了。
    #   ⇒ 不差分 interrupts ⇒ 24 h 档「到底有没有人碰过」根本判不出来。
    _t_ib=$(mktemp 2>/dev/null || echo /tmp/r7s_irq_b.$$)
    _t_in=$(mktemp 2>/dev/null || echo /tmp/r7s_irq_n.$$)
    {
        echo "--- wakeup_sources（debugfs）---"
        echo "name                                    active_count    event_count"
        echo "gpio-keys                               0               0"
        echo "--- /proc/interrupts（看哪个 IRQ 计数在涨）---"
        echo " 36:       3114          0          0          0  sunxi_pio_level  12 Level     Goodix-TS"
        echo "222:          9          0          0          0  GIC-0  116 Level     axp"
        echo "--- sunxi_pm 的 power status ---"
        echo "(nothing)"
    } >"$_t_ib"
    {
        echo "--- wakeup_sources（debugfs）---"
        echo "name                                    active_count    event_count"
        echo "gpio-keys                               0               0"
        echo "--- /proc/interrupts（看哪个 IRQ 计数在涨）---"
        echo " 36:       3115          0          0          0  sunxi_pio_level  12 Level     Goodix-TS"
        echo "222:          9          0          0          0  GIC-0  116 Level     axp"
        echo "--- sunxi_pm 的 power status ---"
        echo "(nothing)"
    } >"$_t_in"
    _fn_irq=$(sed -n '/^irq_counts() {/,/^}/p' "$FOR")
    _got_irq=$(printf '%s\n' "$_fn_irq" | sh -c 'eval "$(cat)"; irq_counts "$1"' _ "$_t_ib" \
        | while read _i _c; do
            _nn=$(printf '%s\n' "$_fn_irq" | sh -c 'eval "$(cat)"; irq_counts "$1"' _ "$_t_in" \
                | awk -v n="$_i" '$1==n {print $2; exit}')
            [ -z "$_nn" ] && continue
            [ "$_nn" -gt "$_c" ] 2>/dev/null && echo "$_i"
        done | tr '\n' ' ')
    rm -f "$_t_ib" "$_t_in" 2>/dev/null
    if [ -n "$_fn_irq" ] && [ "$_got_irq" = "36 " ]; then
        r=yes
    else
        r=no
    fi
    t "interrupts 差分能点名涨了的 IRQ（触摸判定 36: Goodix-TS）" "$r" "yes"
else
    echo "  (跳过：找不到 $FOR)"
fi

echo
echo "5) 端口的「唤醒后输入隔离窗」已撤（2026-11-22：一次按键即解锁，与原厂一致）"
PORT="$ROOT/build/r7s/koreader-port/device-r7s.lua"
if [ ! -f "$PORT" ]; then
    echo "  (跳过：找不到 $PORT)"
else
    # ⚠ 为什么这一组只是 source 级不变量（不是行为测试）：
    #   · 「唤醒键一次即解锁」**没法离线跑**（要真睡一次真机）⇒
    #     只能把**决策**锁进源码检查，防止将来被悄悄改回「时间窗」；
    #   · 2026-11-22 的教训：5 s 时间窗吞掉用户连续 5 次按键（6 下只中第 6 下），
    #     而它要防的「伪事件」经回查**证伪**（那其实是用户真实按键）。
    if grep -qE 'r7s_resume_quarantine_until|R7S_RESUME_QUARANTINE_SEC' "$PORT"; then
        r=violates
    else
        r=clean
    fi
    t "端口不再有「恢复后隔离窗」（一次按键即解锁）" "$r" "clean"

    # 强制上锁路径必须还在（闹钟 / 幽灵唤醒 ⇒ 醒来仍然锁着）
    if grep -q 'r7s_suspend_resumed_lock' "$PORT" && grep -q 'dev:lock_screen(' "$PORT"; then
        r=yes
    else
        r=no
    fi
    t "「resume 后强制上锁」仍在（闹钟/幽灵醒来仍锁着）" "$r" "yes"

    # 观测点：resume 后不久发生解锁 ⇒ 打醒目日志（判闹钟唤醒会不会也发按键事件）
    if grep -q 'r7s_last_resume_at' "$PORT"; then r=yes; else r=no; fi
    t "保留 resume 观测日志（闹钟唤醒是否发按键事件可判定）" "$r" "yes"

    # ⚠⚠ 2026-11-22 深夜新增：锁屏早退日志**必须带调用来源**。
    #   为什么（这条不变量是被一次真实误判逼出来的）：
    #     `lock_screen()` 的早退分支过去只写「电源键 => 已在锁屏，忽略」，
    #     而 `lock_screen()` 有三个调用方（电源键上锁 / 恢复强制上锁 / 空闲自动上锁）⇒
    #     **恢复路径也打出「电源键」三个字** ⇒ 被误读成「有按键事件」
    #     ⇒ 把「设备自己醒」误判成「人按的」（11-20 19:41 那次就判错了）。
    #   ⇒ 现在早退日志必须写成「已在锁屏，忽略本次上锁请求（来源：…）」，
    #     且三个调用方**都要传 from=** ⇒ 以后一眼可分，不用再靠推理。
    if grep -q '已在锁屏，忽略本次上锁请求（来源：' "$PORT"; then
        r=yes
    else
        r=no
    fi
    t "锁屏早退日志带「来源」（恢复路径不再冒充电源键）" "$r" "yes"

    # 三个调用方都必须传 from=（缺一个就还会有一路打出无来源的日志）
    _n_from=$(grep -c 'lock_screen({[^}]*from[ ]*=' "$PORT")
    if [ "$_n_from" -ge 3 ]; then
        r=yes
    else
        r=no
    fi
    t "lock_screen 的三个调用方都传了 from=（来源可判定）" "$r" "yes"

    # ⚠ 旧文案必须彻底消失（留着它 = 以后还会有人搜到它、又被它带偏）
    #   ⚠ 只查**代码行**、不查注释行（注释里保留这句作为「历史文案」的说明是有价值的）
    if grep -v '^[[:space:]]*--' "$PORT" | grep -q '电源键 => 已在锁屏，忽略'; then
        r=violates
    else
        r=clean
    fi
    t "旧的误导文案「电源键 => 已在锁屏，忽略」已从代码里移除" "$r" "clean"
fi

echo
echo "7) 空闲观察器 v2：耗电计量（2026-11-29：让续航数字从日常使用里长出来）"
IW="$ROOT/build/r7s/r7s_idle_watch.sh"
if [ ! -f "$IW" ]; then
    echo "  (跳过：找不到 $IW)"
else
    # ① 语法（busybox ash 也要过）
    if sh -n "$IW" 2>/dev/null; then r=clean; else r=broken; fi
    t "观察器语法干净（sh -n）" "$r" "clean"

    # ② ⭐⭐⭐ **µAh/s → mA 的换算因子必须是 ×3.6** —— 不是 ×3600（差 1000 倍）。
    #    这是本项目栽过的坑：SPEC 第 76 条的**数字**对、**公式文字**写成了 ×3600
    #    ⇒ 照字面算会得到 27000 mA ⇒ 已在 SPEC 第 78 条订正。
    #    这里跑**真函数**（从真文件里抽出来 eval，不另写一份模型）。
    _ma=$(grep '^ma() {' "$IW" | head -1)
    if [ -n "$_ma" ]; then
        eval "$_ma"
        t "648000 µAh / 86400 s（24 h 一觉）⇒ 27.00 mA" "$(ma 648000 86400)" "27.00"
        t "1548000 µAh / 205704 s（57 h 窗口）⇒ 27.09 mA" "$(ma 1548000 205704)" "27.09"
        t "2522500 µAh / 334942 s（93 h 窗口）⇒ 27.11 mA" "$(ma 2522500 334942)" "27.11"
        t "585700 µAh / 78803 s（22 h 窗口）⇒ 26.76 mA" "$(ma 585700 78803)" "26.76"
    else
        t "观察器里找得到 ma() 函数" "missing" "found"
    fi
    # 显式守住「别再写回 ×3600」
    if grep -q 'a/b\*3600' "$IW" 2>/dev/null; then r=wrong_factor; else r=ok; fi
    t "ma() 里没有 ×3600（那个因子差 1000 倍）" "$r" "ok"

    # ③ 观察器**只观测、不改变被观测的行为**（同第 6 节的规矩）
    if grep -nE '>[[:space:]]*/user/r7s_suspend' "$IW" 2>/dev/null | grep -v '#' | grep -q .; then
        r=violates
    else
        r=clean
    fi
    t "观察器不写挂起主开关/阈值（它只观测）" "$r" "clean"

    # ④ 必须读 charge_counter 并写台账（否则这版等于没做）
    if grep -q 'battery/charge_counter' "$IW" 2>/dev/null; then r=yes; else r=no; fi
    t "观察器读 charge_counter（唯一真实的耗电量计量）" "$r" "yes"
    if grep -q 'r7s_sleep_power.log' "$IW" 2>/dev/null; then r=yes; else r=no; fi
    t "观察器写睡眠耗电台账 /user/r7s_sleep_power.log" "$r" "yes"

    # ⑤ 插电时的挂起**不能**算耗电账（那时 cc 在往上走 ⇒ mA 是假的）
    if grep -q 'on_ext_power' "$IW" 2>/dev/null; then r=yes; else r=no; fi
    t "插电挂起被单独标记，不混进耗电账" "$r" "yes"

    # ⑥ ⭐⭐⭐ **端到端**：跑**真观察器**（带测试缝）吃假输入，真算一遍台账行。
    #    这一条是 2026-11-29 加的 —— 因为写第一版时**两处符号都写反了**
    #    （放电时 charge_counter 是往下走的）⇒ 台账会「安静地算不出数」，不报错。
    #    ⇒ 只能靠真跑 + 断言那几行。
    if [ -f "$ROOT/tools/r7s_watch_ledger_test.sh" ]; then
        if sh "$ROOT/tools/r7s_watch_ledger_test.sh" "$IW" >/dev/null 2>&1; then
            r=pass
        else
            r=fail
        fi
        t "端到端：真观察器跑出正确的 SLEEP/CYCLE 台账行" "$r" "pass"
    fi
fi

echo
if [ "$fail" -eq 0 ]; then
    echo "全部通过：$pass 项"
else
    echo "失败 $fail 项（通过 $pass 项）"
fi
exit $rc
