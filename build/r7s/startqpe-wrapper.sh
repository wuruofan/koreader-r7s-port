#!/bin/sh
# r7s 后门 wrapper（取代 /opt/script/startqpe 软链，由部署脚本安装）
#   作用：开机先起「独立于原厂的调试后门」(telnet 2323)，再原样交给原厂脚本。
#   安装：`/opt` 本体是 **ro** 挂载 ⇒ 必须 `mount -o remount,rw /opt` → 写 → `remount,ro`
#         目标 /opt/script/startqpe（= overlay upper 的 /overlay/system/script/startqpe）
#   回退：**不要 `rm`** —— 删除会在 upper 造 whiteout，把原厂 startqpe 从 merge 视图里
#         彻底抹掉（本项目已踩过）。改为用备份字节覆盖 /opt/script/startqpe + md5 校验；
#         备份放 /user，不要往 /opt 里堆。
#   要点：① 后门必须最先起且不依赖任何原厂组件；② exec 原厂脚本保持系统行为完全不变。
MARK=/user/r7s_boot.log
echo "[$(date)] wrapper start uptime=$(cat /proc/uptime)" >>"$MARK" 2>&1

# 1) 独立后门（root shell，自带守护循环；被 kill 也会自动重起）
#
#    ⚠️ 安全：默认 **无口令**（`-l /bin/sh` ⇒ telnetd 直接给 root shell）。
#    任何同网段的人都能拿到 root ⇒ 共享 WiFi / 咖啡厅 / 酒店网络下务必处理。
#    两个可选开关（都不用改本文件）：
#      * 建 /user/r7s_backdoor.pass（内容=口令，600）⇒ 切到「校验口令」模式
#        （login 程序换成 /user/r7s_login.sh，它比对口令文件）；
#      * 建 /user/r7s_boot_telnet_off ⇒ **完全不启**这个通道。
#    ⚠️ **两个开关都只在开机时被读一次** ⇒ 建完/删掉之后必须重启才生效。
#    公开版的用户会拿到这两个开关；本项目自己的设备默认仍是无口令
#    （那是 AGENTS.md §0.1 的「唯一生命通道」，改它要先想清楚）。
TELNET_LOGIN=/bin/sh
[ -f /user/r7s_backdoor.pass ] && TELNET_LOGIN=/user/r7s_login.sh
if [ -f /user/r7s_boot_telnet_off ]; then
    echo "[$(date)] telnetd backdoor DISABLED (/user/r7s_boot_telnet_off)" >>"$MARK" 2>&1
else
    /usr/bin/setsid /bin/sh -c "while true; do /sbin/telnetd -F -l $TELNET_LOGIN -p 2323 2>/dev/null; sleep 1; done" </dev/null >/dev/null 2>&1 &
    echo "[$(date)] telnetd backdoor started (login=$TELNET_LOGIN)" >>"$MARK" 2>&1
fi

# 1b) 冷启动自证探针（v3）：每 5s 记一行 up/ep/wlan0/ip/supp/qpe/guard。
#     必须**在起守护之前**拉起，否则看不到 guard 之前的状态。
#     它不依赖 telnet，所以「重启后到底谁把链路建起来、用了多久」再也不靠人肉观察。
if [ -x /user/r7s_coldboot_probe.sh ]; then
  /usr/bin/setsid /bin/sh /user/r7s_coldboot_probe.sh </dev/null >/dev/null 2>&1 &
  echo "[$(date)] coldboot probe v3 started" >>"$MARK" 2>&1
fi

