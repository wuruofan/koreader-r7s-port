#!/bin/sh
# R7s：给**原厂 launcher** 加一个 KOReader 入口（v2 —— 按 2026-10-24 的逆向结论重写）
#
# 机制（全部来自 libdesktop.so.1 / libqtzlslib.so 的逆向，证据见
#      artifacts/logs/r7s-libdesktop-launcher-exec-semantics-20261024.md）
# ------------------------------------------------------------------------
# 1) **`exec=` 是死键**：`libqtzlslib` / `qpe` / `libdesktop` 三处都**没有**读取
#    `exec` 的代码点 ⇒ 写 `exec=/user/r7s_ko_entry.sh` 不会有任何效果。
# 2) `ZLSAppLnk::execName()` = **app id**（`apps=` 列表里的段名），不是 `exec=` 的值。
# 3) 真正的启动路径只有一条：
#       QProcess::start("<qpeDir>/bin/<appId>", args, ReadWrite)
#    ⇒ 程序路径 = `/opt/image/opt/Qtopia/bin/<appId>`，argv = `args=` 的值。
#    Qt4 的 QProcess 在 Unix 上走 execve()，**不经过 shell**、**不搜 PATH**。
# 4) `bin/<appId>` 若是**指向 quicklauncher 的符号链接**，走插件宿主路径
#    （`plugins/application/lib<appId>.so`）—— 那是厂商自己的机制，别去碰。
#    ⇒ 我们用一个**全新的 app id** `r7skoreader`，在 bin/ 下放一个**普通文件**
#      （带 `#!/bin/sh` shebang ⇒ 内核原生支持，不需要编译任何东西）。
# 5) 图标路径**没有字段**，按名字隐式查找：`pics/apps/<语言>/<页面目录>/<名字>.png`。
# 6) 每个 app 的显示名住在**语言包** `zlsapplnk_<语言>.conf` 里；
#    页面与 apps= 列表住在主 conf `zlsapplnk.conf` 里。
#
# 做什么
# ------
# 1. 备份三份原厂配置到 /user（/opt 是 overlay，备份放 /user 更安全）；
# 2. 写入口脚本 /user/r7s_ko_entry.sh（探针模式只写日志，正式模式才切界面）；
# 3. 新建 bin/r7skoreader（普通文件，shebang 脚本，0755）；
# 4. 放图标 pics/apps/<lang>/<页面>/r7skoreader.png；
# 5. 主 conf 的 [desktop] / [Settings] / [SettingMore] 三段 apps= 各加一项；
# 6. 语言包里加一段 [r7skoreader]（只要 name=；**不写 exec=**、不写 args=）；
# 7. 清理上一版 v1 留下的残骸（[koreader] 段 + koreader*.png 图标）。
#
# 用法
# ----
#   sh r7s-stock-entry-patch.sh install     # 装（探针模式：只写日志）
#   sh r7s-stock-entry-patch.sh entry       # 换成正式入口（会切界面！）
#   sh r7s-stock-entry-patch.sh probe       # 换回探针模式
#   sh r7s-stock-entry-patch.sh rollback    # 一键还原
#   sh r7s-stock-entry-patch.sh status      # 看当前状态
#
# ⚠️ 改了 /opt 的东西 ⇒ 装之前必须用户同意（AGENTS.md §2.6）。
# ⚠️ 回滚会删掉 bin/r7skoreader —— 那是**我们自己新建**的文件，
#    厂商的 bin/koreader / bin/usekoreader 一个字节都不碰。

Q=/opt/image/opt/Qtopia
ETC="$Q/etc"
PICS="$Q/pics/apps"
BIN="$Q/bin"
TS=20261024
BAK=/user

# 我们自己的 app id。**不要**用 `koreader` —— 厂商的 bin/koreader 是
# 指向 quicklauncher 的符号链接（对应 plugins/application/libkoreader.so），
# 走的是厂商自己的 KOReader 插件链路（它会去挂 /user/koreader.img，
# 本机没有那个文件 ⇒ 直接退出）。撞名既没意义又会踩到厂商代码。
APP=r7skoreader

