#!/bin/sh
# wifi-probe 离线自检。
#
# 最重要的一条不变量：**探针绝不能让原厂文件消失**。
# 2026-10-20 在真机上踩过：/opt 是 overlay，包装时用 mv 改名，
# 结果原厂 ins_wifi_mod（1168 B）被从 lowerdir 里"删掉"，
# 设备上只剩 26 B 的测试内容，只能靠字节级重建才恢复。
# ⇒ 这个检查脚本的首要职责就是把"改名"类操作挡在门外。

set -u
rc=0
SANDBOX=$(mktemp -d)
trap 'rm -rf "$SANDBOX"' EXIT

t() {
    if [ "$2" = "$3" ]; then
        printf '  ok    %s\n' "$1"
    else
        printf '  FAIL  %s (got %s want %s)\n' "$1" "$2" "$3"
        rc=1
    fi
}

SRC=build/r7s/koreader-port/wifi-probe.sh

echo "1) 语法检查"
sh -n "$SRC" && echo "  ok    sh -n 通过" || { echo "  FAIL  语法错误"; rc=1; }

echo
echo "2) 源码里绝不能出现 mv 改名（这是 10-20 事故的根因）"
# 只查真正的命令行，不查注释（注释里恰恰要写"别这么干"）。
t "没有 mv 到 .real" \
  "$(grep -v '^#' "$SRC" | grep -c 'mv .*\.real')" "0"
t "没有 mv /opt/script" \
  "$(grep -v '^#' "$SRC" | grep -c 'mv /opt/script')" "0"
t "没有 rm -f /opt/script" \
  "$(grep -v '^#' "$SRC" | grep -c 'rm -f /opt/script')" "0"
t "写的是 upperdir" \
  "$(grep -c 'UPPER=/overlay/system/script' "$SRC")" "1"

echo
echo "3) 沙箱安装"
mkdir -p "$SANDBOX/opt/script" "$SANDBOX/upper/script" "$SANDBOX/user"
cat >"$SANDBOX/opt/script/ins_wifi_mod" <<'EOF'
#!/bin/sh
echo "REAL ins_wifi_mod ran: $@"
EOF
cat >"$SANDBOX/opt/script/disablewifi" <<'EOF'
#!/bin/sh
echo "REAL disablewifi ran: $@"
EOF
chmod +x "$SANDBOX/opt/script/ins_wifi_mod" "$SANDBOX/opt/script/disablewifi"
MD5_BEFORE=$(md5sum "$SANDBOX/opt/script/ins_wifi_mod" | cut -d' ' -f1)

sed -e "s|/opt/script|$SANDBOX/opt/script|g" \
    -e "s|/overlay/system/script|$SANDBOX/upper/script|g" \
    -e "s|/user/r7s_wifi_probe_orig|$SANDBOX/user/r7s_wifi_probe_orig|g" \
    -e "s|/user/wifi_probe.log|$SANDBOX/user/wifi_probe.log|g" \
    -e "s|/user/r7s_wifi_probe_on|$SANDBOX/user/r7s_wifi_probe_on|g" \
    "$SRC" >"$SANDBOX/probe.sh"

sh "$SANDBOX/probe.sh" install >"$SANDBOX/install.out" 2>&1
t "install 退出码 0" "$?" "0"

echo
echo "4) 安装后：原厂文件必须原封不动"
t "原 ins_wifi_mod 内容未变" \
  "$(md5sum "$SANDBOX/opt/script/ins_wifi_mod" | cut -d' ' -f1)" "$MD5_BEFORE"
t "原件已复制到 SAVE 目录" \
  "$(md5sum "$SANDBOX/user/r7s_wifi_probe_orig/ins_wifi_mod" 2>/dev/null | cut -d' ' -f1)" "$MD5_BEFORE"
t "upperdir 里有包装层" \
  "$([ -f "$SANDBOX/upper/script/ins_wifi_mod" ] && echo y || echo n)" "y"

echo
echo "5) 包装层内容正确"
# 沙箱里 SAVE 路径被 sed 换过，所以这里用不依赖具体路径的判据：
# 包装层必须 exec 回 SAVE 目录下的原件，且事件名正确。
t "包装层转调 SAVE 里的原件" \
  "$(grep 'exec ' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null | grep -c 'r7s_wifi_probe_orig/ins_wifi_mod')" "1"
t "包装层有事件名" \
  "$(grep -c 'PROBE_EV=ins_wifi_mod' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "1"
t "包装层记录调用者链" \
  "$(grep -q '_chain=' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null && echo y || echo n)" "y"

echo
echo "5b) 包装层必须是纯 ASCII 且能解析"
# 2026-10-20 踩过：包装层里带中文注释，sed 按字节处理后切出非法 UTF-8，
# 文件被 grep 判成 binary、sh -n 直接失灵。这两条断言把这类坑钉死。
t "无非 ASCII 字节" \
  "$(LC_ALL=C grep -c '[^ -~	]' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "0"
t "sh -n 可解析" \
  "$(sh -n "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null && echo ok || echo fail)" "ok"
t "shebang 只有一行" \
  "$(grep -c '^#!' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "1"

echo
echo "6) 危险动作检查：包装层绝不能自己动网卡"
t "不含 insmod" "$(grep -c 'insmod' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "0"
t "不含 rmmod" "$(grep -c 'rmmod' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "0"
# ifconfig 只允许**只读**取地址，不允许 down/up 这类改状态的。
t "不含 ifconfig down" \
  "$(grep -c 'ifconfig[^|]*down' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "0"
t "不含 ifconfig up" \
  "$(grep -c 'ifconfig[^|]*up' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "0"
t "不含 rm -rf" "$(grep -c 'rm -rf' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "0"
t "不含 kill/killall" \
  "$(grep -cE 'kill(all)? ' "$SANDBOX/upper/script/ins_wifi_mod" 2>/dev/null)" "0"

echo
echo "7) 回滚：删 upperdir 即可回到原厂"
sh "$SANDBOX/probe.sh" uninstall >"$SANDBOX/uninstall.out" 2>&1
t "upperdir 包装层已删除" \
  "$([ -f "$SANDBOX/upper/script/ins_wifi_mod" ] && echo n || echo y)" "y"
t "原厂文件仍在且内容未变" \
  "$(md5sum "$SANDBOX/opt/script/ins_wifi_mod" | cut -d' ' -f1)" "$MD5_BEFORE"
t "SAVE 里的副本保留（供比对）" \
  "$([ -f "$SANDBOX/user/r7s_wifi_probe_orig/ins_wifi_mod" ] && echo y || echo n)" "y"

echo
echo "8) tab 占位符机制（telnet 会吃掉真 tab）"
t "源码里有 tab 占位符" "$(grep -c 'R7STAB' "$SRC")" "2"
t "源码里有 sed 还原 tab" "$(grep -c "sed 's/<<<R7STAB>>>/" "$SRC")" "1"

echo
[ $rc -eq 0 ] && echo "ALL OK" || echo "FAILURES"
exit $rc
