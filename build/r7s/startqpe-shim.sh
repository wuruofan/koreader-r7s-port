#!/bin/sh
# r7s 开机 shim —— 装在 /opt/script/startqpe，真正的 wrapper 放 /user/r7s_startqpe.sh
#
# 为什么要有这一层（2026-12-08）：
#   /opt/script/startqpe **就是启动 telnetd 的那个文件**（/etc/init.d/rcS:134，
#   而且它是 rcS 的最后一行 ⇒ 后面再没有别的东西会起来）。
#   它一旦解析失败 ⇒ 一个字节都不执行 ⇒ telnetd、guard、WiFi 全没有
#   ⇒ 设备失联。而这台机器**没有第二条命令通道**（USB 只编了 mass storage + MTP，
#   给不了任何命令），⇒ 只能人到设备跟前物理处理，甚至要重刷。
#
#   ⇒ 把「逻辑」放到可写分区 /user，/opt 这里只留一个**极小**的壳：
#     正常路径：exec /bin/sh /user/r7s_startqpe.sh（行为与直接把 wrapper 放这里一样）
#     兜底路径：wrapper 缺失/为空/解析不过 ⇒ 壳自己起 guard（建链）+ telnetd（通道）
#                ⇒ **设备仍然可达**，可以从 telnet 进去把 wrapper 修好。
#
#   ⚠️ 兜底路径**必须同时起 guard**：telnet 是网络服务，没有 wlan0 就连不上 ——
#      只起 telnetd 等于没起通道。（两段式说明里最容易漏的一环。）
#
#   兜底时用 --no-qpe：wrapper 没跑起来 ⇒ 原厂脚本也不会跑 ⇒ Qtopia 不会起来
#   ⇒ guard 没有理由等它，直接接管建链。
#
# 不变量（改这个文件时一起看）：
#   I-a  正常路径只做一件事：exec 真正的 wrapper。**不要**在 exec 之前起任何
#        长期进程（会和 wrapper 里的 telnetd / guard 抢）。
#   I-b  壳里任何一条命令失败都不能让壳「安静退出」——那等于没装。
#        所以兜底路径最后是 while true; do sleep 3600; done。
#   I-c  /user 必须在 wrapper 之前挂好（实测：wrapper 现在就能读 /user，
#        所以这一点成立 —— 见 docs/07-hardware/SPEC-boot-sequence.md）。
#
# 回退：/opt/script/startqpe.bak = 上一版 wrapper（字节覆盖，不要 rm）。
MARK=/user/r7s_boot.log

if [ -s /user/r7s_startqpe.sh ] && /bin/sh -n /user/r7s_startqpe.sh 2>/dev/null; then
    echo "[$(date)] startqpe shim: exec /user/r7s_startqpe.sh uptime=$(cat /proc/uptime)" >>"$MARK" 2>&1
    exec /bin/sh /user/r7s_startqpe.sh
fi

# --------------------------------------------------------------------------- #
# 兜底：wrapper 坏了，但设备必须还能连上（guard 建链 + telnetd 开通道）
# --------------------------------------------------------------------------- #
echo "[$(date)] startqpe shim: /user/r7s_startqpe.sh missing/empty/unparsable -> RESCUE mode" >>"$MARK" 2>&1

TELNET_LOGIN=/bin/sh
[ -f /user/r7s_backdoor.pass ] && TELNET_LOGIN=/user/r7s_login.sh
if [ -f /user/r7s_boot_telnet_off ]; then
    echo "[$(date)] rescue: telnetd backdoor DISABLED (/user/r7s_boot_telnet_off)" >>"$MARK" 2>&1
else
    /usr/bin/setsid /bin/sh -c "while true; do /sbin/telnetd -F -l $TELNET_LOGIN -p 2323 2>/dev/null; sleep 1; done" </dev/null >/dev/null 2>&1 &
    echo "[$(date)] rescue: telnetd started (login=$TELNET_LOGIN)" >>"$MARK" 2>&1
fi

# ---- 守护：两条退化路径都要覆盖（与 wrapper 同款）------------------------------
# ① 守护文件在但**没有执行位** ⇒ 补 +x 再起。
#    （2026-10-26 实测：`wget -O` 下发会造出 0644 的文件 ⇒ 开机时判成「不可执行」
#      ⇒ 走退化分支 ⇒ 开机根本没有守护、没有监督 ⇒ 设备从此不自愈。
#      这正是兜底最该生效的场景，**只起 telnetd 是不够的**：没有 wlan0 就连不上。）
if [ -f /user/r7s_net_guard.sh ] && [ ! -x /user/r7s_net_guard.sh ]; then
    chmod +x /user/r7s_net_guard.sh 2>/dev/null
    echo "[$(date)] rescue: net guard was not executable -> chmod +x" >>"$MARK" 2>&1
fi

if [ -x /user/r7s_net_guard.sh ]; then
    # 监督链与 wrapper 里同款（mode 作为 argv[1] 字面传入），裸 guard 死了没人重启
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
    ' _ --no-qpe </dev/null >/dev/null 2>&1 &
    echo "[$(date)] rescue: net guard started (supervised, --no-qpe)" >>"$MARK" 2>&1
elif [ -f /opt/script/ins_wifi_mod ]; then
    # ② 守护**缺失** ⇒ 退到厂商脚本的一次性建链（与 wrapper 的兜底分支逐行同款）：
    #    只保证开机这一刻有网，**之后无人修** ⇒ 但有网才有 telnet，
    #    有 telnet 才进得来把 wrapper 修好 ⇒ 这条退化是兜底的最后一环。
    (
        cd /opt/image 2>/dev/null && . ./run_env 2>/dev/null
        [ -f /bin/get_epd_update_type ] && . /bin/get_epd_update_type
        /opt/script/ins_wifi_mod
        /opt/script/run_wpa_supplicant /home/wpa_supplicant.conf
        sleep 6
        /opt/script/dhcp.sh
        echo "[$(date)] rescue wifi fallback: $(ifconfig wlan0 2>/dev/null | grep 'inet addr')" >>"$MARK" 2>&1
    ) </dev/null >>"$MARK" 2>&1 &
    echo "[$(date)] rescue: net guard missing -> vendor one-shot link fallback" >>"$MARK" 2>&1
else
    echo "[$(date)] rescue: net guard missing and no vendor wifi scripts -> no wifi, telnet only" >>"$MARK" 2>&1
fi

# I-b：壳不能安静退出（rcS 之后没有别的进程接手）
while true; do sleep 3600; done
