#!/bin/sh
# Install the R7s device port into an already-deployed KOReader tree.
#
# Usage: apply.sh [KO_DIR] [STAGE_DIR]
#   KO_DIR   default /user/koreader
#   STAGE_DIR default /tmp/ko-port   (holds device-r7s.lua + frontend-device.lua
#                                     + r7s-powerd.lua + r7s-frontlight.lua)
#
# Idempotent: re-running is safe. Backs up every file it touches once (*.r7sorig).
set -e

KO="${1:-/user/koreader}"
STAGE="${2:-/tmp/ko-port}"

[ -x "$KO/luajit" ]         || { echo "bad KO dir: $KO"; exit 1; }
[ -f "$STAGE/device-r7s.lua" ] || { echo "bad stage dir: $STAGE"; exit 1; }
[ -f "$STAGE/r7s-powerd.lua" ] || { echo "missing r7s-powerd.lua in $STAGE"; exit 1; }
[ -f "$STAGE/r7s-frontlight.lua" ] || { echo "missing r7s-frontlight.lua in $STAGE"; exit 1; }
# The gravity-rotation module is a *dependency* of device.lua now (the port
# requires it from Device:toggleGSensor / Device:exit), so shipping the port
# without it would leave the require failing at runtime. The same is true
# for r7s-powerkey.lua / r7s-shutdown.lua below; those two are checked in
# their own blocks because they are conditional features.
[ -f "$STAGE/r7s-gsensor.lua" ] || { echo "missing r7s-gsensor.lua in $STAGE"; exit 1; }
# The touch filter is a *dependency* of device.lua too (the port requires it from
# r7sTouchAdjust), and it is the module that synthesises the touch lift --
# without it the framework never sees "finger up" and the whole screen stops
# responding to taps.  Same rule as the gravity-rotation module: shipping the
# port without it is not an option.
[ -f "$STAGE/r7s-touch-filter.lua" ] || { echo "missing r7s-touch-filter.lua in $STAGE"; exit 1; }

backup() {
    [ -f "$1" ] || return 0
    [ -f "$1.r7sorig" ] || cp "$1" "$1.r7sorig"
}

# 0. 语法自检 —— **装之前**。
#
# 为什么必须：装一个语法错误的 lua 上去，等于下次开机 KOReader 直接起不来
# （模块加载即报错）。2026-10-26 就踩过：一次 `and` 后断行（Lua 5.1 不允许）
# 被 apply.sh 装上了设备，KOReader 当时只是「内存里还是旧版」才没出事。
#
# 用设备自带的 luajit 检查（与真机同版本、同语法），不依赖 Mac 侧。
if [ -x "$KO/luajit" ]; then
    for f in device-r7s.lua r7s-powerd.lua r7s-frontlight.lua \
             r7s-gsensor.lua r7s-touch-filter.lua r7s-input-dev.lua \
             r7s-powerkey.lua r7s-shutdown.lua r7s-lockscreen.lua \
             r7s-screensaver.lua \
             r7s-debug.lua r7s-network.lua r7s-chooser.lua \
             r7s-settings-patch.lua r7s-network-patch.lua \
             r7s-chooser-patch.lua r7s-flash-clear-patch.lua \
             r7s-reader-wiring.lua \
             r7s-buffer-restore-patch.lua \
             r7s-configdialog-flashui-patch.lua \
             r7s-exit-hint-patch.lua r7s-ui-guard-patch.lua \
             r7s-menu-focus-patch.lua; do
        [ -f "$STAGE/$f" ] || continue
        if ! "$KO/luajit" -e \
            "local f,e = loadfile('$STAGE/$f'); if not f then io.stderr:write(tostring(e)..'\n'); os.exit(1) end"; then
            echo "SYNTAX ERROR in $STAGE/$f -- refusing to install"
            exit 1
        fi
    done
    echo "syntax OK"
