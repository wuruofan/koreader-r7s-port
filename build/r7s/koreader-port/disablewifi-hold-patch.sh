#!/bin/sh
# disablewifi-hold-patch.sh -- 重建 `/opt/script/disablewifi` 的「守护持链路时拒绝拆链」补丁。
#
# 为什么它必须存在于仓库里
# --------------------------
# 这个补丁是 2026-10-18 手插进设备 `/opt/script/disablewifi` 文件头的 16 行
# （原件留在 `/user/disablewifi.orig.20261018`）。**它从来没有被仓库化** ——
# 也就是说设备上有一份我们无法从代码重建、无法审查、无法在别的机器上复现的
# 行为。任何一次「重刷 / 换机 / 从镜像重建 rootfs」都会静默丢掉它，
# 而丢掉它的后果是 guard 与 Qtopia 争抢链路（本项目历次掉线的总根源）。
# ⇒ 这个文件是那份补丁的**唯一权威副本**。
#
# 它做什么
# --------
# 原厂 `disablewifi` = `ifconfig wlan0 down` + `rm_wifi_mod`（rmmod bcmdhd）
# ⇒ **会切断唯一的生命通道**（telnet 跑在 wlan0 上；USB 只编了 mass storage +
# MTP，给不了任何命令通道，见 SPEC §0.1）。
#
# 补丁在文件头插入一个前置判断：
#   - `/user/r7s_wifi_hold` 存在（guard 启动时建的，见 r7s_net_guard.sh v5.5）
#   - **且** 锁文件 `/var/run/r7s_net_guard.pid` 里的 pid 还活着
#     （且那个 pid 确实是 guard 自己，不是被系统回收后复用的别人的 pid）
#   ⇒ 只往 `/user/r7s_net.log` 记一行 `disablewifi BLOCKED`，然后 `exit 0`。
#
# 两个条件都必须成立，缺一不可：
#   - 只有 hold 文件 ⇒ guard 死后补丁会永久锁死 WiFi（设备再也上不了网）；
#   - 只有 pid 活着 ⇒ hold 文件是残留时也会误拦（Qtopia 换网时拆不了链）。
#
# ⚠️ 它分不清「用户关 WiFi」和「系统正在关机」：关机流程也会被拦。
#   2026-10-20 14:42 实测：关机时 Qtopia 调 disablewifi 被挡，当时没造成后果
#   （关机流程仍走完 remount）。这是已知的、被接受的副作用。
#
# 安装方式（照做，不要即兴发挥）
# --------------------------------
#   sh disablewifi-hold-patch.sh install     # 打补丁
#   sh disablewifi-hold-patch.sh uninstall   # 完整回滚
#   sh disablewifi-hold-patch.sh status      # 看当前状态
#
# ⚠️⚠️ 部署方式：**只写 overlay 的 upperdir，不改名、不动 lowerdir**。
#   /opt 是 overlay 挂载：
#     overlay /opt overlay ro,lowerdir=/opt_orig,upperdir=/overlay/system,workdir=/overlay/system_work
#   挂载点标了 ro，但 **upperdir 是可写的** ⇒ 往 upperdir 写同名文件，
#   /opt 视图就会看到新内容（overlay 的 copy-up）。
#
#   ⛔ **绝对不要在 /opt 下改名**（mv xxx xxx.real）：
#     overlay 上"改名"会变成"在 upperdir 里创建白障 + 删除原文件"，
#     **原厂文件就从 lowerdir 里消失了**，再也回不来。
#     2026-10-20 就是这么把 ins_wifi_mod 弄坏的：原厂 1168 B 的版本被删成
#     26 B 的测试内容，只能靠字节级重建才恢复（md5 09dd2ebb…）。
#
#   回滚 = 从 upperdir 删掉同名文件 ⇒ 视图立刻回落到 lowerdir 的原厂文件。
#   ⚠️ 删完之后要 `mount -o remount,ro /opt` 刷新 overlay 视图缓存
#      （已缓存的 dentry 不会自动失效，实测会一直看到旧内容）。

TARGET=/opt/script/disablewifi
UPPER=/overlay/system/script
ORIG=/user/disablewifi.orig.20261018
HOLD=/user/r7s_wifi_hold
LOCK=/var/run/r7s_net_guard.pid
NETLOG=/user/r7s_net.log
MARKER="r7s-wifi-hold-patch"
# 暂存文件放在 /user（持久分区，可写）。做成变量是为了能被离线自检重定向。
TMP=/user/.disablewifi.patched
# /proc 根：做成变量是为了离线自检能指向一个假的 proc 目录（macOS 没有 /proc）。
PROC=/proc

say() { echo "[disablewifi-hold-patch] $*"; }

