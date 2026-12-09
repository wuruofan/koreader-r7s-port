#!/bin/sh
# wifi-probe.sh -- 观察"谁在建链、谁在拆链"，只记录，不改变任何行为。
#
# 为什么需要它（2026-10-20 决定）：
#   用户的担心是"怕 Qtopia 拆链，拆掉刚建立的链接"。这个担心有 2026-10-17 的
#   实测支撑：guard 抢先 insmod 出来的 wlan0 被 Qtopia 的 WiFi 服务撤掉
#   （disablewifi → ifconfig down + rm_wifi_mod），udhcpc 报
#   "SIOCGIFINDEX: No such device"，表现是"开机一直连不上，必须手动打开"。
#
#   要不要动 boot grace（现在每次开机白等 10-11s，占 37s 冷启的 27%），取决于
#   一个**目前没人知道的事实**：
#     Qtopia 在 guard 建链之后，会不会再来拆一次？
#   不知道就不能改 —— grace 正是防这个竞争的，砍掉它撞上就是"开机连不上"，
#   而那种故障在无人值守场景下等于失联。所以这里只做观测，把事实攒出来再决定。
#
# 观测点（两个，都是当前链路上真实存在的动作点）：
#   1) ins_wifi_mod 被调用 —— **建链**。谁调的？调用时 wlan0 在不在？模块加载了没？
#      它是唯一会 insmod 同一模块两次的动作，也是 10-17 那个坑里真正危险的一步：
#      disablewifi 被拦住了，但 ins_wifi_mod 拦不住（重复 insmod 同一 .ko）。
#   2) disablewifi 被调用 —— **拆链**。我们已给它打过补丁（被拦住时只记一行
#      BLOCKED 到 net.log），但补丁**只在拦住时**记录；没拦住（guard 死了 /
#      锁文件没了）就是静默地把链拆掉。包装层记录**每一次**调用，不管拦没拦。
#
# ⚠️⚠️ 部署方式：**只写 overlay 的 upperdir，不改名、不动 lowerdir**。
#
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
#     ⇒ 包装脚本的**原逻辑副本放在 /user 下**（持久分区，可读写），
#        upperdir 里只放一个"记录 + 转调 /user 下副本"的薄壳。
#
#   回滚 = 从 upperdir 删掉同名文件 ⇒ 视图立刻回落到 lowerdir 的原厂文件。
#   ⚠️ 删完之后要 `mount -o remount,ro /opt` 刷新 overlay 视图缓存
#      （已缓存的 dentry 不会自动失效，实测会一直看到旧内容）。
#
# 用法：
#   sh wifi-probe.sh install     # 安装包装
#   sh wifi-probe.sh uninstall   # 完整回滚
#   sh wifi-probe.sh report      # 打印观测结果
#
# 产出（/user/wifi_probe.log，持久分区）：
#   每次被调用一行，含 uptime、调用者进程链、调用前 wlan0/IP/模块/supplicant 状态。

LOG=/user/wifi_probe.log
STAMP=/user/r7s_wifi_probe_on
UPPER=/overlay/system/script
SAVE=/user/r7s_wifi_probe_orig

say() { echo "[wifi-probe] $*"; }

# 装到设备上的包装层模板。$1 = 事件名
#
# ⚠️ 这里的内容会经过 sed 替换后写到 upperdir，**必须全 ASCII**：
#    sed 处理多字节 UTF-8 时按字节处理，中文注释会被切坏成非法字节，
#    文件就成了 "binary"，后续 grep / sh -n 全部失灵（2026-10-20 实测）。
emit_wrapper() {
    cat <<'PROBE_EOF'
#!/bin/sh
# wifi-probe wrapper: record only, behaviour unchanged.
# Original script copy: /user/r7s_wifi_probe_orig/__EV__ (byte-identical).
PROBE_LOG=/user/wifi_probe.log
PROBE_EV=__EV__

# Caller chain: walk up to 4 parent levels at runtime.
_chain=""
_p=$$
_i=0
while [ "$_i" -lt 4 ]; do
    _pp=$(awk '{print $4}' "/proc/$_p/stat" 2>/dev/null)
    [ -n "$_pp" ] || break
    [ "$_pp" = "1" ] && { _chain="$_chain <init>"; break; }
    [ "$_pp" = "$_p" ] && break
    _c=$(tr "\0" " " <"/proc/$_pp/cmdline" 2>/dev/null | cut -c1-70)
    [ -n "$_c" ] || break
    _chain="$_chain | $_c"
    _p=$_pp
    _i=$((_i + 1))
done

_up=$(cut -d" " -f1 /proc/uptime 2>/dev/null)
_wlan0=no; [ -d /sys/class/net/wlan0 ] && _wlan0=yes
_flags=$(cat /sys/class/net/wlan0/flags 2>/dev/null)
_addr=$(ifconfig wlan0 2>/dev/null | grep "inet addr" | sed "s/.*inet addr:\([0-9.]*\).*/\1/")
[ -n "$_addr" ] || _addr=-
_mod=$(grep -c "^bcmdhd " /proc/modules 2>/dev/null)
[ -n "$_mod" ] || _mod=0
_supp=$(ps 2>/dev/null | grep "[w]pa_supplicant" | wc -l)
printf "%s | ev=%s | up=%s | wlan0=%s flags=%s ip=%s bcmdhd=%s supp=%s | caller=%s\n" \
  "$(date "+%Y-%m-%d %H:%M:%S")" "$PROBE_EV" "$_up" "$_wlan0" "$_flags" "$_addr" \
  "$_mod" "$_supp" "$_chain" >>"$PROBE_LOG" 2>/dev/null
exec /user/r7s_wifi_probe_orig/__EV__ "$@"
PROBE_EOF
}