else
    echo "no luajit at $KO/luajit -- skipping syntax check"
fi

# 1. the new port itself
mkdir -p "$KO/frontend/device/r7s"
cp "$STAGE/device-r7s.lua" "$KO/frontend/device/r7s/device.lua"
# The frontlight PowerD and the disp driver it talks to. Both are new files
# (nothing to back up), and the PowerD is what makes hasFrontlight = yes
# mean something.
cp "$STAGE/r7s-powerd.lua" "$KO/frontend/device/r7s/powerd.lua"
cp "$STAGE/r7s-frontlight.lua" "$KO/frontend/device/r7s/frontlight.lua"
# The gravity-rotation module (2026-11-09): reads the bma250 over sysfs and
# tells upstream's gyro handler which way the device is held. New file, so
# there is nothing to back up.
cp "$STAGE/r7s-gsensor.lua" "$KO/frontend/device/r7s/gsensor.lua"
# The touch filter (2026-11-11): turns the driver's raw MT stream into the
# single-touch stream KOReader expects, and synthesises the touch lift.
# It is a *dependency* of device.lua (required from r7sTouchAdjust), so it has
# to be installed together with the port -- see the precondition check above.
cp "$STAGE/r7s-touch-filter.lua" "$KO/frontend/device/r7s/touch_filter.lua"
# The input-node reverse lookup (2026-11-12): resolves /dev/input/eventN by
# Name= from /proc/bus/input/devices, so a driver reload cannot silently
# point the port at the wrong node. It is a *dependency* of device.lua and of
# r7s-powerkey.lua, so it must be installed together with the port.
cp "$STAGE/r7s-input-dev.lua" "$KO/frontend/device/r7s/input_dev.lua"

# 1b. the boot chooser.
#
# Two files, and the split between them is the whole point:
#   frontend/device/r7s/chooser.lua  -- the dialog itself; required by the
#       patch as "device/r7s/chooser" (frontend/?.lua is on package.path)
#   patches/2-r7s-chooser.lua          -- the userpatch that wires it in
#
# 历史上这里装的是 B 路（userpatch 接线，reader.lua 保持官方原样）。
# 2026-11-12 拍板 D1 = A ⇒ 改成「接线打进 reader.lua」（理由见下面）。
# ⚠  **A 路**（D1 = A，2026-11-12 拍板）：装机器必须复现**设备当前**的工作状态。
#   /user/koreader/r7s-chooser.lua   -- 选择器 UI 本体（reader.lua 的接线用 dofile 调它）
#   /user/koreader/reader.lua        -- 由下面的「接线脚本」幂等打上 `--r7s-chooser` 分支
# ⚠️ **B 路（patches/2-r7s-chooser.lua，userpatch 接线）本次不装**：
#    两条路同时装 ⇒ 选择器会**弹两次**（userpatch 的 late 阶段 + reader.lua 的启动前）。
#    B 路留在仓库里作为「上游 reader.lua 不能改时的备选」，
#    但**装机器只用 A 路**（= 设备现状，也是唯一被真机验过的那条）。
#    ⇒ B 路的补丁文件不再进 patches/ ⇒ apply_dryrun 的期望补丁数随之变。
if [ -f "$STAGE/r7s-chooser.lua" ]; then
    cp "$STAGE/r7s-chooser.lua" "$KO/r7s-chooser.lua"
    cp "$STAGE/r7s-chooser.lua" "$KO/frontend/device/r7s/chooser.lua"
fi

