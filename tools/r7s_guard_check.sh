#!/bin/sh
# 离线验证 guard 的健康判据、重建决策与 v6.3 窄规则（不碰真设备、不重启）
#
# 为什么必须离线验
# ----------------
# 这里验的是**判活逻辑**——判错的后果是"该修的不修"（设备失联 = §0.1 生命通道断）
# 或"不该修的乱修"（跑 udhcpc → 路由抖 → 喂 Qtopia 的 WifiDog → 自激循环）。
# 两种后果都不能靠真机撞：前者要等断链，后者要等几十分钟看计数。
# 而这些判据**是纯布尔逻辑**，可以在沙箱里穷举。
#
# 被验的决策表（来自 build/r7s/r7s_net_guard.sh）：
#   v6.2：L1 = carrier=1 且 有 IPv4 且 有默认路由
#         healthy() = L1；L1 不齐才重建
#   v6.3：L1 齐 + supplicant 已死 + ping 连续失败 ≥ PFAIL_HEAL_S
#         （阈值**从 guard 源码取**，不在这儿写死 —— 单一真相源）
#         ⇒ HEAL（只 start_vendor，不跑 dhcp、不动 ifconfig、不 kill_supp）
#
# 用法：sh tools/r7s_guard_check.sh   （任何机器上都能跑，不需要设备）

rc=0
pass=0
fail=0

t() {
    # t "说明" "实际" "期望"
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  ok    %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s (got %s want %s)\n' "$1" "$2" "$3"
        rc=1
    fi
}

# ---------------------------------------------------------------------------
# 沙箱化的判据函数。变量用 M_ 前缀，避免和真脚本的同名变量混。
# ---------------------------------------------------------------------------
M_CARRIER=1
M_IP=yes
M_GW=192.168.1.1
M_SUPP=1
M_PING=yes

m_have_carrier() { [ "$M_CARRIER" = "1" ]; }
m_have_ip() { [ "$M_IP" = "yes" ]; }
m_gw() { echo "$M_GW"; }
m_suppn() { echo "$M_SUPP"; }
m_have_link() { [ "$M_PING" = "yes" ]; }

m_link_structured() { m_have_carrier && m_have_ip && [ -n "$(m_gw)" ]; }
m_healthy() { m_link_structured; }

# 沙箱化的"重建决策"。**注意**：真脚本里已经没有 `need_rebuild()` 这个函数了
#   （减熵：healthy() = L1，主循环"healthy 就 continue，否则重建" ⇒ 走到重建
#   分支时 L1 必然不齐，不需要再判一次）。
#   这里保留它纯粹是为了把决策表写成可读的形式 —— 语义与真脚本一致。
m_need_rebuild() { ! m_link_structured; }

m_decide() {
    if m_need_rebuild; then echo REBUILD; else echo HOLD; fi
}

reset() {
    M_CARRIER=1
    M_IP=yes
    M_GW=192.168.1.1
    M_SUPP=1
    M_PING=yes
    # v6.3 沙箱状态：连续失败起始"uptime"（0 = 当前通）与沙箱时钟。
    M_PFAIL_SINCE=0
    M_NOW=1000
}

echo "1) 稳态：一切正常"
reset
t "healthy"     "$(m_healthy && echo yes || echo no)"  "yes"
t "need_rebuild" "$(m_decide)" "HOLD"

echo
echo "2) ⭐ 核心场景：supplicant 被 Qtopia 杀了，链路仍然完好"
reset
M_SUPP=0
t "healthy 仍为 yes（不再被 supp 判死）" "$(m_healthy && echo yes || echo no)" "yes"
t "决策 = HOLD（不重建 ⇒ 不跑 udhcpc ⇒ 路由不抖）" "$(m_decide)" "HOLD"

echo
echo "3) 同上，但 ping 也不通（ping 不可信，不能因此判要修）"
reset
M_SUPP=0
M_PING=no
t "healthy 仍为 yes" "$(m_healthy && echo yes || echo no)" "yes"
t "决策 = HOLD" "$(m_decide)" "HOLD"

echo
echo "4) 真断链的各种形态：都必须重建"
reset
M_CARRIER=0
t "carrier 掉 ⇒ REBUILD" "$(m_decide)" "REBUILD"

reset
M_IP=no
t "IPv4 没了 ⇒ REBUILD" "$(m_decide)" "REBUILD"

reset
M_GW=""
t "默认路由没了 ⇒ REBUILD" "$(m_decide)" "REBUILD"

reset
M_CARRIER=0
M_IP=no
M_GW=""
M_SUPP=0
M_PING=no
t "全坏 ⇒ REBUILD" "$(m_decide)" "REBUILD"

echo
echo "5) 边界：路由存在但 ping 不通（只丢包）⇒ 不重建"
reset
M_PING=no
t "healthy = yes" "$(m_healthy && echo yes || echo no)" "yes"
t "决策 = HOLD" "$(m_decide)" "HOLD"

echo
echo "6) 边界：supplicant 在、但 carrier 掉 ⇒ 仍要重建（不能只看 supp）"
reset
M_SUPP=1
M_CARRIER=0
t "决策 = REBUILD" "$(m_decide)" "REBUILD"

echo
echo "7) ⭐ 回归：v6.1 的旧判据在这些场景下会误判（证明改动真的有用）"
# 旧判据：healthy = carrier && ip && supp>0 && ping
old_healthy() {
    m_have_carrier && m_have_ip && [ "$(m_suppn)" -gt 0 ] && m_have_link
}
reset
M_SUPP=0
t "v6.1 会判不健康" "$(old_healthy && echo yes || echo no)" "no"
t "v6.2 判健康"     "$(m_healthy && echo yes || echo no)"  "yes"

reset
M_PING=no
M_SUPP=1
t "v6.1 会判不健康（ping 骗人）" "$(old_healthy && echo yes || echo no)" "no"
t "v6.2 判健康"                  "$(m_healthy && echo yes || echo no)"  "yes"

# ---------------------------------------------------------------------------
# v6.3 沙箱：窄规则。
# 镜像真脚本健康路径里的这一段（**必须直接调用、不能放进 $( ) 命令替换**，
# 否则状态修改发生在子 shell 里，父 shell 看不到）：
#   snapshot_ping: ping ok    -> pfail_since=0, return 0
#                  ping FAILED-> pfail_since 首次记为 now, return 1
#   if ! snapshot_ping; then
#       if suppn==0 && now-pfail_since >= PFAIL_HEAL_S -> HEAL + pfail_since=0
#   fi
# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# ⛔ 阈值**从 guard 源码里取**，不在这儿写死。
#
#   2026-10-26 实测踩到：guard 把 PFAIL_HEAL_S 由 600 改成 120 之后，
#   闸门里写死的 600 就成了**第二真相源** ⇒ 源码一致性断言挂了（262/14）。
#   ⇒ 闸门验的必须是**同一张决策表**，不能是它自己抄的一份。
#   以后再改阈值，这里**不用动**（自动跟着走）。
# ---------------------------------------------------------------------------
GUARD_SRC=build/r7s/r7s_net_guard.sh
PFAIL_HEAL_S=$(sed -n 's/^PFAIL_HEAL_S=\([0-9][0-9]*\).*/\1/p' "$GUARD_SRC" 2>/dev/null | head -1)
if [ -z "$PFAIL_HEAL_S" ]; then
    echo "!! 闸门无法从 $GUARD_SRC 读到 PFAIL_HEAL_S= —— 先按 0 跑（所有 v6.3 断言会挂）"
    PFAIL_HEAL_S=0
fi
echo "== 阈值来源：$GUARD_SRC ⇒ PFAIL_HEAL_S=$PFAIL_HEAL_S =="

m_snapshot_ping() {
    if [ "$M_PING" = yes ]; then
        M_PFAIL_SINCE=0
        return 0
    fi
    [ "$M_PFAIL_SINCE" = 0 ] && M_PFAIL_SINCE=$M_NOW
    return 1
}

# 一次完整检查轮的 v6.3 决策，结果放 M_RESULT（HEAL / HOLD）。
m_v63_tick() {
    M_RESULT=HOLD
    if ! m_snapshot_ping; then
        if [ "$M_SUPP" = 0 ] \
           && [ $((M_NOW - M_PFAIL_SINCE)) -ge "$PFAIL_HEAL_S" ]; then
            M_PFAIL_SINCE=0
            M_RESULT=HEAL
        fi
    fi
}

echo
echo "8) v6.3 窄规则：两个条件必须同时成立"
reset
M_SUPP=0
M_PING=no
M_PFAIL_SINCE=$((M_NOW - PFAIL_HEAL_S - 1))   # 已连续失败 (阈值+1)s，supp 已死
m_v63_tick
t "supp 死 + 失败 (阈值+1)s ⇒ HEAL" "$M_RESULT" "HEAL"
t "HEAL 后 streak 清零（不会连续触发）" "$M_PFAIL_SINCE" "0"

M_SUPP=0
M_PING=no
m_v63_tick                        # 同一时钟再失败一轮：streak 从 0 重新计
t "HEAL 后立刻再失败 ⇒ HOLD（每 ${PFAIL_HEAL_S}s 最多一次）" "$M_RESULT" "HOLD"

reset
M_SUPP=0
M_PING=no
M_PFAIL_SINCE=$((M_NOW - PFAIL_HEAL_S))
m_v63_tick
t "边界：刚好阈值 ⇒ HEAL" "$M_RESULT" "HEAL"

reset
M_SUPP=0
M_PING=no
M_PFAIL_SINCE=$((M_NOW - PFAIL_HEAL_S + 1))
m_v63_tick
t "边界：阈值-1s ⇒ HOLD（阈值内不动手）" "$M_RESULT" "HOLD"

reset
M_SUPP=1
M_PING=no
M_PFAIL_SINCE=$((M_NOW - 3600))
m_v63_tick
t "supp 活着 + 失败 1 小时 ⇒ HOLD（不碰 supp）" "$M_RESULT" "HOLD"

reset
M_SUPP=0
M_PING=yes
m_v63_tick
t "ping 通 + supp 死 ⇒ HOLD（v6.2 场景不变）" "$M_RESULT" "HOLD"
t "ping 通 ⇒ streak 清零" "$M_PFAIL_SINCE" "0"

echo
echo "9) streak 累计与清零（不预设 pfail_since，全靠 tick 累加）"
reset
M_SUPP=0
M_PING=no
m_v63_tick                        # since=1000
M_NOW=$((1000 + PFAIL_HEAL_S - 1))
m_v63_tick
t "累计 (阈值-1)s ⇒ HOLD" "$M_RESULT" "HOLD"
M_NOW=$((1000 + PFAIL_HEAL_S))
m_v63_tick
t "累计 阈值 s ⇒ HEAL" "$M_RESULT" "HEAL"
t "HEAL 后清零" "$M_PFAIL_SINCE" "0"

reset
M_SUPP=0
M_PING=no
m_v63_tick                        # since=1000
M_NOW=1500
m_v63_tick                        # 500s
M_PING=yes
m_v63_tick                        # 成功一轮 ⇒ 清零
M_PING=no
M_NOW=1510
m_v63_tick
t "中途成功过 ⇒ 从 0 重新计 ⇒ HOLD" "$M_RESULT" "HOLD"
t "重新计时后 since=1510" "$M_PFAIL_SINCE" "1510"

echo
echo "10) ⭐ 反例回归：2026-10-20 22:35–00:04 的 85 分钟失联，v6.3 必须能自愈"
#   当时：carrier/ip/默认路由全程在（L1 全绿），supp 已死，ping 不通 ——
#   v6.2 判"健康"什么都不做，聋了 85 分钟。窄规则就是为了这一帧。
reset
M_SUPP=0
M_PING=no
M_NOW=6000
M_PFAIL_SINCE=900                 # 已连续失败 5100s
m_v63_tick
t "85 分钟失联场景 ⇒ HEAL" "$M_RESULT" "HEAL"

echo
echo "11) 源码一致性（v6.2 判据）"
GUARD=$GUARD_SRC
if [ -f "$GUARD" ]; then
    # healthy() 的定义行里不能出现 suppn
    hline=$(grep -n '^healthy()' "$GUARD" | head -1)
    t "healthy() 定义行存在" "$([ -n "$hline" ] && echo yes || echo no)" "yes"
    case "$hline" in
        *suppn*) t "healthy() 不含 suppn" "bad" "good";;
        *)       t "healthy() 不含 suppn" "good" "good";;
    esac
    # link_structured 必须存在
    t "link_structured() 存在" \
      "$(grep -c '^link_structured()' "$GUARD" | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # 减熵：need_rebuild 和它的死分支都不该再有（可执行代码里）
    t "need_rebuild 已删（减熵）" \
      "$(grep -c '^need_rebuild()' "$GUARD" | awk '{print ($1==0)?"yes":"no"}')" "yes"
    t "死分支已删（可执行代码里没有）" \
      "$(grep -n 'link intact without supplicant' "$GUARD" | grep -vE ':[[:space:]]*#' | grep -c . | awk '{print ($1==0)?"yes":"no"}')" "yes"
    # 主循环里**可执行代码**不能再有"无条件 start_vendor"。
    #   只看非注释行；函数定义行（start_vendor() {）与
    #   "接口缺失/接口 down" 那两条路径（本来就该重建）不算违规。
    # ⚠️ 用 [[:space:]] 而不是 \s —— toybox grep（0.8.13）不支持 \s，
    #   会让 `:[[:space:]]*#` 匹配不到任何东西 ⇒ 注释行里的 start_vendor 全被算成"裸调用"，
    #   本项假失败（53 项里唯一那项）。[[:space:]] 在 BSD / GNU / toybox 上都对。
    bare=$(grep -n 'start_vendor' "$GUARD" \
           | grep -vE ':[[:space:]]*#' \
           | grep -vE '^[0-9]+:start_vendor\(\)' \
           | grep -vE '^[0-9]+:[[:space:]]+start_vendor[[:space:]]+#' \
           | grep -vE '^[0-9]+:[[:space:]]+start_vendor$' \
           | head -1)
    t "主循环无裸 start_vendor" "$bare" ""
    # 快照里必须记 ping（诊断用）
    t "snapshot_ping 已接线" \
      "$(grep -c 'snapshot_ping' "$GUARD" | awk '{print ($1>1)?"yes":"no"}')" "yes"
    # 统计变量必须在（判断 C 路线有没有用的唯一数据源）
    t "supp_kills 统计已接线" \
      "$(grep -c 'supp_kills' "$GUARD" | awk '{print ($1>1)?"yes":"no"}')" "yes"
    # ⭐ 回归项：had_supp 必须是**边沿**而不是电平。
    #   v6.2 初版只写 `had_supp=1` 从不复位 ⇒ 一旦见过一次 supplicant>0，
    #   之后每个 tick 都会重复记同一次死亡（实测 22:20–22:26 记了 20 次，
    #   实际只发生过 1 次真实死亡）。计数失真 ⇒ C 路线的数据源就废了。
    #   要求：存在把 had_supp 复位为 0 的可执行语句。
    # 注意：初始化那一行（`had_supp=0`，单独成行、不带 if）不算复位路径。
    # grep 输出是 `行号:内容`，所以要先剥掉行号前缀再判断"整行就是 had_supp=0"。
    reset_line=$(grep -n 'had_supp=0' "$GUARD" \
            | grep -vE ':[[:space:]]*#' \
            | sed 's/^[0-9]*://' \
            | grep -vE '^[[:space:]]*had_supp=0[[:space:]]*$' \
            | head -1)
    t "had_supp 有复位路径（非只置1）" \
      "$([ -n "$reset_line" ] && echo yes || echo no)" "yes"
    # 且复位必须与当前值同步（if/else 形式），不是无条件清零
    t "had_supp 与当前值同步" \
      "$(grep -c 'if \[ "\$supp_now" -gt 0 \]; then had_supp=1; else had_supp=0; fi' "$GUARD" | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # POSIX sh（busybox ash）没有 `?:` 三元运算符 —— 用到了就是语法错
    t "无 bash 专有的 ?: 三元运算符" \
      "$(grep -n 'supp_now > 0 ?' "$GUARD" | grep -c . | awk '{print ($1==0)?"yes":"no"}')" "yes"
