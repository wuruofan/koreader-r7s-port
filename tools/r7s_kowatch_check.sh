#!/bin/sh
# 离线验证 ko-watch 的熔断逻辑（不碰真设备、不 reboot）
#
# ko-watch 在 KOReader 卡死时会 /sbin/reboot。那是这台设备上唯一能落地的恢复
# 动作（D 状态杀不掉），但也是最不该靠设备试错验证的一条 —— 重启一次的代价
# 是 telnet 断、上下文全丢。所以熔断逻辑必须在这里离线证明，而不是在设备上撞。
#
# 用法：sh tools/r7s_kowatch_check.sh   （在任何机器上都能跑）
CNT=/tmp/kow_cnt
MAX=3
rc=0

read_count() {
    c=$(cat "$CNT" 2>/dev/null)
    case "$c" in ''|*[!0-9]*) echo 0 ;; *) echo "$c" ;; esac
}
decide() {  # $1=current
    [ "$1" -ge "$MAX" ] && echo FUSE || echo GO
}
t() {
    if [ "$2" = "$3" ]; then printf '  ok    %s\n' "$1"
    else printf '  FAIL  %s (got %s want %s)\n' "$1" "$2" "$3"; rc=1; fi
}
# tge: "至少一次命中"就通过。用于 grep -c 校验 —— 注释里也会提到这些字符串，
# 要求恰好等于 1 是把注释当成违反项，那种校验会逼着人删掉解释。
tge() {
    if [ "${2:-0}" -ge 1 ] 2>/dev/null; then printf '  ok    %s (%s)\n' "$1" "$2"
    else printf '  FAIL  %s (got %s want >=1)\n' "$1" "$2"; rc=1; fi
}

echo "1) 熔断推进"
: > $CNT
t "count=0 -> GO"        "$(decide $(read_count))" "GO"
t "count=1 -> GO"        "$(decide $(read_count 2>/dev/null; echo 1))" "GO"
t "count=2 -> GO"        "$(decide 2)" "GO"
t "count=3 -> FUSE"      "$(decide 3)" "FUSE"
t "count=9 -> FUSE"      "$(decide 9)" "FUSE"

echo "2) 非数字输入被守卫"
echo "garbage" > $CNT
t "count='garbage' -> 0" "$(read_count)" "0"
: > $CNT
t "count=missing -> 0"   "$(read_count)" "0"
echo "-1" > $CNT
t "count=-1 -> -1(guard only rejects non-digit)" "$(read_count)" "0"

echo "3) wrapper 清零语句存在且在 exec 之前"
W=build/r7s/startqpe-wrapper.sh
z=$(grep -n 'r7s_ko_reboot_count.*echo 0' "$W" | cut -d: -f1 | head -1)
x=$(grep -n 'exec /opt/script/startqpe_guowen_v6' "$W" | tail -1 | cut -d: -f1)
if [ -n "$z" ] && [ -n "$x" ] && [ "$z" -lt "$x" ]; then
  t "clear (line $z) precedes exec (line $x)" ok ok
else
  t "clear before exec" "${z:-none}/${x:-none}" "z<x"
fi

echo "4) action 默认是 snapshot（不会误重启）"
t "default ACTION" "$(grep -oE 'ACTION=\$\{4:-[a-z]*\}' build/r7s/koreader-port/ko-watch.sh)" "ACTION=\${4:-snapshot}"

echo "5) 误判防线：连中次数默认 3 且可覆盖"
t "default HITS" "$(grep -oE 'HITS=\$\{5:-\$\{R7S_KO_HITS:-[0-9]+\}\}' build/r7s/koreader-port/ko-watch.sh)" 'HITS=${5:-${R7S_KO_HITS:-3}}'
t "hit test uses \$HITS" "$(grep -c 'hit -ge "\$HITS"' build/r7s/koreader-port/ko-watch.sh)" "1"

