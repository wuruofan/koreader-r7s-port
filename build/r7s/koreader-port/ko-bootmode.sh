#!/bin/sh
# Start KOReader in a given orientation with no touch input at all.
#   R7S_BOOTMODE=<0..3>  rotation mode applied by device-r7s.lua at init
#   R7S_DUMPPNG=<prefix> fb_sunxi dumps every submitted buffer as <prefix>NNN.png
#   TAG=<name>           png prefix, so portrait and landscape runs never collide
set -u
MODE="${MODE:-1}"
TAG="${TAG:-ls}"

S=/user/koreader/settings.reader.lua
# Earlier attempts appended a key *after* the table's closing brace. Two traps
# in that: the result is invalid Lua, and `luajit -e "loadfile(...)"` exits 0
# even when loadfile returns nil+message, so a naive `&&` guard passes anyway.
# Use an explicit compare on the loaded value instead.
if ! /user/koreader/luajit -e "if loadfile('$S') then os.exit(0) else os.exit(1) end"; then
    echo "settings unparseable"
    [ -f "$S.r7sbak" ] && { cp "$S.r7sbak" "$S"; echo "restored from backup"; }
fi
if ! /user/koreader/luajit -e "if loadfile('$S') then os.exit(0) else os.exit(1) end"; then
    echo "SETTINGS_UNRECOVERABLE"; exit 1
fi

cp /tmp/fb_new.lua /user/koreader/ffi/framebuffer_sunxi.lua
cp /tmp/dev_new.lua /user/koreader/frontend/device/r7s/device.lua
md5sum /user/koreader/ffi/framebuffer_sunxi.lua /user/koreader/frontend/device/r7s/device.lua

BOOK=$(find /user -maxdepth 3 -type f -name '*.epub' -size +20k 2>/dev/null | head -1)
if [ -z "$BOOK" ]; then echo "NO_BOOK"; exit 1; fi
echo "book=$BOOK"

# ⚠️ `case` 写在 `$( ... )` **外面**：case 的模式表自带一个 `)`，它会提前闭合
#    命令替换 ⇒ macOS 的 bash/dash 直接报 "syntax error near unexpected token
#    ';;'"（设备上的 busybox ash 能过，所以这坑只在 Mac 侧暴露）。
#    顺便：`2>/dev/null` 必须写在输入重定向**之前**（重定向按序生效），
#    否则进程在读之前退出时那句 "can't open" 会打到 stderr。
pids=""
for p in /proc/[0-9]*; do
  c="$(tr '\0' ' ' 2>/dev/null <"$p/cmdline")"
  case "$c" in *reader.lua*) pids="$pids ${p#/proc/}";; esac
done
if [ -n "$pids" ]; then echo "kill: $pids"; kill -9 $pids; fi
sleep 3

rm -f /tmp/$TAG-*.png /user/ko_rot.log /user/ko_submit.log
cd /user/koreader || exit 1
setsid env R7S_BOOTMODE="$MODE" R7S_DUMPPNG=/tmp/$TAG- ./koreader-launch.sh "$BOOK" >/tmp/ko.out 2>&1 </dev/null &
sleep 28
live=""
for p in /proc/[0-9]*; do
  c="$(tr '\0' ' ' 2>/dev/null <"$p/cmdline")"
  case "$c" in *reader.lua*) live="$live ${p#/proc/}";; esac
done
echo "ko:$live"
echo "--- pngs ---"
ls -l /tmp/$TAG-*.png 2>&1 | head
echo "--- rotlog ---"
cat /user/ko_rot.log 2>&1
echo "--- submit ---"
tail -3 /user/ko_submit.log 2>&1
echo "--- errors ---"
tail -6 /tmp/ko.out