else
    echo "  (跳过源码一致性检查：找不到 ${GUARD}，请从仓库根运行)"
fi

echo
echo "12) 源码一致性（v6.3 窄规则）"
if [ -f "$GUARD" ]; then
    t "guard 的 PFAIL_HEAL_S 与闸门取到的同一个值（单一真相源）" \
      "$(grep -c "^PFAIL_HEAL_S=$PFAIL_HEAL_S\$" "$GUARD" | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "PFAIL_HEAL_S 被引用（不止定义处）" \
      "$(grep -c 'PFAIL_HEAL_S' "$GUARD" | awk '{print ($1>1)?"yes":"no"}')" "yes"
    t "pfail_since 已初始化" \
      "$(grep -c '^pfail_since=0' "$GUARD" | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "supp_heals 计数器接线（init+inc+snapshot）" \
      "$(grep -c 'supp_heals' "$GUARD" | awk '{print ($1>2)?"yes":"no"}')" "yes"
    t "snapshot 带 pfail 诊断字段" \
      "$(grep -c 'pfail=${pfail_for}s' "$GUARD" | awk '{print ($1>0)?"yes":"no"}')" "yes"

    # snapshot_ping 本体：必须返回 0/1，并在 ping 通时清零 streak
    sp=$(awk '/^snapshot_ping\(\) \{/{f=1} f{print} /^\}/{if(f)exit}' "$GUARD")
    case "$sp" in
        *"pfail_since=0"*) t "ping 通 ⇒ streak 清零" "good" "good";;
        *)                 t "ping 通 ⇒ streak 清零" "bad" "good";;
    esac
    case "$sp" in
        *"return 0"*) t "snapshot_ping 返回 0（ok）" "good" "good";;
        *)            t "snapshot_ping 返回 0（ok）" "bad" "good";;
    esac
    case "$sp" in
        *"return 1"*) t "snapshot_ping 返回 1（FAILED）" "good" "good";;
        *)            t "snapshot_ping 返回 1（FAILED）" "bad" "good";;
    esac

    # HEAL 必须位于 `if ! snapshot_ping; then` 分支内（只在 ping 失败时考虑）
    hb=$(awk '/if ! snapshot_ping; then/{f=1} f{print} /supp_now=\$\(suppn\)/{if(f)exit}' "$GUARD")
    case "$hb" in
        *"stale association"*) t "HEAL 在 ping 失败分支内" "good" "good";;
        *)                     t "HEAL 在 ping 失败分支内" "bad" "good";;
    esac
    # HEAL 块绝不能碰 dhcp / ifconfig / kill_supp —— 这是"只重启 supplicant"的保证
    case "$hb" in
        *run_dhcp*|*kill_supp*|*ifconfig*) t "HEAL 块不跑 dhcp/不动网卡/不 kill_supp" "bad" "good";;
        *)                                t "HEAL 块不跑 dhcp/不动网卡/不 kill_supp" "good" "good";;
    esac
    # L1 不齐（state=bad）时必须重置计时窗口
    bad=$(awk '/^    state=bad/{f=1} f{print; n++} n>3{exit}' "$GUARD")
    case "$bad" in
        *pfail_since=0*) t "L1 不齐 ⇒ 重置计时窗口" "good" "good";;
        *)               t "L1 不齐 ⇒ 重置计时窗口" "bad" "good";;
    esac
else
    echo "  (跳过源码一致性检查：找不到 ${GUARD}，请从仓库根运行)"
fi

# ---------------------------------------------------------------------------
# v6.4：换网后 IP 必须跟着换（"界面显示上一张网的 IP" 的修复点）
# ---------------------------------------------------------------------------
echo
echo "13) ⭐ v6.4：网络身份变了 ⇒ 必须重取租约"

# 沙箱化「网络身份」与「租约切换」判定，语义与真脚本一致。
# ⚠️ M_ADDR 与 M_IP 是**两个不同的量**：
#    M_IP=yes/no 是 v6.2 的「有没有 IPv4」标志，M_ADDR 才是地址字符串。
#    混用会得到"IP=yes"这种荒谬值 —— 之前就是这么写错的。
M_NETID="<HOME_SSID>@<ROUTER_BSSID>"
M_ADDR=192.168.1.8
M_LAST_NETID=""
M_DHCP_RUNS=0

m_cur_netid() { echo "$M_NETID"; }
m_ipof() { echo "$M_ADDR"; }
m_run_dhcp() { M_DHCP_RUNS=$((M_DHCP_RUNS + 1)); }

# 真脚本的判据（见 build/r7s/r7s_net_guard.sh v6.4 段）：
#   身份变了 ⇒ run_dhcp ⇒ 再看 IP 的前两段有没有跟着变
m_netid_changed() {
    [ -n "$M_NETID" ] && [ -n "$M_LAST_NETID" ] && [ "$M_NETID" != "$M_LAST_NETID" ]
}
m_lease_switched() {
    _oldpfx=$(echo "${M_OLDIP:-}" | cut -d. -f1-3)
    _newpfx=$(echo "$M_ADDR" | cut -d. -f1-3)
    [ -n "$M_ADDR" ] && [ -n "$_oldpfx" ] && [ "$_newpfx" != "$_oldpfx" ]
}

echo "13a) 基线：第一次拿到身份只建基线，不重跑 DHCP"
reset
M_NETID="<HOME_SSID>@<ROUTER_BSSID>"
M_ADDR=192.168.1.8
M_LAST_NETID=""
M_DHCP_RUNS=0
t "第一次（无基线）不判为变化" "$(m_netid_changed && echo yes || echo no)" "no"
t "不跑 dhcp" "$M_DHCP_RUNS" "0"

echo "13b) 换到新网（不同 SSID 不同 BSSID）⇒ 触发重取租约"
reset
M_NETID="Office@aa:bb:cc:dd:ee:ff"
M_LAST_NETID="<HOME_SSID>@<ROUTER_BSSID>"
M_ADDR=192.168.2.214
M_DHCP_RUNS=0
M_OLDIP="$M_ADDR"
t "判定为网络变化" "$(m_netid_changed && echo yes || echo no)" "yes"
m_run_dhcp
M_ADDR=192.168.1.8          # udhcpc 拿到新租约
t "跑了 1 次 dhcp" "$M_DHCP_RUNS" "1"
t "租约确实换了（前两段不同）" "$(m_lease_switched && echo yes || echo no)" "yes"

echo "13c) ⚠️ 换网但 DHCP 握手失败 ⇒ 旧 IP 留在接口上 ⇒ 不能报成功"
reset
M_NETID="Office@aa:bb:cc:dd:ee:ff"
M_LAST_NETID="<HOME_SSID>@<ROUTER_BSSID>"
M_ADDR=192.168.2.214        # udhcpc -n 拿不到就退出 ⇒ IP 原封不动
M_DHCP_RUNS=0
M_OLDIP="$M_ADDR"
m_run_dhcp                  # 握手失败：IP 不变
t "租约**没有**换（判据必须看前两段，不能只看 L1）" \
  "$(m_lease_switched && echo yes || echo no)" "no"
t "L1 仍然是齐的（旧租约也满足 L1！）" \
  "$(m_link_structured && echo yes || echo no)" "yes"

echo "13d) 同一个 SSID 的另一个 AP（BSSID 不同）⇒ 也要判为变化"
reset
M_NETID="<HOME_SSID>@<PEER_BSSID>"
M_LAST_NETID="<HOME_SSID>@<ROUTER_BSSID>"
t "BSSID 不同 ⇒ 判为变化" "$(m_netid_changed && echo yes || echo no)" "yes"

echo "13e) 网络没变 ⇒ 不重跑 DHCP（这是 v6.2 拼命要避免的路由抖动源）"
reset
M_NETID="<HOME_SSID>@<ROUTER_BSSID>"
M_LAST_NETID="<HOME_SSID>@<ROUTER_BSSID>"
M_DHCP_RUNS=0
t "不判为变化" "$(m_netid_changed && echo yes || echo no)" "no"
t "不跑 dhcp" "$M_DHCP_RUNS" "0"

echo "13f) 源码一致性（v6.4）"
if [ -f "$GUARD" ]; then
    # ⚠️ 全部只查**可执行行**（去掉整行注释）。
    #    否则把某行注释掉就能骗过检查 —— 变异测试实测过这个洞。
    GEXEC=$(grep -v '^[[:space:]]*#' "$GUARD")
    t "cur_netid 函数已定义（可执行）" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^cur_netid() {' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "cur_ssid 函数已定义（可执行）" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^cur_ssid() {' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "cur_bssid 函数已定义（可执行）—— 同 SSID 多 AP 靠它区分" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^cur_bssid() {' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "last_netid 已在启动时取基线" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^last_netid=\$(cur_netid)' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "网络变化时调用 run_dhcp" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'network changed:' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "用 wpa_cli 读网络身份（不碰网卡）" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'wpa_cli' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "用绝对路径 /usr/sbin/wpa_cli" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^WPA_CLI=/usr/sbin/wpa_cli' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # ⚠️ 反向检查：**可执行代码**里绝不能出现 iwlist scan（会挂死 bcmdhd 驱动）。
    #    只查非注释行 —— 头部注释里那条警告本身写着 "iwlist wlan0 scan"。
    t "可执行代码里没有 iwlist scan（会挂死驱动致失联）" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'iwlist.*scan' | awk '{print ($1==0)?"yes":"no"}')" "yes"
    # 租约切换的判据必须是"/24 三段变了"，不能只看 L1
    # ⚠️ 提取范围必须锚在**整个 if/elif 链**上，不能用 "network changed:" → "last_netid=$netid"
    #    这种「就近配对」：v6.6 的跳过分支里也有 `last_netid=$netid`，用它当结束锚点会
    #    把范围截成跳过分支那一小段（判据逻辑整个漏掉），甚至从文件头的注释开始
    #    一直取到代码中段（把无关的 ifconfig/rmmod 也圈进来 ⇒ 误报「拆网卡」）。
    v64=$(awk '/^[[:space:]]+netid=\$\(cur_netid\)$/{f=1} f{print} /^[[:space:]]+elif \[ -n "\$netid" \]; then$/{if(f)exit}' "$GUARD")
    # ⚠️ 查**可执行行**，不能查整个块 —— 块里有注释写着 "run_dhcp"，
    #    整块 grep 会把注释也算进去，变异（把 run_dhcp 注释掉）就抓不到。
    # ⚠️ 而且必须匹配"整行就是 run_dhcp"：变异写成 `: # run_dhcp` 时
    #    整行仍然包含 "run_dhcp" 字样 ⇒ 宽松匹配会被骗过。
    v64exec=$(printf '%s\n' "$v64" | grep -v '^[[:space:]]*#')
    case "$v64exec" in
        *"run_dhcp"*) t "v6.4 分支里有可执行的 run_dhcp" "good" "good";;
        *)            t "v6.4 分支里有可执行的 run_dhcp" "bad" "good";;
    esac
    t "v6.4 分支里 run_dhcp 是独立命令（不是被注释掉的那行）" \
      "$(printf '%s\n' "$v64exec" | grep -c '^[[:space:]]*run_dhcp[[:space:]]*$' \
         | awk '{print ($1>0)?"yes":"no"}')" "yes"
    case "$v64" in
        *"cut -d. -f1-3"*) t "用 /24 三段判租约是否真换了" "good" "good";;
        *)                 t "用 /24 三段判租约是否真换了" "bad" "good";;
    esac
    # ⚠️ 只查「块里出现过 f1-3」太粗：把**其中一行**改成两段也能过（变异 M8 实测漏网）。
    #    比较单位错了会永远判「没换」（192.168.2.x 与 192.168.1.x 前两段都是 192.168），
    #    而这正是 v6.4 文档里记过的坑 ⇒ **两行都得是三段**。
    t "oldpfx 用三段" \
      "$(printf '%s\n' "$v64" | grep -c 'oldpfx=.*cut -d\. -f1-3' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "newpfx 用三段" \
      "$(printf '%s\n' "$v64" | grep -c 'newpfx=.*cut -d\. -f1-3' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # ⚠️ 绝不能出现拆网卡的动作（会切生命通道）
    case "$v64exec" in
        *"ifconfig"*down*|*"rmmod"*) t "v6.4 分支不拆网卡" "bad" "good";;
        *)                            t "v6.4 分支不拆网卡" "good" "good";;
    esac
    # ⚠️ 绝不能出现 iwlist scan（可执行行）
    case "$v64exec" in
        *iwlist*) t "v6.4 分支不跑 iwlist scan" "bad" "good";;
        *)         t "v6.4 分支不跑 iwlist scan" "good" "good";;
    esac