case "$1" in

install)
    say "安装探针（overlay upperdir 包装，不改名、不动 lowerdir）"

    # 1) 先把原脚本内容存到 /user（持久分区，可写）
    mkdir -p "$SAVE" || { say "无法创建 $SAVE"; exit 1; }
    for _t in ins_wifi_mod disablewifi; do
        if [ -f "$SAVE/$_t" ]; then
            say "  $_t 原件已在 ${SAVE}，跳过备份"
            continue
        fi
        if [ ! -f "/opt/script/$_t" ]; then
            say "  警告：/opt/script/$_t 不存在，跳过"
            continue
        fi
        cp "/opt/script/$_t" "$SAVE/$_t" || { say "  $_t 备份失败"; continue; }
        chmod +x "$SAVE/$_t"
        say "  $_t 原件已存到 $SAVE/$_t (md5 $(md5sum "$SAVE/$_t" | cut -d' ' -f1))"
    done

    # 2) 在 upperdir 写包装层。**必须用占位符换 tab** ——
    #    telnet 传输会吃掉真 tab（实测 45 B 的文件传过去变 43 B）。
    for _t in ins_wifi_mod disablewifi; do
        [ -f "$SAVE/$_t" ] || continue
        _src="$SAVE/$_t"
        _tmp="$SAVE/$_t.wrapsrc"
        sed -e 's/\t/<<<R7STAB>>>/g' "$_src" >"$_tmp"
        {
            emit_wrapper | sed -e "s/__EV__/$_t/g"
        } >"$SAVE/$_t.wrap"
        sed 's/<<<R7STAB>>>/\t/g' "$SAVE/$_t.wrap" >"$UPPER/$_t" 2>/dev/null
        if [ ! -s "$UPPER/$_t" ]; then
            say "  $_t 写入 upperdir 失败"
            continue
        fi
        chmod 755 "$UPPER/$_t" 2>/dev/null
        rm -f "$_tmp"
        say "  $_t 包装已写入 upperdir"
    done

    # 3) 刷新 overlay 视图（已缓存的 dentry 不会自动更新）
    mount -o remount,ro /opt 2>/dev/null

    {
        echo "# wifi-probe 安装于 $(date '+%Y-%m-%d %H:%M:%S')"
        echo "# boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
    } >"$LOG"
    echo "$STAMP" >"$STAMP"
    say "探针已启用，日志：$LOG"
    say "回滚：sh wifi-probe.sh uninstall"
    ;;

uninstall)
    say "回滚探针"
    for _t in ins_wifi_mod disablewifi; do
        if [ -f "$UPPER/$_t" ]; then
            rm -f "$UPPER/$_t" && say "  $_t 已从 upperdir 删除（视图将回落到原厂文件）"
        else
            say "  $_t upperdir 里没有包装层，跳过"
        fi
    done
    # 刷新视图：没有这一步，/opt 还会一直显示被删掉的旧内容
    mount -o remount,ro /opt 2>/dev/null
    for _t in ins_wifi_mod disablewifi; do
        if [ -f "/opt/script/$_t" ]; then
            say "  $_t 现在 md5=$(md5sum "/opt/script/$_t" | cut -d' ' -f1)"
        else
            say "  警告：$_t 视图里也不存在了！用 $SAVE/$_t 手动恢复"
        fi
    done
    rm -f "$STAMP"
    say "完成。原脚本副本仍留在 ${SAVE}（供比对），确认无误后可删。"
    ;;

report)
    say "探针状态"
    if [ -f "$STAMP" ]; then say "  已启用"; else say "  未启用（stamp 文件不存在）"; fi
    for _t in ins_wifi_mod disablewifi; do
        if [ -f "$UPPER/$_t" ]; then
            say "  $_t = 已包装（upperdir），原件在 $SAVE/$_t"
        else
            say "  $_t = 未包装"
        fi
    done
    echo
    say "日志：$LOG"
    if [ -s "$LOG" ]; then
        echo "--- 内容 ---"
        cat "$LOG"
        echo "--- 统计 ---"
        echo "总行数:        $(grep -vc '^#' "$LOG")"
        echo "ins_wifi_mod:  $(grep -c 'ev=ins_wifi_mod' "$LOG")"
        echo "disablewifi:   $(grep -c 'ev=disablewifi' "$LOG")"
    else
        echo "  (空)"
    fi
    ;;

*)
    echo "用法: sh wifi-probe.sh {install|uninstall|report}"
    exit 1
    ;;
esac
