#!/bin/sh
# R7s 设备回来后的「单实例」恢复脚本（在设备上执行）
#
# ⚠️ 为什么需要它（2026-10-24 踩的坑）：
#   我连着发了两次 `setsid strace ... startqpe_guowen_v6`，
#   结果起了**两个 qpe 家族**（两个 qpe / 两个 wifidevicecontroller / 两个 bookreader）
#   ⇒ 两个 bookreader 同时往 disp 图层提交图像 ⇒ 内核 e-ink worker 可能卡死
#      （已知现象：dmesg 每 104 ms 刷 "Has image to be processed"，进程双双 D 状态，
#        kill 无效，**只能断电重启**）
#   ⇒ 恢复要点：**先全杀，再只起一个**；绝不能"再起一个补上"。
#
# 用法（在设备 telnet 里）: sh /user/r7s_recover_single_qpe.sh

echo "== 1) 杀掉所有 qpe 家族 + 所有 strace =="
for c in qpe qpeservice bookreader quicklauncher obooktrackdrawer wifidevicecontr qpeentry; do
    for p in /proc/[0-9]*; do
        [ "$(cat $p/comm 2>/dev/null)" = "$c" ] && kill -9 "${p#/proc/}" 2>/dev/null
    done
done
for p in /proc/[0-9]*; do
    case "$(tr '\0' ' ' <"$p/cmdline" 2>/dev/null)" in
        *strace*startqpe*) kill -9 "${p#/proc/}" 2>/dev/null ;;
    esac
done
sleep 3
echo "  剩余 qpe 家族："
for c in qpe qpeservice bookreader quicklauncher obooktrackdrawer wifidevicecontr qpeentry; do
    for p in /proc/[0-9]*; do
        [ "$(cat $p/comm 2>/dev/null)" = "$c" ] && echo "    $c ${p#/proc/}"
    done
done

echo "== 2) 只起一个 qpe（挂 verbose strace，完整 argv）=="
cd /opt/image && . ./run_env >/dev/null 2>&1
cd /
setsid strace -f -v -e trace=execve -o /user/qpe5.strace \
    /opt/script/startqpe_guowen_v6 > /user/qpe_restart5.log 2>&1 &
sleep 30

echo "== 3) 确认单实例 =="
for c in qpe qpeservice bookreader quicklauncher obooktrackdrawer wifidevicecontr qpeentry; do
    n=0
    for p in /proc/[0-9]*; do
        [ "$(cat $p/comm 2>/dev/null)" = "$c" ] && n=$((n+1))
    done
    echo "  $c x$n"
done
echo "== 4) 链路 =="
cat /sys/class/net/wlan0/carrier 2>/dev/null
ifconfig wlan0 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/ip=\1/p'
wpa_cli -i wlan0 status 2>/dev/null | grep -E "^(ssid|ip_address)="