# 入口脚本本体（装到 /user）。探针模式：只写一行日志，什么都不碰。
cat > /user/r7s_ko_entry.sh <<'ENTRY'
#!/bin/sh
# 原厂 launcher → KOReader 的入口脚本（由 /opt/.../bin/r7skoreader execve 触发）。
#
# 探针模式（默认）：只写一行日志就退出，用来验「launcher 真的会 exec 我们指定的
# 程序吗」—— 这一步不碰任何进程、不碰网卡，所以**绝对无害**。
#
# 正式模式：等 /user/r7s_ko_entry.mode 变成 "real" 才切界面。
#
# ⚠️ 日志写 /user 而不是 /tmp：原厂 clearqpe 会 `rm -rf /tmp/*`。
MODE=$(cat /user/r7s_ko_entry.mode 2>/dev/null)
echo "ko_entry: mode=$MODE args=$* uptime=$(cut -d' ' -f1 /proc/uptime)" \
    >> /user/r7s_ko_entry.log
[ "$MODE" = "real" ] || exit 0

# ---- 正式模式从这里开始 ----
# 0) 电源键行为开关（debug 开关，设备端文件，KOReader 每次按键现读）：
#      screen  = 息屏 / 唤醒（默认；**不挂起、不碰 WiFi** ⇒ telnet 不受影响）
#      off     = 不响应电源键
#      suspend = v2 预留（息屏 + 整机挂起 ⇒ WiFi 会断，尚未实现）
#    缺省建一个 screen，免得端口读不到文件时行为不确定。
[ -f /user/r7s_power_mode ] || echo screen > /user/r7s_power_mode

# 0b) **杀掉原厂合成器**（起 KOReader 之前）——
#
#    为什么必须杀（2026-10-29 真机实测出来的硬故障）：
#      原厂 qpe 一旦跑起来，就会 EVIOCGRAB 触摸（event3）、电源键（event0）、
#      gpio（event2）这些节点。而 **EVIOCGRAB 是先到先得**：后来者拿到 EBUSY。
#      ⇒ **把 qpe 冻住并不释放它的 grab**（fd 还在，grab 还在）
#      ⇒ 之后启动的 KOReader 永远抢不到输入节点 ⇒
#        **触摸与电源键全哑**，而 KOReader 进程活着、在 poll 等输入、
#        看门狗也不报 HIT（不是卡死，是「输入送不到」）。
#      2026-10-29 这次就是：10:05 那次重启时本脚本的 EXIT trap 把 qpe 解冻了
#      ⇒ qpe 抢走 grab ⇒ 10:05 与 10:09 两个 KOReader 实例都是聋的。
#    ⇒ 释放 grab 的唯一办法是**关掉 qpe 的 fd** ⇒ 直接杀它。
#
#    只杀「画界面 / 抓输入」的那两个：**不杀 qpeservice**（Qtopia 的网络栈住在
#    service 层，冻/杀它会让链路半死）也**不杀 wifidevicecontr**
#    （它一恢复就会跑 disablewifi ⇒ 拆掉唯一链路 ⇒ telnet 断）。
#    ⇒ 代价：原厂 UI 在本次开机周期内不再存在（原厂唯一的用途是「交还屏幕」
#      这个回退目标；开机路径 koreader 分支本来就不起原厂）。
for c in /proc/[0-9]*/comm; do
    n=$(cat "$c" 2>/dev/null)
    case "$n" in
        qpe|qpeentry)
            pid=$(basename "$(dirname "$c")")
            echo "kill factory compositor: $pid ($n)"
            kill -9 "$pid" 2>/dev/null
            ;;
    esac
done
sleep 1