# 1b-bis. 把选择器接线打进 reader.lua（A 路的另一半）。
#
# ⚠️ **这是唯一一个会改上游文件的步骤** ⇒ 失败必须让整次装机失败（set -e）：
#    reader.lua 坏了 = KOReader 起不来 = 设备只能靠回滚看门狗救。
# ⚠️ 脚本是**幂等**的（已打过就跳过），锚点找不到时**报错且不写文件**。
#    官方 reader.lua md5 `b9568863` ⇒ 打完的期望 md5 `adc3e7c6`
#    （= 设备当前那份；2026-11-12 离线复现验证：字节一致）。
if [ -f "$KO/reader.lua" ] && [ -f "$STAGE/r7s-reader-wiring.lua" ]; then
    ( cd "$KO" && ./luajit "$STAGE/r7s-reader-wiring.lua" reader.lua )
    echo "reader.lua wired (md5 $(md5sum "$KO/reader.lua" | cut -d' ' -f1))"
elif [ ! -f "$KO/reader.lua" ]; then
    echo "NOTE: no reader.lua in $KO -- skipping the chooser wiring"
fi

# 1c. the network backend (P3).
#
# Three files, and the split is not arbitrary:
#   frontend/device/r7s/network.lua -- the backend (reads state, writes
#       intents); required as "device/r7s/network"
#   frontend/device/r7s/device.lua  -- implements Device:initNetworkManager(),
#       which is upstream's own injection point for a network backend
#       (manager.lua calls it at the top of NetworkMgr:init())
#   patches/2-r7s-network.lua        -- the userpatch that removes the three
#       dangerous dispatcher actions (wifi_on / wifi_off / toggle_wifi)
#
# The patch directory is "<install dir>/patches", NOT "data/patches":
# DataStorage:getPatchesDir() is getDataDir().."/patches" and with KO_HOME
# unset getDataDir() returns "." (the install dir).  The reader's log shows
# the real path: "Applying patch: ./patches/2-r7s-flash-clear.lua".
#
# The "2-" prefix is the "late" priority.  It has to be 2: reader.lua only
# applies priorities "0", "1", "2", "8" and "9", and the matcher is
# `entry:match("^" .. priority .. "%d*%-")` -- a file named "3-..." is never
# executed, silently.
if [ -f "$STAGE/r7s-network.lua" ]; then
    cp "$STAGE/r7s-network.lua" "$KO/frontend/device/r7s/network.lua"
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-network-patch.lua" "$KO/patches/2-r7s-network.lua"
fi

# 1d. the lock screen + the debug switch (2026-10-26).
#
#   frontend/device/r7s/lockscreen.lua  -- the lock screen widget (a hand-drawn
#       "K" plus a line of Chinese text).  Required as "device/r7s/lockscreen".
#   frontend/device/r7s/debug.lua       -- the debug switch implementation
#       (the guard/keepawake side).  Required as "device/r7s/debug".
#   patches/2-r7s-settings.lua         -- the userpatch that puts the switch
#       into KOReader's "Settings" tab.  It hooks MenuSorter.mergeAndSort
#       because that is the only point where an item can still be added to the
#       menu before it is sorted (see the patch's own header).
if [ -f "$STAGE/r7s-lockscreen.lua" ]; then
    cp "$STAGE/r7s-lockscreen.lua" "$KO/frontend/device/r7s/lockscreen.lua"
    cp "$STAGE/r7s-debug.lua" "$KO/frontend/device/r7s/debug.lua"
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-settings-patch.lua" "$KO/patches/2-r7s-settings.lua"
fi

# 1d-bis. the lock screen on the framework screensaver stack (2026-11-03).
#
#   frontend/device/r7s/screensaver.lua -- R7sScreenSaver = ScreenSaverWidget:extend{}
#       (the framework's screensaver container + close semantics; our own drawing
#        content lives in lockscreen.lua).  Required as "device/r7s/screensaver".
if [ -f "$STAGE/r7s-screensaver.lua" ]; then
    cp "$STAGE/r7s-screensaver.lua" "$KO/frontend/device/r7s/screensaver.lua"
fi