else
    echo "  (跳过源码一致性检查：找不到 $GUARD)"
fi

echo
echo "14) ⭐ 部署工具一致性（2026-10-22 真机连续踩到的坑）"
# 这些坑的共同形状：**看起来对、实际错**，靠人眼看 code review 一定会再犯，
# 而且每一个都是在真机上才暴露的（部署成功、guard 起来了，但 mode 是错的）。
DEP=tools/archive/r7s_deploy_v64.py
RB=build/r7s/r7s_net_rollback.sh
if [ -f "$DEP" ] && [ -f "$RB" ]; then
    # 只看可执行内容：剥掉纯注释行与空行
    dep=$(grep -v '^[[:space:]]*#' "$DEP" | grep -v '^[[:space:]]*$')
    rb=$(grep -v '^[[:space:]]*#' "$RB" | grep -v '^[[:space:]]*$')

    # B1 mode 传参：必须是 wrapper（/opt/script/startqpe）**同款**形式。
    #    写成单引号块内的 "$MODE" ⇒ 子 shell 里该变量未定义 ⇒ mode 变成空
    #    ⇒ guard 退回默认 expect-qpe ⇒ KOReader 路径下干等 120s 等一个
    #    永不到来的 Qtopia，且这期间没有自愈。
    case "$dep" in
      *'mode="$1"; shift'*) t "B1a 启动块用 mode=\"\$1\"; shift 取 mode" "good" "good";;
      *)                      t "B1a 启动块用 mode=\"\$1\"; shift 取 mode" "bad" "good";;
    esac
    case "$dep" in
      *'_ "$MODE"'*) t "B1b mode 以 argv[1] 字面传入（' _ \"\$MODE\"）" "good" "good";;
      *)               t "B1b mode 以 argv[1] 字面传入（' _ \"\$MODE\"）" "bad" "good";;
    esac
    case "$dep" in
      *'r7s_net_guard.sh "$MODE"'*) t "B1c 禁止块内 \"\$MODE\" 传参（会展开为空）" "bad" "good";;
      *)                            t "B1c 禁止块内 \"\$MODE\" 传参（会展开为空）" "good" "good";;
    esac

    # B2 mode 来源：权威是 marker 判据（与 wrapper 同规则），不是运行实例。
    #    从运行实例读 ⇒ 那个实例可能本身就是 mode 丢失后以默认 expect-qpe
    #    跑着的 ⇒ 读它只会把错误固化。
    case "$dep" in
      *'r7s_last_reader'*) t "B2a mode 来源是 marker 判据（与 wrapper 同规则）" "good" "good";;
      *)                    t "B2a mode 来源是 marker 判据（与 wrapper 同规则）" "bad" "good";;
    esac
    # 上一条太弱（全文出现即可），这一条要求**同一条 if 条件**里同时出现两个
    # marker —— 那正是 wrapper 的判据条件本身。（排除掉那行只是*打印* marker
    # 的 echo，否则判据被拆开也照样匹配。）
    if printf '%s\n' "$dep" | grep -qE 'if .*r7s_chooser_on.*r7s_last_reader'; then
        t "B2a2 marker 判据在同一条 if 条件里（与 wrapper 逐字一致）" "good" "good"
    else
        t "B2a2 marker 判据在同一条 if 条件里（与 wrapper 逐字一致）" "bad" "good"
    fi
    case "$dep" in
      *'*--no-qpe*) MODE='*) t "B2b 禁止从运行实例反推 mode" "bad" "good";;
      *)                            t "B2b 禁止从运行实例反推 mode" "good" "good";;
    esac

    # B3 备份路径必须与看门狗的 BAK 一致，否则看门狗回滚的是**另一场会话**的
    #    旧版本（真机上就是退回 10-18 的 v3）。
    case "$dep" in
      *'backup = f"{GUARD}.bak"'*) t "B3a 备份路径与看门狗 BAK 一致（.bak）" "good" "good";;
      *)                             t "B3a 备份路径与看门狗 BAK 一致（.bak）" "bad" "good";;
    esac
    case "$dep" in
      *'.bak.'*) t "B3b 禁止带版本后缀的备份名（看门狗找不到它）" "bad" "good";;
      *)          t "B3b 禁止带版本后缀的备份名（看门狗找不到它）" "good" "good";;
    esac

    # B4 短路条件必须同时比对 guard 与看门狗 —— 只比 guard 会静默跳过看门狗更新。
    case "$dep" in
      *'WATCHDOG_MD5") == want_watch'*) t "B4a 短路条件同时比对 guard 与看门狗" "good" "good";;
      *)                                  t "B4a 短路条件同时比对 guard 与看门狗" "bad" "good";;
    esac

    # B5 看门狗幂等：起新的之前先杀旧的（两个看门狗各持一份 BAK，会互相覆盖）。
    # 检查的是**真的在 kill 那条路径**，不是 echo 文案里的 "killing" 字样。
    if printf '%s\n' "$dep" | grep -qE 'r7s_net_rollback\.sh\*\).*kill "\$\(basename "\$p"\)"'; then
        t "B5 起新看门狗前先杀旧看门狗" "good" "good"
    else
        t "B5 起新看门狗前先杀旧看门狗" "bad" "good"
    fi

    # B6 send_raw 的脚本必须以换行结尾 —— 否则最后一行会被设备 shell 拼到
    #    下一个提示符上、**回显但不执行**（静默失败）。
    #    逐个检查每个 f-string 的 run() 调用：缺一个就算不合格。
    nrun=$(printf '%s\n' "$dep" | grep -cF 'run(f"')
    nok=$(printf '%s\n' "$dep" | grep -F 'run(f"' | grep -cF '\n", settle=')
    t "B6 每个 run(f\"..) 调用都以换行结尾" "$nok" "$nrun"

    # B7 看门狗自身：mode 参数化 + 回滚后起**监督链**（裸 guard 死后没人重启
    #    ⇒ 回滚反而把设备变成"再也不会自愈"）。
    case "$rb" in
      *'GUARD_MODE="$1"'*) t "B7a 看门狗 mode 参数化" "good" "good";;
      *)                     t "B7a 看门狗 mode 参数化" "bad" "good";;
    esac
    case "$rb" in
      *'while true'*) t "B7b 看门狗回滚后起监督链" "good" "good";;
      *)                 t "B7b 看门狗回滚后起监督链" "bad" "good";;
    esac
    # start_guard 体内不得出现硬编码的 mode（任何写法都不行）
    sg=$(sed -n '/^start_guard() {/,/^}/p' "$RB")
    case "$sg" in
      *--expect-qpe*|*--no-qpe*) t "B7c start_guard 不得硬编码 mode" "bad" "good";;
      *)                            t "B7c start_guard 不得硬编码 mode" "good" "good";;
    esac
    case "$dep" in
      *'"$WATCH_LIVE" "$MODE"'*) t "B8 看门狗也拿到 mode（回滚时才起对）" "good" "good";;
      *)                           t "B8 看门狗也拿到 mode（回滚时才起对）" "bad" "good";;
    esac
else
    echo "  (跳过：找不到 $DEP 或 $RB)"
fi

echo
echo "15) ⭐ v6.5：身份来源不只信 wpa_cli + 重取租约限频"
# 这两项都是 2026-10-22 真机验证时被打破的前提（详见
# docs/07-hardware/2026-10-22-v6.4-live-verification-and-supplicant-blindspot.md）：
#   ① `wpa_cli status` 随 supplicant 重启而失明 ⇒ v6.4 静默失效；
#   ② Qtopia 切网振荡 ⇒ 每次都重跑 DHCP ⇒ 路由抖 ⇒ 喂 Qtopia 的 WifiDog。
echo "15a) 身份变了但距上次重取不足 gap ⇒ 本轮跳过（不跑 DHCP）"
M_NOW=1000; M_GAP=300; M_LAST_DHCP_AT=990
M_NETID="aa:bb:cc:dd:ee:ff"; M_LAST_NETID="11:22:33:44:55:66"; M_DHCP_RUNS=0
m_need_lease() { [ -n "$M_NETID" ] && [ -n "$M_LAST_NETID" ] && [ "$M_NETID" != "$M_LAST_NETID" ]; }
m_gap_ok() { [ $(( M_NOW - ${M_LAST_DHCP_AT:-0} )) -ge "$M_GAP" ]; }
t "判定为需要重取" "$(m_need_lease && echo yes || echo no)" "yes"
t "但 gap 未到 ⇒ 不跑 dhcp" "$(m_gap_ok && echo run || echo skip)" "skip"
t "跳过时**不更新** last_netid（gap 到了还要补跑）" "$M_LAST_NETID" "11:22:33:44:55:66"

echo "15b) gap 到了 ⇒ 跑 DHCP 并更新 last_netid / last_dhcp_at"
M_NOW=1400; M_LAST_DHCP_AT=1000
t "gap 已到 ⇒ 跑 dhcp" "$(m_gap_ok && echo run || echo skip)" "run"

echo "15c) 身份没变 ⇒ 不重取"
M_NOW=1400; M_NETID="11:22:33:44:55:66"; M_LAST_NETID="11:22:33:44:55:66"
t "不判定为需要重取" "$(m_need_lease && echo yes || echo no)" "no"

echo "15d) 源码一致性（v6.5）"
if [ -f "$GUARD" ]; then
    GEXEC=$(grep -v '^[[:space:]]*#' "$GUARD")
    t "有 iw 兜底函数 cur_bssid_iw（可执行）" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^cur_bssid_iw() {' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # ⚠️ 必须查**调用点**：只查函数存在的话，把调用删掉照样通过（变异测试实测过这个洞）。
    t "cur_netid() 里真的调用了 iw 兜底" \
      "$(printf '%s\n' "$GEXEC" | sed -n '/^cur_netid() {/,/^}/p' | grep -c 'cur_bssid_iw' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "iw 用绝对路径探测（guard 的 PATH 不保证有 /sbin）" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'IW_BIN=""' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "身份主键是纯 BSSID（不再拼 ssid@bssid）" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'echo "$_s@$_b"' | awk '{print ($1==0)?"yes":"no"}')" "yes"
    t "有 DHCP_MIN_GAP 限频" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^DHCP_MIN_GAP=' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "限频分支存在（gap 未到时跳过）" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'lt "\$DHCP_MIN_GAP"' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # ⚠️ 限频分支里**不能**更新 last_netid —— 否则 gap 到了也不会补跑，
    #    这次换网就被彻底漏掉（旧 IP 永远留在接口上）。
    t "限频跳过时不更新 last_netid" \
      "$(printf '%s\n' "$GEXEC" | sed -n '/lt "\$DHCP_MIN_GAP"/,/^ *fi$/p' | grep -c 'last_netid=' | awk '{print ($1==0)?"yes":"no"}')" "yes"
    # ⚠️ 标签里的 `$(up)` 必须转义 —— 否则 shell 会执行它，标签里就变成空的
    #    （"必须是  赋值"），信息丢失，看着像断言失败其实是标签坏了。
    t 'v6.5 分支里记了 last_dhcp_at（必须是 $(up) 赋值，不是只有初始化）' \
      "$(printf '%s\n' "$GEXEC" | grep -c 'last_dhcp_at=\$(up)' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # ⚠️ 绝不能出现 iwlist scan（可执行行）：会挂死驱动 ⇒ 设备当场失联
    case "$GEXEC" in
        *iwlist*) t "可执行代码里没有 iwlist scan" "bad" "good";;
        *)         t "可执行代码里没有 iwlist scan" "good" "good";;
    esac
else
    echo "  (跳过源码一致性检查：找不到 $GUARD)"
fi

echo "16) v6.6：判据参照系 + 租约已刷新则不重取（2026-10-22 真机 13:44 暴露）"
echo "16a) IP 已经被人换掉 ⇒ 不该再跑 DHCP（跑一次就 deleting routers 抖一下路由）"
M_NOW=2000; M_LAST_DHCP_AT=0; M_DHCP_RUNS=0
M_NETID="22:33:44:55:66:77"; M_LAST_NETID="11:22:33:44:55:66"
m_v66_decide() {
    if [ -n "$M_OLDIP" ] && [ -n "$M_PREVIP" ] && [ "$M_OLDIP" != "$M_PREVIP" ]; then
        echo skip; return 0
    fi
    m_gap_ok || { echo defer; return 0; }
    echo run
}
M_OLDIP="192.168.3.23"; M_PREVIP="192.168.2.214"   # Qtopia 已把租约换成新网的
t "IP 已变（别人取的租约）⇒ 跳过" "$(m_v66_decide)" "skip"
M_OLDIP="192.168.2.214"; M_PREVIP="192.168.2.214"   # IP 还是旧的 ⇒ 这才是要修的 bug
t "IP 还是旧的 ⇒ 跑 dhcp" "$(m_v66_decide)" "run"

echo "16b) 判据参照系必须是**上一个身份**的 IP"
M_PREVIP="192.168.2.214"; M_OLDIP="192.168.3.23"; M_NEWIP="192.168.3.23"
m_v66_verdict() {
    _o=$(echo "$1" | cut -d. -f1-3); _n=$(echo "$M_NEWIP" | cut -d. -f1-3)
    if [ -n "$M_NEWIP" ] && [ -n "$_o" ] && [ "$_n" != "$_o" ]; then
        echo "lease re-acquired"
    else
        echo "lease NOT switched"
    fi
}
t "参照系=previp ⇒ 报 lease re-acquired" "$(m_v66_verdict "$M_PREVIP")" "lease re-acquired"
t "参照系=oldip（旧错法）⇒ 同一现场会误报 NOT switched（负向对照）" \
  "$(m_v66_verdict "$M_OLDIP")" "lease NOT switched"