# 1) 冻结**所有在画东西的进程**（stop-painters = qpe + 各 app）。
#
#    ⚠️ **qpe 必须冻**（2026-10-25 真机实测）：qpe 是 Qtopia 的合成器，
#    它有一块 54.5 MB 的 dmabuf，**每 ~60 s 把整个原厂界面重刷一帧**提交给
#    disp ⇒ **会盖掉 KOReader 的画面**。
#    现象就是「点进 KOReader 后过一会儿又变回原系统界面」。
#    实测：冻住 qpe 后，dmesg 里那条每 60 s 一次的 e-ink 刷屏节律
#    **完全停止**（171 s 窗口内新增刷屏对 = 0）。
#
#    ⚠️ 但 **qpeservice / qpeentry / wifidevicecontr 不能冻**：
#    旧版 `stop-ui` 把 service 层一起冻了 ⇒ Qtopia 网络栈半死 ⇒ 同网段 ping 不通。
#    只冻 qpe（service 层照常活着）实测：ping **30/30 全通**、telnet 始终 OPEN、
#    整个冻结窗口内 disablewifi **一次都没被触发**。
#    ⇒ 触摸独占由 KOReader 的 EVIOCGRAB 负责，不靠冻结。
sh /user/r7s_ko_switch.sh stop-painters

# 保险：脚本若中途 `exit`（例如 cd 失败），也要把原厂界面还回去。
# 正常回程在脚本末尾也会显式调一次 restore-painters（幂等，重复无害）。
#
# ⚠️ 2026-10-26 修正：用 **`restore-painters-if-idle`** 而不是 `restore-painters`。
#   理由：入口脚本可能同时有两个实例（旧的没退干净、新的已经起来了）⇒
#   旧实例退出时的 trap 会在**新实例冻结之后**把原厂进程解冻 ⇒ 原厂 qpe 每 60 s
#   抢刷一帧盖掉 KOReader，而 KOReader 仍抓着 event0/event3 ⇒ 屏幕变成
#   「原厂界面 + 点一下闪出 KOReader 局部界面」的混合态。
#   真机证据（/tmp/ko_entry.out，2026-10-26 00:16）：stop-painters 把 5 个 painter
#   全部冻成 state=T，紧接着两次 restore-painters 又全放回 S。
#   ⇒ 不变量：**屏上只要还有 KOReader，原厂就不许抢画。**
#   `-if-idle` 就是这条不变量的执行点；手动交还屏幕仍用 restore-painters。
trap 'sh /user/r7s_ko_switch.sh restore-painters-if-idle' EXIT

# 2) 起 KOReader，**前台运行、不 detach** ⇒ 它是本脚本的子进程 ⇒
#    它退出时本脚本还在 ⇒ 可以把显示交还原厂。
#    注意：这里不能用 setsid —— setsid 会切断父子关系，回程语义就没了。
#
# ⚠️ **也不能用 exec**（2026-10-24 修正）：`exec` 会把本脚本的映像换成
#    koreader-launch.sh ⇒ KOReader 退出后**本脚本根本不会回来** ⇒
#    下面的 restore-ui 永远执行不到 ⇒ 原厂 UI 被永久冻住（屏幕点不动）。
#    ⇒ 改成**前台调用 + 捕获 rc**，让脚本有机会走回程。
cd /user/koreader || exit 1
# KOReader 的 stdout/stderr **必须落盘**，否则 logger / 崩溃栈全丢（2026-10-25
# 之前一直是「前台无重定向」，所以 KOReader 侧什么都查不到）。
# ⚠️ 写 /tmp（tmpfs）而不是 /user —— /user 在 sdc1 上，而 sdc1 正在刷 I/O RTO
#    错误；让 KOReader 的 stdout 写 SD 卡有把它卡死的风险。
# ⚠️ stdout 指向文件时 C 库默认 4 KB 块缓冲 ⇒ 日志会卡在缓冲里；端口侧
#    `io.stdout:setvbuf("no")`（device-r7s.lua）已经强制无缓冲。
: > /tmp/ko_ko.log
env R7S_GRAB_INPUT=1 R7S_ALLOW_WITH_QPE=1 ./koreader-launch.sh >>/tmp/ko_ko.log 2>&1
rc=$?