# ---- 要插入到文件头的补丁代码 --------------------------------------------
# ⚠️ 全部 ASCII：sed 处理多字节 UTF-8 时按字节处理，中文注释会被切坏成非法
#    字节，文件就成了 "binary"，后续 grep / sh -n 全部失灵（2026-10-20 实测）。
#
# ⚠️ 路径必须是**变量**而不是写死的字面量：
#    写死的路径在真机上是对的，但离线自检要把它重定向到临时目录，
#    而 heredoc 里的字面量不会被顶部的 sed 替换到。
#    变量化的做法：补丁体自己定义 HOLD/LOCK/NETLOG 三个变量，
#    由 install 阶段用 sed 把它们填成实际路径。
emit_patch() {
    cat <<'PATCH_EOF'
# --- r7s-wifi-hold-patch (added by build/r7s/koreader-port/disablewifi-hold-patch.sh) ---
# The guard owns the link while it is alive.  Tearing the interface down
# (ifconfig down + rmmod bcmdhd) cuts the only command channel this device
# has (telnet rides on wlan0; USB only carries mass storage + MTP).
# Both conditions must hold: the hold file exists AND the locked pid is
# still a live guard.  If the guard died, the hold file is stale and the
# vendor behaviour must come back, otherwise WiFi would be locked out forever.
_R7S_HOLD=__R7S_HOLD__
_R7S_LOCK=__R7S_LOCK__
_R7S_NETLOG=__R7S_NETLOG__
_R7S_PROC=__R7S_PROC__
if [ -f "$_R7S_HOLD" ]; then
    _r7s_gpid=$(cat "$_R7S_LOCK" 2>/dev/null)
    if [ -n "$_r7s_gpid" ] && kill -0 "$_r7s_gpid" 2>/dev/null; then
        case "$(tr '\0' ' ' 2>/dev/null <"$_R7S_PROC/$_r7s_gpid/cmdline")" in
            *r7s_net_guard*) echo "disablewifi BLOCKED (guard pid $_r7s_gpid holds the link)" >> "$_R7S_NETLOG" 2>/dev/null; exit 0 ;;
        esac
    fi
fi
# --- end r7s-wifi-hold-patch ---
PATCH_EOF
}

case "$1" in

install)
    say "installing the hold patch"

    # 1) 保存原厂文件（只保存一次，避免二次安装把补丁当成原件存下来）
    if [ -f "$ORIG" ]; then
        say "  original already at $ORIG (md5 $(md5sum "$ORIG" | cut -d' ' -f1))"
    elif [ -f "$TARGET" ]; then
        if grep -q "$MARKER" "$TARGET" 2>/dev/null; then
            say "  $TARGET already carries the patch, but no pristine copy at $ORIG"
            say "  cannot recover the vendor original -> aborting"
            exit 1
        fi
        cp "$TARGET" "$ORIG" || { say "  failed to save the original"; exit 1; }
        chmod +x "$ORIG"
        say "  original saved to $ORIG (md5 $(md5sum "$ORIG" | cut -d' ' -f1))"
    else
        say "  $TARGET does not exist -> aborting"
        exit 1
    fi

    # 2) 已经在 upperdir 里了就刷新视图即可
    if [ -f "$UPPER/disablewifi" ]; then
        say "  upperdir already has a wrapper, refreshing the overlay view"
        mount -o remount,ro /opt 2>/dev/null
        say "  done"
        exit 0
    fi

    # 3) 生成「原件 + 补丁头」的新文件，写进 upperdir
    {
        emit_patch \
            | sed -e "s|__R7S_HOLD__|$HOLD|g" \
                  -e "s|__R7S_LOCK__|$LOCK|g" \
                  -e "s|__R7S_NETLOG__|$NETLOG|g" \
                  -e "s|__R7S_PROC__|$PROC|g"
        cat "$ORIG"
    } >"$TMP" || { say "  failed to build the patched file"; exit 1; }
    if ! grep -q "$MARKER" "$TMP"; then
        say "  patched file lost the marker -> aborting"
        exit 1
    fi
    sh -n "$TMP" || { say "  patched file is not valid shell -> aborting"; exit 1; }
    say "  patched file built, $(wc -c <"$TMP") bytes"

    # 4) 写进 upperdir（**不要**在 /opt 下改名 —— 会让 lowerdir 的原厂文件消失）
    cp "$TMP" "$UPPER/disablewifi" || { say "  failed to write into upperdir"; exit 1; }
    chmod 755 "$UPPER/disablewifi"
    rm -f "$TMP"

    # 5) 刷新 overlay 视图（已缓存的 dentry 不会自动更新）
    mount -o remount,ro /opt 2>/dev/null

    # 6) 验证：视图里的文件必须带补丁标记，且必须还是合法 shell
    if grep -q "$MARKER" "$TARGET" 2>/dev/null && sh -n "$TARGET" 2>/dev/null; then
        say "  OK: $TARGET carries the patch and parses"
    else
        say "  WARNING: $TARGET does not look patched in the view -- check manually"
    fi
    say "done. original kept at $ORIG; rollback: sh $0 uninstall"
    ;;

uninstall)
    say "removing the hold patch"
    if [ -f "$UPPER/disablewifi" ]; then
        rm -f "$UPPER/disablewifi" && say "  removed from upperdir (view falls back to the vendor file)"
    else
        say "  no file in upperdir, nothing to remove"
    fi
    mount -o remount,ro /opt 2>/dev/null
    if grep -q "$MARKER" "$TARGET" 2>/dev/null; then
        say "  WARNING: the view still shows the patch -- the vendor original is NOT back"
        say "  manual fix: cp $ORIG $TARGET"
    else
        say "  $TARGET is now the vendor original (md5 $(md5sum "$TARGET" 2>/dev/null | cut -d' ' -f1))"
    fi
    ;;

status)
    say "status"
    [ -f "$HOLD" ] && say "  hold file: present ($HOLD)" || say "  hold file: absent (patch is inactive)"
    if [ -f "$LOCK" ]; then
        p=$(cat "$LOCK" 2>/dev/null)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            say "  lock pid: $p (alive)"
        else
            say "  lock pid: ${p:-?} (dead or empty)"
        fi
    else
        say "  lock file: absent"
    fi
    if grep -q "$MARKER" "$TARGET" 2>/dev/null; then
        say "  $TARGET: PATCHED"
    else
        say "  $TARGET: vendor original"
    fi
    [ -f "$ORIG" ] && say "  pristine copy: $ORIG (md5 $(md5sum "$ORIG" | cut -d' ' -f1))"
    ;;

*)
    echo "usage: sh $0 {install|uninstall|status}"
    exit 1
    ;;
esac