echo "16c) 源码一致性（v6.6）"
if [ -f "$GUARD" ]; then
    GEXEC=$(grep -v '^[[:space:]]*#' "$GUARD")
    t "跟踪 last_ip（上一身份对应的 IP）" \
      "$(printf '%s\n' "$GEXEC" | grep -c '^last_ip=\$(ipof)' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "身份没变时也更新 last_ip（参照系才准）" \
      "$(printf '%s\n' "$GEXEC" | sed -n '/^[[:space:]]*elif \[ -n "\$netid" \]; then/,/^[[:space:]]*fi$/p' | grep -c 'last_ip=' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "有跳过分支（租约已被别人刷新）" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'lease already refreshed by another actor' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # ⚠️ 跳过分支里**绝对不能**有 run_dhcp：多跑一次就是一次 deleting routers ⇒ 路由抖
    SKIPBR=$(printf '%s\n' "$GEXEC" | awk '/if \[ -n "\$oldip" \] && \[ -n "\$previp" \]/{f=1} f{print} f&&/^ *else *$/{exit}')
    t "跳过分支里不跑 DHCP（避免 deleting routers 抖路由）" \
      "$(printf '%s\n' "$SKIPBR" | grep -c 'run_dhcp' | awk '{print ($1==0)?"yes":"no"}')" "yes"
    t "跳过分支里更新 last_ip（否则下一轮又判成变化）" \
      "$(printf '%s\n' "$SKIPBR" | grep -c 'last_ip=' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "判据参照系用 previp 而不是 oldip" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'oldpfx=\$(echo "\${previp' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    t "lease re-acquired 那行也用 previp" \
      "$(printf '%s\n' "$GEXEC" | grep -c 'lease re-acquired: ip \${previp' | awk '{print ($1>0)?"yes":"no"}')" "yes"
    # ⚠️ 跳过后**不能**更新 last_dhcp_at：没重取过就不该消耗限频额度
    t "跳过分支不占限频额度（不更新 last_dhcp_at）" \
      "$(printf '%s\n' "$SKIPBR" | grep -c 'last_dhcp_at=' | awk '{print ($1==0)?"yes":"no"}')" "yes"
    # v6.7：开机后第一次拿到身份时**必须**补记基线（启动那一刻往往还没关联上）
    t "第一次拿到身份时补记基线（v6.7）" \
      "$(printf '%s\n' "$GEXEC" | sed -n '/^[[:space:]]*elif \[ -n "\$netid" \]; then/,/^[[:space:]]*fi$/p' | grep -c 'baseline network:' | awk '{print ($1>0)?"yes":"no"}')" "yes"
fi

echo
echo "17) ⭐ P1 协作模式（source 真 guard + 假 /proc 树，跑真函数）"
# 这一节**不建模型**：它 source 真脚本，用假 /proc 树驱动真函数。
#   理由（spec §6.1）：「coexist 下不重建」这类判据**不能真机验** ——
#   要触发它得删掉 wlan0，那等于切断唯一生命通道（AGENTS.md §0.1）
#   ⇒ 只能用假树跑判定逻辑。而「跑真函数」比「在自检里另写一份模型」强得多：
#   模型只能证明设计自洽，证明不了代码真的这么判（AGENTS.md §2.2）。
#   R7S_GUARD_SRC 可指向别的文件 ⇒ 负向变异测试用同一套断言去跑被改坏的副本。
G_LIB="${R7S_GUARD_SRC:-build/r7s/r7s_net_guard.sh}"
if [ ! -f "$G_LIB" ]; then
    echo "  (跳过：找不到 ${G_LIB}，请从仓库根运行)"
else
    PT=$(mktemp -d 2>/dev/null || echo "/tmp/r7s_p1.$$")
    mkdir -p "$PT/proc" "$PT/net" "$PT/log"
    _hsave=$HOME; _ldsave=$LD_LIBRARY_PATH
    R7S_GUARD_LIB=1
    if . "$G_LIB"; then
        R7S_GUARD_LIB=0
        HOME=$_hsave; LD_LIBRARY_PATH=$_ldsave

        # ---- 开机初值（source 后立即取，yreset 用它复位，测的才是**真初值**）----
        INIT_COOP_EXIT=$coop_exit

        # ---- 把真脚本指到假树上 ----
        # 假时钟：sleep 推进假 uptime，于是整段等待跑完只要几毫秒。
        # 假副作用：把真 snapshot 的实现留下来，外面套一层计数器。
        # ⚠️ G_CUR = **当前装进来的那份**脚本（变异测试会换成变异体）
        #   ⇒ snapshot 的真实现必须从 G_CUR 取，否则测的还是原版。
        G_CUR="$G_LIB"
        # v6.12：假的 supplicant 配置（真机上这是厂商的 /home/wpa_supplicant.conf，
        #   格式照抄真机 2026-10-23 的样子：network 块里是**明文 psk**）。
        reset_conf() {
            rm -f "$PT/wpa_supplicant.conf.bak.r7s" 2>/dev/null
            cat >"$PT/wpa_supplicant.conf" <<'CONFEOF'
ctrl_interface=/var/run/wpa_supplicant
update_config=1

network={
        ssid="<PEER_SSID>"
        psk="66666666"
        proto=RSN
        key_mgmt=WPA-PSK
}
CONFEOF
        }
        install_stubs() {
            LOG="$PT/log/net.log"; STATUS="$PT/log/net.status"
            PROC_ROOT="$PT/proc"; SYS_NET="$PT/net"; IFACE=wlan0
            COEXIST_OFF="$PT/coexist_off"
            AW="$PT/keepawake"; AW_GATE="$PT/gate"
            FAKE_UP=0
            up() { echo "$FAKE_UP"; }
            sleep() { FAKE_UP=$((FAKE_UP + ${1:-0})); [ -n "$SLEEP_HOOK" ] && eval "$SLEEP_HOOK"; return 0; }
            SNAP_N=0; SNAP_LABEL=""
            _snapdef=$(sed -n '/^snapshot() {/,/^}/p' "$G_CUR")
            if [ -n "$_snapdef" ]; then
                eval "$(printf '%s\n' "$_snapdef" | sed '1s/^snapshot()/snapshot_real()/')"
            fi
            snapshot() {
                SNAP_N=$((SNAP_N + 1)); SNAP_LABEL="$1"
                [ -n "$_snapdef" ] && snapshot_real "$1"
                return 0
            }
            keepawake() { :; }
            start_vendor() { :; }
            DH_RUNS=0
            run_dhcp() { DH_RUNS=$((DH_RUNS + 1)); }
            FAKE_L1=0; FAKE_IP=""
            link_structured() { [ "$FAKE_L1" = 1 ]; }
            ipof() { echo "$FAKE_IP"; }
            # v6.9（P2）：意图通道的落点与假 wpa_cli。
            # ⛔ 假 wpa_cli 只记录调用、不碰射频 —— 真机跑 switch 会短暂断链，
            #    而「切网成功」这件事本身需要真射频，不能离线验（spec §6.2 的边界）。
            INTENT="$PT/intent"; INTENT_PROC="$PT/intent.processing"
            INTENT_RESULT="$PT/intent.result"
            # v6.12：配置文件与密码文件都指到假树上（真路径是厂商的，不能碰）。
            CONF="$PT/wpa_supplicant.conf"; PWDFILE="$PT/pwd"
            reset_conf
            WPA_CLI="$PT/wpa_cli"
            if [ ! -f "$PT/wpa_cli" ]; then
                # v6.11：假 wpa_cli 必须是**有状态的**——它得能回答「现在连在哪个 SSID」，
                #   否则 guard 的切网判据（assoc_is）永远为假 ⇒ 真机行为验不出来。
                #   $PT/wpa_state = 当前 supplicant 的认知（ssid=/id=/wpa_state=）。
                #   $PT/select_fail 存在 ⇒ select_network **关联不上**（AP 不在 / 密码错）。
                cat >"$PT/wpa_cli" <<WPAEOF
#!/bin/sh
[ "\$1" = "-i" ] && shift 2
cmd=\$1; arg=\$2
case "\$cmd" in
    list_networks) printf 'network id / ssid / bssid / flags\n'; cat "$PT/networks" ;;
    reconfigure)
        echo "reconfigure" >>"$PT/wpa_calls"
        # $PT/reload_fail 存在 ⇒ 模拟「supplicant 重读配置失败」（真机上会回 FAIL，
        # 配置没被重读 ⇒ 它不知道新网络）。
        if [ -f "$PT/reload_fail" ]; then
            echo "FAIL"
            exit 1
        fi
        echo "OK"
        # 模拟 supplicant 重新读配置：conf 里**新出现**的 network 进入已保存列表。
        # （真机上 reconfigure 之后 list_networks 就会多出它。）
        awk -v netf="$PT/networks" -v conff="$PT/wpa_supplicant.conf" '
            BEGIN {
                n = 0
                while ((getline l < netf) > 0) {
                    c = split(l, f, "\t")
                    if (c >= 2 && f[2] != "") { print l; seen[f[2]] = 1; n = f[1] + 0 }
                }
                close(netf)
                while ((getline l < conff) > 0) {
                    if (match(l, /ssid="[^"]*"/)) {
                        s = substr(l, RSTART + 6, RLENGTH - 7)
                        if (!(s in seen)) { n++; print n "\t" s "\tany\t"; seen[s] = 1 }
                    }
                }
                close(conff)
            }
        ' >"$PT/networks.new" 2>/dev/null
        [ -f "$PT/networks.new" ] && mv -f "$PT/networks.new" "$PT/networks"
        ;;
    reload_config)
        # ⚠️ 真机实况（2026-10-23，`wpa_cli help`）：这条命令**不存在**，
        #    真机回 "Unknown command 'reload_config'"。假 wpa_cli 必须如实模拟，
        #    否则闸门会把「用错命令名」当成通过（v6.12 就是这么漏过去的）。
        echo "reload_config" >>"$PT/wpa_calls"
        echo "Unknown command 'reload_config'"
        exit 1
        ;;
    select_network)
        echo "select_network \$arg" >>"$PT/wpa_calls"
        [ -f "$PT/select_fail" ] && exit 0
        _s=\$(awk -v id="\$arg" 'BEGIN{FS="\\t"} \$1 == id {print \$2; exit}' "$PT/networks")
        [ -n "\$_s" ] && printf 'ssid=%s\nid=%s\nwpa_state=COMPLETED\n' "\$_s" "\$arg" >"$PT/wpa_state"
        ;;
    enable_network) echo "enable_network \$arg" >>"$PT/wpa_calls" ;;
    status)
        if [ -f "$PT/wpa_state" ]; then cat "$PT/wpa_state"; else printf 'wpa_state=COMPLETED\n'; fi
        ;;