# 1c) **常驻的 USB 文件通道**（MTP responder）
#
#     为什么这不是"多余的功能"：这台机器的 USB 内核只编了 mass storage + MTP，
#     **RNDIS / NCM / ACM / OBEX / HID 全没编** ⇒ USB **永远给不了命令通道**
#     ⇒ USB 的唯一价值就是「**人能改 /user 里的文件**」。
#     而 /user 里装着我们**全部**的开机逻辑（wrapper / guard / 熔断状态文件）
#     ⇒ 它是设备失联时唯一的「人」通道。
#
#     ⛔ 为什么必须**我们自己**起（而不是靠 Qtopia）：
#       厂商的触发链是「插线 → udev(android_usb_connectable) → 通知 Qtopia →
#       用户在 Qtopia 里点确认 → start_upan → start_mtp.sh → mtp-server」。
#       而 KOReader 路径下 **Qtopia 根本不启动** ⇒ 这条链断在中间
#       ⇒ 实测（2026-12-10）`pidof mtp-server` = none ⇒ **插上 USB 也只能看到空设备**。
#       ⇒ 自己起 ⇒ 任何模式、任何故障态，插线就有文件通道。
#
#     只起 `start_mtp_server.sh`（responder），**不起** `start_mtp.sh`
#     （后者会 `rm -rf` 再重挂 gadget function + 写 UDC ⇒ 一次 USB 重新枚举；
#       而内核端本来就绑着 mtp.gs0、开机即绑 ⇒ 根本不需要）。
#
#     幂等：同一次开机只起一次（`/tmp` 标记；`/tmp` 是 tmpfs ⇒ 重启即失效）。
#     失败只记一行日志 ⇒ 绝不影响 telnetd / guard / 开机链。
#     开关：`/user/r7s_mtp_off` 存在 ⇒ 不起（公开仓用户可以关掉）。
start_mtp_responder() {
    if [ -f /user/r7s_mtp_off ]; then
        echo "[$(date)] mtp responder DISABLED (/user/r7s_mtp_off)" >>"$MARK" 2>&1
        return 0
    fi
    if [ -f /tmp/r7s_mtp_started ]; then
        echo "[$(date)] mtp responder already started this boot -> left alone" >>"$MARK" 2>&1
        return 0
    fi
    if [ ! -f /opt/script/start_mtp_server.sh ]; then
        echo "[$(date)] mtp responder: /opt/script/start_mtp_server.sh MISSING -> no USB file channel" >>"$MARK" 2>&1
        return 0
    fi
    touch /tmp/r7s_mtp_started 2>/dev/null
    /usr/bin/setsid /bin/sh /opt/script/start_mtp_server.sh </dev/null >/dev/null 2>&1 &
    echo "[$(date)] mtp responder started (USB file channel, MTP root = /user)" >>"$MARK" 2>&1
}
start_mtp_responder

# 1d) 跨重启链路熔断：**判定**（只读，这一步一个字节都不写 /user）
#
#     设计见 docs/plans/2026-12-09-cross-reboot-link-fuse-spec.md（v2）。
#
#     为什么要它：现有四层机制（shim 兜底 / telnetd 自守护 / guard 退避重起 /
#     ko_wedged 熔断）全是「本次开机内」的自愈 ⇒ 设备可以无限次重启、无限次失败，
#     每次行为一模一样。本熔断给「连续失败」一个跨重启的记忆。
#
#     四条硬约束（改这段之前先看 spec §4.3）：
#       ① **默认关**：`/user/r7s_link_fuse_on` 不存在 ⇒ 本段完全不生效
#          （行为与加这段之前逐字节一致，也不写任何状态文件）。
#       ② **只读**：判定阶段不写 `/user` —— 它是在变坏的卡（写一次 ≈1 s），
#          而建链必须在 guard 起来之后 ⇒ **写账放到 step 2c（guard 之后）**，
#          这样写卡再慢也不会推迟建链（对基线 up=21s 的影响 = 0 s）。
#       ③ **判定与 guard 模式必须原子**：保命模式必须用 --no-qpe，且保命模式
#          绝不 exec 原厂；两者由同一个 FUSE_DECISION 决定 ⇒ 不会出现
#          「guard 抢着建链 + 原厂之后起来拆链」的组合（2026-10-18 掉线总根源）。
#       ④ **失败方向偏向正常**：状态读不出/坏格式 ⇒ 当作没有历史 ⇒ **不进保命模式**。
FUSE_SWITCH=/user/r7s_link_fuse_on
FUSE_STATE=/user/r7s_link_fail.n
FUSE_OKFILE=/user/r7s_link_ok
FUSE_MARK=/user/r7s_life_mode
FUSE_ARMED=/user/r7s_link_armed
FUSE_THRESHOLD=2                      # 连续 N 次没建起链 ⇒ 下一次开机进保命模式
FUSE_LIFE_NO_NET=${R7S_FUSE_LIFE_NO_NET:-900}    # 一次都没建起链 ⇒ 到点交还原厂（秒）
FUSE_LIFE_MAX=${R7S_FUSE_LIFE_MAX:-3600}         # 保命模式硬上限（秒）
FUSE_DECISION=normal
FUSE_STREAK=0
FUSE_PREV_BID=""
FUSE_CUR_BID=""
FUSE_SUP_PID=""

# 读 <streak> <boot_id>；坏格式 ⇒ streak=0（失败方向偏向正常）
fuse_read_state() {
    _fs=""
    [ -f "$FUSE_STATE" ] && _fs=$(cat "$FUSE_STATE" 2>/dev/null)
    set -- $_fs
    if [ $# -lt 2 ]; then FUSE_STREAK=0; FUSE_PREV_BID=""; return 1; fi
    case "$1" in ''|*[!0-9]*) FUSE_STREAK=0; FUSE_PREV_BID=""; return 1 ;; esac
    FUSE_STREAK=$1
    FUSE_PREV_BID=$2
    return 0
}