# 2b) 把这一次的 KOReader stdout **落到持久分区**。
#
# 为什么：stdout 写 /tmp（tmpfs）是为了不压 eMMC，但 /tmp **重启即丢**。
# 而 ko-watch 的「卡死 → reboot」路径会重启设备 ⇒ 那一次崩溃的 Lua 栈
# 就会跟着消失（只有「确认卡死」那条路径会把现场复制到 /user/ko_crash/，
# 而未达阈值的偶发异常根本没有那份现场）。
# ⇒ 退出时留两份：
#    /user/ko_last.log          永远是最近一次（覆盖，几 KB）
#    /user/ko_crash/ko_ko.<up>.log   仅在 rc != 0 时留一份带开机秒的（不覆盖）
# 名字用 /proc/uptime 而不是 date —— 这台机器的墙上时钟会跳（实测 8 小时级），
# 用它当时间戳会给出误导性的顺序。
if [ -s /tmp/ko_ko.log ]; then
    cp /tmp/ko_ko.log /user/ko_last.log 2>/dev/null
    if [ "$rc" != "0" ]; then
        mkdir -p /user/ko_crash 2>/dev/null
        cp /tmp/ko_ko.log "/user/ko_crash/ko_ko.$(cut -d' ' -f1 /proc/uptime).log" 2>/dev/null
    fi
fi

# 3) KOReader 退出后（正常退出或被 ko-watch 拉死）回到这里 ⇒ 把显示交还原厂。
echo "ko_entry: koreader exited rc=$rc uptime=$(cut -d' ' -f1 /proc/uptime)" \
    >> /user/r7s_ko_entry.log
# 同样用 `-if-idle`：万一这期间**另一个** KOReader 实例起来了（新的入口脚本），
# 那块屏归它 ⇒ 这里绝不能把原厂放回来。
sh /user/r7s_ko_switch.sh restore-painters-if-idle
ENTRY
chmod +x /user/r7s_ko_entry.sh