# 1e. the power key state probe (2026-10-26).
#
#   frontend/device/r7s/powerkey.lua -- asks the kernel "is KEY_POWER still
#       held right now?" via EVIOCGKEY.  Used by the port to tell a short
#       press from a long one when the driver does not deliver a release
#       event.  Required as "device/r7s/powerkey".
#
# It is a *dependency* of device.lua (the port requires it at load time),
# so unlike the optional blocks above this one is NOT conditional: shipping
# device.lua without it would make the port fail to load.
if [ -f "$STAGE/r7s-powerkey.lua" ]; then
    cp "$STAGE/r7s-powerkey.lua" "$KO/frontend/device/r7s/powerkey.lua"
else
    echo "missing r7s-powerkey.lua in $STAGE (device.lua requires it)"
    exit 1
fi

# 1f. the shutdown notice screen (2026-10-26).
#
#   frontend/device/r7s/shutdown.lua -- the "shutting down" screen that is
#       drawn while the power key is still held, so that the last frame
#       before the PMIC cuts the power says so.  Required as
#       "device/r7s/shutdown".
#
# Like r7s-powerkey.lua this is a *dependency* of device.lua (the port
# requires it once a long press is confirmed), so it is NOT conditional:
# shipping device.lua without it would make the port fail to load.
if [ -f "$STAGE/r7s-shutdown.lua" ]; then
    cp "$STAGE/r7s-shutdown.lua" "$KO/frontend/device/r7s/shutdown.lua"
else
    echo "missing r7s-shutdown.lua in $STAGE (device.lua requires it)"
    exit 1
fi

# 1g. (2026-10-27) **软件关机路径已删除** —— 本机内核没有关机能力：
#
#   busybox `poweroff`  ⇒ rc=0 但设备不关（没有 poweroff handler）
#   /sys/power/state     ⇒ 没有 "off" 这个状态
#   /proc/sys/pm/poweroff ⇒ 文件不存在
#
# ⇒ 关机只剩 **PMIC 长按硬切电**；端口只负责「刷提示屏 + 点亮前光」，
#   断电由 PMIC 在 6000 ms 时做。原来的 `r7s-shutdown.sh`（sync + poweroff）
#   与 `/user/r7s_shutdown_mode` 开关一并作废，**不再安装**。
#
# ⚠️ 历史上那个 helper 还有个副作用：`os.execute` 的 `system()` 会等管道 EOF，
#    而后台的 `sync` 持有那个管道 ⇒ **KOReader 主线程被卡死**
#    ⇒ release 事件没人处理、兜底定时器也不跑。

# 1h. the WeRead (weread.koplugin) autostart patch — **2026-10-28 傍晚撤掉**。
#
#   用户决定改成**手动进入**：开机直接进文件管理器，微信读书从主菜单点进去。
#   ⇒ 这个补丁与它的源文件（r7s-weread-autostart-patch.lua）一起从仓库删除，
#     apply.sh 也不再安装它。
#   ⇒ 设备上那份 `patches/2-r7s-weread-autostart.lua` 需要单独删（当时设备已离线）：
#         rm /user/koreader/patches/2-r7s-weread-autostart.lua
#         rm /user/r7s_weread_autostart        # marker，一起删更干净
#   ⇒ 想恢复自动进书架：`git show b63124b:build/r7s/koreader-port/r7s-weread-autostart-patch.lua`
#     取回源文件，再照原样装回 patches/2-r7s-weread-autostart.lua 并写 marker 即可。
#
# ⚠️ **别把设备上的 .bak 当成「代码丢了」**（2026-12-05 实测）：
#    设备上只剩 `2-r7s-weread-autostart.lua.bak` 与 `.bak-20261029`（活动文件已按上面的
#    指示删掉，备份留着），当时看着像「源文件只剩设备上那份」⇒ 其实**代码没丢**：
#    git 历史里完整保留，而且恢复路径就写在上面这段注释里。
#    ⇒ 查证顺序：① 先 `git log --all --diff-filter=AD -- '*weread-autostart*'` 看有没有
#      删除提交 ② 再 `git show <commit>:path` 取回 ③ 最后才考虑从设备回捞。
#    （设备那份 md5 `a165aac222a465058ceef31412fa4539` = 旧版；
#      git 里那份 md5 `d57b5c03dd47a595b3ab8bb752f276d2` = 新版、未下发。）
#
# 插件本身不受影响（它仍是上游发行物，见 weread-fetch.sh / weread-install.sh）：
# 去掉自启只是不再自动弹书架，插件照旧从**主菜单**手动进入。