esac
exit 0
WPAEOF
                chmod +x "$PT/wpa_cli"
            fi
        }

        # ---- 假 /proc 树 ----
        mkproc() {   # mkproc <pid> <comm> <state>
            _d="$PT/proc/$1"; mkdir -p "$_d"
            printf '%s\n' "$2" >"$_d/comm"
            printf '%s (%s) %s 1 1 0 0 0 0 0 0\n' "$1" "$2" "$3" >"$_d/stat"
        }
        rmproc() { rm -rf "$PT/proc/$1"; }
        clearproc() { rm -rf "$PT/proc"; mkdir -p "$PT/proc"; }

        # ---- 每个场景之前的复位 ----
        yreset() {
            FAKE_UP=0; SNAP_N=0; SNAP_LABEL=""; SLEEP_HOOK=""
            FAKE_L1=0; FAKE_IP=""
            boot_link_built=0; coop_mode=solo; coop_enter=0; coop_exit=$INIT_COOP_EXIT
            last_supp_event_at=0; last_lease_event_at=0; last_qtopia_scan_at=0
            had_supp=0; had_wifi=0; last_seen_ip=""
            p1_had_supp=0; p1_had_wifi=0; p1_last_ip=""
            # v6.9（P2）：意图通道状态
            DH_RUNS=0; do_full=0
            last_dhcp_at=0; last_switch_ssid=""; last_switch_at=0
            RM_INTENT
            clearproc
        }
        # 隔离用：清掉上一场景的意图/结果/假 wpa_cli 调用记录。
        #   单独成函数是因为 yreset 在 section 18 之前就已定义，而 INTENT 变量
        #   由 install_stubs 提供 —— 用函数包一层，yreset 不必知道 PT。
        RM_INTENT() {
            rm -f "$INTENT" "$INTENT_PROC" "$INTENT_RESULT" "$INTENT_RESULT.tmp"
            : >"$PT/wpa_calls" 2>/dev/null
            # v6.11：假 supplicant 的「当前认知」也必须每个场景复位，
            #   否则上一个场景切到哪张网会漏进下一个场景的判据。
            rm -f "$PT/wpa_state" "$PT/select_fail" 2>/dev/null
            # v6.12：配置与密码文件也要复位（add-network 会改配置）。
            rm -f "$PT/pwd" 2>/dev/null
            reset_conf
        }

        install_stubs

        echo "17a) 进程族判定：{qpe, wifidevicecontr}，冻结与僵尸都不算「在管」"
        yreset; mkproc 100 qpe S; proc_scan
        t "qpe 在跑 ⇒ 在管" "$(qtopia_active)" "1"
        yreset; mkproc 100 qpe T; proc_scan
        t "qpe 被冻结(T) ⇒ 不在管（判 solo）" "$(qtopia_active)" "0"
        yreset; mkproc 100 qpe Z; proc_scan
        t "qpe 是僵尸(Z) ⇒ 不在管（判 solo）" "$(qtopia_active)" "0"
        yreset; mkproc 100 qpe T; mkproc 200 wifidevicecontr S; proc_scan
        t "族内任一进程活着 ⇒ 在管（不能只看 qpe）" "$(qtopia_active)" "1"
        yreset; mkproc 200 wifidevicecontr S; proc_scan
        t "只有 wifidevicecontr 在跑 ⇒ 在管（它才是真正调 disablewifi 的那个）" "$(qtopia_active)" "1"
        yreset; mkproc 100 qpe S; proc_scan
        t "qpe 计数被认出来" "$PS_QPE" "1"
        yreset; mkproc 200 wifidevicecontr S; proc_scan
        t "wifidevicecontr 计数被认出来（15 字符截断名）" "$PS_WIFI" "1"

        echo "17b) 迟滞：进入慢、退出快（生命通道优先）"
        yreset; mkproc 100 qpe S
        i=0; while [ $i -lt 29 ]; do probe_qtopia; i=$((i + 1)); done
        t "进入 coexist 要 30 轮：第 29 轮仍是 solo" "$coop_mode" "solo"
        probe_qtopia
        t "第 30 轮才切到 coexist" "$coop_mode" "coexist"
        clearproc
        probe_qtopia; probe_qtopia
        t "退出要 3 轮：第 2 轮仍是 coexist" "$coop_mode" "coexist"
        probe_qtopia
        t "第 3 轮回 solo" "$coop_mode" "solo"
        t "退出迟滞短于进入迟滞" \
          "$([ "$COEXIST_EXIT_ROUNDS" -lt "$COEXIST_ENTER_ROUNDS" ] && echo yes || echo no)" "yes"

        echo "17b2) 开机初值不得是「刚从 coexist 退出来」（2026-10-23 07:20 冷启动踩到）"
        # 真机日志：up=6s 就 `mode: solo -> coexist (qtopia_run=0 qpe=0 wifi=0)`，
        #   15s 后才退回 solo —— Qtopia 从头到尾都不在，却凭空"进"了 coexist。
        #   根因：coop_exit 初值 0 ⇒ 退出迟滞分支在**从没进过** coexist 时也判 coexist。
        #   危害：开机链路若坏，coexist_grace() 会白等 10s 生命通道空窗。
        t "初值 coop_exit ≥ COEXIST_EXIT_ROUNDS（= 已在 coexist 之外）" \
          "$([ "$INIT_COOP_EXIT" -ge "$COEXIST_EXIT_ROUNDS" ] && echo yes || echo no)" "yes"
        yreset
        probe_qtopia
        t "开机首个探测（Qtopia 不在）⇒ 仍是 solo" "$coop_mode" "solo"
        YIELD_SLICE_S=5
        coexist_grace
        t "开机期没有 Qtopia ⇒ 不宽限（不白等 10s）" "$FAKE_UP" "0"
        probe_qtopia; probe_qtopia
        t "连续 3 轮无 Qtopia ⇒ 仍是 solo" "$coop_mode" "solo"

        echo "17c) coexist_off 运行时开关 ⇒ 强制 solo 且状态可辨"
        yreset; mkproc 100 qpe S
        : >"$COEXIST_OFF"
        probe_qtopia
        t "开关存在 ⇒ 报 coexist(disabled)（远程能看出「被人关了」）" "$coop_mode" "coexist(disabled)"
        rm -f "$COEXIST_OFF"

        echo "17d) 让位窗口：开机首次不等待 / 运行期短等 / 有进展才延长"
        # ⚠️ 断言看的是 **$YIELD_VERDICT**（有名有姓的结论），不是返回值。
        #   2026-10-22 真机踩过：返回值语义在调用点写反了 ⇒ 冷启动时 guard
        #   永远不重建 ⇒ wlan0 起不来 ⇒ 设备 20 分钟没网 ⇒ 见 17h 的接线断言。
        yreset
        boot_link_built=0
        yield_window
        t "开机首次（boot_link_built=0）⇒ 立即接管" "$YIELD_VERDICT" "takeover"
        t "开机首次 ⇒ 一秒都没等（守住冷启动 up≤25s）" "$FAKE_UP" "0"

        yreset
        boot_link_built=1
        YIELD_SLICE_S=5
        yield_window
        t "运行期 ⇒ 接管重建" "$YIELD_VERDICT" "takeover"
        t "运行期 ⇒ 只短等 YIELD_SHORT_S（没有证据就不延长）" "$FAKE_UP" "$YIELD_SHORT_S"
        t "每片等待都刷新 status（≥2 片）" \
          "$([ "$SNAP_N" -ge 2 ] && echo yes || echo no)" "yes"

        yreset
        boot_link_built=1
        YIELD_SLICE_S=5
        SLEEP_HOOK='mkproc 300 wpa_supplicant S'
        yield_window
        SLEEP_HOOK=""
        t "看到 Qtopia 建链进展 ⇒ 让位延长到 YIELD_LONG_S" "$FAKE_UP" "$YIELD_LONG_S"
        t "延长期间仍然接管重建" "$YIELD_VERDICT" "takeover"

        yreset
        boot_link_built=1
        YIELD_SLICE_S=5
        SLEEP_HOOK='FAKE_L1=1'
        yield_window
        SLEEP_HOOK=""
        t "让位期间链路自己好了 ⇒ 提前收工，不重建" "$YIELD_VERDICT" "recovered"
        t "提前收工 ⇒ 等的时间 ≤ YIELD_SHORT_S" \
          "$([ "$FAKE_UP" -le "$YIELD_SHORT_S" ] && echo yes || echo no)" "yes"

        echo "17d2) ⭐ coexist 的语义：链接真的坏了（超阈值）才介入"
        # spec §3.2.2 的模式表：coexist = 「避让」，② 链接**真的**坏了才介入。
        #   ⇒ 这是 solo 与 coexist **唯一**的行为差异：若不实现它，
        #     coexist 就只是个装饰性的状态字段，P1 等于没做。
        #   solo = 「现状不变：全权建链、重建」⇒ 不加这个宽限。
        yreset
        coop_mode=coexist
        YIELD_SLICE_S=5
        coexist_grace
        t "coexist：L1 一直坏 ⇒ 超阈值后介入" "$GRACE_VERDICT" "intervene"
        t "coexist：介入前等满了 YIELD_SHORT_S" "$FAKE_UP" "$YIELD_SHORT_S"

        yreset
        coop_mode=coexist
        YIELD_SLICE_S=5
        SLEEP_HOOK='FAKE_L1=1'
        coexist_grace
        SLEEP_HOOK=""
        t "coexist：等待期间链路自己好了 ⇒ 不介入" "$GRACE_VERDICT" "recovered"

        yreset
        coop_mode=solo
        YIELD_SLICE_S=5
        coexist_grace
        t "solo：现状不变，立刻介入（不宽限）" "$GRACE_VERDICT" "intervene"
        t "solo：一秒都没等" "$FAKE_UP" "0"

        yreset
        coop_mode="coexist(disabled)"
        YIELD_SLICE_S=5
        coexist_grace
        t "coexist(disabled)：行为等同 solo（不宽限）" "$FAKE_UP" "0"

        echo "17e) 硬护栏：分片长度不能超过回滚看门狗的容忍度"
        FRESH=$(sed -n 's/^FRESH_SECS=\([0-9]*\).*/\1/p' build/r7s/r7s_net_rollback.sh | head -1)
        t "让位分片 ≤ FRESH_SECS/4（否则看门狗会误回滚）" \
          "$([ "$YIELD_SLICE_S" -le $(( ${FRESH:-90} / 4 )) ] && echo yes || echo no)" "yes"
        t "YIELD_LONG_S ≥ YIELD_SHORT_S" \
          "$([ "$YIELD_LONG_S" -ge "$YIELD_SHORT_S" ] && echo yes || echo no)" "yes"

        echo "17f) status 必须能看出「现在是谁在管」"
        yreset; mkproc 100 qpe S
        coop_mode=coexist
        snapshot healthy
        t "status 里有 mode= 字段" \
          "$(grep -c 'mode=coexist' "$STATUS" | awk '{print ($1>0)?"yes":"no"}')" "yes"
        t "status 里有 boot_link_built= 字段" \
          "$(grep -c 'boot_link_built=' "$STATUS" | awk '{print ($1>0)?"yes":"no"}')" "yes"
        : >"$COEXIST_OFF"
        # 走真实路径：开关存在 ⇒ coop_update 把模式报成 coexist(disabled)
        probe_qtopia
        snapshot healthy
        t "status 里能看出 coexist(disabled)" \
          "$(grep -c 'mode=coexist(disabled)' "$STATUS" | awk '{print ($1>0)?"yes":"no"}')" "yes"
        rm -f "$COEXIST_OFF"

        echo "17h) ⭐ 接线层：调用点必须按**结论变量**分支，不能用返回值"
        # 这一组是 2026-10-22 真机 bug 的直接产物：
        #   函数本身的契约（0 = 接管重建）**是对的**，错的是**调用点把它写反了**
        #   ⇒ 冷启动时 guard 判定「Qtopia 把链接救回来了」⇒ **永远不重建**
        #   ⇒ wlan0 起不来 ⇒ 设备 20 分钟没网（22:47–23:05，最后是用户切原厂
        #     才由 Qtopia 建的链）。
        #   ⇒ **「函数对」不等于「接对了」** ⇒ 这一组断言查的就是接线本身。
        GEXEC=$(grep -v '^[[:space:]]*#' "$G_LIB")
        t "主循环里不再有 if yield_window（返回值不得当条件用）" \
          "$(printf '%s\n' "$GEXEC" | grep -c 'if yield_window')" "0"
        t "主循环里不再有 if ! coexist_grace" \
          "$(printf '%s\n' "$GEXEC" | grep -c 'if ! coexist_grace')" "0"
        t "两个调用点都按 YIELD_VERDICT 分支" \
          "$(printf '%s\n' "$GEXEC" | grep -c 'if \[ "\$YIELD_VERDICT" = recovered \]')" "2"
        t "coexist_grace 的调用点按 GRACE_VERDICT 分支" \
          "$(printf '%s\n' "$GEXEC" | grep -c 'if \[ "\$GRACE_VERDICT" = recovered \]')" "1"
        t "yield_window 不用返回值表达结论（函数体里没有 return 1）" \
          "$(sed -n '/^yield_window() {/,/^}/p' "$G_LIB" | grep -c 'return 1')" "0"
        t "coexist_grace 不用返回值表达结论" \
          "$(sed -n '/^coexist_grace() {/,/^}/p' "$G_LIB" | grep -c 'return 1')" "0"
        t "yield_window 会写结论变量（两个取值都写）" \
          "$(sed -n '/^yield_window() {/,/^}/p' "$G_LIB" | grep -c 'YIELD_VERDICT=')" "2"
        t "coexist_grace 会写结论变量（两个取值都写）" \
          "$(sed -n '/^coexist_grace() {/,/^}/p' "$G_LIB" | grep -c 'GRACE_VERDICT=')" "2"

        echo "17g) ⭐ 负向变异：把 guard 改坏，同一套断言必须抓到"
        # 为什么必须做：断言全绿只说明「现在的代码符合现在的断言」。
        #   如果断言写得太松、或者判据本身就搞反了，全绿一样说明不了任何事
        #   （AGENTS.md §2.2：代码相似 ≠ 逻辑正确）。
        #   ⇒ 每条关键判据故意改坏一次，确认断言会失败。
        #   用法：mut_caught <说明> <sed 参数> <探针命令> <好代码的期望值>
        mut_caught() {
            _mfile="$PT/mutant.sh"
            sed "$2" "$G_LIB" >"$_mfile"
            if cmp -s "$G_LIB" "$_mfile"; then
                t "变异被抓住：$1" "not-mutated" "caught"
                return
            fi
            R7S_GUARD_LIB=1
            . "$_mfile" 2>/dev/null
            R7S_GUARD_LIB=0
            G_CUR="$_mfile"
            install_stubs
            _got=$(eval "$3" 2>/dev/null)
            t "变异被抓住：$1" \
              "$([ "$_got" != "$4" ] && echo caught || echo missed)" "caught"
            # 装回真脚本（后面还要继续跑）
            G_CUR="$G_LIB"
            R7S_GUARD_LIB=1
            . "$G_LIB" 2>/dev/null
            R7S_GUARD_LIB=0
            install_stubs
        }

        mut_caught "开机首次也等待（破坏 up=≤25s 的冷启动指标）" \
            's/if \[ "\${boot_link_built:-0}" = 0 \]; then/if [ "${boot_link_built:-0}" = -1 ]; then/' \
            'yreset; boot_link_built=0; yield_window >/dev/null 2>&1; echo $FAKE_UP' "0"

        mut_caught "迟滞方向写反（退出比进入还慢 ⇒ 威胁生命通道）" \
            's/^COEXIST_EXIT_ROUNDS=3$/COEXIST_EXIT_ROUNDS=300/' \
            'yreset; mkproc 100 qpe S; i=0; while [ $i -lt 30 ]; do probe_qtopia; i=$((i+1)); done; clearproc; probe_qtopia; probe_qtopia; probe_qtopia; echo $coop_mode' "solo"

        mut_caught "冻结/僵尸被当成「在管」（⇒ 永久卡在 coexist，不会自愈）" \
            's/case "\$_st" in/case "MUTANT" in/' \
            'yreset; mkproc 100 qpe T; proc_scan; qtopia_active' "0"

        mut_caught "comm 写成 19 字符全名（内核截断到 15 ⇒ 永远匹配不上）" \
            's/wifidevicecontr) PS_WIFI/wifidevicecontroller) PS_WIFI/; s/qpe|wifidevicecontr)/qpe|wifidevicecontroller)/' \
            'yreset; mkproc 200 wifidevicecontr S; proc_scan; echo $PS_WIFI' "1"

        mut_caught "status 里去掉 mode=（远程看不出是谁在管）" \
            's/mode=\${coop_mode:-solo} //' \
            'yreset; coop_mode=coexist; snapshot healthy; grep -c "mode=" "$STATUS"' "1"

        mut_caught "让位等待不刷新 status（看门狗会误回滚）" \
            's/snapshot coexist-wait/: #mutant/' \
            'yreset; boot_link_built=1; YIELD_SLICE_S=5; yield_window >/dev/null 2>&1; echo $SNAP_N' "2"

        mut_caught "没有建链进展也延长到 60s（⇒ 白等 60s，生命通道空窗）" \
            's/\[ "\$_yprog" = 1 \] || break/:/' \
            'yreset; boot_link_built=1; YIELD_SLICE_S=5; yield_window >/dev/null 2>&1; echo $FAKE_UP' "10"

        mut_caught "coexist_off 开关失效（⇒ 远程看不出协作被人关了）" \
            's/if \[ -f "\$COEXIST_OFF" \]; then _cm="coexist(disabled)"; fi/:/' \
            'yreset; mkproc 100 qpe S; : > "$COEXIST_OFF"; probe_qtopia; echo $coop_mode' "coexist(disabled)"

        mut_caught "coexist 的宽限被去掉（⇒ 与 solo 无异，协作模式形同虚设）" \
            's/\[ "\$coop_mode" = coexist \] || return 0/return 0/' \
            'yreset; coop_mode=coexist; YIELD_SLICE_S=5; coexist_grace >/dev/null 2>&1; echo $FAKE_UP' "10"

        mut_caught "coop_exit 初值回到 0（⇒ 开机凭空进 coexist，白等 10s）" \
            's/^coop_exit=\$COEXIST_EXIT_ROUNDS/coop_exit=0/' \
            'clearproc; probe_qtopia; echo "$coop_mode"' "solo"

        mut_caught "接线反转：调用点把 YIELD_VERDICT 的分支写反（⇒ 冷启动永远不重建）" \
            's/if \[ "\$YIELD_VERDICT" = recovered \]/if [ "$YIELD_VERDICT" = takeover ]/' \
            'grep -v "^[[:space:]]*#" "$G_CUR" | grep -c "YIELD_VERDICT.*=.*recovered"' "3"

        echo
        echo "18) ⭐ P2 意图通道（source 真 guard + 假 wpa_cli，跑真 intent_poll）"
        # 这一节同样**不建模型**：意图通道的坑全在**时序**上（TOCTOU、执行中被杀、
        #   限频），模型只能证明设计自洽，证明不了代码真的这么跑（AGENTS.md §2.2）。
        # ⛔ 假 wpa_cli 只记录调用、不碰射频：真机上 `switch` 会短暂断链
        #   （生命通道风险），「切网成功」必须真机另行验（spec §6.2 的边界）。
        i_write() { printf '%s\n' "$1" >"$INTENT"; }
        i_res() { head -1 "$INTENT_RESULT" 2>/dev/null; }
        i_fld() { i_res | cut -d' ' -f"$1"; }
        i_calls() { grep -c "$1" "$PT/wpa_calls" 2>/dev/null | awk '{print $1 + 0}'; }
        i_netlist() {
            printf '0\t<OFFICE_SSID>\tany\t[ENABLED]\n1\t<HOME_SSID>\tany\t[DISABLED]\n2\t<PEER_SSID>\tany\t[DISABLED]\n' \
                >"$PT/networks"
        }

        echo "18a) SSID = 「第二个空格之后的整段余部」：带空格的 SSID 不能被拆成 token"
        yreset; i_netlist
        FAKE_UP=100; last_dhcp_at=99      # 1s 前刚重取过 ⇒ 顺带验 switch 不受限频
        i_write 'switch 1 <OFFICE_SSID>'
        intent_poll
        t "结果第一字段是 req_id" "$(i_fld 1)" "1"
        t "状态 ok" "$(i_fld 2)" "ok"
        t "动作 switched（switch 不受 DHCP_MIN_GAP 约束）" "$(i_fld 3)" "switched"
        t "SSID 整段保留（含空格）" \
          "$(i_res | grep -c 'ssid="<OFFICE_SSID>"')" "1"
        t "按 SSID 查到 id=0" "$(i_calls 'select_network 0')" "1"
        t "切完把其余 2 个 network 重新 enable（select_network 会抑制它们）" \
          "$(i_calls 'enable_network ')" "2"
        t "跑了 1 次 DHCP（换网必须重取租约）" "$DH_RUNS" "1"
        t "意图文件已被消费" "$([ -f "$INTENT" ] && echo yes || echo no)" "no"
        t ".processing 已清" "$([ -f "$INTENT_PROC" ] && echo yes || echo no)" "no"
        t "结果文件原子写（无 .tmp 残留）" \
          "$([ -f "$INTENT_RESULT.tmp" ] && echo yes || echo no)" "no"
        t "结果只写了一行（UI 轮询不会读到半行）" "$(i_res | wc -l | tr -d ' ')" "1"

        echo "18b) 白名单与坏行：一律拒绝，且不触发任何网络动作"
        yreset; i_netlist
        i_write 'switch 2 Foo Bar'
        intent_poll
        t "未知 SSID ⇒ failed（原样回显 SSID）" "$(i_res)" '2 failed unknown ssid "Foo Bar"'
        t "未知 SSID 不调 select_network" "$(i_calls 'select_network')" "0"
        t "未知 SSID 不跑 DHCP" "$DH_RUNS" "0"
        t "意图文件已消费" "$([ -f "$INTENT" ] && echo yes || echo no)" "no"

        yreset; i_netlist
        i_write 'reboot 3'
        intent_poll
        t "未知动词 ⇒ failed" "$(i_res)" "3 failed unknown verb reboot"

        yreset; i_netlist
        i_write 'switch x7 <OFFICE_SSID>'
        intent_poll
        t "非数字 req_id ⇒ failed" "$(i_fld 2)" "failed"
        t "非数字 req_id 不执行" "$(i_calls 'select_network')" "0"

        yreset; i_netlist
        i_write 'garbage'
        intent_poll
        t "没有 req_id 的行 ⇒ failed" "$(i_fld 2)" "failed"
        t "坏行也被消费（不会每轮重读）" "$([ -f "$INTENT" ] && echo yes || echo no)" "no"

        yreset; i_netlist
        i_write 'check-now 4 extra'
        intent_poll
        t "check-now 带多余参数 ⇒ failed" "$(i_fld 2)" "failed"

        echo "18c) ⭐ TOCTOU：执行期间 UI 又写一份 ⇒ 新的那份不能被删"
        # 这是 intent 通道最容易写错的地方（spec §4.3）：
        #   「读完最后删 ${INTENT}」会在执行期间吞掉用户的第二次点击。
        yreset; i_netlist
        TOKENS_OK=0
        run_dhcp() {
            DH_RUNS=$((DH_RUNS + 1))
            [ -f "$INTENT_PROC" ] && [ ! -f "$INTENT" ] && TOKENS_OK=1
            printf 'check-now 2\n' >"$INTENT"
        }
        i_write 'switch 1 <OFFICE_SSID>'
        intent_poll
        t "执行前已把意图 mv 成 .processing" "$TOKENS_OK" "1"
        t "第一条执行成功" "$(i_fld 2)" "ok"
        t "执行期间 UI 写的新意图**还在**（第二次点击没被吞）" \
          "$(grep -c 'check-now 2' "$INTENT" 2>/dev/null)" "1"
        t "被消费的是旧那份（.processing 已清）" \
          "$([ -f "$INTENT_PROC" ] && echo yes || echo no)" "no"
        run_dhcp() { DH_RUNS=$((DH_RUNS + 1)); }   # 还原

        echo "18d) 上次执行被中断 ⇒ 写 interrupted 并清掉，**不重做**"
        yreset; i_netlist
        printf 'switch 1 <OFFICE_SSID>\n' >"$INTENT_PROC"
        intent_poll
        t "结果 = interrupted" "$(i_fld 2)" "interrupted"
        t "req_id 从遗留的 .processing 里读出来" "$(i_fld 1)" "1"
        t "没有重做（未调 select_network）" "$(i_calls 'select_network')" "0"
        t ".processing 已清（否则每轮都会再报一次 interrupted）" \
          "$([ -f "$INTENT_PROC" ] && echo yes || echo no)" "no"

        echo "18e) refresh-lease 不绕过限频：被挡回 deferred + 剩余秒数"
        yreset; i_netlist
        FAKE_UP=1000; last_dhcp_at=900
        i_write 'refresh-lease 8'
        intent_poll
        t "状态 deferred" "$(i_fld 2)" "deferred"
        t "写明剩余秒数（200s to go）" "$(i_res | grep -c '200s to go')" "1"
        t "没有跑 DHCP" "$DH_RUNS" "0"

        yreset; i_netlist
        FAKE_UP=1300; last_dhcp_at=900
        i_write 'refresh-lease 8'
        intent_poll
        t "gap 到了 ⇒ ok refreshed" "$(i_fld 3)" "refreshed"
        t "跑了 1 次 DHCP" "$DH_RUNS" "1"
        t "更新了 last_dhcp_at（下一次限频从这里算）" "$last_dhcp_at" "1300"

        echo "18f) 同一目标 SSID 的重复 switch 被限频挡住"
        yreset; i_netlist
        FAKE_UP=2000
        i_write 'switch 1 <HOME_SSID>'
        intent_poll
        t "首次 switch 执行" "$(i_fld 3)" "switched"
        t "跑了 1 次 DHCP" "$DH_RUNS" "1"
        i_write 'switch 2 <HOME_SSID>'
        intent_poll
        t "重复 switch ⇒ deferred" "$(i_fld 2)" "deferred"
        t "重复 switch 带剩余秒数" "$(i_res | grep -c 'switch throttled')" "1"
        t "重复 switch 不再跑 DHCP" "$DH_RUNS" "1"

        echo "18g) check-now：立刻给结果，并把本轮升级为完整检查"
        yreset; i_netlist
        FAKE_L1=1; FAKE_IP=192.168.1.8; do_full=0
        i_write 'check-now 9'
        intent_poll
        t "结果 ok" "$(i_fld 2)" "ok"
        t "结果里 link=up" "$(i_res | grep -c 'link=up')" "1"
        t "立刻升级为完整检查（不等 20s 完整轮）" "$do_full" "1"

        yreset; i_netlist
        FAKE_L1=0; do_full=0
        i_write 'check-now 9'
        intent_poll
        t "L1 不齐 ⇒ 结果里 link=down" "$(i_res | grep -c 'link=down')" "1"

        echo "18h) 接线层：意图必须在廉价轮被轮询（5s 粒度）"
        GEXEC=$(grep -v '^[[:space:]]*#' "$G_LIB")
        t "主循环里调用 intent_poll" \
          "$(printf '%s\n' "$GEXEC" | grep -c '^[[:space:]]*intent_poll[[:space:]]*$')" "1"
        ipos=$(printf '%s\n' "$GEXEC" | grep -n '^[[:space:]]*intent_poll[[:space:]]*$' | head -1 | cut -d: -f1)
        fpos=$(printf '%s\n' "$GEXEC" | grep -n 'if \[ "\$do_full" = 0 \]' | head -1 | cut -d: -f1)
        t "intent_poll 在 do_full 短路**之前**（否则「立刻」退化成 20s）" \
          "$([ -n "$ipos" ] && [ -n "$fpos" ] && [ "$ipos" -lt "$fpos" ] && echo yes || echo no)" "yes"
        t "先 mv 取走（TOCTOU），不是读完删" \
          "$(printf '%s\n' "$GEXEC" | grep -cF 'mv -f "$INTENT" "$INTENT_PROC"')" "1"
        t "可执行代码里没有 rm -f \"\$INTENT\"（会删掉 UI 刚写的新意图）" \
          "$(printf '%s\n' "$GEXEC" | grep -c 'rm -f "\$INTENT"[^_]')" "0"
        t "结果原子写（tmp + rename）" \
          "$(printf '%s\n' "$GEXEC" | grep -cF 'mv -f "$INTENT_RESULT.tmp" "$INTENT_RESULT"')" "1"
        t "SSID 用「第二个空格之后余部」解析" \
          "$(printf '%s\n' "$GEXEC" | grep -cF 'I_ARG=${_rest#* }')" "1"
        t "按 tab 取 SSID 字段（SSID 可能含空格）" \
          "$(printf '%s\n' "$GEXEC" | grep -cF 'BEGIN{FS="\t"}')" "2"
        # ⛔ 这两条是 2026-10-23 真机踩出来的：**BusyBox v1.18.3 的 awk 不解释
        # -F 参数里的反斜杠转义** ⇒ `awk -F'\t'` 的分隔符变成字面的两字符 `\t`
        # ⇒ $2 恒为空 ⇒ intent_net_id 永远匹配不到 ⇒ switch 永远报
        # "unknown ssid"，intent_enable_others 也从来没真的 enable 过谁。
        # 离线闸门跑在 Mac 的 GNU awk 上，**语义不同 ⇒ 行为断言抓不到**，
        # 只能靠这两条静态断言守住。
        t "⛔ 不用 awk -F + 反斜杠 t（BusyBox awk 不解释 -F 里的转义）" \
          "$(printf '%s\n' "$GEXEC" | grep -cE 'awk -F[^ ]*\\t')" "0"
        t "切网后重新 enable 其余 network" \
          "$(printf '%s\n' "$GEXEC" | grep -c '^intent_enable_others()')" "1"

        echo "18h-bis) ⭐ 设备上的 awk 语义（设备是 BusyBox v1.18.3；Mac 上通常没有 busybox）"
        if command -v busybox >/dev/null 2>&1; then
            t "busybox awk: BEGIN{FS=\"\\t\"} 取得到第二个字段" \
              "$(printf '0\t<OFFICE_SSID>\tany\t\n' | busybox awk 'BEGIN{FS="\t"} NR==1{print $2}')" "<OFFICE_SSID>"
            t "busybox awk: -F'\\t' 取不到第二个字段（所以不能用）" \
              "$(printf '0\t<OFFICE_SSID>\tany\t\n' | busybox awk -F'\t' 'NR==1{print $2}' | wc -c | tr -d ' ')" "0"
        else
            echo "  (跳过：本机没有 busybox ⇒ 设备上的 awk 语义靠上面两条静态断言兜底)"
        fi

        echo "18j) ⭐ v6.11：切网**必须真的切走**（判据 = 当前关联的 SSID == 目标）"
        # 真机现象（2026-10-23，用户点 <OFFICE_SSID>）：
        #   guard 报 `ok switched ssid="<OFFICE_SSID>"`，但 `wpa_cli status` 仍是
        #   ssid=<PEER_SSID> / id=8、IP 没变 ⇒ **假阳性**（UI 显示 "Connected." 却在撒谎）。
        # 现在：关联没落地 ⇒ failed + 写明还在哪个网 + 把设备拉回原来的网。
        yreset; i_netlist
        printf 'ssid=<HOME_SSID>\nid=1\nwpa_state=COMPLETED\n' >"$PT/wpa_state"
        : >"$PT/select_fail"        # 模拟「关联不上」（AP 不在 / 密码错）
        i_write 'switch 1 <OFFICE_SSID>'
        intent_poll
        t "关联没落地 ⇒ failed（不能报 ok）" "$(i_fld 2)" "failed"
        t "失败原因写明实际还连在哪个网" \
          "$(i_res | grep -c 'still on "<HOME_SSID>"')" "1"
        t "失败时把设备拉回原来的 network（select_network 1）" \
          "$(i_calls 'select_network 1')" "1"
        t "失败后重取租约（把链路恢复回来）" "$DH_RUNS" "1"
        t "失败后仍把其余 network enable（自动选网能力不能丢）" \
          "$(i_calls 'enable_network ')" "2"

        echo "18j-bis) 已经在目标网上 ⇒ 什么都不做（不白断一次链）"
        yreset; i_netlist; FAKE_IP=192.168.3.23
        printf 'ssid=<OFFICE_SSID>\nid=0\nwpa_state=COMPLETED\n' >"$PT/wpa_state"
        i_write 'switch 1 <OFFICE_SSID>'
        intent_poll
        t "已经在目标网上 ⇒ ok" "$(i_fld 2)" "ok"
        t "已经在目标网 ⇒ **不** select_network（不白断一次生命通道）" \
          "$(i_calls 'select_network')" "0"
        t "已经在目标网且有 IP ⇒ 不重跑 DHCP" "$DH_RUNS" "0"

        echo "18j-ter) ⭐ 顺序：enable 其余 network 必须发生在**关联落地之后**"
        # 反了的话：supplicant 一看到那些「已知/信号好」的网就立刻切回去
        #   ⇒ 表现就是「报 ok 但还在原来那张网」（2026-10-23 真机现象）。
        wa_line=$(printf '%s\n' "$GEXEC" | grep -nF 'if wait_assoc "$_sw_ssid"; then' | head -1 | cut -d: -f1)
        eo_line=$(printf '%s\n' "$GEXEC" | grep -nF 'intent_enable_others "$_sid"' | head -1 | cut -d: -f1)
        t "切网必须等关联落地（wait_assoc）" \
          "$(printf '%s\n' "$GEXEC" | grep -cF 'if wait_assoc "$_sw_ssid"; then')" "1"
        t "切网用 assoc_is 取真值（当前关联 SSID）" \
          "$(printf '%s\n' "$GEXEC" | grep -cF 'if assoc_is "$_sw_ssid"; then')" "1"
        t "enable 其余 network 发生在关联落地**之后**" \
          "$([ -n "$wa_line" ] && [ -n "$eo_line" ] && [ "$eo_line" -gt "$wa_line" ] && echo yes || echo no)" "yes"
        t "失败路径必须拉回旧 network（select_network \"\$_prev_id\"）" \
          "$(printf '%s\n' "$GEXEC" | grep -cF 'select_network "$_prev_id"')" "1"
        t "失败文案用的是**恢复之后**的关联（不是失败那一瞬间的 unknown）" \
          "$(printf '%s\n' "$GEXEC" | grep -cF '_after=$(assoc_ssid)')" "1"

        echo "18k) ⭐ v6.12：手动添加网络（写 conf → reload → 走同一条切网路径）"
        # UI 手输 SSID/密码 ⇒ guard 往厂商的 supplicant 配置里加一个 network 块。
        # ⛔ 不做射频扫描（扫描会挂死驱动）—— 用户手输。
        yreset; i_netlist
        printf 'secret pass\n' >"$PT/pwd"
        i_write 'add-network 42 MyNewNet'
        intent_poll
        t "add-network 成功" "$(i_fld 2)" "ok"
        t "配置里出现了新网络" "$(grep -c 'ssid="MyNewNet"' "$PT/wpa_supplicant.conf")" "1"
        t "密码按厂商格式写进配置（明文 psk）" \
          "$(grep -c 'psk="secret pass"' "$PT/wpa_supplicant.conf")" "1"
        t "新块里写了 key_mgmt=WPA-PSK" \
          "$(awk '/^network=\{/{b=""} {b=b $0 "\n"} /^}/{if (b ~ /MyNewNet/) printf "%s", b}' "$PT/wpa_supplicant.conf" | grep -c 'key_mgmt=WPA-PSK')" "1"
        t "原配置被备份了" \
          "$([ -f "$PT/wpa_supplicant.conf.bak.r7s" ] && echo yes || echo no)" "yes"
        t "备份里**没有**新网络（备份的是写之前的版本）" \
          "$(grep -c 'MyNewNet' "$PT/wpa_supplicant.conf.bak.r7s" 2>/dev/null)" "0"
        t "supplicant 被重读配置（否则它不知道新网络）" "$(i_calls 'reconfigure')" "1"
        t "supplicant 真的知道新网络了（list_networks 里查得到）" \
          "$(grep -c 'MyNewNet' "$PT/networks")" "1"
        t "密码文件读完就删（不在盘上留明文）" \
          "$([ -f "$PT/pwd" ] && echo yes || echo no)" "no"
        t "新网络随后被选中（走同一条切网路径）" "$(i_calls 'select_network')" "1"
        t "结果里写明新 SSID" "$(i_res | grep -c 'MyNewNet')" "1"

        echo "18k-bis) SSID 带空格 + 开放网络（无密码）也要写对"
        yreset; i_netlist
        i_write 'add-network 43 My Home Net'
        intent_poll
        t "带空格的 SSID 被完整解析" "$(i_fld 2)" "ok"
        t "配置里的 SSID 带空格且没被拆开" \
          "$(grep -c 'ssid="My Home Net"' "$PT/wpa_supplicant.conf")" "1"
        t "开放网络写 key_mgmt=NONE（不是 WPA-PSK）" \
          "$(awk '/^network=\{/{b=""} {b=b $0 "\n"} /^}/{if (b ~ /My Home Net/) printf "%s", b}' "$PT/wpa_supplicant.conf" | grep -c 'key_mgmt=NONE')" "1"

        echo "18k-ter) ⭐ v6.13：重读配置失败 ⇒ 必须报 failed，且**不切网**"
        # 判据不能是「命令跑完了」（v6.11 的教训）：supplicant 重读失败 ⇒ 它根本
        # 不知道新网络 ⇒ 切过去是切一个不存在的网 ⇒ 只能报 failed。
        yreset; i_netlist
        : >"$PT/reload_fail"
        printf 'secret\n' >"$PT/pwd"
        i_write 'add-network 42 MyNewNet'
        intent_poll
        rm -f "$PT/reload_fail"
        t "重读失败 ⇒ 报 failed" "$(i_fld 2)" "failed"
        t "失败原因说清是「配置没生效」而不是「SSID 不认识」" \
          "$(i_res | grep -c 'could not add')" "1"
        t "重读失败 ⇒ **没有**去 select_network（不拿生命通道去试一个不存在的网）" \
          "$(i_calls 'select_network')" "0"

        echo "18i) ⭐ 负向变异：把意图通道改坏，同一套断言必须抓到"
        mut_caught "SSID 只取最后一个 token（带空格的名字会切错网）" \
            's/I_ARG=\${_rest#\* }/I_ARG=${_rest##* }/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n" > "$PT/networks"; printf "switch 1 <OFFICE_SSID>\n" > "$INTENT"; intent_poll >/dev/null 2>&1; cut -d" " -f2 "$INTENT_RESULT"' "ok"

        mut_caught "执行完把 UI 新写的意图也删了（TOCTOU：第二次点击被吞）" \
            's/rm -f "\$INTENT_PROC"$/rm -f "$INTENT" "$INTENT_PROC"/' \
            'yreset; printf "0\tX Y\tany\t[ENABLED]\n" > "$PT/networks"; run_dhcp() { printf "check-now 2\n" > "$INTENT"; }; printf "switch 1 X Y\n" > "$INTENT"; intent_poll >/dev/null 2>&1; [ -f "$INTENT" ] && echo kept || echo lost' "kept"

        mut_caught "refresh-lease 绕过限频（违背不变量 5）" \
            's/if \[ "\$DHCP_MIN_GAP" -gt "\$_since" \]; then/if [ "$_since" -gt "$DHCP_MIN_GAP" ]; then/' \
            'yreset; FAKE_UP=1000; last_dhcp_at=900; printf "refresh-lease 8\n" > "$INTENT"; intent_poll >/dev/null 2>&1; cut -d" " -f2 "$INTENT_RESULT"' "deferred"

        mut_caught "执行完不删 .processing（下一轮误报 interrupted）" \
            's/rm -f "\$INTENT_PROC"$/:/' \
            'yreset; printf "check-now 9\n" > "$INTENT"; intent_poll >/dev/null 2>&1; [ -f "$INTENT_PROC" ] && echo left || echo clean' "clean"

        mut_caught "中断后不写结果（UI 永远停在「切换中…」）" \
            's/intent_result "\$_irid" interrupted .*/: #mutant/' \
            'yreset; printf "switch 1 X\n" > "$INTENT_PROC"; intent_poll >/dev/null 2>&1; wc -l < "$INTENT_RESULT" 2>/dev/null | tr -d " "' "1"

        mut_caught "未知 SSID 照样执行（白名单失效）" \
            's/if \[ -z "\$_sid" \]; then/if false; then/' \
            'yreset; printf "0\tX Y\tany\t[ENABLED]\n" > "$PT/networks"; printf "switch 1 Foo\n" > "$INTENT"; intent_poll >/dev/null 2>&1; grep -c "select_network" "$PT/wpa_calls"' "0"

        # v6.11：切网判据的三条命门，每条都必须能被变异抓住。
        mut_caught "切网判据退回「命令执行了就算成功」（v6.10 的假阳性）" \
            's/if wait_assoc "\$_sw_ssid"; then/if true; then/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n1\t<HOME_SSID>\tany\t[DISABLED]\n" > "$PT/networks"; printf "ssid=<HOME_SSID>\nid=1\nwpa_state=COMPLETED\n" > "$PT/wpa_state"; : > "$PT/select_fail"; printf "switch 1 <OFFICE_SSID>\n" > "$INTENT"; intent_poll >/dev/null 2>&1; cut -d" " -f2 "$INTENT_RESULT"' "failed"

        mut_caught "切网失败时不把设备拉回原来的网（可能把设备留在没网状态）" \
            's/"$WPA_CLI" -i "$IFACE" select_network "\$_prev_id" >>"$LOG" 2>&1/:/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n1\t<HOME_SSID>\tany\t[DISABLED]\n" > "$PT/networks"; printf "ssid=<HOME_SSID>\nid=1\nwpa_state=COMPLETED\n" > "$PT/wpa_state"; : > "$PT/select_fail"; printf "switch 1 <OFFICE_SSID>\n" > "$INTENT"; intent_poll >/dev/null 2>&1; grep -c "select_network 1" "$PT/wpa_calls"' "1"

        mut_caught "切完不把其余 network 重新 enable（自动选网能力被削掉）" \
            's/^\( *\)intent_enable_others "\$_sid"$/\1: #mutant/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n1\t<HOME_SSID>\tany\t[DISABLED]\n" > "$PT/networks"; printf "switch 1 <OFFICE_SSID>\n" > "$INTENT"; intent_poll >/dev/null 2>&1; grep -c "enable_network " "$PT/wpa_calls"' "2"

        mut_caught "已经在目标网也照样 select_network（白断一次生命通道）" \
            's/if assoc_is "\$_sw_ssid"; then/if false; then/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n" > "$PT/networks"; printf "ssid=<OFFICE_SSID>\nid=0\nwpa_state=COMPLETED\n" > "$PT/wpa_state"; FAKE_IP=192.168.3.23; printf "switch 1 <OFFICE_SSID>\n" > "$INTENT"; intent_poll >/dev/null 2>&1; grep -c "select_network" "$PT/wpa_calls"' "0"

        # BusyBox awk 的转义坑：**行为断言在 Mac 上抓不到**（GNU awk 认 -F'\t'），
        # 所以用静态断言守：把 BEGIN{FS="\t"} 换回 -F"\t" 必须被抓。
        mut_caught "把 tab 分隔符写成 awk -F\"\\t\"（BusyBox awk 下 switch 永远 unknown ssid）" \
            's/awk -v want="\$1" /awk -F"\\t" -v want="$1" /' \
            'grep -cE "awk -F[^ ]*\\\\t" "$G_CUR"' "0"

        echo "18l) ⭐ 负向变异：把 add-network 改坏，同一套断言必须抓到"
        mut_caught "add-network 不写配置（UI 说连上了，其实没保存）" \
            's/^    mv -f "\$CONF.new" "\$CONF" 2>\/dev\/null || return 1$/    : #mutant/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n" > "$PT/networks"; printf "secret\n" > "$PT/pwd"; printf "add-network 42 MyNewNet\n" > "$INTENT"; intent_poll >/dev/null 2>&1; grep -c "ssid=\"MyNewNet\"" "$PT/wpa_supplicant.conf"' "1"

        mut_caught "add-network 不备份就覆盖原配置（写坏了连自愈都没用）" \
            's/^    cp "\$CONF" "\$CONF_BAK" 2>\/dev\/null || { log "add-network: backup failed"; return 1; }$/    : #mutant/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n" > "$PT/networks"; printf "secret\n" > "$PT/pwd"; printf "add-network 42 MyNewNet\n" > "$INTENT"; intent_poll >/dev/null 2>&1; [ -f "$PT/wpa_supplicant.conf.bak.r7s" ] && echo yes || echo no' "yes"

        mut_caught "add-network 用错命令名（本机没有 reload_config ⇒ 配置根本没被重读）" \
            's|^    _an_reload=\$("\$WPA_CLI" -i "\$IFACE" reconfigure 2>&1)$|    _an_reload=$("$WPA_CLI" -i "$IFACE" reload_config 2>\&1)|' \
            'yreset; i_netlist; printf "secret\n" > "$PT/pwd"; i_write "add-network 42 MyNewNet"; intent_poll >/dev/null 2>&1; cut -d" " -f2 "$INTENT_RESULT"' "ok"

        mut_caught "add-network 根本不重读配置（supplicant 不知道新网络 ⇒ 切不过去）" \
            's|^    _an_reload=\$("\$WPA_CLI" -i "\$IFACE" reconfigure 2>&1)$|    _an_reload="OK"|' \
            'yreset; i_netlist; printf "secret\n" > "$PT/pwd"; i_write "add-network 42 MyNewNet"; intent_poll >/dev/null 2>&1; cut -d" " -f2 "$INTENT_RESULT"' "ok"

        mut_caught "add-network 不验证 supplicant 是否真知道这个网络（错误原因会说错）" \
            's|^    _an_id=\$(intent_net_id "\$_an_ssid")$|    _an_id=1|' \
            'yreset; i_netlist; : > "$PT/reload_fail"; printf "secret\n" > "$PT/pwd"; i_write "add-network 42 MyNewNet"; intent_poll >/dev/null 2>&1; rm -f "$PT/reload_fail"; i_res' \
            '42 failed could not add "MyNewNet" to the supplicant config'

        mut_caught "add-network 不删密码文件（明文密码留在盘上）" \
            's/^                rm -f "\$PWDFILE"        # 密码只读这一次 ⇒ 立刻删掉$/                : #mutant/' \
            'yreset; printf "0\t<OFFICE_SSID>\tany\t[ENABLED]\n" > "$PT/networks"; printf "secret\n" > "$PT/pwd"; printf "add-network 42 MyNewNet\n" > "$INTENT"; intent_poll >/dev/null 2>&1; [ -f "$PT/pwd" ] && echo left || echo gone' "gone"

        echo "19) ⭐ v6.16：接口收发计数判据（source 真 guard + 假 sysfs 树，跑真 ctr_* 函数）"
        # 为什么要单独验这一层（SPEC §13.E 末尾）：
        #   guard 的健康判据只有 L1（结构层）与 L2（ping），
        #   两者的盲区都被真机暴露过：L1 全是陈旧值；ping 只测 ICMP 层且会骗人。
        #   ⇒ v6.16 加第三层：**网卡自己有没有在收发帧**（独立于 ICMP 与 carrier）。
        #   它只做两件事：**否决器**（ICMP 不通但 rx 在长 ⇒ 不动手）+ **诊断**（tx 冻结）。
        #   ⚠️ 它**不新增任何动作** —— 设备不在身边，无法在真机上验证
        #     「计数冻结 ⇒ 动手」而不切断生命通道（AGENTS.md §0.1）⇒ 只减动作，不加动作。

        CTRW="$PT/net/wlan0/statistics"
        mkdir -p "$CTRW"
        ctrreset() {
            printf '1000\n' >"$CTRW/rx_bytes"
            printf '2000\n' >"$CTRW/tx_bytes"
            ctr_rx_last=""; ctr_tx_last=""
            ctr_rx_delta=0; ctr_tx_delta=0; ctr_tx_idle=0; ctr_rx_seen=0
            ctr_last_at=0; ctr_read_fail=0
        }
        ctrgrow() {   # ctrgrow <rx_new> <tx_new>
            printf '%s\n' "$1" >"$CTRW/rx_bytes"
            printf '%s\n' "$2" >"$CTRW/tx_bytes"
        }

        echo "19a) 第一次采样只建基线，不能把开机以来的总量当成「这一轮的增长」"
        ctrreset
        ctr_sample
        t "rx 增量为 0" "$ctr_rx_delta" "0"
        t "tx 增量为 0" "$ctr_tx_delta" "0"
        t "还没冻结" "$ctr_tx_idle" "0"
        t "还没见过流量" "$ctr_rx_seen" "0"

        echo "19b) 健康态：rx/tx 都在长 ⇒ 判「链路是活的」"
        ctrreset; ctr_sample
        ctrgrow 1052 2098
        ctr_sample
        t "rx 增量 = 52" "$ctr_rx_delta" "52"
        t "tx 增量 = 98" "$ctr_tx_delta" "98"
        t "见过流量了" "$ctr_rx_seen" "1"
        t "tx 没冻结" "$ctr_tx_idle" "0"
        t "判链路活" "$(ctr_link_alive && echo yes || echo no)" "yes"

        echo "19c) 计数不动 ⇒ 不判活，且 tx 冻结计时在累加"
        ctrreset; ctr_sample
        ctrgrow 1052 2098; ctr_sample
        ctr_sample
        t "rx 增量 = 0" "$ctr_rx_delta" "0"
        t "判链路不活" "$(ctr_link_alive && echo yes || echo no)" "no"
        t "tx 冻结计时在走" "$ctr_tx_idle" "20"

        echo "19d) ⭐ 计数器归零（接口重建）⇒ 差值必须是 0，不能是负数"
        ctrreset; ctr_sample
        ctrgrow 1052 2098; ctr_sample
        ctrgrow 0 0
        ctr_sample
        t "rx 增量不是负数" "$ctr_rx_delta" "0"
        t "tx 增量不是负数" "$ctr_tx_delta" "0"

        echo "19e) 读不到计数（文件消失）⇒ 状态必须原封不动，不能当成「没流量」"
        ctrreset; ctr_sample
        ctrgrow 1052 2098; ctr_sample
        _b_rx=$ctr_rx_last; _b_idle=$ctr_tx_idle
        mv "$CTRW/rx_bytes" "$CTRW/rx_bytes.bak"
        ctr_sample 2>"$PT/ctr_err.txt" && _got=ok || _got=failed
        t "读失败被识别出来" "$_got" "failed"
        t "rx 基线没被改" "$ctr_rx_last" "$_b_rx"
        t "tx 冻结计时没被改" "$ctr_tx_idle" "$_b_idle"
        t "⭐ stderr 必须干净（重定向失败会绕过 2>/dev/null 直接刷屏）" \
          "$(wc -c <"$PT/ctr_err.txt" | tr -d ' ')" "0"
        mv "$CTRW/rx_bytes.bak" "$CTRW/rx_bytes"

        # ⚠️ 下面几节的「接线层」断言都读同一份**去注释**的源码。
        #   注释里出现的函数名会把位置判据算错 ⇒ 一律先剥注释。
        GEXEC2=$(grep -v '^[[:space:]]*#' "$G_LIB")

        echo "19f) ⭐ 阈值从 guard 源码取（单一真相源，不在闸门里写死）"
        CNT_IDLE_S=$(sed -n 's/^CNT_IDLE_S=\([0-9][0-9]*\).*/\1/p' "$G_LIB" 2>/dev/null | head -1)
        t "能从 guard 源码读到 CNT_IDLE_S" "$([ -n "$CNT_IDLE_S" ] && echo yes || echo no)" "yes"
        t "闸门取到的值与源码一致" \
          "$(grep -c "^CNT_IDLE_S=$CNT_IDLE_S\$" "$G_LIB" | awk '{print ($1>0)?"yes":"no"}')" "yes"
        t "CNT_IDLE_S 被引用（不止定义处，且注释不算）" \
          "$(printf '%s\n' "$GEXEC2" | grep -c 'CNT_IDLE_S' | awk '{print ($1>1)?"yes":"no"}')" "yes"

        # 复刻「ctr_sample 在主循环 healthy 分支之前」这条判据，但可以指定读哪份文件。
        #   ⚠️ mut_caught 的探针跑在**变异体**上 ⇒ 必须读 ${G_CUR}，不能读 $G_LIB
        #     （读 $G_LIB 的话探针看的是原版 ⇒ 变异永远抓不住 ⇒ 这种断言等于没有）。
        ctr_wired_before_healthy() {   # $1 = 要检查的脚本
            _we=$(grep -v '^[[:space:]]*#' "$1")
            _ws=$(printf '%s\n' "$_we" | grep -n '^[[:space:]]*ctr_sample[[:space:]]*$' | head -1 | cut -d: -f1)
            # ⚠️ guard 里有**两处** `if healthy; then`：
            #   boot-grace 让位窗口里的（8 空格缩进）和主循环里的（4 空格缩进）。
            #   取错行 ⇒ 拿 boot-grace 的行号去比 ⇒ 断言恒假（闸门自己踩过一次）。
            _wh=$(printf '%s\n' "$_we" | grep -n '^    if healthy; then$' | tail -1 | cut -d: -f1)
            if [ -n "$_ws" ] && [ -n "$_wh" ] && [ "$_ws" -lt "$_wh" ]; then echo yes; else echo no; fi
        }

        echo "19g) ⭐ 接线层：计数采样必须在完整检查轮、且在 healthy 分支之外"
        t "主循环里调用了 ctr_sample" \
          "$(printf '%s\n' "$GEXEC2" | grep -c '^[[:space:]]*ctr_sample[[:space:]]*$')" "1"
        t "ctr_sample 在**主循环**的 healthy 分支之前（链路一坏就进不到 healthy 分支）" \
          "$(ctr_wired_before_healthy "$G_LIB")" "yes"
        t "status 里带上了计数字段（掉线时只有这一个文件能看）" \
          "$(printf '%s\n' "$GEXEC2" | grep -c 'ctr=rx:')" "1"

        echo "19h) ⭐ v6.16 只减动作、不加动作：否决器必须**在**动手之前"
        # ⚠️ 只 grep `ctr_link_alive` 会命中**函数定义**（定义在调用点前面几百行）
        #   ⇒ 必须看调用点 `if ctr_link_alive`。
        _vpos=$(printf '%s\n' "$GEXEC2" | grep -n 'if ctr_link_alive' | head -1 | cut -d: -f1)
        _apos=$(printf '%s\n' "$GEXEC2" | grep -n 'stale association: supplicant dead' | head -1 | cut -d: -f1)
        t "否决器存在" "$([ -n "$_vpos" ] && echo yes || echo no)" "yes"
        t "⭐ 否决器在动手**之前**（否则否决就是摆设）" \
          "$([ -n "$_vpos" ] && [ -n "$_apos" ] && [ "$_vpos" -lt "$_apos" ] && echo yes || echo no)" "yes"
        t "⭐ v6.16 没有引入新的破坏性动作（不出现 ifconfig/rmmod/rm_wifi_mod）" \
          "$(printf '%s\n' "$GEXEC2" | grep -cE 'ifconfig wlan0 down|rm_wifi_mod|rmmod bcmdhd')" "0"

        echo "19i) ⭐ 负向变异：把计数判据改坏，同一套断言必须抓到"
        mut_caught "计数器归零被当成负增长（⇒ 每次接口重建都误判）" \
            's/\[ "\$ctr_rx_delta" -lt 0 \] \&\& ctr_rx_delta=0/[ "$ctr_rx_delta" -lt 0 ] \&\& ctr_rx_delta=-1/' \
            'ctrreset; ctr_sample; ctrgrow 1052 2098; ctr_sample; ctrgrow 0 0; ctr_sample; echo $ctr_rx_delta' "0"

        mut_caught "读不到计数时照样更新状态（⇒ 把「读不到」当成「没流量」）" \
            's/    if \[ -z "\$_rx" \] || \[ -z "\$_tx" \]; then/    if false; then/' \
            'ctrreset; ctr_sample; ctrgrow 1052 2098; ctr_sample; mv "$CTRW/rx_bytes" "$CTRW/rx.bak"; ctr_sample 2>/dev/null; echo "$ctr_rx_last/$ctr_tx_idle"' "1052/0"

        # ⚠️ 这个变异必须**真的去掉** `[ -r ]` 保护，才会撞上
        #   「重定向失败发生在命令执行前 ⇒ 2>/dev/null 拦不住」那个坑。
        #   之前写成「原样 + 尾部 #」⇒ 语义没变 ⇒ 变异等于没做（闸门自己失败过一次）。
        mut_caught "读不到计数时污染 stderr（接口重建窗口刷屏）" \
            's/^    \[ -r "\$1" \] || { echo ""; return 1; }$/    true/' \
            'ctrreset; ctr_sample; ctrgrow 1052 2098; ctr_sample; mv "$CTRW/rx_bytes" "$CTRW/rx.bak"; ctr_sample 2>"$PT/e2.txt"; wc -c <"$PT/e2.txt" | tr -d " "' "0"

        mut_caught "计数采样被挂到 healthy 之后（链路一坏就采不到计数）" \
            's/^    ctr_sample$/    healthy \&\& ctr_sample/' \
            'ctr_wired_before_healthy "$G_CUR"' "yes"

        mut_caught "否决器被放到动手**之后**（⇒ 否决成了摆设）" \
            's/^            if ctr_link_alive; then$/            if false; then/' \
            'grep -v "^[[:space:]]*#" "$G_CUR" | grep -c "if ctr_link_alive"' "1"

        echo "20) ⭐ 跨重启熔断的**武装**：没武装不许计数，达成 ok 才武装"
        # 为什么必须离线验（2026-12-11）：熔断的触发条件是「连续 N 次开机没建起链」，
        #   而新装用户最常见的失败原因恰好是「我还没配好 WiFi」——保命模式**没有屏**
        #   ⇒ 一次误触发就是一台新机器开机黑屏。
        # ⇒ 熔断只允许在**武装**的设备上计数：装过机（装机那一下 WiFi 是好的 ⇒
        #   之后的失败都是真回归）或证明过（guard 达成过 ok）。
        # 这一组直接 source 真 guard 的 fuse_healthy 跑（不是照抄逻辑）。
        FUSE_SWITCH="$PT/fuse_on"; FUSE_OKFILE="$PT/link_ok"
        FUSE_MARK="$PT/life_mark"; FUSE_ARMED="$PT/armed"
        FUSE_BOOT_ID="$PT/boot_id"; FUSE_OK_HOLD=120
        printf '%s\n' "test-boot-id" >"$PT/boot_id"
        rm -f "$PT/fuse_on" "$PT/link_ok" "$PT/armed" "$PT/life_mark"
        fuse_hs=""; fuse_written=""

        # ① 开关不存在 ⇒ 一个状态文件都不许碰（"关"就必须是关）
        FAKE_UP=100
        fuse_healthy
        t "开关不存在时不写任何状态文件" \
          "$([ -e "$PT/link_ok" ] && echo yes || echo no)" "no"
        t "开关不存在时不武装" \
          "$([ -e "$PT/armed" ] && echo yes || echo no)" "no"

        # ② 开关在 + 还没攒够 ok ⇒ 只写 ok=0，**不武装**
        : >"$PT/fuse_on"
        FAKE_UP=100
        fuse_healthy
        t "未达成 ok 时不武装" \
          "$([ -e "$PT/armed" ] && echo yes || echo no)" "no"
        t "未达成 ok 时 ok 文件记 ok=0" \
          "$(awk '{print $3}' "$PT/link_ok")" "0"

        # ③ 连续 healthy ≥ FUSE_OK_HOLD ⇒ 武装（这台机器证明过自己能建链）
        FAKE_UP=260
        fuse_healthy
        t "达成 ok 后写入武装标记" \
          "$([ -e "$PT/armed" ] && echo yes || echo no)" "yes"
        t "ok 文件记着 boot_id / ok=1 / healthy_since" \
          "$(cat "$PT/link_ok")" "test-boot-id 1 1 100"

        # ④ 负向变异：把武装那一段改坏 ⇒ 同一套断言必须抓到
        mut_caught "达成 ok 后不武装（⇒ 存量设备永远不会被熔断保护）" \
            's/^        : 2>\/dev\/null >"\$FUSE_ARMED"$/        : 2>\/dev\/null >"$PT\/never_armed"/' \
            'rm -f "'"$PT"'/armed"; FUSE_ARMED="'"$PT"'/armed"; FAKE_UP=100; fuse_hs=""; fuse_written=""; fuse_healthy >/dev/null 2>&1; FAKE_UP=260; fuse_healthy >/dev/null 2>&1; [ -e "'"$PT"'/armed" ] && echo yes || echo no' "yes"

        rm -rf "$PT"
    else
        echo "  (跳过：source $G_LIB 失败)"
    fi
fi

echo
echo "----------------------------------------"
echo "pass=$pass fail=$fail"
if [ "$rc" = 0 ]; then
    echo "ALL CHECKS PASSED"
else
    echo "FAILED"
fi
exit $rc