# 上一次开机建没建起链？（ok 文件只认属于上一次 boot_id 的那一份）
fuse_prev_link_seen() {
    _pls=0
    [ -f "$FUSE_OKFILE" ] || return 0
    set -- $(cat "$FUSE_OKFILE" 2>/dev/null)
    if [ $# -ge 2 ] && [ "$1" = "$FUSE_PREV_BID" ]; then _pls=$2; fi
    case "$_pls" in 1) _pls=1 ;; *) _pls=0 ;; esac
}

# 本次开机建没建起链？
fuse_cur_link_seen() {
    _cls=0
    [ -f "$FUSE_OKFILE" ] || return 0
    set -- $(cat "$FUSE_OKFILE" 2>/dev/null)
    if [ $# -ge 2 ] && [ "$1" = "$FUSE_CUR_BID" ]; then _cls=$2; fi
    case "$_cls" in 1) _cls=1 ;; *) _cls=0 ;; esac
}

fuse_decide() {
    FUSE_DECISION=normal
    FUSE_STREAK=0
    FUSE_PREV_BID=""
    [ -f "$FUSE_SWITCH" ] || return 0
    # 武装条件（2026-12-11）：只有「这台机器装过机 / 曾经建起过链」才允许计数。
    #
    #   为什么要有这一条：熔断的触发条件是「连续 N 次开机没建起链」，
    #   而**新装用户最常见的失败原因恰好就是「还没配好 WiFi」** ——
    #   保命模式里**没有屏**（不 exec 原厂、不启动 KOReader）⇒ 一次误触发
    #   就是一台新机器开机黑屏 ⇒ 比「反复失败」严重得多。
    #
    #   装机时写 /user/r7s_link_armed（**装机那一下 WiFi 是好的**：整个装机流程
    #   就是靠原厂的「WiFi 传输」做的）⇒ 武装之后的所有失败都是**真回归**，
    #   不是「还没配好」。guard 第一次达成 ok 时也会补写这个文件
    #   （给早于这个机制的存量设备：它们一旦证明过自己能建链就武装）。
    #
    #   没武装 ⇒ 计数恒 0 ⇒ **熔断永远不会触发** ⇒ 失败方向偏向正常。
    #
    #   ⚠️ 没武装时**仍然把陈旧计数清零**（写 "0 <boot_id>"）：否则解除武装之前
    #   攒下的计数，会在「第一次武装」的那次开机立刻把熔断引爆 ⇒ 武装必须是
    #   一个干净的起点。
    FUSE_CUR_BID=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    if [ ! -f "$FUSE_ARMED" ]; then
        FUSE_STREAK=0
        FUSE_PREV_BID=""
        return 0
    fi
    if ! fuse_read_state; then
        # 读不出 ⇒ 没有历史 ⇒ 不进保命模式（熔断是优化，不是生命通道）
        return 0
    fi
    if [ "$FUSE_PREV_BID" != "$FUSE_CUR_BID" ]; then
        # 新的一次开机：上一次建过链 ⇒ 不算失败；否则 +1
        fuse_prev_link_seen
        if [ "$_pls" = "1" ]; then FUSE_STREAK=0; else FUSE_STREAK=$((FUSE_STREAK + 1)); fi
    fi
    # 同一 boot_id（wrapper 被手工重跑）⇒ streak 不变 ⇒ 幂等
    [ "$FUSE_STREAK" -ge "$FUSE_THRESHOLD" ] && FUSE_DECISION=life
    return 0
}
fuse_decide

# 2) WiFi 由守护接管（后台执行，绝不阻塞启动）
#    守护自己不发明 wpa_supplicant 参数，一律走厂商 run_wpa_supplicant，
#    并额外要求"能 ping 通网关"才算健康（详见 r7s_net_guard.sh 头部说明）。
#    注意：这里**不再**用 `wpa_supplicant -B -i wlan0 -D nl80211` 起实例——
#    那种参数顺序与厂商不同，等于两个进程同时拥有一个网卡，是掉线的成因之一。
#
#    **选择器这一步要跑多久，决定了 guard 该用哪个模式**（这是本次改动新增的判断）：
#      记住的选择 = koreader ⇒ Qtopia 整场都不启动 ⇒ guard 立即接管（--no-qpe）
#      记住的选择 = factory  ⇒ Qtopia 要起来 ⇒ guard 等它 + 让位（--expect-qpe）
#      没有记住的选择       ⇒ 选择器会先弹 20 秒框 ⇒ 这 20 秒里 Qtopia 还没起，
#                             用 --expect-qpe 正好（它会等 qpe，超时才接管）
#    ⇒ 关键点：**别在"要弹框"这条路上用 --no-qpe**。弹框期间 KOReader 在跑，
#    若此时让 guard 立即接管并建链，Qtopia 之后起来会认为"这条链不是它建的"
#    而拆掉它（2026-10-18 掉线的总根源，见 AGENTS.md §0.2）。
# 2026-10-26：装机时用 `wget -O` 下发会造出 **0644** 的文件（wget 不带 +x），
#   `mv` 原子替换覆盖掉旧文件后**执行位就丢了** ⇒ 下面判成「守护不可执行」
#   ⇒ 走 DEGRADED 兜底 ⇒ **开机根本没有 guard、没有监督** ⇒ 设备从此不自愈
#   （2026-10-26 真机实测：重启后 guard 根本没起，只有一次性 wifi fallback 建了链；
#    这次失联的直接后果就是「开机没有守护」）。
#   ⇒ 改成：**文件在就补执行位**，再走正常路径起；真缺失才退化。
if [ -f /user/r7s_net_guard.sh ] && [ ! -x /user/r7s_net_guard.sh ]; then
  chmod +x /user/r7s_net_guard.sh 2>/dev/null
  echo "[$(date)] net guard was not executable -> chmod +x (deployed via wget)" >>"$MARK" 2>&1
