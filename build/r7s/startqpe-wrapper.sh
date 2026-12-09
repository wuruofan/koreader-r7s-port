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
  if [ -f /user/r7s_chooser_on ] && [ "$(cat /user/r7s_last_reader 2>/dev/null)" = "koreader" ]; then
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
