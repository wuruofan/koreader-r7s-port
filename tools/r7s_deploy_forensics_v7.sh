#!/bin/sh
# 装机取证助手 v7（唤醒源「看见名字」探针）
#
# 为什么需要这个脚本（2026-11-22 深夜）
# ------------------------------------------------------------------
#   目标：给 wakesource bit 23（= 0x800000）取名 —— 它是「设备自醒」那条路
#   （自醒全 0x800000；真人按键全 0x10000 DESCEND ⇒ 两条不同的路）。
#   ⇒ 只能让**内核自己报名字**（`wakeup_sources` / `Last active Wakeup Source`）。
#   ⇒ 而设备**自己醒**的时刻我们不可能在场 ⇒ 探针必须常驻自动采。
#
# ⛔ 前置条件（不满足就别跑）：
#   ① **设备必须醒着**（深睡时 telnet 不通 ⇒ 跑不了）；
#   ② **人按电源键唤醒即可** —— ⛔ 不是重启、不是断电（本脚本不碰设备电源）；
#   ③ Mac 侧 HTTP 服务在 8765 且 cwd=/tmp/ko-port（文件已暂存在那里）。
#
# ⛔ 本脚本**只换这一个文件**：
#   · 不碰 /opt（引导链）
#   · 不重启设备（热替换：换文件 + 重启该脚本即可）
#   · 不碰网络（guard 不动）
#   · 不碰挂起开关 / 阈值 / 深睡闸门（⇒ 不影响正在跑的睡眠实验）
#
# 用法：sh tools/r7s_deploy_forensics_v7.sh
set -e

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/build/r7s/r7s_wake_forensics.sh"
STAGE=/tmp/ko-port/r7s_wake_forensics.sh
PORT=8765

# 1) 设备在线？
# ⚠ `r7s_find.py` 找不到时**会打印多行提示并以非 0 退出** ⇒ 不能直接 `eval`
#   （否则那些提示会被当命令执行）⇒ 显式取第一行、且必须以 `R7S_HOST=` 开头。
R7S_HOST=$(python3 "$ROOT/tools/r7s_find.py" --export 2>/dev/null | sed -n 's/^export R7S_HOST=//p' | head -n 1)
[ -n "$R7S_HOST" ] || { echo "找不到设备（按 MAC 查）—— 它多半还在睡 ⇒ 先按一下电源键"; exit 1; }
echo "设备 = $R7S_HOST"
nc -z -G 3 "$R7S_HOST" 2323 || { echo "设备不通（可能还在睡 ⇒ 先按一下电源键）"; exit 1; }

# 2) 暂存 + 自检（Mac 侧 md5 必须与源文件一致）
cp "$SRC" "$STAGE"
MD5=$(md5 -q "$SRC")
echo "源文件 md5 = $MD5"
curl -s -m 5 "http://127.0.0.1:$PORT/r7s_wake_forensics.sh" | md5

# 3) 推 + 设备端语法自检 + 原子换入（不覆盖正在跑的那份）
( cat <<EOF
cd /tmp
setsid wget -O /user/r7s_wake_forensics.sh.new http://$(ipconfig getifaddr en0):$PORT/r7s_wake_forensics.sh >/tmp/wget_forensics.log 2>&1 &
sleep 6
sh -n /user/r7s_wake_forensics.sh.new && echo DEVICE_SYNTAX_OK
md5sum /user/r7s_wake_forensics.sh.new
EOF
sleep 8 ) | LC_ALL=C nc -w 30 "$R7S_HOST" 2323 | LC_ALL=C tr -cd '\11\12\15\40-\377' \
  | LC_ALL=C sed 's/\x1b\[[0-9;]*m//g'

echo
echo "↑ 上一步应出现 DEVICE_SYNTAX_OK 和 md5 $MD5"
echo "确认无误后再执行下面这行（原子换入 + 重启该脚本）："
echo
echo "  ( cat <<'EOF'"
echo "  cd /user"
echo "  cp r7s_wake_forensics.sh r7s_wake_forensics.sh.pre-v7"
echo "  mv r7s_wake_forensics.sh.new r7s_wake_forensics.sh"
echo "  chmod +x r7s_wake_forensics.sh"
echo "  kill \$(cat /var/run/r7s_forensics.pid) 2>/dev/null"
echo "  setsid sh /user/r7s_wake_forensics.sh >/dev/null 2>&1 &"
echo "  sleep 2; ps | grep r7s_wake_forensics"
echo "  EOF"
echo "  ) | LC_ALL=C nc -w 25 \"$R7S_HOST\" 2323 | LC_ALL=C tr -cd '\\11\\12\\15\\40-\\377'"