fi
if [ -x /user/r7s_net_guard.sh ]; then
  # 自愈（v5.1，按评审修订）：
  #   - 退避 1→2→4→…→300s 封顶。原来"5 次后彻底放弃"与"WiFi 自愈是唯一安全网"矛盾；
  #   - 只在状态变化/每 10 次时写一行日志，避免刷 flash；
  #   - rc=0 不重起（= guard 侧确认锁里已有真守护，本进程正常让位）；
  #   - 模式显式传给 guard：厂商路径 --expect-qpe（等 qpe + 让位）。
  #     选择器路径传 --no-qpe（否则空等 120+180s 才有网）——
  #     所以先按 marker 判断走哪条，marker 不存在时行为与旧版完全一致。
  if [ "$FUSE_DECISION" = life ]; then
    # 保命模式：本次开机**不 exec 原厂** ⇒ Qtopia 不会起来 ⇒ guard 不必等它，直接接管。
    # ⛔ 这一支与下面的「进保命模式」分支必须由同一个变量决定（见 1c 的约束③）：
    #    出现「--no-qpe + 又 exec 原厂」＝ guard 抢链、原厂拆链 ⇒ telnet 断。
    GUARD_MODE=--no-qpe
  elif [ -f /user/r7s_chooser_on ] && [ "$(cat /user/r7s_last_reader 2>/dev/null)" = "koreader" ]; then
    # 记住的就是 KOReader ⇒ 本次开机不进 Qtopia ⇒ 立即接管，别空等。
    GUARD_MODE=--no-qpe
  else
    # 其余两种（记住 factory / 没记住，要弹框）都可能让 Qtopia 起来 ⇒ 等它 + 让位。
    GUARD_MODE=--expect-qpe
  fi
  /usr/bin/setsid /bin/sh -c '
    mode="$1"; shift
    n=0; b=1
    while true; do
      /bin/sh /user/r7s_net_guard.sh "$mode" "$@"
      rc=$?
      [ "$rc" = 0 ] && break
      n=$((n + 1))
      if [ $n -le 3 ] || [ $((n % 10)) -eq 0 ]; then
        echo "[$(date)] net guard died rc=$rc (restart #$n, backoff ${b}s)" >>/user/r7s_boot.log
      fi
      sleep $b
      b=$((b * 2))
      [ $b -gt 300 ] && b=300
    done
  ' _ "$GUARD_MODE" </dev/null >/dev/null 2>&1 &
  FUSE_SUP_PID=$!
  echo "[$(date)] net guard started (supervised, $GUARD_MODE)" >>"$MARK" 2>&1
else
  # 兜底：守护**缺失或不可执行**时用厂商脚本一次性拉起（只保证开机那一刻有网，
  #       之后无人修 —— 所以装机必须 chmod +x，见 spec §5.3）。
  (
    cd /opt/image 2>/dev/null && . ./run_env 2>/dev/null
    [ -f /bin/get_epd_update_type ] && . /bin/get_epd_update_type
    /opt/script/ins_wifi_mod
    /opt/script/run_wpa_supplicant /home/wpa_supplicant.conf
    sleep 6
    /opt/script/dhcp.sh
    echo "[$(date)] wifi fallback: $(ifconfig wlan0 2>/dev/null | grep 'inet addr')" >>"$MARK" 2>&1
  ) </dev/null >>"$MARK" 2>&1 &
  echo "[$(date)] net guard missing/not executable -> DEGRADED fallback (no supervision)" >>"$MARK" 2>&1
fi