install_entry() {
    echo "probe" > /user/r7s_ko_entry.mode

    echo "== 1) 备份 =="
    # ⚠️ 备份**不能被重复安装覆盖**（2026-10-24 踩过：v2 install 把 v1 的备份覆盖成
    #    「已含 v1 改动」的状态 ⇒ 厂商原始 conf 就丢了，只能去 overlay 下层
    #    /opt_orig 找，而 /opt_orig 与当前上层**还有别的合法差异**
    #    （btsetting / notesuspendsetting / emailmanager / uselitehtml）⇒ 不能整体重建）。
    #    ⇒ 规则：**首次安装才建 .bak-$TS**；之后每次安装另存 .pre-<时间戳>。
    if [ -f "$BAK/r7s_zlsapplnk.conf.bak-$TS" ]; then
        echo "  备份已存在，不覆盖（保留首次安装时的原始状态）"
    else
        cp "$ETC/zlsapplnk.conf" "$BAK/r7s_zlsapplnk.conf.bak-$TS" && echo "  backed up zlsapplnk.conf"
    fi
    STAMP=$(date +%H%M%S)
    cp "$ETC/zlsapplnk.conf" "$BAK/r7s_zlsapplnk.conf.pre-$STAMP"
    echo "  当前状态另存 r7s_zlsapplnk.conf.pre-$STAMP"
    for L in zh_CN en_US; do
        if [ -f "$BAK/r7s_zlsapplnk_$L.conf.bak-$TS" ]; then
            echo "  [$L] 备份已存在，不覆盖"
        else
            [ -f "$ETC/zlsapplnk_$L.conf" ] &&
                cp "$ETC/zlsapplnk_$L.conf" "$BAK/r7s_zlsapplnk_$L.conf.bak-$TS" &&
                echo "  backed up zlsapplnk_$L.conf"
        fi
        [ -f "$ETC/zlsapplnk_$L.conf" ] &&
            cp "$ETC/zlsapplnk_$L.conf" "$BAK/r7s_zlsapplnk_$L.conf.pre-$STAMP"
    done

    echo "== 2) 放图标 =="
    mount -o remount,rw /opt || { echo "  remount rw FAILED"; return 1; }
    # 图标按名隐式查找：pics/apps/<lang>/<页面目录>/<名>.png
    # 页面目录**不只 desktop 一个**：实测 /opt/.../pics/apps/zh_CN/ 下有
    #   Applications  DesktopSettings  OffenUsed  SettingMore  Tools
    #   desktop  functionreading  lawrelated  mediatools  network
    #   networkbooklist  onlinelibrary  telecommunication
    # ⇒ 入口要出现在哪个页面，就得把图标放到**那个页面目录**里。
    # 我们把图标铺到所有存在的页面目录（每个 1575 B，代价可忽略）。
    #
    # 优先用**专属图标** /user/r7s_koreader_icon.png；没有就退回借
    # 厂商自己的 usekoreader.png（KOReader 设置那个图标，书+K，一眼能认）。
    # ⚠️ **不要**借 library.png：它和「我的书屋」md5 完全一样 ⇒ 肉眼分不出，会点错。
    SRC=""
    if [ -f /user/r7s_koreader_icon.png ]; then
        SRC=/user/r7s_koreader_icon.png
        echo "  icon source: /user/r7s_koreader_icon.png"
    fi
    for L in zh_CN en_US; do
        [ -d "$PICS/$L" ] || continue
        for D in "$PICS/$L"/*; do
            [ -d "$D" ] || continue
            if [ -n "$SRC" ] && [ -f "$SRC" ]; then
                cp "$SRC" "$D/$APP.png" && cp "$SRC" "$D/${APP}_act.png" \
                    && echo "  icon: $L/$(basename "$D")"
            elif [ -f "$D/usekoreader.png" ]; then
                cp "$D/usekoreader.png" "$D/$APP.png" \
                    && cp "$D/usekoreader.png" "$D/${APP}_act.png" \
                    && echo "  icon(vendor): $L/$(basename "$D")"
            else
                echo "  WARN: 没有可用图标：$L/$(basename "$D")"
            fi
        done
    done

    echo "== 3) 清理 v1 残骸 =="
    # v1 用的 app id 是 `koreader`，那会踩到厂商的 bin/koreader（→quicklauncher）
    # ⇒ 删掉它的**语言包段**和**主 conf apps= 列表里的条目**。
    # ⚠️ 只删 `,koreader`（列表元素形式）；`[r7skoreader]`/`name=KOReader` 不受影响。
    # ⚠️ 厂商原始 conf 里本来就没有 `koreader`（已用 /opt_orig 核对过）⇒ 删它是安全的。
    for L in zh_CN en_US; do
        F="$ETC/zlsapplnk_$L.conf"
        [ -f "$F" ] || continue
        sed -i '/^\[koreader\]$/,/^$/d' "$F"
    done
    sed -i 's/,koreader//g' "$ETC/zlsapplnk.conf"
    rm -f "$PICS/zh_CN"/*/koreader.png "$PICS/zh_CN"/*/koreader_act.png \
          "$PICS/en_US"/*/koreader.png "$PICS/en_US"/*/koreader_act.png
    echo "  v1 残骸已清（[koreader] 段 + apps= 里的 koreader + koreader*.png）"

    echo "== 4) 新建 bin/${APP}（普通文件，shebang ⇒ execve 直接能跑）=="
    # QProcess::start("<qpeDir>/bin/<appId>") → execve("/opt/.../bin/r7skoreader")
    # ⇒ 必须是**普通文件**（不是 symlink）：symlink 会被 getLnkAppName 认成
    #    quicklauncher 插件宿主而走另一条路。
    cat > "$BIN/$APP" <<'BINEOF'
#!/bin/sh
# 原厂 launcher 的 KOReader 入口（由 QProcess::start execve 触发）。
# exec 保持 pid 不变 ⇒ qpe 的 QProcess 看到的是同一个进程 ⇒ 它退出时
# qpe 能把显示交还原厂界面。
exec /user/r7s_ko_entry.sh "$@"
BINEOF
    chmod 755 "$BIN/$APP"
    ls -l "$BIN/$APP"

    echo "== 5) 改主 conf（把入口挂到**看得见的页面**）=="
    add_to_apps() {
        awk -v sec="[$1]" -v add="$APP" '
            /^\[/ { cur = $0 }
            /^apps=/ {
                if (cur == sec && index($0, add) == 0) { print $0 "," add; next }
            }
            { print }
        ' "$ETC/zlsapplnk.conf" > /tmp/r7s_zlsapplnk.new || return 1
        cp /tmp/r7s_zlsapplnk.new "$ETC/zlsapplnk.conf" || return 1
        echo "  +$APP -> [$1]"
    }
    add_to_apps desktop
    add_to_apps Settings
    add_to_apps SettingMore
    grep -n '^apps=' "$ETC/zlsapplnk.conf"

    echo "== 6) 改语言包（只要 name=）=="
    # ⚠️ **不要写 exec=**（死键，没有任何读取点）
    # ⚠️ **不要写 args=**（args 会变成 argv[1]；这里不需要任何参数）
    for L in zh_CN en_US; do
        F="$ETC/zlsapplnk_$L.conf"
        [ -f "$F" ] || continue
        sed -i "/^\[$APP\]$/,/^$/d" "$F"
        cat >> "$F" <<CONF

[$APP]
name=KOReader
CONF
        echo "  --- $L ---"
        tail -n 4 "$F"
    done

    mount -o remount,ro /opt
    echo "== done（/opt 已 remount 回 ro）=="
}

rollback_entry() {
    mount -o remount,rw /opt || { echo "  remount rw FAILED"; return 1; }
    if [ -f "$BAK/r7s_zlsapplnk.conf.bak-$TS" ]; then
        cp "$BAK/r7s_zlsapplnk.conf.bak-$TS" "$ETC/zlsapplnk.conf" && echo "  restored zlsapplnk.conf"
    fi
    for L in zh_CN en_US; do
        if [ -f "$BAK/r7s_zlsapplnk_$L.conf.bak-$TS" ]; then
            cp "$BAK/r7s_zlsapplnk_$L.conf.bak-$TS" "$ETC/zlsapplnk_$L.conf" && echo "  restored zlsapplnk_$L.conf"
        fi
    done
    rm -f "$PICS/zh_CN"/*/$APP.png "$PICS/zh_CN"/*/${APP}_act.png \
          "$PICS/en_US"/*/$APP.png "$PICS/en_US"/*/${APP}_act.png && echo "  removed icons"
    rm -f "$PICS/zh_CN"/*/koreader.png "$PICS/zh_CN"/*/koreader_act.png \
          "$PICS/en_US"/*/koreader.png "$PICS/en_US"/*/koreader_act.png
    rm -f "$BIN/$APP" && echo "  removed bin/$APP"
    rm -f /user/r7s_ko_entry.sh /user/r7s_ko_entry.mode && echo "  removed entry script"
    mount -o remount,ro /opt
    echo "== rolled back =="
}

status_entry() {
    echo "--- 主 conf 的 apps= ---"
    grep -n '^apps=' "$ETC/zlsapplnk.conf"
    echo "--- bin/$APP ---"
    ls -l "$BIN/$APP" 2>&1
    echo "--- 语言包里的 [$APP] ---"
    for L in zh_CN en_US; do
        echo "  [$L]"
        sed -n "/^\[$APP\]$/,/^$/p" "$ETC/zlsapplnk_$L.conf"
    done
    echo "--- 图标 ---"
    ls -l "$PICS/zh_CN"/*/$APP.png "$PICS/en_US"/*/$APP.png 2>&1 | head -30
    echo "--- 入口脚本模式 ---"
    cat /user/r7s_ko_entry.mode 2>&1
    echo "--- 入口日志 ---"
    tail -n 5 /user/r7s_ko_entry.log 2>&1
    echo "--- /opt 挂载 ---"
    mount | grep ' /opt '
}

case "$1" in
install)  install_entry ;;
entry)    echo "real" > /user/r7s_ko_entry.mode; echo "mode=real (正式入口：会切界面)" ;;
probe)    echo "probe" > /user/r7s_ko_entry.mode; echo "mode=probe (只写日志)" ;;
rollback) rollback_entry ;;
status)   status_entry ;;
*)        echo "usage: $0 {install|entry|probe|rollback|status}"; exit 1 ;;
esac