# 1i. the WeRead plugin itself, if it has been staged.
#
# weread-fetch.sh (Mac side) stages the release zip; weread-install.sh
# (device side) verifies its SHA-256 and unpacks it into
# $KO/plugins/weread.koplugin/.  Both have to be staged for this step to
# run -- otherwise the port is still perfectly fine, just without WeRead.
#
# ⚠️ **不写死版本号**（2026-12-05）：这个脚本过去硬编码
#    `weread.koplugin-v1.6.0.zip`，是同一个版本的**第三份副本**
#    （另两份在 weread-fetch.sh / weread-install.sh）。
#    ⇒ 现在按 `weread.koplugin-v*.zip` 找，**具体版本由 weread.pin 决定**
#    （pin 由 weread-fetch.sh 从 build/r7s/baselines.tsv 读出来写出）。
#    ⇒ 升级插件版本只改登记表一处。
WR_ZIP=""
for _f in "$STAGE"/weread.koplugin-v*.zip; do
    [ -f "$_f" ] || continue
    # Several staged versions: take the one the pin names, if it is there.
    if [ -f "$STAGE/weread.pin" ]; then
        _want="$(sed -n 's/^ASSET=\(.*\)$/\1/p' "$STAGE/weread.pin" | head -1)"
        if [ -n "$_want" ] && [ -f "$STAGE/$_want" ]; then
            WR_ZIP="$STAGE/$_want"
            break
        fi
    fi
    [ -z "$WR_ZIP" ] && WR_ZIP="$_f"
done
if [ -n "$WR_ZIP" ] && [ -f "$WR_ZIP" ]; then
    if [ -f "$STAGE/weread-install.sh" ]; then
        sh "$STAGE/weread-install.sh" install "$WR_ZIP" "$KO" \
            || { echo "weread plugin install FAILED"; exit 1; }
    else
        echo "NOTE: $WR_ZIP staged but weread-install.sh is not -- plugin not installed"
    fi
else
    echo "NOTE: no weread.koplugin-v*.zip staged -- WeRead plugin not installed (run weread-fetch.sh)"
fi