# 2c) 跨重启链路熔断：**写账** + 保命模式（guard 已经起来 ⇒ 写卡再慢也不推迟建链）
#
#     设计见 docs/plans/2026-12-09-cross-reboot-link-fuse-spec.md §4.3–4.5。
#     这里的三个动作各自独立、任何一个失败都不许挡住后面的步骤：
#       ① 写账：把本次的 streak 落盘（**只有 wrapper 写这个文件 ⇒ 不需要锁**）
#       ② 保命模式：只起 telnetd + guard + MTP，**不 exec 原厂、不进选择器**
#       ③ 有界交还：到点还没链路 ⇒ 把设备交还给人（原厂界面 + MTP + 人工连 WiFi）
fuse_account() {
    [ -f "$FUSE_SWITCH" ] || return 0
    [ -n "$FUSE_CUR_BID" ] || return 0
    [ "$FUSE_PREV_BID" = "$FUSE_CUR_BID" ] && return 0     # 同一次开机 ⇒ 不重复记账
    printf '%s %s\n' "$FUSE_STREAK" "$FUSE_CUR_BID" >"$FUSE_STATE.tmp" 2>/dev/null || return 0
    mv -f "$FUSE_STATE.tmp" "$FUSE_STATE" 2>/dev/null || return 0
    echo "[$(date)] fuse: streak=$FUSE_STREAK recorded (boot_id=$FUSE_CUR_BID)" >>"$MARK" 2>&1
}

# 保命模式里唯一的人工通道：MTP。
#   内核端（mtp.gs0）开机就绑好了，但「主机看得见文件」靠的是**用户态** responder
#   `mtp-server /user`（由 /opt/script/start_mtp_server.sh 起）⇒ 不 exec 原厂它就不会自己起来
#   ⇒ 补这一条，否则「USB 改 /user」这条退路在保命模式里**根本不存在**。
#
#   2026-12-10 真机核实（脚本原文已拉回比对）：
#     · 脚本内容 = export MTP_ROOT_DIR=/user + 一个 `if [ -f /config/usb_gadget/g1/os_desc/use ]`
#       的门卫（该文件**存在** ⇒ 分支是活的）⇒ 里面 `killall -9 mtp-server; mtp-server $MTP_ROOT_DIR`。
#     · `/bin/mtp-server` 是软链（→ /opt/image/opt/Qtopia/bin/mtp-server）⇒ **默认 PATH 就能解析**
#       ⇒ **不需要 source run_env**（别学降级分支那套 . ./run_env，多余且会多一次 fork）。
#     · `mtp-server` 在脚本里是**前台**跑的 ⇒ **setsid + & 是必须的**：
#       wrapper 是 rcS 的最后一行，卡在这里＝开机链停在那（比不装还糟）。
#     · ⛔ **不要调 `/opt/script/start_mtp.sh`**：它会 `rm -rf` 再重挂 gadget function + `mount -a`
#       + 写 UDC ⇒ 那是一次 USB 重新枚举；内核端本来就好好的 ⇒ 不必要的风险。
#
#   ⚠ 现在这层是**常驻**的（step 1c 就起了，熔断之前）⇒ 保命模式里它多半已经在跑
#   ⇒ 这里再调一次是幂等空操作；保留这一行是为了「万一 step 1c 那次没成功」还能补一次。
fuse_start_mtp() {
    start_mtp_responder
    if [ -f /opt/script/start_mtp_server.sh ]; then
        echo "[$(date)] life mode: USB file channel available (MTP root = /user -> USB can edit it)" >>"$MARK" 2>&1
    else
        echo "[$(date)] life mode: /opt/script/start_mtp_server.sh MISSING -> NO USB file channel in life mode" >>"$MARK" 2>&1
    fi
}

# 交还前先停 guard：guard 是用 --no-qpe 起的 ⇒ 它抢的链会被后来的 Qtopia 当成
# 「不是它建的」拆掉 ⇒ telnet 又断（2026-10-18 的机制）。停掉 ⇒ 原厂拿到干净的网络。
#
# ⚠️ 顺序：先等 guard 真的起来（它起来才会写 /var/run/r7s_net_guard.pid），
#    再停监督链、再停 guard 本体。
#    反过来（监督链刚 fork 出来、还没跑到 guard 就被杀）会留下一个「监督链没了、
#    guard 也没起」的空档 —— 那种情况下设备既没有自愈、又要交给原厂 ⇒ 最糟。
fuse_stop_guard() {
    _wi=0
    while [ $_wi -lt 5 ]; do
        [ -f /var/run/r7s_net_guard.pid ] && break
        sleep 1
        _wi=$((_wi + 1))
    done
    [ -n "$FUSE_SUP_PID" ] && kill "$FUSE_SUP_PID" 2>/dev/null
    _gp=""
    [ -f /var/run/r7s_net_guard.pid ] && _gp=$(cat /var/run/r7s_net_guard.pid 2>/dev/null)
    case "$_gp" in ''|*[!0-9]*) _gp="" ;; esac
    [ -n "$_gp" ] && kill -9 "$_gp" 2>/dev/null
    echo "[$(date)] life mode: guard stopped (supervisor=$FUSE_SUP_PID guard=$_gp waited=${_wi}s)" >>"$MARK" 2>&1
}