echo "6) 看护真的被接上（部署前最容易漏的一步）"
L=build/r7s/koreader-launch.sh
tge "launch arms ko-watch" "$(grep -c 'ko-watch.sh "\$\$"' "$L")"
tge "watcher is setsid'd" "$(grep -c 'setsid sh /user/ko-watch.sh' "$L")"
t "default watch action is reboot" "$(grep -oE 'KO_WATCH_ACTION:-[a-z]+' "$L" | head -1)" "KO_WATCH_ACTION:-reboot"
tge "grace clears fuse count" "$(grep -c 'echo 0 >/user/r7s_ko_reboot_count' "$L")"

echo "7) 熔断的另一半：标记必须有人读"
tge "launch refuses when wedged" "$(grep -c 'KO_IGNORE_WEDGED' "$L")"
tge "wrapper skips chooser when wedged" "$(grep -c 'WEDGED marker present' build/r7s/startqpe-wrapper.sh)"

# 拒绝路径不该有副作用：被熔断拦下的那次启动不能再拉起 watcher。
# 2026-10-20 实机顺序反了 —— 先打印 "ko-watch armed"，再打印拒绝。
w=$(grep -n 'r7s_ko_wedged' "$L" | head -1 | cut -d: -f1)
a=$(grep -n 'ko-watch.sh "\$\$"' "$L" | head -1 | cut -d: -f1)
if [ -n "$w" ] && [ -n "$a" ] && [ "$w" -lt "$a" ]; then
  t "wedged check (line $w) precedes arm (line $a)" ok ok
else
  t "wedged check before arm" "${w:-none}/${a:-none}" "w<a"
fi

echo "8) 第二条件：心跳（2026-11-02）"
KW=build/r7s/koreader-port/ko-watch.sh
KP=build/r7s/koreader-port/r7s-buffer-restore-patch.lua
t "BEAT file default" "$(grep -oE 'BEAT=\$\{R7S_KO_BEAT_FILE:-/tmp/r7s_ko_beat\}' $KW)" 'BEAT=${R7S_KO_BEAT_FILE:-/tmp/r7s_ko_beat}'
t "BEAT_STALE default" "$(grep -oE 'BEAT_STALE=\$\{R7S_KO_BEAT_STALE:-[0-9]+\}' $KW)" 'BEAT_STALE=${R7S_KO_BEAT_STALE:-6}'
tge "patch writes the heartbeat file" "$(grep -c 'r7s_ko_beat' $KP)"
tge "heartbeat written on every main-loop turn" "$(grep -c 'beat()' $KP)"

echo "9) 行为测试：真跑判据（不是 grep 断言）"
BF=/tmp/kow_beat_test
SC="0 0x5 0x406 0x0 0x0"          # 卡在 DISP_EINK_UPDATE2
NS="1 0x3 0x0 0x0 0x0"            # 不在 ioctl 里
J() { R7S_KO_JUDGE_ONLY=1 R7S_KO_FAKE_SYSCALL="$1" R7S_KO_NOW="$2" \
      R7S_KO_BEAT_FILE="$3" sh $KW; }
echo "1000.00" > $BF
t "真卡死（ioctl + 心跳停 30s）"     "$(J "$SC" 1030 $BF)" "HIT"
echo "1029.00" > $BF
t "合法慢刷新（ioctl + 心跳 1s 前）"  "$(J "$SC" 1030 $BF)" "MISS"
echo "1000.00" > $BF
t "不在 ioctl 里"                    "$(J "$NS" 1030 $BF)" "MISS"
t "心跳文件缺失 ⇒ 退回旧判据"        "$(J "$SC" 1030 /nonexistent)" "HIT"
echo "garbage" > $BF
t "心跳内容坏 ⇒ 保持命中（不放过）"  "$(J "$SC" 1030 $BF)" "HIT"
rm -f $BF

[ $rc -eq 0 ] && echo "ALL OK" || echo "FAILURES"
exit $rc