# 1j. the extra font (2026-10-28) -- FangZheng ShengShi KaiShu (方正盛世楷书).
#
#   Installed into KOReader's font directory ($KO/fonts): that is where
#   frontend/fontlist.lua scans (fontdir = "./fonts", relative to the install
#   dir) and where font_settings.lua's "Open fonts folder" points on Linux
#   (home/koreader/fonts).  KOReader rebuilds its font cache at startup, so
#   the font shows up in the font picker after the next KOReader start.
#
#   Staging (Mac side):  mkdir -p /tmp/ko-port/fonts \
#                          && cp build/r7s/koreader-port/fonts/*.ttf /tmp/ko-port/fonts/
#
#   Why the font IS in git but the Chinese translations are NOT: a font is a
#   fixed asset (one file, pinned bytes, no upstream schedule), while the
#   translations are an upstream release artifact (see zh-cn-fetch.sh).
#
#   ⚠️ The inventory (size / md5 / whether it is actually on the device /
#      licensing caveat) is in build/r7s/koreader-port/fonts/README.md.
#      The loop below installs EVERY .ttf found there: that is the decided
#      policy (2026-10-29) -- all four fonts, 31.4 MB -- so stage the whole
#      directory.  Only one of them has been verified on the device; the
#      README lists what to check after the first deployment.
if [ -d "$STAGE/fonts" ]; then
    mkdir -p "$KO/fonts"
    for f in "$STAGE"/fonts/*.ttf; do
        [ -f "$f" ] || continue
        cp "$f" "$KO/fonts/"
        echo "installed font $(basename "$f") -> $KO/fonts/"
    done
fi

# 1k. the UI guard patch (2026-10-29).
#
#   patches/2-r7s-ui-guard.lua -- keeps a tap on a not-yet-painted Button from
#       killing KOReader.  Upstream's Button:_doFeedbackHighlight() reads
#       self[1].dimen without the nil check that upstream's own
#       Button:refresh() has; on 2026-10-29 a tap that landed on a dialog
#       which had not been painted yet produced
#           frontend/ui/widget/button.lua:415: attempt to index field 'dimen'
#       and killed reader.lua (rc=137).  See the patch's own header for the
#       whole story.
#
# It is a patch, not a core edit: one file to remove, and reader.lua stays
# byte-identical to the vendor copy.
if [ -f "$STAGE/r7s-ui-guard-patch.lua" ]; then
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-ui-guard-patch.lua" "$KO/patches/2-r7s-ui-guard.lua"
fi

# 1l. the buffer-restore patch (2026-10-30).
#
#   patches/2-r7s-buffer-restore.lua -- when a widget is closed, put the
#       screen buffer back the way it was before that widget was shown, then
#       flash-refresh the area it covered.
#
#   Why it exists: KOReader's screen buffer is *persistent*.  Closing a widget
#   does not clear it, and the widget below only repaints its own bits, so the
#   gaps in between keep the closed widget's ink.  The panel faithfully shows
#   the buffer, so the old ink is permanent -- even a full-screen GC16 flash
#   does not remove it (the flash just redraws the same stale pixels).
#       Confirmed on the real device on 2026-10-29/30: the settings menu's
#       text survived two full-screen GC16 flashes.
#
#   This supersedes the earlier 2-r7s-fullscreen-refresh.lua, which only
#   handled widgets flagged covers_fullscreen -- and the settings menu is NOT
#   one of them, so that patch never saw the very case that ghosts.
#   The old file is removed below so the two hooks never run at once.
if [ -f "$STAGE/r7s-buffer-restore-patch.lua" ]; then
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-buffer-restore-patch.lua" "$KO/patches/2-r7s-buffer-restore.lua"
    rm -f "$KO/patches/2-r7s-fullscreen-refresh.lua"
fi

# 1l-bis. the config-dialog flashui patch (2026-11-08).
#
#   patches/2-r7s-configdialog-flashui.lua -- after the settings panel is
#       rebuilt (tab switch), ask for a **full-screen flashui** refresh.
#
#   Why: this panel's *local* refresh is 1-level (only adds black, never
#   erases, and renders mid-gray as white).  The settings panel switches tabs
#   with a "ui" (local) refresh, so the previous tab's ink survives on the
#   panel and the new tab is drawn on top of it => overlapping gray blocks;
#   mid-gray selected cells also come out washed out.
#   Upstream already knows the fix: the touch menu asks for a full-screen
#   "flashui" "to avoid ghosting" (touchmenu.lua:971).  This gives the
#   settings panel the same treatment.
#   The port (fb_sunxi.device.lua v12) escalates a full-screen "flashui" to the
#   non-local 16-level waveform (whole-panel CLEAR) when the region contains a
#   solid mid-gray block -- that both clears the old ink and renders the gray
#   selected cells.  Page turns (full-screen partial) are still never escalated.
if [ -f "$STAGE/r7s-configdialog-flashui-patch.lua" ]; then
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-configdialog-flashui-patch.lua" "$KO/patches/2-r7s-configdialog-flashui.lua"
fi

# 1m. the two patches that were on the device but NOT installed by this
#     script (2026-11-04 补装 —— 真机对账发现的唯一残口).
#
#   2026-11-04 的真机对账（telnet hex 回传 + md5 校验）确认：
#     /user/koreader/patches/2-r7s-flash-clear.lua  md5 82dbd92e…  ← 与仓库源一致
#     /user/koreader/patches/8-r7s-exit-hint.lua    md5 e3efc976…  ← 与仓库源一致
#   两个文件**在设备上确实在跑**，但这个脚本从来没有 cp 过它们
#   ⇒ 装机产出的补丁集 ≠ 设备的补丁集 ⇒ 一键装机后行为会变。
#
#   ⚠️ exit-hint 的优先级是 **8** 不是 2：reader.lua 只应用 0/1/2/8/9
#      这几个优先级（frontend/userpatch.lua 的 match 规则
#      `^<priority>%d*%-`），写成 2 也能加载，但会挤在 2 段里排序。
#
#   ⚠️ flash-clear 是 2026-10-21 的存量补丁，handoff 里写过「下次一起清账」
#      （它把开机后第一次全屏刷新升格成 full，budget=12 自解除）。
#      **装它是为了与当前设备行为一致**；「要不要继续保留」是另一件事，
#      要清就**设备 + 仓库一起**清，不能由装机器默默决定。
if [ -f "$STAGE/r7s-flash-clear-patch.lua" ]; then
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-flash-clear-patch.lua" "$KO/patches/2-r7s-flash-clear.lua"
fi
if [ -f "$STAGE/r7s-exit-hint-patch.lua" ]; then
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-exit-hint-patch.lua" "$KO/patches/8-r7s-exit-hint.lua"
fi

# 1n. the menu focus patch (2026-11-11).
#
#   patches/2-r7s-menu-focus.lua -- stops the menu's focused row from drifting
#       down by two rows on every rebuild.
#
#   Why: upstream's Menu:mergeTitleBarIntoLayout() adds the title bar's rows to
#       the top of the focus grid and then compensates by adding the same count
#       to `self.selected.y` -- but `self.selected` is never reset, so each
#       rebuild stacks another offset on top.  Measured on the device
#       (2026-11-11): the focus went 1,3 -> 1,5 -> 1,7 while the user was
#       tapping a menu item in the landscape file manager, so the highlight
#       landed two rows below the item that was tapped.  Landscape only (the
#       portrait layout has no title_bar, so the merge returns early).
#       See the patch's own header for the full story.
#
#   It is a userpatch, not a core edit: one file to remove, and the vendor
#   menu.lua stays byte-identical.
if [ -f "$STAGE/r7s-menu-focus-patch.lua" ]; then
    mkdir -p "$KO/patches"
    cp "$STAGE/r7s-menu-focus-patch.lua" "$KO/patches/2-r7s-menu-focus.lua"
fi

# 2. probe hook (whole file)
backup "$KO/frontend/device.lua"
cp "$STAGE/frontend-device.lua" "$KO/frontend/device.lua"
# 3. generic device: declare isR7s default (so isR7s() is callable everywhere)
#
# ⚠️ 这里**不能用** `sed -i 's/.../...\n.../'`：
#    替换串里的 `\n` 只有 busybox sed 认，**BSD sed（Mac）不认**
#    ⇒ 同一份脚本在设备上能跑、在 Mac 上直接 `sed: command a expects \` 崩掉。
#    2026-11-04 实跑 apply.sh 时抓到的。
#    ⇒ 改用 awk 逐行插入：**两边语义一致**，而且这台机器的 BusyBox awk
#       （v1.18.3）在这种**不含任何转义**的程序里行为是可靠的
#       （它真正坑的是 `-F'\t'` 那种反斜杠分隔符，见 r7s_net_guard.sh 的说明）。
if ! grep -q 'isR7s = no,' "$KO/frontend/device/generic/device.lua"; then
    backup "$KO/frontend/device/generic/device.lua"
    awk '{ print; if ($0 ~ /^ *isSDL = no,$/) print "    isR7s = no," }' \
        "$KO/frontend/device/generic/device.lua" > "$KO/frontend/device/generic/device.lua.new" \
        && mv "$KO/frontend/device/generic/device.lua.new" "$KO/frontend/device/generic/device.lua"
fi

# 4. sunxi backend: let the R7s through the device-type gate
#
# ⚠️ 同样**不用 `sed -i`**：`sed -i` 不带后缀是 GNU/busybox 写法，
#    BSD sed（Mac）会把 `sed -i 's/…/…/' file` 里的**脚本当成文件名**，
#    然后拿 file 当脚本去执行 ⇒ 报错并**静默没改成功**。
#    ⇒ 改成「重定向到 .new 再 mv」：两边语义一致，而且 mv 是原子的。
if grep -q 'if self.device:isKobo() then' "$KO/ffi/framebuffer_sunxi.lua"; then
    backup "$KO/ffi/framebuffer_sunxi.lua"
    sed 's/if self.device:isKobo() then/if self.device:isKobo() or self.device:isR7s() then/' \
        "$KO/ffi/framebuffer_sunxi.lua" > "$KO/ffi/framebuffer_sunxi.lua.new" \
        && mv "$KO/ffi/framebuffer_sunxi.lua.new" "$KO/ffi/framebuffer_sunxi.lua"
fi

# 4b. sunxi 显示层：装**带 tag 的 trace 版**（2026-10-27）。
#
#   为什么这一步是必需的：`/user/ko_submit.log` 是「断电后唯一活下来的硬证据」
#   （面板读不回来，只能靠提交记录反推屏上最后一帧是什么）。
#   而关机序列里有**两次全屏闪刷** —— 阶段1「正在关机…」提示屏、终态「已关机」——
#   在提交日志里**长得一模一样** ⇒ 数次数/看时序都判不出哪一笔是终态。
#   ⇒ fb trace 里加了 `tag=` 字段：终态那一笔带 `tag=shutdown_final`
#      ⇒ `grep shutdown_final /user/ko_submit.log` 一次判定（见
#         tools/r7s_shutdown_accept.py）。
#
#   ⚠️ 这是**显示层**的文件（KOReader 启动必加载）⇒ 装之前必须过语法自检。
#   ⚠️ 备份用**专用名字** `.bak-pretag`：`.r7sorig` 是「厂商原版」，
#      而设备上这份早已被换成带 trace 的版本 ⇒ 回滚点应该是「带 trace 但没有 tag」。
if [ -f "$STAGE/fb_sunxi.device.lua" ]; then
    if [ -x "$KO/luajit" ]; then
        if ! "$KO/luajit" -e \
            "local f,e = loadfile('$STAGE/fb_sunxi.device.lua'); if not f then io.stderr:write(tostring(e)..'\n'); os.exit(1) end"; then
            echo "SYNTAX ERROR in $STAGE/fb_sunxi.device.lua -- refusing to install"
            exit 1
        fi
    fi
    [ -f "$KO/ffi/framebuffer_sunxi.lua.bak-pretag" ] || \
        cp "$KO/ffi/framebuffer_sunxi.lua" "$KO/ffi/framebuffer_sunxi.lua.bak-pretag"
    cp "$STAGE/fb_sunxi.device.lua" "$KO/ffi/framebuffer_sunxi.lua"
    echo "installed fb_sunxi.device.lua -> $KO/ffi/framebuffer_sunxi.lua"
else
    echo "NOTE: $STAGE/fb_sunxi.device.lua not staged -- ko_submit.log will have no tag= field"
fi

echo "APPLY_OK"
echo "-- patched lines --"
grep -n 'isR7s' "$KO/ffi/framebuffer_sunxi.lua" "$KO/frontend/device/generic/device.lua" "$KO/frontend/device.lua"