# 保命模式的等待与交还（spec §4.5）。
#   退出条件一：guard 达成 ok ⇒ 它删掉标记 ⇒ 链路已恢复 ⇒ 结束（本次开机仍是最小模式，
#              **下次开机**回正常路径；现在就 exec 原厂会有拆链风险）。
#   退出条件二：一次都没建起链且超过 FUSE_LIFE_NO_NET，或超过硬上限 FUSE_LIFE_MAX
#              ⇒ 交还：停 guard + 清零计数 + 删标记 + exec 原厂（人接管）。
fuse_life_wait() {
    while [ -f "$FUSE_MARK" ]; do
        _fu=$(cut -d. -f1 /proc/uptime 2>/dev/null)
        case "$_fu" in ''|*[!0-9]*) _fu=0 ;; esac
        fuse_cur_link_seen
        if [ "$_cls" = "1" ]; then
            # 链路建起来了 ⇒ 不急，等 guard 攒满 ok（它会删标记）
            [ "$_fu" -ge "$FUSE_LIFE_MAX" ] && break
        else
            # 一次都没建起来 ⇒ 到点就交还给人
            [ "$_fu" -ge "$FUSE_LIFE_NO_NET" ] && break
        fi
        sleep 15
    done
    if [ -f "$FUSE_MARK" ]; then
        # 先停 guard（日志先写「停掉了」），再写「交还」⇒ 日志的先后顺序就是事实的先后顺序。
        fuse_stop_guard
        echo "[$(date)] life mode: timeout -> handing the device back to the factory" >>"$MARK" 2>&1
        printf '0 %s\n' "$FUSE_CUR_BID" >"$FUSE_STATE.tmp" 2>/dev/null && mv -f "$FUSE_STATE.tmp" "$FUSE_STATE" 2>/dev/null
        rm -f "$FUSE_MARK" 2>/dev/null
        exec /opt/script/startqpe_guowen_v6
    fi
    echo "[$(date)] life mode: link recovered -> the normal path returns on the NEXT boot" >>"$MARK" 2>&1
    while true; do sleep 3600; done
}

if [ -f "$FUSE_SWITCH" ]; then
    fuse_account
    if [ "$FUSE_DECISION" = life ]; then
        echo "[$(date)] life mode: link fuse tripped (streak=$FUSE_STREAK), telnetd+guard only" >>"$MARK" 2>&1
        printf '%s\n' "$FUSE_CUR_BID" >"$FUSE_MARK.tmp" 2>/dev/null && mv -f "$FUSE_MARK.tmp" "$FUSE_MARK" 2>/dev/null
        fuse_start_mtp
        fuse_life_wait
        # fuse_life_wait 不会返回（要么 exec 原厂，要么永久停住）；下面只是兜底，
        # 绝不能让保命模式一路落到选择器/exec 原厂（那正是 2026-10-18 掉线的形状）。
        echo "[$(date)] life mode: parking (unexpected fallthrough)" >>"$MARK" 2>&1
        while true; do sleep 3600; done
    fi
fi

# 2b) 掐掉开机进度条 —— **只掐进 KOReader 的那两条路**，原厂路径完全不动。
#
#     rcS:69 是 `$SCRIPT_DIR/boot_progress &`：后台跑 progress.sh，每 1 秒画一段，
#     共 SEG 段。几何来自 /opt/image/opt/Qtopia/etc/boot_refresh_times = 10X1560Y995W40H600
#     ⇒ 物理矩形 x∈[1560,1600]、y 从 995 往上 600，10 段每段 60 高；
#     按 lx=py / ly=px 转到竖屏，就是「屏幕 84% 高度处偏右的一条横杠」。
#
#     为什么要掐（2026-10-21 实测）：KOReader 首帧是全屏刷新，本来能把已经画上的
#     段盖掉（开机 logo 就被盖得干干净净）。但 progress.sh 是并发的，**首帧之后**
#     画的段会直接落在 KOReader 的页面上 —— 屏幕上就留下一条黑杠，直到下次整屏
#     刷新才消失。wrapper 在 uptime≈7s 起来、KOReader 首帧≈10s，而进度条要画到
#     ≈13s，正好错开在这条缝里。
#
#     掐法：杀掉**真正画屏的那个进程**，并等它真的没了。
#
#     ⚠ 这里踩过一个坑：最初只 `kill $(pidof progress.sh)`，以为杀掉壳就完了。
#     实际上在 B300 机型上 progress.sh 里根本没循环 —— 它 `source
#     /bin/get_epd_update_type` 后命中 `IS_B300=1` 分支，直接
#     `exec /eink_test_b300 -f ... "X:Y:W:H:STEP:INTERVAL" 0` 然后 `exit 0`。
#     整条分段动画是 eink_test_b300 一个 C 进程内部跑完的，而且 **SIGTERM 不向
#     子进程传播**（设备实测：`sh -c 'sleep 45' &` 杀掉父 shell 后 sleep 仍在，
#     变孤儿）。所以壳死了、动画照画，日志里还写着 "extra wait 0s" —— 假的。
#     ⇒ 残留黑块（照片实测 185x43 ≈ 3 段 × 60x40）就是这么来的。
#
#     现在两个都杀，并且以 **eink_test_b300 消失**为真正的完成条件。最多等 3 秒，
#     等不到也不等了 —— 进程已经收不到新的绘制指令。
stop_boot_progress() {
  rm -f /tmp/boot_progress
  _p="$(pidof progress.sh 2>/dev/null) $(pidof eink_test_b300 2>/dev/null)"
  [ -n "$(pidof progress.sh 2>/dev/null)" ] && kill $(pidof progress.sh 2>/dev/null) 2>/dev/null
  [ -n "$(pidof eink_test_b300 2>/dev/null)" ] && kill $(pidof eink_test_b300 2>/dev/null) 2>/dev/null
  _i=0
  while [ $_i -lt 3 ]; do
    [ -z "$(pidof progress.sh 2>/dev/null)" ] &&
      [ -z "$(pidof eink_test_b300 2>/dev/null)" ] && break
    sleep 1
    _i=$((_i + 1))
  done
  echo "[$(date)] boot progress stopped (pids=[$_p], extra wait ${_i}s)" >>"$MARK" 2>&1
}

# 3) 开机选择器（新增，默认不启用）
#
#    四道闸，任何一道都能独立回到原厂：
#      闸 1  telnetd 与 guard 都已在上面 setsid 起，与前台无父子依赖。
#            选择器卡死 / 黑屏 / 挂死都不影响 2323 与 WiFi。
#      闸 2  marker 开关：只在 /user/r7s_chooser_on 存在时启用。删文件即回原厂，
#            而删文件通过 telnet 或 MTP 都能做 —— 设备上永远有一条撤销路径。
#      闸 3  20 s 超时默认原厂（在 r7s-chooser.lua 里实现）。
#      闸 4  连续失败计数：chooser_attempt 累加；连续 3 次没能进书架
#            → 自动删掉 marker，此后开机直接进原厂。
#
#    **不区分退出码**：选 KOReader 时 KOReader 不退出（弹完框继续 init 进书架），
#    所以它一旦返回到 wrapper，只有三种可能 —— 选了原厂 / 超时 / 崩了。
#    三种都该回原厂。零重启、零分支。
#    闸 5  卡死熔断：ko-watch 连续重启 3 次后会 touch /user/r7s_ko_wedged。
#          那个标记必须在这里被读 —— 否则"熔断"只是不再重启，下次开机照样
#          进一个起不来的 KOReader，用户连原厂界面都回不去，等于把设备锁死。
#          标记存在 ⇒ 跳过选择器，直接进原厂。人工确认修复后 rm 掉即可。
if [ -f /user/r7s_ko_wedged ]; then
  echo "[$(date)] WEDGED marker present -> skipping chooser, KOReader will not auto-start" >>"$MARK" 2>&1
  echo "[$(date)]   (fix it, then: rm /user/r7s_ko_wedged)" >>"$MARK" 2>&1
elif [ -f /user/r7s_chooser_on ] && [ -x /user/koreader/koreader-launch.sh ]; then
  # 「记住上次选择」：/user/r7s_last_reader 里是 koreader 或 factory。
  #
  # 这一步是"问不问"的开关，与"选哪个"分开存，是为了让「每次都问」与
  # 「记住」成为同一个开关的两档，而不是两个开关：
  #   marker 在 + last_reader 无 ⇒ 弹框（首次），用户选完写盘
  #   marker 在 + last_reader=koreader ⇒ 不问，直接进 KOReader
  #   marker 在 + last_reader=factory  ⇒ 不问，直接进原厂
  #   marker 不在 ⇒ 直接进原厂（闸 2 的语义，不变）
  # ⇒ 想恢复"每次开机都问"：rm /user/r7s_last_reader（一条 telnet 命令）。
  LAST="$(cat /user/r7s_last_reader 2>/dev/null)"
  case "$LAST" in
    koreader|factory) ;;
    *) LAST="" ;;
  esac

  if [ "$LAST" = "koreader" ]; then
    # 记住的是 KOReader ⇒ 跳过选择器，直接起 KOReader（Qtopia 不会起来）。
    # 注意这里**不**带 --r7s-chooser：没有框要弹。
    echo "[$(date)] remembered choice = koreader -> starting KOReader directly" >>"$MARK" 2>&1
    rm -f /user/r7s_chooser_ok
    stop_boot_progress
    /user/koreader/koreader-launch.sh
    echo "[$(date)] KOReader returned rc=$?, handing over to factory" >>"$MARK" 2>&1
  elif [ "$LAST" = "factory" ]; then
    # 记住的是原厂 ⇒ 跳过选择器，直接 exec 原厂（第 5 步）。
    echo "[$(date)] remembered choice = factory -> skipping chooser" >>"$MARK" 2>&1
  else
    # 没有记住的选择 ⇒ 弹框问一次。
    N=$(($(cat /user/chooser_attempt 2>/dev/null) + 1))
    echo "$N" >/user/chooser_attempt
    echo "[$(date)] chooser attempt #$N (no remembered choice)" >>"$MARK" 2>&1

    # 清掉上一轮的"成功"标记。lua 侧成功进书架时会写它；
    # 缺失或过期 ⇒ 这次没进成，闸 4 计数该 +1 了。
    rm -f /user/r7s_chooser_ok

    # 弹框前也要掐进度条：否则那一段黑杠会画到选择框旁边。
    stop_boot_progress
    /user/koreader/koreader-launch.sh --r7s-chooser
    echo "[$(date)] chooser returned rc=$?, handing over to factory" >>"$MARK" 2>&1

    if [ -f /user/r7s_chooser_ok ]; then
      echo 0 >/user/chooser_attempt
    elif [ "$N" -ge 3 ]; then
      rm -f /user/r7s_chooser_on
      echo "[$(date)] chooser DISABLED after $N failed attempts" >>"$MARK" 2>&1
    fi
  fi
fi

# 4) 清理 KOReader 卡死重启计数。
#
#    ko-watch.sh 在 D 状态卡死时会 reboot，代价是 /tmp 全清（它在 tmpfs）。
#    所以每次进 KOReader 都把计数清零：只要 KOReader 真的起来了，上一次卡死就是
#    偶发，熔断不该留着。反过来，若 KOReader 一启动就卡死，wrapper 根本走不到
#    下一行，计数会一直涨，到 3 次 ko-watch 自己不再重启。
#
#    这里覆盖的是"没走 chooser"与"chooser 返回原厂/超时"两条路径。**选 KOReader 那条
#    走不到这里** —— koreader-launch.sh 不返回。那个分支的清零由 r7s-chooser.lua 的
#    mark_ok() 负责（同理也清 chooser_attempt，否则闸 4 会退化）。改这里时两边一起看。
[ -f /user/r7s_ko_reboot_count ] && echo 0 >/user/r7s_ko_reboot_count

# 4b) 交给原厂之前，先把**还活着的 KOReader** 清掉。
#
#     为什么：wrapper 只管得住自己拉起的那一个。手动起的（telnet 里直接跑
#     koreader-launch.sh）不在链上：它会一直开着 /dev/input/event3，又因为
#     KO_DONT_GRAB_INPUT 根本不抓 ⇒ 同一个点击原厂和 KOReader 都会响应。
#     2026-10-23 实测就是一个这样的孤儿 reader.lua（pid 11060）：
#     手动起、没 setsid ⇒ telnet 会话一断就被 init 收养 ⇒ 活过了整场交接，
#     于是"退到原生系统"之后原厂界面点右上角，KOReader 的菜单照样弹出来。
#
#     正常路径下这里是**空操作**：刚退出的那个 reader.lua 已经没了，
#     而 koreader-launch.sh 的单实例闸本来就不允许第二个起来。
#     拦的是"绕过 wrapper 手动起"的那条缝。
#
#     为什么用 kill -9：这里要的是"交接前必须干净"，不是"优雅退出"。
#     真卡在 D 状态的那个本来就杀不掉（那是 ko-watch 的活）。
for p in /proc/[0-9]*; do
    # glob 没匹配到时 shell 会把模式原样留下来，这一句把它挡掉
    [ -f "$p/cmdline" ] || continue
    case "$(tr '\0' ' ' 2>/dev/null <"$p/cmdline")" in
        *reader.lua*)
            echo "[$(date)] stray KOReader ${p#/proc/} still alive -> killing before handover to factory" >>"$MARK" 2>&1
            kill -9 "${p#/proc/}" 2>/dev/null
            ;;
    esac
done

# 5) 原样交给原厂（UI / 网络 / 挂载等一切不变）
exec /opt/script/startqpe_guowen_v6
