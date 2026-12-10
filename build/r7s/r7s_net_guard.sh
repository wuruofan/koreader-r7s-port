#!/bin/sh
# r7s WiFi 守护 v6.22
#
# v6.22（2026-11-19）—— **拉起唤醒取证助手**（`/user/r7s_wake_forensics.sh`）。
#   起因：「深睡被非闹钟原因唤醒」（11-19 14:12，睡了 6.54 h，而 24 h 闹钟是准的）。
#   障碍：dmesg 环形缓冲只有 442 行，而 eMMC 在刷 RTO 错误（实测每秒一条）
#     ⇒ 缓冲只撑 ~7 分钟 ⇒ 事后去看已经滚掉了。
#   ⇒ 取证助手在**唤醒后 ≤5 s**落盘 dmesg/RTC/厂商配置/唤醒源。
#   ⚠ 它**只读设备状态、只往 /tmp 写** ⇒ 不影响挂起与网络行为；
#     且**绝不碰** `/user/r7s_suspend_confirm`（碰了会把入睡推迟最多 1 h）。
#
# v6.21（2026-11-19）—— **修「深睡保持闸门从来没生效过」**（真机实证，不是理论风险）。
#   起因：11-19 实测发现「每次醒来网络都会回来 ~1 分钟」⇒ 闸门形同虚设。
#   根因（2026-11-19 真机实测 `printf '12345' > f; read -r B < f` ⇒ **rc=1 但 B=12345**）：
#     端口写闸门时**不带换行** ⇒ busybox `read` 读到 EOF ⇒ **返回 1**
#     ⇒ 旧写法 `read ... || return 1` ⇒ **每一次都判成「闸门无效」**。
#   本次两处改动：
#     ① 忽略 `read` 的返回值，只校验内容是不是纯十进制整数。
#     ② 「刚睡醒」从**一次性标志**改成**时间窗口**（`_wake_grace_until`，默认 180 s）：
#        睡了几小时 ⇒ 睡前的闸门（到期时刻）早过期了 ⇒ 端口要等 gotosleep 返回
#        才重写（15 分钟宽限）⇒ 这段竞态窗口内若判成「过期」⇒ guard 立刻把链路
#        装回来 ⇒ **每次醒来网络都回来** ⇒ 契约②「整个睡眠期都断着」失效。
#        一次性标志只覆盖 guard 的**第一轮**（下一轮 5 s 后就失效）⇒ 不够。
#   ⚠ 「文件在」仍是**硬门槛** ⇒ 用户解锁 ⇒ 端口删文件 ⇒ 网络 20 s 内回来
#     （契约③不受窗口影响）。
#   ⚠ 窗口一过 ⇒ 端口若崩了没人重写 ⇒ 恢复自愈 ⇒ **不会把设备变成砖**。
#
# v6.20（2026-11-18）—— **深睡保持闸门**（睡眠期**故意**让网络断着）。
#   起因（用户 2026-11-15 明确要求的产品形态）：深睡 = 「断网 + 睡到人按键/触摸醒」
#   ⇒ **整个睡眠期网络必须全程断着**（用户原话：「超过 48 小时网络又恢复了？
#   不符合逻辑吧」）。
#   而 guard 的天职是「链路没了就装回来」⇒ 兜底闹钟（24 h）一响，guard 20 s 内
#   就把网卡装回来 ⇒ 网络就回来了 ⇒ 违背「整个睡眠期都断着」。
#   ⇒ 端口（KOReader）在「准备深睡」「醒来续约」两个时刻写闸门文件；
#     用户真的回来（解锁）时端口删掉它 ⇒ guard 恢复自愈。
#   判据：文件在 **且** 内容里的到期时刻（uptime 整秒）还没到。
#     · 为什么用 uptime 而不是墙钟：墙钟被拨过（SPEC §10）；`/proc/uptime` 是
#       BOOTTIME（**含挂起**）⇒ 睡多久都算得到，且不会被拨。
#   ⛔ **闸门必须带有效期**：端口崩了就没人来删 ⇒ 到期后 guard 自动恢复自愈
#     ⇒ 最坏是「网络晚 ≤20 分钟才回来」，而不是永久失联（AGENTS §0.1 的铁律）。
#   ⚠ 本闸门**只挡「重建链路」**：探活、status 刷新照旧
#     ⇒ 运行时看门狗（判 status 的 mtime）不会误判 guard 卡死。
#   ⛔ 它**不会**让设备在睡眠期被 WiFi 的 SDIO 中断叫醒（11-15 实录的「45 秒」）：
#     断网后到真挂起之间有 ~10 s，guard 本来会在这段时间把网卡装回来
#     ⇒ WiFi 芯片重新带电 ⇒ 挂起期间 SDIO 中断把系统叫醒 ⇒ 闸门堵住了这个窗口。
#
# v6.19（2026-11-18）—— **拉起运行时看门狗**（`/user/r7s_guard_watchdog.sh`）。
##
# v6.19（2026-11-18）—— **拉起运行时看门狗**（`/user/r7s_guard_watchdog.sh`）。
#   起因（2026-11-17 隔夜尸检，SPEC 第 60 条）：深睡后设备异常醒来（07:35），
#   guard **活着但卡住**（全程零日志）⇒ 网络空了 11.5 h ⇒ 19:00 耗光电
#   ⇒ 19:08 插电才重新开机。而 guard 是**唯一的自动修复者** ⇒ 它卡住 = 无人兜底。
#   ⇒ 补一个「有人盯着那个修复者」的进程：status 文件不新鲜 ⇒ 杀掉卡住的 guard
#     ⇒ wrapper 的监督循环重新拉起它 ⇒ 链路自愈能力恢复。
#   判据用 **status 的 mtime 新鲜度**（不是内容）：guard 有相当长时间处于
#   「不健康但正确」的状态（让位期 / 等 qpe 期）⇒ 按内容判会误杀。
#   阈值 180 s + 连续 3 轮：稳态刷新间隔实测 20 s，最坏空档（重建链）≈60~90 s。
#   ⛔ 只在**链路已经不健康**时才动手 —— 杀一个链路健康的 guard 可能掐断
#     唯一的 telnet 通道（AGENTS §0.1）。
#
# v6.18（2026-10-31）—— **墙钟校准**（网络依赖；链路上来之后自己校一次）。
#   起因（真机查清，证据链见
#     docs/handoff/2026-10-31-device-clock-epoch-rootcause.md）：
#     这台设备**没有可持久化的 RTC** —— /dev/rtc0 是 sunxi 的 always-on 域、
#     **不接电池** ⇒ 整机断电后纪元丢失；开机时引导器塞进来一个**陈旧纪元**
#     （实测长期是 **2017-06-08**，只有时分秒是当下的）⇒
#     设备显示的日期可以差 9 年多（实测总偏差 **3431 天 + 2h43m22s**）。
#     原厂唯一的校时脚本 /opt/script/get_private_time **只在 Qtopia 路径里跑**
#     ⇒ 走「记住 koreader」这条路时 Qtopia 整场不启动 ⇒ **时钟从来没被校过**
#     ⇒ KOReader 里看到的时钟、guard 日志里的时间戳，全是错的。
#   做法：链路健康时让 guard 顺手叫一次独立脚本（后台跑，不阻塞主循环）。
#     ⛔ **不碰网卡**：校时只发一个 HTTP GET 走默认路由，
#        不 ifconfig / 不 ifup / 不 rmmod ⇒ 不违反 AGENTS.md §0.1；
#     ⛔ **不新增任何「动网卡」的动作** —— 与 v6.16 同一条原则：只减动作，不加动作。
#   细节（校时源为什么只剩厂商那一个、为什么必须 `hwclock -u -w`、
#   原厂 `hwclock -s` 的 +8h 是怎么来的）见
#   build/r7s/r7s_time_sync.sh 的头部注释。
#
# v6.17（2026-10-28）—— **电源遥测**（只加日志，**不改任何行为**）。
#   起因：2026-10-28 那次「电池上开机 5～7 分钟后整机失联」。
#   当天把厂商的空闲挂起链逐条查证，结论是**在本机全是空动作**
#   （misc_ctl 是 MIPS ELF；alarm_suspend 读不到 /Settings/autopoweroff.conf）
#   ⇒ 剩下的解释是**电池本身**（实测 capacity=0、voltage_now=3.291V，靠 USB 供电）。
#   完整查证见 power_telemetry() 上方注释。
#   本版只加遥测：电源指纹每 30s 比一次，变了立刻记，5 分钟记一次全量。
#   下次再失联时，最后一行 `pwr` 就是当时的真实供电状态，
#   不用再像 10-28 那样「磁盘上已无法分辨是挂起还是掉电」。
#
# v6.15（2026-10-26 01:1x）—— **PFAIL_HEAL_S 600s → 120s**。
#   2026-10-26 00:15 设备掉线 27 分钟，根因量清了：Qtopia 在「KOReader 被 kill、
#   原厂界面短暂接管」期间杀了我们的 supplicant ⇒ 链路真死，但 carrier/IP/路由
#   全是陈旧值 ⇒ L1 一路绿灯 ⇒ guard 判"健康" ⇒ 10 分钟里什么都不做。
#   （**不是挂起**：idle.log 的 SUSPEND DETECTED 最后一条在 up=22565，失联窗口
#     up=25800–27400 里一条都没有；设备全程活着、guard 一直在 ping 网关成功。）
#   ⇒ v6.3 窄规则的阈值从 600s 降到 120s（噪声上限 60s 的 2 倍）。
#   误判代价 = 几秒重新关联；漏判代价 = **唯一生命通道断 27 分钟**（已实测）。
#   详见头部 v6.15 与 SPEC §13.E。
#
# v6.16（2026-10-26 07:5x）—— **接口收发计数判据（counter liveness）**。
#   动机（SPEC §13.E 末尾「无人值守的下一个硬指标」）：
#     guard 的健康判据只有两层 —— L1 结构层（carrier + IPv4 + 默认路由）
#     和 L2 可达层（ping 网关）。两次失联把它们各自的盲区都暴露了：
#       · L1 全是**陈旧值**（carrier 驱动还留着、IP 还在接口上、路由还在）
#         ⇒ 链路真死也判「健康」（00:15 那次）；
#       · ping 是**唯一**的活信号，而它只测 ICMP 层、有 60 秒噪声，
#         而且**ICMP 被过滤/限速时会说谎**（AGENTS.md §0.2 第 6 条）。
#   ⇒ 新增第三层判据：**接口自己的收发计数**（/sys/class/net/wlan0/statistics/）。
#     它不问「网关回不回我」，只问「这个网卡到底有没有在收发帧」——
#     这是**独立于 ICMP、也独立于 carrier** 的证据。
#
#   ⛔ **v6.16 只做两件事，都不新增破坏性动作**：
#     ① **否决器（veto）**：ping 失败、但**收**到了帧（rx_bytes 在长）
#        ⇒ 射频通路是通的 ⇒ 失败只发生在 ICMP 层（被过滤/被限速）
#        ⇒ **不动手**。
#        为什么必须否决：v6.3 窄规则一旦满足就重起 supplicant，
#        而重起 ⇒ 跑 DHCP ⇒ **路由抖一下** ⇒ Qtopia 的 WifiDog 判据
#        （「默认路由在不在」）正好喂它 ⇒ **我们的重建动作本身
#        可能就是下一次拆链的触发源**（SPEC §3.2.3 的原话）。
#        ⇒ 「ICMP 不通但链路是活的」时，动手的代价大于不动的代价。
#     ② **诊断（计数冻结）**：tx_bytes 连续 CNT_IDLE_S 秒不增长
#        ⇒ 记进 status 与日志。
#        为什么这条值得记：guard 每 20 秒必发一次 ping（完整检查轮），
#        **正常网络里 tx 必然增长** ⇒ tx 冻结 = 「网卡层面根本没在发包」
#        = 与 ICMP 无关的独立故障（vs. 只是网关不回包）。
#        ⇒ 下一次再掉线时，**一眼就能分辨「网卡层死」还是「ICMP 层问题」**
#        —— 这正是 §13.E 说缺的那个判据。
#   ⛔ **为什么 v6.16 不新增「计数触发自愈」**：
#     「计数冻结 ⇒ 动手」这个动作**没有真机证据支撑**（设备不在身边，
#     无法在真机上制造「网卡死了但 carrier 还是 1」而不切断生命通道）。
#     而它的误判代价是「动网卡」⇒ 违反 AGENTS.md §0.1。
#     ⇒ 先把判据**装上并让它可见**，真机验证过之后再说要不要让它动手
#     （AGENTS.md §2.2：验证先于断言）。
#
# v6.14（2026-10-26）—— **keepawake 新增 `debug` 档**（配合 KOReader 的
#   「R7s 调试」开关）。
#   背景（SPEC §13 故障 A，2026-10-25 真机实测）：设备在 22:47:10 挂起、
#   23:21:40 才被按键唤醒，telnet 断了 34 分钟。根因是**原厂锁屏 → 挂起**，
#   而挂起期间 guard 自己也停摆 ⇒ 无法自愈。
#   闸门链已经量清：厂商的 `/opt/script/gotosleep_suspend` 第 3 行是
#   `[ -f /tmp/ignorepowerbutton ] && exit 0`（位于一切动作之前）⇒
#   **这个文件在 ⇒ 原厂永不挂起 ⇒ 网络不会被挂起切断**。
#   本档与已有的 `always`（空/其它内容）只差一件事：**不设 6h 自毁**。
#   always 是给临时手动用的，必须会自己消失；debug 是 KOReader 里显式打开的
#   调试开关，由人自己关 ⇒ 不给它自毁。
#
# v6.13（2026-10-23）—— **修「添加网络」用错了 wpa_cli 命令名**。
#   v6.12 写完 conf 后调 `wpa_cli reload_config` 让 supplicant 重读配置。
#   真机实测：`wpa_cli reload_config` 回 **"Unknown command 'reload_config'"**
#   —— 这台机器的 wpa_cli 只有 `reconfigure`（"force wpa_supplicant to re-read
#   its configuration file"）⇒ 配置**根本没被重读** ⇒ supplicant 不知道新网络
#   ⇒ do_switch 必然报 "unknown ssid" ⇒ 「添加网络」在真机上 100% 失败。
#   （2026-10-23 真机查 `wpa_cli help`：命令表里只有 reconfigure。）
#   v6.13 的做法：
#     1. 先试 `reconfigure`；只有当它回 "Unknown command" 时才退回 `reload_config`
#        （老版本 wpa_cli 用的是后一个名字）；
#     2. **不把「命令跑完了」当成功**（v6.11 的教训）：重读之后必须用
#        `list_networks` 查到那个 SSID 的 id，才算 supplicant 真的知道了；
#        查不到 ⇒ 报 failed，**不切网**（切了也是切到一个不存在的网）。
#
# v6.12（2026-10-23）—— **手动添加网络**（UI 手输 SSID/密码）。
#   为什么需要：连接页的列表是**已保存**的网络（读 conf）⇒ 一个从没连过的热点
#   永远不会出现在列表里 ⇒ 用户没有路可走（spec §8 待办 13）。
#   ⛔ **不做射频扫描**（扫描会挂死 bcmdhd 驱动 ⇒ 失联，AGENTS.md §0.1）：
#      用户手输 SSID/密码。
#   做法：UI（KOReader）只**写意图** ⇒ guard（唯一执行点）往
#   `/home/wpa_supplicant.conf` 追加一个 network 块 ⇒ `wpa_cli reconfigure`
#   （⚠️ v6.12 这里写的 `reload_config` 是**错的命令名**，v6.13 订正，见下）
#   ⇒ 走**同一条**切网路径（do_switch）⇒ 成功判据仍是「关联真的落到目标 SSID」。
#   ⚠️ 写的是**厂商配置文件** ⇒ 先备份（`.bak.r7s`）、写临时文件再 mv（原子）、
#      写完自检「块里有那个 SSID」才替换原文件。
#   ⚠️ 密码**不走意图行**（意图行里 SSID 之后全是参数 ⇒ 带空格的密码会被截断），
#      单独放一个文件，guard 读一次就删。
#
# v6.11（2026-10-23）—— **修「切网假阳性」**（报 ok 但其实没切走）。
#   真机现场（2026-10-23，用户点 "<OFFICE_SSID>"）：
#     guard 报 `5 ok switched ssid="<OFFICE_SSID>" id=6 ip=192.168.3.23`
#     但真机 `wpa_cli status` 仍是 ssid=<PEER_SSID> / id=8，IP 也没变
#     ⇒ **报 ok 是假的**：UI 显示 "Connected." 却在撒谎。
#   根因：v6.10 的成功判据只有两条「命令跑完了」——
#     ① `wpa_cli select_network <id>` 执行了（**它静默无输出**，失败也照样退出 0）；
#     ② DHCP 跑完了（拿到的还是**旧网的租约**，因为根本没切走）。
#     缺的第三条：**当前关联的 SSID 必须等于目标 SSID**。
#   为什么 select_network "不生效"：
#     wpa_supplicant 的 select_network 会**禁用其余 network** 再连目标；
#     目标 AP 不在/密码不对时它**不会**回退（已被禁用）⇒ 设备掉线。
#     v6.10 紧接着 `intent_enable_others` 把其余 network 全部重新 enable
#     ⇒ supplicant 按 network selection 立刻挑回**已知/信号最好**的那张
#     ⇒ 看起来「切了又弹回原来的网」，且全程没有任何报错。
#   v6.11 的做法（**顺序是关键**）：
#     1. 记住旧身份（当前 network id + SSID）——失败时要能把设备拉回去；
#     2. select_network 目标；
#     3. **等关联真的落到目标 SSID**（轮询两个真值源，上限 SWITCH_WAIT_SECS）；
#     4. 切走了 ⇒ 这时才 enable 其余 network（恢复「自动选网」）⇒ DHCP ⇒ 报 ok；
#     5. 没切走 ⇒ **拉回旧 network** ⇒ enable 其余 ⇒ DHCP ⇒ 报 failed（写明还在哪个网）。
#     ⇒ **宁可报错也不撒谎**；且失败不会把设备留在「没网」的状态（生命通道）。
#
# v6.10（2026-10-23）—— **修「switch 永远失败」**（BusyBox awk 的转义坑）。
#   ⛔ 之前用 `awk -F'\t'` 解析 `wpa_cli list_networks` 的 SSID 字段。这台机器的
#      awk 是 **BusyBox v1.18.3**（2016），它的 -F **不解释反斜杠转义** ⇒ 分隔符
#      变成字面的两字符 `\t` ⇒ $2 恒为空 ⇒ intent_net_id 永远匹配不到 ⇒
#      **每一次 switch 都报 "unknown ssid"**（真机实测：list_networks 输出正常、
#      字节确实是 0x09，但 awk 拆不出字段；`<OFFICE_SSID>` 这种带空格的 SSID 同理）。
#      同一个 bug 还让 intent_enable_others 一直空转 ⇒ 切网后**其余 network
#      从来没有被重新 enable**（F19 的副作用修复没生效 ⇒「自动选网」能力被削）。
#      ⇒ 分隔符改在 awk 程序**内部**用 BEGIN{FS="\t"} 设定（那里的转义由 awk
#         自己解释，BUSYBOX 也认）。真机对照：-F"\t" → $2 为空；
#         BEGIN{FS="\t"} → $2 正确（<PEER_SSID>→8、<OFFICE_SSID>→6）。
#   ⚠️ 离线闸门（tools/r7s_guard_check.sh）跑在 Mac 的 GNU awk 上 ⇒ **语义不同**、
#      行为断言抓不到这个 bug ⇒ 闸门里加了**静态断言**（源码里不得出现
#      `awk -F` + 反斜杠 t）+ 一个负向变异 + 可选的 busybox 真机语义段。
#
# v6.9（2026-10-22）—— **P2：意图通道**（spec §4.3）。
#   UI（KOReader 连接页）**不直接执行网络动作**，只在 /tmp/r7s_net_intent 写一行意图：
#     switch <req_id> <ssid…> / refresh-lease <req_id> / check-now <req_id>
#   guard 每轮（廉价轮，5s）**先 mv 取走**（TOCTOU：执行期间 UI 写的新意图是另一份
#   文件，不会被本轮的清理误删）⇒ 校验 ⇒ 执行 ⇒ 原子写结果 ⇒ 删 .processing。
#   若 guard 在执行中被杀 ⇒ .processing 留在盘上 ⇒ 下轮写 interrupted、**不重做**。
#   ⛔ 意图**不绕过** DHCP_MIN_GAP：refresh-lease 被挡时回 deferred + 剩余秒数；
#      switch 不受限频约束，但同一目标 SSID 的重复 switch 仍会被挡。
#   ⛔ SSID = **第二个空格之后的整段余部**（已保存网络里有 `<OFFICE_SSID>` 这种带空格
#      的名字）⇒ 不能按空格切 token、不剥引号、不做 shell 展开。
#   ⛔ guard 自己按 SSID 查 `wpa_cli list_networks` 的 id（id 是位置索引，会漂）；
#      切完要把其余 network 重新 enable（select_network 会运行期抑制它们）。
#
# v6.8（2026-10-22）—— **P1：网络单主，guard 的协作模式**。
#   设计依据：docs/07-hardware/SPEC-network-single-owner.md §3（三轮评审定稿）。
#
#   出发点（AGENTS.md §0.0）：「每次重启之后，WiFi 必须自己起来、telnet 必须能连上」。
#   而现状是**补丁堆出来的和平**：guard 以 `--no-qpe`（独占）模式在跑，
#   Qtopia 却已经在旁边动网络了（真机 2026-10-22：qpe/qpeservice/wifidevicecontr
#   全套在跑，guard pid 比它们小 ⇒ Qtopia 是后起来的，guard 不知道）。
#   今天靠两个补丁兜住：hold 补丁挡住 Qtopia 的拆链、v6.6 让重复的 DHCP 不再发生。
#   ⇒ 本版把「补丁堆出来的和平」换成**显式的协作模式**。
#
#   三件事：
#   ① **看得见**：guard 自己判断「Qtopia 在不在、在不在管网络」，
#      两层判据（进程族存在性 + 网络活动证据），模式落进 status 与日志。
#   ② **让得开**：wlan0 消失时**先让位**（两段式）——
#      wlan0 消失必然是外部动的（guard 自己从不拆它）⇒ 避让很便宜；
#      而「让 Qtopia 建链」只在**看到它的建链进展**时才继续等，否则 10s 收工。
#   ③ **退得快**：Qtopia 崩了/被冻结 ⇒ 15s 内恢复全权自愈（迟滞方向不能写反：
#      进入慢（150s）、退出快（15s）—— 退出误判直接威胁生命通道）。
#
#   为什么不靠「Qtopia 在不在」单层判据：
#     只看进程存在性 ⇒ Qtopia 明明没碰网络时也白等 60s（纯延迟）；
#     只看行为证据 ⇒ Qtopia 刚起来还没动手时，guard 会抢它的链。
#
#   ⛔ 本版**不碰**网卡存在性（不变量 1：guard 不主动 ifconfig down / rmmod）。
#   ⛔ 协作模式只是**避让**，不承担建链责任 —— 建链责任永远在 guard。
#
# v6.5（2026-10-22）—— **修 v6.4 的两个被真机打破的前提**（v6.4 的真机验证见
# docs/07-hardware/2026-10-22-v6.4-live-verification-and-supplicant-blindspot.md）。
#
#   前提一：「网络身份可以用 wpa_cli 读到」—— **不成立**。
#     `wpa_cli status` 反映的是 **supplicant 进程的内存认知**，不是内核的真值。
#     supplicant 一重启（Qtopia 每隔几十秒就杀一次），认知即丢失：
#       wpa_cli status  → wpa_state=DISCONNECTED、没有 ssid/bssid
#       而内核侧        → carrier=1、IPv4 还在、默认路由还在、网关还回 ping
#     ⇒ v6.4 的 `cur_netid` 恒空 ⇒ **v6.4 静默失效**（日志里连一行都没有）。
#     修法：身份主键改成 **BSSID**，wpa_cli 读不到时退回 `iw dev <if> link`
#     （内核真值，纯 ioctl，**不触发射频扫描**）。
#     降级安全：iw 不可用 ⇒ 返回空 ⇒ 行为退化成 v6.4（不更糟）。
#
#   前提二：「每次身份变化都重跑一次 DHCP 是安全的」—— **不成立**。
#     Qtopia 切网会来回振荡（实测 10:41–11:01 切了 6 次），
#     每次都跑 dhcp.sh ⇒ 每次都先 `deleting routers` 再装回 ⇒ 路由抖一下
#     ⇒ 正是 v6.2 拼命要避免的触发源（Qtopia 的 WifiDog 判据是"默认路由在不在"）。
#     修法：加限频 `DHCP_MIN_GAP`（默认 300s）。被限频挡下时**不更新 last_netid**，
#     这样 gap 一到仍会补跑一次 ⇒ 不会把这次换网彻底漏掉。
#
# v6.7（2026-10-22）—— **补上「先建链、后关联」场景的基线日志**。
#
#   冷启动实测（v6.6，up=24s healthy）暴露：guard 通常是**自己把链路建起来**的
#   （开机时 `no wlan0 -> ins_wifi_mod`），所以它启动那一刻**还没关联上任何 AP**
#   ⇒ `cur_netid` 为空 ⇒ 启动时的 `baseline network:` 那一行**根本不会打印**
#   ⇒ 日志里看不到「guard 心里以为的基线是哪张网」⇒
#     ① 开机后第一次换网时，没有可对照的基线；
#     ② v6.6 的判据参照系 `last_ip` 是什么时候建立的，日志里也看不出来。
#   修法：主循环里**第一次**拿到身份时补记一行基线（只记一次，不刷屏）。
#
# v6.6（2026-10-22）—— **v6.5 的真机验收暴露了判据的参照系错了**。
#
#   真机现场（13:44:47，用户在 Qtopia 网络设置里把网切到 <PEER_SSID>）：
#     network changed: <PEER_BSSID> -> <PEER_BSSID> (ssid=<PEER_SSID>, ip was 192.168.3.23)
#     lease NOT switched (ip was 192.168.3.23, now 192.168.3.23) -> old IP still on interface
#   ⇒ 判据说「旧 IP 还留在接口上」，**但 192.168.3.23 已经是新网的地址**！
#   ⇒ 真相：**Qtopia 的 wifi 服务（wifidevicecontroller）比 guard 早一步自己跑了 dhcp.sh**
#     （真机证据：Qtopia 进程栈活着 —— qpe / wifidevicecontroller / networksetting / bookreader）
#     ⇒ 接口上的 IP 早就换好了，guard 到这一轮时旧租约**根本不存在**。
#
#   两个错：
#   1. **参照系错**：判据拿「检测瞬间的 IP」当旧 IP。可检测瞬间的 IP 已经被别人换掉了
#      ⇒ 判据把「这次 DHCP 没换 IP」误当成「旧 IP 还留着」⇒ **日志说假话**。
#      正确参照系 = **上一个身份对应的 IP**（`last_ip`）。
#   2. **多余动作**：租约已经是新的 ⇒ 再跑一次 dhcp.sh 只会 `deleting routers` 抖一下路由
#      ⇒ 正是 v6.2 拼命要避免的触发源（Qtopia 的 WifiDog 判据就是"默认路由在不在"）。
#
#   修法：
#   - 跟踪 `last_ip`（跟着 `last_netid` 一起记的 IP）；
#   - 检测到身份变化时，若**当前 IP ≠ last_ip** ⇒ 租约已被别人刷新 ⇒
#     **跳过重取**（只更新身份），日志写清楚「lease already refreshed by another actor」；
#   - 否则（IP 还是旧的 ⇒ 正是要修的那个 bug）⇒ 照旧跑 DHCP，判据改用 `last_ip` 做参照系。
#
# v6.4（2026-10-22）—— **换网后 IP 不跟着换 ⇒ Qtopia 界面显示上一张网的地址**。
#
#   现象：连上新的 WiFi 后，Qtopia 网络设置里显示的还是**上一张网**的 IP
#   （公司热点 192.168.2.214，而实际已在 192.168.1.x）；
#   「取消保存重新连接」也不生效。
#
#   根因链（离线反汇编 artifacts/probes/libwifi.so 定案）：
#     1) Qtopia 的 `WifiAdapter::getIPAddress` 走 `ioctl(SIOCGIFADDR)` 问接口
#        （反汇编：movw r1,#0x8915 → ioctl），问的是它记住的接口名 ——
#        接口上还挂着旧地址，显示的就是旧地址；
#     2) 旧地址要靠**新的 DHCP 租约**才能被覆盖；
#     3) 而原厂换网流程（`disablewifi` → `ifconfig down` → `rm_wifi_mod` →
#        `cancel_wifi_connecting` → udhcpc 重来）**整个被我们的补丁拦住了**
#        （`/user/r7s_wifi_probe_orig/disablewifi` 里的 hold 检查 ⇒ exit 0）
#        ⇒ 旧 IP 一直留在接口上 ⇒ 换任何网都先显示旧网段。
#
#   修法：**网络身份（SSID@BSSID）变了 ⇒ 主动重跑一次 DHCP**，把租约换成新网的。
#   - 为什么不拆网卡重建：`ifconfig down` + `rmmod bcmdhd` 会切掉唯一生命通道
#     （AGENTS.md §0.1）。`udhcpc` 只重发 DHCP 握手，`dhcpc.rc` 的 bound 分支
#     会 `ifconfig $interface $ip ...` ⇒ **旧 IP 就被冲掉了**，全程不碰网卡存在性。
#   - 为什么用 SSID@BSSID 而不是「IP 与网关不同段」：DHCP 给的地址可以合法地
#     与网关不同段；两张网前三段相同时也区分不出来。网络身份是**确定变了**的信号。
#     BSSID 是必需的：同一个 SSID 常有多个 AP（2.4G/5G/各楼层），网段不同。
#   - 代价：`dhcpc.rc` 会先 `deleting routers` 再装回 ⇒ 路由抖一下（毫秒级），
#     而 Qtopia 的 `WifiDog::checkApAvailable()` 判据恰好是「默认路由在不在」
#     ⇒ 这是 v6.2 拼命避免的触发源。**所以只在网络身份变了的那一轮跑一次**，
#     跑完立刻重判 L1：拿不到新租约就保留旧的，不反复重试。
#
# v6.3（2026-10-21 00:3x）—— **补上 v6.2 的第一个硬反例：关联过期（stale association）**。
#
#   反例（2026-10-20 22:35–00:04，85 分钟失联）：
#     carrier=1、IPv4、默认路由**全程都在**（L1 一路绿灯），
#     但 supplicant 在 22:20 死亡后没有谁续密钥 ⇒ 802.11 关联慢慢过期
#     ⇒ ping 不通、外部完全摸不到，而 v6.2 的 healthy() 只看 L1 ⇒ 判"健康" ⇒ 什么都不做。
#     ⇒ **L1 是必要不充分条件**：能看见"关联过期"的只有 ping，而 v6.2 刚把 ping 降级成诊断。
#     （那次恢复是用户 00:03:58 手动开关 WiFi：Qtopia 只重起了 supplicant，
#       dhcp 都没跑 ⇒ 证明"缺的只是重新关联"，IP/租约/路由本来就还有效。）
#
#   v6.3 的窄规则（**两个条件必须同时成立**）：
#     supplicant 已死 **且** ping 连续失败超过 PFAIL_HEAL_S（600s）
#       ⇒ 只 start_vendor 重新关联。**不跑 dhcp、不动 ifconfig、不 kill_supp。**
#   为什么必须是两个条件：
#     - 只有 supp 死：无害 —— v6.2 实测链路还活了十几分钟；
#     - 只有 ping 失败：噪声 —— 实测最长连续 60 秒（同期 telnet 是通的）；
#     - 两个同时持续 10 分钟：只能是关联过期。设备上没有任何东西会自愈它
#       （空闲 Qtopia 近 4 小时零动作；唯一 7×24 在跑的只有 guard）。
#   600s 的取值：观测噪声上限（60s）的 10 倍；误动作代价也极小
#     （只重启 supplicant，不碰路由），且天然限频（每 600s 最多一次）。
#
# v6.15（2026-10-26 01:1x）—— **把 PFAIL_HEAL_S 从 600s 降到 120s**。
#
#   触发这次改动的实测（2026-10-26 00:15–00:42 真机掉线，27 分钟）：
#     up=25880  Qtopia 杀了我们的 supplicant（KOReader 被 kill、原厂界面短暂接管期间）
#     ⇒ 链路实际已死，但 **carrier=1、IPv4、默认路由全是陈旧值** ⇒ L1 一路绿灯
#     ⇒ v6.2 的 healthy() 判"健康" ⇒ 什么都不做。
#     up=25880→26480  ping 网关连续失败 **603 秒**（= PFAIL_HEAL_S），
#               v6.3 的窄规则才终于触发 → 重起 supplicant → 链路自愈。
#     ⇒ 从「Qtopia 抢链路」到「设备能被人从 LAN 上摸到」，中间空了 10 分钟；
#       而这次掉线的**真实代价是 27 分钟失联**（Mac 侧 ARP 一直 incomplete）。
#
#   为什么 120s 是安全的（代价不对称）：
#     - 误判的代价：supplicant 本来就死了，重起它只多花几秒重新关联；
#       **不碰路由、不碰网卡存在性** ⇒ 生命通道不受影响。
#     - 漏判的代价：**唯一生命通道断 27 分钟**（已实测一次）。
#     ⇒ 两者差三个数量级 ⇒ 阈值该往「宁可误动作」那边挪。
#   120s = 观测噪声上限（60s）的 **2 倍**（原来是 10 倍）。
#   仍然保留 v6.3 的两个必要条件（supplicant 已死 **且** ping 连续失败）
#   ⇒ 「只是 ping 噪声」这条不会误触发。
#
# v6.2（2026-10-20 22:0x）—— **健康判据重构：supplicant 从"判据"降级为"修复手段"**。
#
#   起因（设备端 1 Hz 实测，2026-10-20 22:0x）：
#     `libwifi.so` 的 `WifiAdapter::disable()` 用 `fork`+`execvp` 逐条**直执行**
#     六条命令，其中 `killall -9 wpa_supplicant` 是**裸命令** ——
#     我们的 shell 补丁（`/opt/script/disablewifi`）只覆盖其中一条脚本，
#     **原理上拦不到**。⇒ Qtopia 每隔几十秒就杀一次 supplicant。
#     详见 `docs/07-hardware/2026-10-20-teardown-rootcause-libwifi-bypasses-patch.md`。
#
#   而实测证明：**supplicant 死了，链路照样是好的**：
#       0 t=16688.00 ip=192.168.1.8 flags=0x1003 carrier=1 supp=1 ug=1
#     → kill -9 supplicant →
#       5 t=16696.26 ip=192.168.1.8 flags=0x1003 carrier=1 supp=0 ug=1
#       …（此后 14 秒 ip / flags / carrier / 默认路由 全程不变）
#     ⇒ `kill -9` 不发 deauth，**802.11 关联还活着**，IP 与默认路由也还在。
#     ⇒ v6.1 的 `healthy()`（含 `suppn > 0`）**把一条完全可用的链路判成不健康**。
#
#   代价还不止"多跑一轮"：
#     每次误判 unhealthy ⇒ `start_vendor` + `run_dhcp` ⇒ udhcpc 重新握手
#     （`dhcpc.rc` 会先 `deleting routers` 再装回）⇒ 路由抖一下
#     ⇒ 而 Qtopia 的 `WifiDog::checkApAvailable()` 判据恰好就是
#     「默认路由在不在」（`route -n | grep UG`）
#     ⇒ **我们的重建动作本身可能正是下一次拆链的触发源**（自激循环）。
#     实测代价：`net.log` 里 `start supplicant` 累计 **73 次**，每轮约 13 秒。
#
#   v6.2 的判据分三层：
#     L1 结构层（客观，不骗人）：carrier=1 **且** 有 IPv4 **且** 有默认路由
#     L2 可达层（会骗人）：ping 网关 —— **不参与判据**，只记进 snapshot 做诊断
#         （依据：AGENTS.md §0.2 第 6 条，ping 373 秒里 42 次不可达、最长连续 60 秒，
#           同期 telnet 是通的 ⇒ 那是 ICMP 层丢包，不是设备失联）
#     L3 修复层：supplicant 进程 —— **不是健康指标**，只是修链的手段
#
#   行为变化只有一条：**L1 齐备时，即使 supplicant 没了也什么都不做**。
#   L1 不齐（carrier 掉 / IP 没 / 路由没）才走原来的重建流程。
#   ⇒ 断链仍然会被发现并修好；但 Qtopia 杀 supplicant **不再触发任何重建**
#   ⇒ 没有 udhcpc ⇒ 路由不抖 ⇒ 自激循环被切断。
#
# v6.1（2026-10-19 10:36）—— **修正"外接供电"判据：ac 节点不是唯一真值**。
#   10:33 实测（用户插上 USB-C 充电线，只变了这一个变量）：
#       ac:   online=0 present=0 volt=0     <- v6.0 只看这个 ⇒ 判成离电
#       usb:  online=1 present=1            <- 充电器从这条上报
#       batt: status=Charging               <- 充电 IC 的最终结论
#   ⇒ 只要 flag 是 `ac`，v6.0 会在 20s 去抖后撤闸门，把插着线的设备送去挂起。
#   这就是 07:29–07:34 那轮"插上了≠供上电"塌成死结的原因：**不是硬件问题，是判据**。
#   v6.1 改成 ext_power()：ac/online、usb/online、battery/status 任一命中即算在线。
#   待验：拔线后三者是否都回落（需要人在设备边配合一次拔插）。
#
# v6.0（2026-10-19 07:35）—— **ac 模式加去抖，并在电源回插时立刻验链**。
#   实测（07:25 那次拔插）：`ac/online` 在 33 秒内 1→0→1→0 抖了三次（接头没插实）。
#   旧逻辑每抖一次就同步删/建闸门：
#       [07:25:20] keepawake OFF (ac offline) ...
#       [07:25:43] keepawake ON  (ac online)  ...
#       [07:25:53] keepawake OFF (ac offline) ...
#   每次 OFF 都是把设备交给厂商挂起链 —— 而厂商链在真正睡下去之前**先把 WiFi 拆掉**
#   （`disconnect_wifi` → wifidevicecontroller）。于是出现了一个很坏的中间态：
#   **WiFi 已被拆、设备却没睡**（dmesg 里没有 `enter standby`，`/proc/uptime` 也没跳变），
#   用户看到的就是"网掉线了，得手动连一下"。
#   ⇒ 两处改动：
#     1) **AC 去抖** `AC_OFF_HOLD=20s`：`ac=0` 必须连续 20s 才撤闸门；中途回 1 立刻取消计时。
#        接头抖动 / 短暂拔插不再触发拆链。持续拔电（真的要带走）仍正常放行睡眠。
#     2) **电源沿唤醒一次完整检查**：闸门状态一变（on/off 都算）就把下一轮强制升级成
#        完整检查（`healthy()`），而不是最多再等 20s。电源回插正是链路最可能已断的时刻。
#   另修一处 supervision bug：TERM 原来 `exit 0`，而 wrapper 的监督循环把 rc=0 当
#   "守护正常结束"并 `break` ⇒ kill 之后**再也没有守护**（07:07 那次就是这样丢的）。
#   现在 TERM 以 143 退出，循环会按退避重启一份。
#
# v5.9（2026-10-19 01:00）—— **保通路开关支持"插电才保活"**。
#   实测（00:41 冷启动）：v5.8 已经能在 up=35s 建好链，但设备在 up=36s 自己挂起
#   （`enter standby, wakesrc:0x99f000, timeout: 0` + `Suspended for 312s`），而且当时
#   **外接电源已在线**（`/sys/class/power_supply/ac/online=1`、battery=Charging）
#   ⇒ 厂商的挂起**不看是否充电**，所以"插着线就不会睡"必须由我们自己实现。
#   `/user/r7s_keepawake` 的内容变成模式选择：空=一直不睡（调试），`ac`=仅插电时不睡。
#   判据只用 `ac/online`；`usb/online` 是 OTG 设备口、本机恒 0，不能当"插线"信号。
#
# v5.8（2026-10-19 凌晨）—— **"开机没网"的最终真凶：缺 LD_LIBRARY_PATH**。
#   2026-10-19 00:12 那次开机，禁睡闸门生效（设备一次没睡），但 20 分钟没有网络，
#   人工在 Qtopia 里点一次就连上了。取证结论：guard 调的 `run_wpa_supplicant` 里
#   `wpa_supplicant` **加载失败**（`libnl-3.so.200: cannot open shared object file`），
#   进程根本没起来；而脚本 `-B` 后台化 + 退出码恒 0，日志里完全看不出来。
#   补上 run_env 里的库路径后 `wpa_supplicant -v` 正常（v2.5）。
#   ⇒ 这也推翻了此前"guard 能自愈建链"的理解：历史那些 `recovered` 是 Qtopia 在
#   **挂起恢复**时自己连的（所以只有发生过挂起的开机才会恢复）。禁睡把 resume 这条
#   路掐掉后，"guard 自己起不来 supplicant"就暴露成了 20 分钟无网络。
#
# v5.7（2026-10-18 深夜）—— **保通路改用厂商自己的闸门，wakelock 证伪**。
#   v5.6 试过 `/sys/power/wake_lock`，实测**无效**：那次开机 up=6s 就举锁，probe 仍记到
#   `SUSPECT suspend #1: uptime jumped 17s`，dmesg 是 `Suspended for 11.8s` + `1.4s`。
#   原因：`/sys/power/autosleep` 是 **off**，厂商直接用 `echo mem > /sys/power/state`
#   （落笔的是编译好的 `/opt/script/alarm_suspend`），这条路不查 wakelock —— 锁只在
#   autosleep 模式下参与判定。所以它在这台机器上是**结构性无效**，不是调参问题。
#   厂商另一条路 `suspend_disable`（`misc_ctl 112`）在本机**是坏的**：
#   `misc_ctl: line 1: syntax error: unexpected "("`，rc=2，等于没有。
#
#   最终落点：`/opt/script/gotosleep_suspend` 第 3 行自带一个判据 ——
#   `[ -f /tmp/ignorepowerbutton ] && exit 0`，位于**一切动作之前**（不会 disconnect_wifi、
#   不会调 alarm_suspend）。实测打印 `Do nothing...` 并 rc=0，`grep -rn` 确认全 /opt/script
#   只有这一处引用它。⇒ keepawake 就是「创建/删除这个文件」，不碰任何厂商脚本。
#   ⚠️ /tmp 是 tmpfs，重启就没了 ⇒ guard 必须在开机早期重建（它在 up≈6s 就起来，早于
#   实测的 36s 挂起）。这也是为什么不能只手工 touch 一次。
#

# v5.5（2026-10-18 深夜，冷启动取证的直接结论）—— **计时器换成 uptime**：
#   让位期用 `date +%s` 计时是错的。本机开机早期墙钟会被改写：实测同一次开机、
#   相隔 4 秒的两条日志 `boot.log [Mon Oct 19 06:40:02]`（uptime 6.9s）与
#   `net.log [2026-10-18 22:40:06]`（guard 启动）差 8 小时 ⇒ 开机窗口内有
#   **-28800s 的跳变**（`startqpe_guowen_v6:init_time()` 的 `hwclock -s` 把 RTC 里
#   的本地时间当 UTC 读，之后被 Qtopia/NTP 校正回来）。
#   ⇒ `grace=$(( $(date +%s) - gstart ))` 在时钟被改写的那一轮会**一次性跨过上限**，
#   GRACE_CAP 形同虚设，超时时长随机（实测 827s / 483s 两次，超出量 647 / 453）。
#   v5.5 起所有计时一律用 /proc/uptime（不可被设置），并且每条日志带 `up=` 秒数，
#   使「开机后多久」这件事可跨日志对时。
#   GRACE_CAP 同时从 180→30→**5**：原厂开机本来就不联网（见下方 v5.3 注释与 §0.2），
#   等 Qtopia 建链等的是不会发生的事；5s 只用于捕捉"Qtopia 恰好在建链"的窗口。
#
# v5.3（2026-10-18）—— 让位策略按「无人值守」重写，见下方 GRACE_CAP 与让位段。
#
# v5.2（2026-10-18，冷启动实测后修）—— **一处致命修复**：
#   `ins_wifi_mod` 的 save_mac() 用 `$HOME/Settings/Network/mac.txt`，
#   而 $HOME 只在 /opt/image/run_env 里定义。guard 不 source 它 ⇒ $HOME 为空 ⇒ 路径变成
#   `//Settings/Network/mac.txt` ⇒ 写失败 ⇒ **ins_wifi_mod 非零退出**。
#   实测后果（2026-10-18 20:13 冷启动）：模块 insmod **成功**、ifconfig up **成功**，
#   但 supplicant 一直没起来 ⇒ 设备 **58 分钟无网络**（telnet 同断）⇒ 只能人工重连。
#   为什么没人发现：廉价轮只看「设备在不在」，而设备**确实在**、模块**确实加载了**，
#   唯一症状是 supplicant=0 —— 要等 20s 的完整轮才看见，而那时已经太晚。
#
# v5.1（2026-10-18，按独立评审修订）相对 v3/v4 动了四处：
#   1) **模式由 wrapper 显式给**（`--expect-qpe` / `--no-qpe`），不再靠"启动后 15s 内
#      探测 qpe"猜。评审 S1：qpe 只可能在 wrapper exec 原厂之后才出现，15s 是**未测量
#      的赌注**，判错的代价是「wlan0 掉 + telnet 断 + 只能重启设备」（handoff 记过 3 次）。
#      实测（2026-10-18 该次开机，HZ=100 实测）：qpe starttime=708 ticks ⇒ 开机后 7.1s，
#      而 wrapper 约在 6.1–6.9s 启动 ⇒ 窗口很窄。厂商路径因此沿用 v3 语义
#      （等 qpe ≤120s + 让位 ≤180s），只有 KOReader 路径（--no-qpe）才立即接管。
#   2) 主循环拆两档，廉价轮**看两件事**（都靠 shell 内建、0 fork）：
#         a) /sys/class/net/wlan0 还在不在；
#         b) /sys/class/net/wlan0/flags 的 IFF_UP 位（bit0）还是不是 1。
#      评审 S2：原厂 `disablewifi` 是**先 ifconfig down、后 rm_wifi_mod**，down 之后
#      设备节点仍在 ⇒ 只看 (a) 会漏掉这一段。实测 flags 现为 0x1003、设备 sh 支持
#      `[ $((f & 1)) -eq 0 ]` —— 都验过。完整健康检查仍每 20s 一次。
#   3) status 刷新覆盖**全部**等待阶段（评审 S3）：让位期每轮 `snapshot yield`；
#      **等 qpe 的那段也刷**（v5.1 初稿漏了，最长 120s 不写）。否则装机时的回滚看门狗
#      会把"qpe 迟迟不来"这种完全正常的开机误判成「守护已死」并回滚好 guard。
#   4) 锁文件里的 pid 必须先确认**确实是本守护**才退出（pid 会被系统回收给别人，
#      那时 `kill -0` 成功会让本进程 exit 0，而 wrapper 把 rc=0 当"正常结束"）。
#   保留不动：让位（qpe 在时就只观察、不抢）= 2026-10-17 的实测教训 ——
#   Qtopia 的 WiFi 服务会把抢先 insmod 出来的 wlan0 再撤掉。
#
# 背景（2026-10-17 实测）：
#   厂商 /opt/script/stop_wpa_supplicant 用 `ps | grep "wpa_supplicant -D"` 找进程，
#   而实际 cmdline 是 `wpa_supplicant -i wlan0 -D nl80211 -c ...`，`-i wlan0` 夹在中间，
#   这个 grep **永远匹配不上**（连厂商自己启的实例也匹配不上）。于是它跳过
#   `wpa_cli terminate`，直接 `rm -rf /var/run/wpa_supplicant`，留下
#   「进程还活着、控制 socket 已被删」的僵尸态；紧接着 run_wpa_supplicant 再起
#   第二个实例抢同一个 wlan0，DHCP 租约随之丢失，表现就是"开机连上了，过会儿自己断"。
#
# 本守护的原则（与厂商协作，不对抗）：
#   1) 不自己发明 supplicant 参数：一律走厂商的 /opt/script/run_wpa_supplicant；
#   2) 调它之前先自己把旧实例清干净（厂商那个 stop 匹配不上，不能指望）；
#   3) 健康判据四层：carrier + IPv4 + supplicant 进程 + **能 ping 通网关**。
#      前三层全绿而链路已死，是本机最常见的故障态——2026-10-17 实测：
#      supplicant 被杀后 IP 仍在、carrier 仍为 1，但完全不通。只看前三层会把
#      断网误判成健康，守护就形同虚设。
#   4) 每轮把四层状态覆盖写入 /user/r7s_net.status。日志只在状态变化和动作时写，
#      但 status 每轮刷新——它的时间戳能证明守护本身还在跑（v2 就是靠这个才发现
#      曾有一段 9 分钟的判断黑箱）。
#
# 安装：/user/r7s_net_guard.sh，由 /opt/script/startqpe wrapper 开机拉起
# 日志：/user/r7s_net.log      状态：/user/r7s_net.status     wpa 输出：/user/r7s_wpa.log

LOG=/user/r7s_net.log
STATUS=/user/r7s_net.status
WPA_LOG=/user/r7s_wpa.log
LOCK=/var/run/r7s_net_guard.pid
CONF=/home/wpa_supplicant.conf
IFACE=wlan0
# v5.7 保通路开关：**独立于** hold。存在 ⇒ 建 /tmp/ignorepowerbutton，设备不挂起、链路不断。
#   为什么不用 hold 兼任：hold 是常开的防抢保护，keepawake 是"用功耗换确定性"，
#   绑在一起会让「忘了关 keepawake」变成常态（电池放干 = 设备变砖的路径之一）。
# v5.9：开关的**文件内容**决定语义（`/user/r7s_keepawake`）：
#   空 / 其它   → 一直不睡（调试用，6h 自毁兜底，AW_MAX=21600）
#   ac          → **只在插着外接电源时不睡**；拔掉电源立刻恢复原厂睡眠
#   debug       → 一直不睡且**不自毁**（v6.14；KOReader 的「R7s 调试」开关用）
#   判据见下方 ext_power()。
#   ⚠️ 2026-10-19 10:33 实测**推翻**了原先那句"usb/online 是 OTG 口、本机恒为 0"：
#      插上 USB-C 充电器后 `ac` 节点仍是 online=0 present=0 volt=0，而
#      `usb` 变成 online=1 present=1、`battery/status` 由 Discharging 变 Charging。
#      只读 `ac/online` ⇒ **插着线也被判成离电** ⇒ 20s 去抖后撤闸门睡死。
#      这正是 07:29–07:34 那轮"插上≠供上电"的真因：不是硬件没供上，是判据读了不报的节点。
#   为什么要有 ac 模式：调试时插着线就该一直可达，拔线后又不能忘了关而放干电池。
AW=/user/r7s_keepawake
# 厂商挂起入口自带的闸门（见头部 v5.7）。存在即让 gotosleep_suspend 直接 exit 0。
AW_GATE=/tmp/ignorepowerbutton
# 自毁上限：**只对"一直不睡"模式生效**（ac 模式拔电即失效，不需要计时）。
#   原为 4h（14400）。2026-10-19 10:27 远程调试期间延到 6h：当时设备在电池上
#   （86%、放电 -188mA ≈ 7.7%/h ⇒ 6h 后约 38%）。到期动作是
#   `rm -f "$AW" "$AW_GATE"`（**连开关一起删**），
#   所以到点后模式回落 ac、AC 不在线 ⇒ 闸门永久消失 ⇒ 设备睡死、链路丢失。
AW_MAX=21600
WATCH_SH=/user/r7s_idle_watch.sh
# v6.0：ac=0 去抖窗口。必须在**连续**离线这么久之后才撤闸门，理由见头部 v6.0。
#   取值依据：07:25 实测抖动周期 ~10-23s；真实的"拔线带走"远长于此。
AC_OFF_HOLD=20
export WIFIPATH=/opt/image/opt/Qtopia/share/wifi

# v5.2 关键修复：`ins_wifi_mod` 依赖 ${HOME}，但它只在 /opt/image/run_env 里被定义
#   （`export HOME=/home`，第 82 行）。guard 自己不 source run_env ⇒ $HOME 为空 ⇒
#   save_mac() 拼出 `//Settings/Network/mac.txt` ⇒ 写失败 ⇒ **脚本非零退出**。
#   2026-10-18 冷启动实测后果：模块 insmod 成功，但 supplicant 一直没起来，
#   设备 58 分钟没有网络（telnet 同断），直到人工在 Qtopia 里连上 WiFi。
#   代价 = 失联（§0.1 生命通道）。这里显式给出，不 source 整个 run_env（避免副作用）。
export HOME=/home

# v5.8（2026-10-19）—— **第二处同类环境缺失，也是"开机没网"的最终真凶**：
#   `wpa_supplicant` 由 /opt/script/run_wpa_supplicant 启动，它需要 `libnl-3.so.200`，
#   而该库只在 `/opt/image/opt/Qtopia/lib`；路径由 run_env 第 69 行的 LD_LIBRARY_PATH 提供。
#   guard 不 source run_env ⇒ 动态链接器找不到库 ⇒ `wpa_supplicant` **进程压根没起来**：
#       wpa_supplicant: error while loading shared libraries: libnl-3.so.200: ...
#   实测（2026-10-19 00:12 开机）：guard 三次"start supplicant"，探针全程 `sp=0`、
#   DHCP `No lease, failing`，设备在线 20 分钟却没有网络，直到人工在 Qtopia 里连上。
#   为什么一直没发现：`start_vendor()` 不检查结果，日志只留一行"start supplicant"，
#   看起来像启动了；而以前每次"自愈"其实是 Qtopia 在**挂起恢复**时自己连的
#   （所以只有发生过挂起的开机才会恢复，这一条解释了全部历史现象）。
#   不 source 整个 run_env（有副作用），只补这一个变量，并按 run_env 的顺序拼。
QTOPIA_LIB=/opt/image/opt/Qtopia/lib
export LD_LIBRARY_PATH="/opt/image/opt/Qtopia/share/kmod/lib:$WIFIPATH:$QTOPIA_LIB:${LD_LIBRARY_PATH}"

# v5.3：开机让位上限（秒）。**只在这一处调整**。
#   旧值 180 在冷启动实测跑到 827s，而原厂开机本来就不联网 ⇒ 纯白等，
#   这段空窗对「无人值守」就是故障本身。30s 足够 Qtopia 的 wifi 服务起进程。
# v5.5：30 → 5，因为计时改成 uptime（见头部）；且原厂开机**确实不联网**
#   （用户多次重启实测 + §0.2 脚本全文），让位的唯一意义是"别在 Qtopia 正在建链时插手"。
GRACE_CAP=5

# v6.3：ping 连续失败多久 **且** supplicant 已死，才允许"只重启 supplicant"自愈。
#   取值依据见头部 v6.3 / v6.15：观测噪声上限 60s 的 2 倍（2026-10-26 由 600 降到 120
#   —— 实测那次漏判的代价是 27 分钟失联，而误判的代价只有几秒重新关联）。
PFAIL_HEAL_S=120

# v6.16：接口收发计数判据（counter liveness）—— 详见头部 v6.16。
#
#   CNT_IDLE_S：tx_bytes 连续多少秒不增长就算「冻结」。
#     为什么这个阈值要**大于**完整检查轮的间隔（20s）：
#     guard 每 20 秒必发一次 ping ⇒ 正常网络里 tx 每轮都在长；
#     但**空闲网络**上 tx 也可能十几秒不动（没有别的流量、ping 恰好没发）。
#     ⇒ 取 120s = 6 轮 ⇒ 足够长，正常网络绝不会误判为冻结。
#   ⛔ 这个值**只用于诊断与日志**，v6.16 不用它触发任何动作
#     （理由见头部 v6.16 末段：那个动作没有真机证据，代价是动网卡）。
CNT_IDLE_S=120

# ---------------------------------------------------------------------------
# v6.8（P1）：协作模式的常量与状态
# ---------------------------------------------------------------------------
# 进程树根 / sysfs 根做成变量，是为了**离线自检能用假树跑真函数**
#   （spec §6.1：「coexist 下不重建」不能真机验 —— 要触发它得删掉 wlan0，
#    那是切断唯一生命通道的动作 ⇒ 只能用假树跑判定逻辑）。
#   设备上就是默认值，行为不变。
PROC_ROOT=/proc
SYS_NET=/sys/class/net

# 迟滞（spec §3.4）。**方向不能写反**：
#   进入 coexist = 少做事 ⇒ 误判代价是「暂时不抢」⇒ 可以慢 ⇒ 30 轮 × 5s = 150s
#   退出 coexist = 恢复自愈 ⇒ 误判代价是「Qtopia 已死却还在等」
#     ⇒ 直接威胁生命通道 ⇒ 必须快 ⇒ 3 轮 × 5s = 15s
COEXIST_ENTER_ROUNDS=30
COEXIST_EXIT_ROUNDS=3

# 「近期网络活动证据」窗口 N（spec §3.2.2）：Qtopia 近 N 秒动过网络
COEXIST_ACT_WINDOW=30

# 让位窗口（spec §3.2.2.1 + §3.3）
#   第一段：无条件短等 YIELD_SHORT_S —— 理由不是「Qtopia 在不在管网络」，
#     而是「**guard 自己从不拆 wlan0**」⇒ 它消失必然是外部动的 ⇒ 避让很便宜。
#   第二段：只有**看到 Qtopia 的建链进展**才延长到 YIELD_LONG_S。
YIELD_SHORT_S=10
YIELD_LONG_S=60
# 分片长度：每片结束刷新一次 status。⚠️ 必须 ≤ 回滚看门狗的 FRESH_SECS/4（=22s）：
#   看门狗靠 status 的**新鲜度**判守护存活，整段 sleep 会让它误判「守护已死」
#   ⇒ 把刚装上的 guard 回滚掉（spec §3.5.1，装机当天就会咬人的坑）。
YIELD_SLICE_S=10

# 协作模式的运行时开关：存在 ⇒ 强制 solo（人在设备旁一行命令就能解除）。
#   ⚠️ 它在 /user（flash）上 ⇒ 人工置位后**永久生效**，直到手动 rm
#   ⇒ 「关了之后忘了删」是真实的运维坑 ⇒ 状态里必须能看出它被关着。
COEXIST_OFF=/user/r7s_net_coexist_off

# --- 运行期状态（开机即初值；离线自检 source 本文件后拿到的是同一组初值）---
boot_link_built=0      # 本次开机是否已经 healthy 过（=「建过链」）
coop_mode=solo         # solo | coexist | coexist(disabled)
coop_enter=0           # 连续判定「Qtopia 在管」的轮数
# ⚠️ 初值必须是「已经在 coexist 之外」，不能是 0：退出迟滞分支在 coop_exit < 3
#   时会判 coexist ⇒ 初值 0 等于让每次开机**凭空进 coexist 15s**（Qtopia 根本不在）。
#   真机证据 2026-10-23 07:20 冷启动：up=6s `mode: solo -> coexist (qtopia_run=0 ...)`
#   ⇒ 那 15s 里若链路坏，coexist_grace() 会白等 10s 生命通道空窗。
coop_exit=$COEXIST_EXIT_ROUNDS
last_supp_event_at=0   # supplicant 从有到无的时间
last_lease_event_at=0  # 接口 IP 变了的时间
last_qtopia_scan_at=0  # wifidevicecontr 出现的时间
# 下面两个是**边沿检测的上一状态**。
# ⚠️ 与 v6.2 的 had_supp 分开是故意的：v6.2 那个服务于诊断计数 supp_kills，
#   只在 healthy 分支里更新；这里要的是**时间戳**，而且必须在链路坏的时候
#   也能采到 —— 链路一坏恰恰是最该判断「Qtopia 是不是在拆链」的时候。
p1_had_supp=0
p1_had_wifi=0
p1_last_ip=""
# v6.8：两个「有名有姓的结论」——**不要用返回值表达要不要动手**
#   （2026-10-22 真机踩过：返回值语义写反 ⇒ 冷启动时 guard 永远不重建 ⇒ 设备没网）
YIELD_VERDICT=takeover    # yield_window 的结论：takeover | recovered
GRACE_VERDICT=intervene   # coexist_grace 的结论：intervene | recovered
# proc_scan 的产物
PS_QPE=0; PS_WIFI=0; PS_SUPP=0; PS_QRUN=0; PS_QFROZEN=0

# v5.5：以 /proc/uptime 为准的秒数。**不要用 date**（开机早期墙钟会被改写）。
up() { read u rest </proc/uptime 2>/dev/null; echo "${u%.*}"; }

log() { echo "[$(date '+%F %T')] up=$(up)s $*" >>"$LOG"; }

# ---------------------------------------------------------------------------
# v6.20：深睡保持闸门（deep-sleep hold）
#
# 契约（两端）：
#   · 写端 = KOReader 端口 `device-r7s.lua`：
#       - 「准备深睡」时写（有效期 20 分钟）
#       - 「从挂起恢复」时续写（有效期 15 分钟）
#       - 「用户真的回来（解锁）」时删
#   · 读端 = 本函数（guard 主循环每 5 s 问一次）。
#
# 内容 = 「保持到哪个 uptime 整秒」（BOOTTIME，含挂起）。
# ⚠ 为什么必须带有效期：端口崩了 ⇒ 没人来删 ⇒ 到期后 guard 自动恢复自愈
#   ⇒ 最坏是「网络晚 ≤20 分钟才回来」，而不是永久失联（AGENTS §0.1 铁律）。
# ⚠ 为什么用 uptime 而不是墙钟：墙钟被拨过（SPEC §10）；uptime 不会，
#   而且它是 BOOTTIME ⇒ 挂起期间照样推进。
DEEPSLEEP_HOLD=/tmp/r7s_deepsleep_hold
# 「睡过没有」的阈值（uptime 跳变超过这么多秒 = 设备睡过）。
SUSPEND_GAP=${R7S_GUARD_SUSPEND_GAP:-300}
# 「刚睡醒」的宽限窗口（秒）：检测到 uptime 跳变后的这段时间内，
#   **睡之前写的那个闸门（早就过期了）仍然算数**。见下面 `deepsleep_hold_active`。
WAKE_GRACE_SEC=${R7S_GUARD_WAKE_GRACE_SEC:-180}

# 判「设备是不是睡过」：uptime 跳变 > SUSPEND_GAP。
# ⚠ 为什么用 uptime 而不是墙钟：墙钟被拨过（SPEC §10）；/proc/uptime 是 BOOTTIME
#   （**含挂起**）⇒ 睡 7 h 就跳 7 h ⇒ 判据成立。
# ⚠ 为什么抽成函数：离线回归要**跑真函数**（spec §6.1：不另写一份模型）。
# @param $1 当前 uptime（整秒）
# @param $2 上一次 uptime（整秒；0 或空 = 刚开机）
suspend_gap_detected() {
    [ -n "$1" ] && [ -n "$2" ] || return 1
    [ "$2" -gt 0 ] 2>/dev/null || return 1
    [ $(($1 - $2)) -gt "$SUSPEND_GAP" ]
}

# 深睡保持闸门是否仍然算数。
# ⚠⚠ **read 的返回值不能用来判「读失败」**（2026-11-19 真机实证）：
#   端口写的是「到期时刻」**不带换行** ⇒ busybox `read` 读到 EOF ⇒ **返回 1**
#   （内容其实已经读到了）⇒ 旧写法 `read ... || return 1` ⇒ **闸门永远判成「无效」**
#   ⇒ 真机实测：`printf '12345' > f; read -r B < f` ⇒ **rc=1 但 B=12345**
#     ⇒ 真机上的闸门文件（端口写的就是无换行）永远被判成无效
#     ⇒ 「网络全程断着」失效（每次醒来网络都回来 ~1 分钟）。
#   ⇒ 现在：**忽略 read 的返回值**，只校验内容是不是纯十进制整数。
#
# ⚠ 判据 = 「文件在」且（**未过期** 或 **在刚睡醒宽限窗口内**）：
#   · 「文件在」是**硬门槛** ⇒ 用户解锁 ⇒ 端口删文件 ⇒ 闸门立即失效
#     ⇒ 网络 20 s 内回来（契约③「解锁 = 用户回来 ⇒ 网络回来」不受窗口影响）。
#   · 「未过期」：正常路径（端口写的到期时刻还没到）。
#   · 「刚睡醒宽限窗口」：睡了几小时 ⇒ 睡前的闸门早就过期了，
#     而端口要等 gotosleep 返回才重写（15 分钟宽限）⇒ 这几秒~几十秒里
#     若判成「过期」⇒ guard 立刻把链路装回来 ⇒ **每次醒来网络都回来** ⇒ 契约②失效。
#     ⇒ 用**时间窗口**而不是「一次性标志」：一次性标志只覆盖 guard 的**第一轮**
#       （下一轮 5 s 后就失效），窗口能覆盖「端口还没来得及重写」的全部竞态。
#     ⇒ 窗口一过 ⇒ 端口若崩了没人重写 ⇒ 恢复自愈（**不会把设备变成砖**）。
deepsleep_hold_active() {
    [ -f "$DEEPSLEEP_HOLD" ] || return 1
    read -r _dh <"$DEEPSLEEP_HOLD" 2>/dev/null
    # 只认「纯十进制整数」：内容坏了 ⇒ 当没有闸门（宁可恢复自愈，不要卡死）
    case "$_dh" in ''|*[!0-9]*) return 1 ;; esac
    _now=$(up)
    [ "$_dh" -gt "$_now" ] && return 0
    if [ -n "${_wake_grace_until:-}" ]; then
        [ "$_now" -lt "$_wake_grace_until" ] && return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# v6.18：日志轮转
# ---------------------------------------------------------------------------
# 为什么要做：`/user` 是**正在变坏的 SD 卡**，而本日志是 append-only、**无上限**的
#   （实测 2026-11-15：5.85 MB / 133k 行、约 285 KB/天，写在坏卡的 FAT 上）。
#   空间账其实是宽裕的（/user 25.9 G，剩 20.3 G，按这个速率够用很多年），
#   真正的痛点不是「装不下」，而是：
#     ① 日志越大 ⇒ 出事后 `tail`/`grep` 越慢、越吃紧一颗正在报 I/O 错误的卡；
#     ② 旧行（几天前的稳态 ping ok）没有任何取证价值，却把「最近一次故障的
#        完整上下文」挤到文件深处 —— 而故障现场恰恰只看尾部。
#   ⇒ 钉一个上限：超过 1 MB 就把当前文件挪成 `.1`，重新开一个空的。
#   保留 `.1` 是为了「刚出事时看 .1、平时看当前」两段都在，不丢证据。
# 为什么阈值 1 MB：一轮完整检查（ping + 电源遥测）约 300 字节，1 MB ≈ 数天稳态，
#   而任何一次真实故障（stale association / network changed / keepawake 翻转）
#   都在几分钟内集中产生 ⇒ 1 MB 足够覆盖「一次故障的前因后果」。
#
# ⛔ 本改动**只管理日志文件的大小，不碰任何网络逻辑**（不新增 insmod / down /
#   rmmod / dhcp 调用，也不改 healthy 判定）。guard 是生命通道脚本：
#   与建链相关的任何改动都要单独评审；这里只做文件大小管理。
# ⛔ 失败必须**什么都不做**：轮转失败（卡坏了、mv 失败）就保留原文件继续写，
#   宁可日志长，也不能因为轮转出错而让 guard 本体出错。
LOG_MAX_BYTES=1048576
LOG_ROTATE_EVERY_TICKS=12       # 主循环 5 s 一轮 ⇒ ≈60 s 检查一次（够密，也不至于每秒 stat 坏卡）
rotate_log() {
    [ -f "$LOG" ] || return 0
    _lsz=$(wc -c 2>/dev/null <"$LOG" | tr -d ' ')   # ⚠️ 2>/dev/null 必须在输入重定向**之前**：ash 按序处理重定向，`<` 失败时的报错会绕过放在后面的 2>/dev/null（guard 自己 proc_scan 那段踩过同一条）
    case "$_lsz" in ''|*[!0-9]*) return 0 ;; esac   # 读不出大小就放弃，不猜、不动文件
    [ "$_lsz" -le "$LOG_MAX_BYTES" ] && return 0
    mv -f "$LOG" "$LOG.1" 2>/dev/null || return 0    # 挪不动就放弃（保持原样）
    : >"$LOG" 2>/dev/null || true
    return 0
}

gw() { route -n 2>/dev/null | awk '$4=="UG"{print $2; exit}'; }
have_carrier() { [ "$(cat "$SYS_NET/$IFACE/carrier" 2>/dev/null)" = "1" ]; }
have_ip() { ifconfig $IFACE 2>/dev/null | grep -q "inet addr:"; }
ipof() { ifconfig $IFACE 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | head -1; }

# ---------------------------------------------------------------------------
# v6.16：接口收发计数（counter liveness）—— 详见头部 v6.16。
# ---------------------------------------------------------------------------
# 为什么要它（SPEC §13.E 末尾）：
#   guard 只有两层判据 —— L1 结构层（carrier + IPv4 + 默认路由）和 L2 可达层
#   （ping 网关）。两次失联把两层的盲区都暴露了：
#     · L1 全是**陈旧值** ⇒ 链路真死也判「健康」（00:15 那次）；
#     · ping 只测 ICMP 层、有 60 秒噪声，且**被过滤/限速时会说谎**。
#   ⇒ 第三层：**网卡自己有没有在收发帧**。这条证据独立于 ICMP、独立于 carrier。
#
# 读的是什么：/sys/class/net/wlan0/statistics/{rx_bytes,tx_bytes}（内核累计字节数）。
#   真机已确认可读（2026-10-26 07:26 实测 rx=3459932 / tx=1880257，
#   且健康态下每 5 秒 rx +52 / tx +98 字节 ⇒ 稳定在长）。
#
# ⚠️ 为什么用 `read` 而不是 `cat`：
#   `read x < file` 是 shell 内建（**零 fork**）；`cat` 是外部命令（每次一次 fork）。
#   计数采样在完整检查轮（20 秒一次）里做，代价很小，但 guard 一直守着
#   「廉价轮必须 0 fork」这条纪律 ⇒ 这里也用内建，别开先例。
#
# ⚠️ 计数器会**归零**（接口重建时）⇒ 差值可能为负 ⇒ 必须当成「重新开始」，
#   不能当成「流量倒退」或「没增长」。
#
# 三个量的语义：
#   ctr_rx_delta / ctr_tx_delta —— 距上次采样增长了多少字节
#   ctr_tx_idle                 —— tx 连续多少秒没增长（0 = 正在长）
#   ctr_rx_seen                 —— 本次开机以来 rx 是否**曾经**增长过
#                                  （用来区分「网卡从没动过」与「网卡动过但现在停了」）
ctr_rx_last=""
ctr_tx_last=""
ctr_rx_delta=0
ctr_tx_delta=0
ctr_tx_idle=0
ctr_rx_seen=0
ctr_last_at=0

ctr_read() {
    # 读一个计数文件，返回数值（读不到返回空）。用内建 read，零 fork。
    # ⚠️ 必须先判文件存在再 read：`read _cr < missing` 的**重定向失败**发生在
    #   命令执行之前 ⇒ shell 会直接把错误打到 stderr，`2>/dev/null` 拦不住
    #   （实测真机上会往 guard 的 stderr 刷 "No such file or directory"）。
    #   接口重建的窗口里这个文件本来就会短暂消失 ⇒ 那时必须安静。
    [ -r "$1" ] || { echo ""; return 1; }
    _cr=""
    read -r _cr <"$1" 2>/dev/null
    case "$_cr" in
        ''|*[!0-9]*) echo "" ;;
        *) echo "$_cr" ;;
    esac
}

# 采样一次收发计数，更新 delta / idle / seen。
#   必须在**完整检查轮**里调用（20 秒一次）—— 廉价轮不碰它。
ctr_sample() {
    _rx=$(ctr_read "$SYS_NET/$IFACE/statistics/rx_bytes")
    _tx=$(ctr_read "$SYS_NET/$IFACE/statistics/tx_bytes")
    _now=$(up)
    # 读不到（文件不存在 / 接口刚重建）⇒ 本轮不更新任何状态，
    #   保留上一次的基线 ⇒ 宁可少判，不能把「读不到」当成「没流量」。
    if [ -z "$_rx" ] || [ -z "$_tx" ]; then
        ctr_read_fail=$(( ${ctr_read_fail:-0} + 1 ))
        return 1
    fi
    ctr_read_fail=0
    # 第一次采样：只建基线，不算 delta（否则会把开机以来的总量当成「这一轮的增长」）。
    if [ -z "$ctr_rx_last" ]; then
        ctr_rx_last=$_rx
        ctr_tx_last=$_tx
        ctr_last_at=$_now
        return 0
    fi
    ctr_rx_delta=$(( _rx - ctr_rx_last ))
    ctr_tx_delta=$(( _tx - ctr_tx_last ))
    # 计数器归零（接口重建）⇒ 差值为负 ⇒ 当成重新开始，不能当「增长」。
    [ "$ctr_rx_delta" -lt 0 ] && ctr_rx_delta=0
    [ "$ctr_tx_delta" -lt 0 ] && ctr_tx_delta=0
    ctr_rx_last=$_rx
    ctr_tx_last=$_tx
    ctr_last_at=$_now
    [ "$ctr_rx_delta" -gt 0 ] && ctr_rx_seen=1
    # tx 冻结计时：这一轮长了就归零，没长就累加经过的秒数。
    if [ "$ctr_tx_delta" -gt 0 ]; then
        ctr_tx_idle=0
    else
        ctr_tx_idle=$(( ctr_tx_idle + 20 ))
    fi
    return 0
}

# 「射频通路是通的」吗？
#   判据 = **rx_bytes 还在增长**（收到了帧）。
#   为什么用 rx 而不是 tx：tx 只说明「本机把包交出去了」，
#   网卡在关联失效时仍可能把包丢进驱动（tx 照涨）；而 rx 增长
#   **必须**是网络上真的有东西到达了本机 ⇒ 那是射频/链路层的硬证据。
#   ⇒ 它能独立于 ICMP 地回答「链路通不通」—— ping 说不行、但 rx 在长
#     ⇒ 失败只发生在 ICMP 层（被过滤/限速）⇒ **不动手**。
ctr_link_alive() { [ "$ctr_rx_delta" -gt 0 ]; }

# v6.4：当前关联的 SSID。
#
# 为什么需要它（2026-10-22 根因）：
#   设备的 IP 是**上一张网的租约**时，Qtopia 的界面会显示那个旧网段的地址
#   （`libwifi.so` 的 `WifiAdapter::getIPAddress` 走 `ioctl(SIOCGIFADDR)`，
#    问的是它自己记住的接口名 ⇒ 接口上还挂着旧地址就是旧地址）。
#   而"清掉旧 IP"这一步在原厂流程里是由 `disablewifi` 做的
#   （`ifconfig wlan0 down` → `rm_wifi_mod` → `cancel_wifi_connecting` → udhcpc 重来），
#   **而我们为了保生命通道拦住了整个 `disablewifi`** ⇒ 旧 IP 一直留在接口上。
#   ⇒ 换任何一张网，界面都会先显示旧网段的地址。
#
# 判据为什么是「网络身份变了」而不是「IP 与网关不同网段」：
#   后者在这台机器上会误判 —— DHCP 可能给一个与网关不同段的地址（合法的），
#   而且**两张网的前三段相同**时根本区分不出来。SSID+BSSID 是**确定变了**的信号。
#
# 读法：`wpa_cli status` 的 `ssid=` 与 `bssid=`。wpa_cli 在 /usr/sbin/wpa_cli（本机有）。
# 它走的是 wpa_supplicant 的控制 socket，**不碰网卡**，因此比任何 ioctl 都安全。
# ⚠️ **用绝对路径**：guard 是被 wrapper 用 `sh /user/r7s_net_guard.sh` 拉起的，
#    PATH 不保证含 /usr/sbin（实测 guard 自己的环境里 `which` 不一定找得到）。
# ⚠️ **绝对不要用 `iwlist wlan0 scan` 来列 AP**：在 bcmdhd 已关联的状态下扫描会
#    **挂死驱动**（2026-10-22 实测：设备当场失联，只能物理重启）。厂商的
#    `libwifi.so` 自己也用它，但那是它在驱动无其他占用时。列 AP 用 wpa_cli 的
#    `list_networks`（读配置，不触发射频扫描）。
WPA_CLI=/usr/sbin/wpa_cli
# v6.5：内核真值兜底用的 iw。绝对路径优先（guard 的 PATH 不保证有 /sbin）。
# 探测一次就够 —— iw 的位置不会变。
IW_BIN=""
for _p in /sbin/iw /usr/sbin/iw /bin/iw /usr/bin/iw; do
    [ -x "$_p" ] && { IW_BIN="$_p"; break; }
done
cur_ssid() { "$WPA_CLI" -i "$IFACE" status 2>/dev/null | sed -n 's/^ssid=//p' | head -1; }
# wpa_cli 给的 bssid —— 这是 **supplicant 的认知**。
cur_bssid() { "$WPA_CLI" -i "$IFACE" status 2>/dev/null | sed -n 's/^bssid=//p' | head -1 | tr 'A-Z' 'a-z'; }
#
# v6.5 的关键新增：内核真值兜底。
#   背景（2026-10-22 真机实测）：`wpa_cli status` 反映的是 **supplicant 进程的内存认知**。
#   supplicant 一重启，认知即丢失 —— 它不知道内核其实还保持着旧关联，
#   于是 `wpa_cli status` 里没有 bssid/ssid（wpa_state=DISCONNECTED），
#   而内核侧 carrier=1、IPv4 还在、默认路由还在、网关还回 ping。
#   ⇒ 任何以 `wpa_cli status` 为输入的逻辑会**静默失效**（v6.4 的 `cur_netid` 就是）。
#   ⇒ Qtopia 每隔几十秒就杀一次 supplicant ⇒ 这个状态在正常使用中是**常态**。
#
#   `iw dev <if> link` 读的是内核的关联状态（ioctl 查询，**不触发射频扫描** ——
#   与被明令禁止的 `iwlist wlan0 scan` 不是一回事：后者是 SIOCSIWSCAN，
#   会挂死 bcmdhd 驱动 ⇒ 设备当场失联）。
#   输出：已关联时 `Connected to <bssid> (on wlan0), signal: -52 dBm`；
#         未关联时 `Not connected.` ⇒ 两种情况都能区分。
#
#   为什么用 BSSID 而不是 SSID@BSSID 当主键：
#     两种来源的格式必须**可比**，否则每轮都会被判成"身份变了"⇒ 疯狂重跑 DHCP。
#     BSSID 在两边都是同一个形态（小写冒号分隔）⇒ 归一化后直接可比。
#     而「同 SSID 不同 AP」这种场景 BSSID 照样不同 ⇒ 判"换了网"的能力没有损失。
#     （同一 AP 改 SSID 会被漏判 —— 极罕见，认这个代价。）
cur_bssid_iw() {
    [ -n "$IW_BIN" ] || return 0
    "$IW_BIN" dev "$IFACE" link 2>/dev/null \
        | sed -n 's/^Connected to \([^ ]*\) .*/\1/p' | head -1 | tr 'A-Z' 'a-z'
}
# iw 给的 SSID —— **内核真值**（ioctl 查询，**不触发射频扫描**；与被明令禁止的
#   `iwlist wlan0 scan` 不是一回事）。
#   用途：wpa_cli 失明时（supplicant 重启 ⇒ 认知丢失，见 v6.5 的说明）仍能知道
#   **当前到底连在哪个 SSID 上** ⇒ 这是 v6.11「切网必须真的切走」判据的兜底。
cur_ssid_iw() {
    [ -n "$IW_BIN" ] || return 0
    "$IW_BIN" dev "$IFACE" link 2>/dev/null \
        | sed -n 's/^[[:space:]]*SSID:[[:space:]]*//p' | head -1
}
# ---------------------------------------------------------------------------
# v6.11：切网的**真判据**（配套说明见文件头 v6.11 段）
# ---------------------------------------------------------------------------
# 当前 network id（`wpa_cli status` 的 id=）——切网失败时用来拉回原来那张网。
#   真机 2026-10-23 实测：`wpa_cli status` 里有 `id=8`（= list_networks 的第 8 号）。
cur_net_id() {
    "$WPA_CLI" -i "$IFACE" status 2>/dev/null | sed -n 's/^id=//p' | head -1
}
# 当前关联的 SSID —— **两个真值源，任一命中即算命中**：
#   ① `wpa_cli status` 的 ssid=（**supplicant 的认知**；supplicant 被 Qtopia 重启后失明）
#   ② `iw dev wlan0 link` 的 SSID 行（**内核真值**；失明时的兜底）
#   ⛔ 不用 `iwlist wlan0 scan`：那是 SIOCSIWSCAN，**会挂死 bcmdhd 驱动** ⇒ 设备当场
#      失联（2026-10-22 实测，代价=物理断电重启）。`iw dev ... link` 是 ioctl 查询，
#      **不触发射频扫描**，与前者不是一回事（SPEC §0.1 / §2.4）。
assoc_is() {
    [ "$(cur_ssid)" = "$1" ] && return 0
    [ "$(cur_ssid_iw)" = "$1" ] && return 0
    return 1
}
# 报告用：当前到底连在哪个网上（supplicant 失明时用内核真值兜底）。
assoc_ssid() {
    _as=$(cur_ssid)
    [ -n "$_as" ] && { echo "$_as"; return 0; }
    cur_ssid_iw
}
# 等关联落到目标 SSID 上。上限 SWITCH_WAIT_SECS 秒（SWITCH_POLL_SECS 一轮）。
#   真机关联通常 1–5 s；15 s 足够覆盖热点慢的情况。
#   离线闸门里 sleep 是桩（推进假时钟）⇒ 这个循环在闸门里也是**真跑**的。
SWITCH_WAIT_SECS=15
SWITCH_POLL_SECS=1
wait_assoc() {
    _wa_target=$1
    _wa_waited=0
    while [ "$_wa_waited" -lt "$SWITCH_WAIT_SECS" ]; do
        assoc_is "$_wa_target" && return 0
        sleep "$SWITCH_POLL_SECS"
        _wa_waited=$((_wa_waited + SWITCH_POLL_SECS))
    done
    assoc_is "$_wa_target" && return 0
    return 1
}
# 网络身份 = BSSID（先问 supplicant，再问内核）。
# 降级安全：iw 不存在或读不到 ⇒ 返回空 ⇒ 行为退化成 v6.4（不更糟）。
cur_netid() {
    _b=$(cur_bssid)
    [ -n "$_b" ] && { echo "$_b"; return 0; }
    _b=$(cur_bssid_iw)
    [ -n "$_b" ] && { echo "$_b"; return 0; }
}
# v6.5 限频：两次「重取租约」之间至少间隔 DHCP_MIN_GAP 秒。
# 为什么：Qtopia 切网时会来回振荡（实测 10:41–11:01 切了 6 次），
# 而每次身份变化都跑一次 dhcp.sh ⇒ 每次都先 `deleting routers` 再装回 ⇒ 路由抖一下
# ⇒ 正是 v6.2 拼命要避免的触发源（Qtopia 的 WifiDog 判据恰好是"默认路由在不在"）。
DHCP_MIN_GAP=300

# v6.9（P2）：意图通道（spec §4.3）。UI 只写文件，网络动作只有 guard 一个执行点。
#   为什么用普通文件而不是 FIFO：/tmp 是 tmpfs，重启自然消失；
#   busybox 上 FIFO 的读写语义更容易出坑（写端无人读时阻塞）；代价是最多 5s 轮询延迟。
INTENT=/tmp/r7s_net_intent
INTENT_PROC=/tmp/r7s_net_intent.processing
INTENT_RESULT=/tmp/r7s_net_intent.result

# 用 /proc 扫，不依赖 pgrep（本机 busybox 没有）
supp_pids() {
    for p in "$PROC_ROOT"/[0-9]*; do
        # 2>/dev/null 必须放在输入重定向**之前**：shell 按序处理重定向，放在 `<` 之后
        # 时，`<` 本身失败（父进程已回收）的报错会绕过它 ⇒ 日志里冒出怪行。
        case "$(tr '\0' ' ' 2>/dev/null <"$p/cmdline")" in
            *wpa_supplicant*) echo "${p#/proc/}" ;;
        esac
    done
}
suppn() { supp_pids | wc -l; }

have_link() {
    g=$(gw)
    [ -n "$g" ] || return 1
    ping -c 2 -W 2 "$g" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# v6.8（P1）：Qtopia 在不在、Qtopia 在不在管网络
# ---------------------------------------------------------------------------
# 为什么不用 `ps`：busybox ps 自己要 fork + 渲染，输出还有方括号歧义（SPEC §2.9）。
# 为什么不用 `cat /proc/<pid>/comm`：每读一个进程就 fork 一次（一次全表扫描 =
#   几十次 fork）⇒ 廉价轮（5s 一次）扛不住。
# ⇒ 只用 shell 内建（read / case / 参数展开）⇒ **零 fork、零 exec**。
#
# 判定集合 = {qpe, wifidevicecontr}：
#   wifidevicecontr 才是真正调 disablewifi / run_wpa_supplicant 的那个进程；
#   只判 comm == qpe 会漏掉它 ⇒ guard 会在 Qtopia 正在建链时去抢它的链。
#   ⚠️ 名字必须写**截断后**的 15 字符：内核 comm 上限 15，真名 19 字符
#   （wifidevicecontroller）。这个坑在 r7s_ko_switch.sh 里已经踩过一次 ——
#   它按 19 字符匹配 ⇒ 从来没冻住过真正动网络的那个进程。
proc_scan() {
    PS_QPE=0; PS_WIFI=0; PS_SUPP=0; PS_QRUN=0; PS_QFROZEN=0
    for p in "$PROC_ROOT"/[0-9]*; do
        [ -r "$p/comm" ] || continue
        read -r _c <"$p/comm" 2>/dev/null || continue
        case "$_c" in
            qpe)             PS_QPE=$((PS_QPE + 1)) ;;
            wifidevicecontr) PS_WIFI=$((PS_WIFI + 1)) ;;
            wpa_supplicant)  PS_SUPP=$((PS_SUPP + 1)) ;;
        esac
        case "$_c" in
            qpe|wifidevicecontr)
                # State 取自 /proc/<pid>/stat 的第 3 个字段。
                # ⚠️ stat 里的 (comm) 是**可执行名**，可能含空格/括号
                #   ⇒ 按位置切字段不可靠 ⇒ 取最后一个 ") " 之后的第一个字段。
                read -r _sl <"$p/stat" 2>/dev/null || continue
                _rest=${_sl##*) }
                _st=${_rest%% *}
                [ -n "$_st" ] || continue
                case "$_st" in
                    T|Z) PS_QFROZEN=$((PS_QFROZEN + 1)) ;;
                    *)   PS_QRUN=$((PS_QRUN + 1)) ;;
                esac
                ;;
        esac
    done
}
# Qtopia 家族里是否有人**真的在跑**。
#   冻结（T）与僵尸（Z）都**不算**「在管」：
#     T = 被 r7s_ko_switch.sh stop-qpe 冻住（它们不会碰网络）；
#     Z = 父进程还没 reap，它不会做任何网络动作。
#   若把 T/Z 当成「在管」⇒ guard 会永久停在 coexist ⇒ 链路真坏时不会自愈。
qtopia_active() { [ "$PS_QRUN" -gt 0 ] && echo 1 || echo 0; }

# v6.8：活动证据的**边沿检测**（spec §3.2.2）。
#   ⚠️ 这三个时间戳必须维护在 healthy 分支**之外** ——
#     v6.2 的两个计数器（supp_kills、租约参照系）都在 `if healthy` 分支里，
#     链路一坏就进不到那个分支 ⇒ 放里面就等于形同虚设。
#   这里放在廉价轮里（每 5s 一次），与链路好坏无关。
detect_edges() {
    _now=$(up)
    # supplicant 从有到无（Qtopia 杀了它）
    if [ "$PS_SUPP" -eq 0 ] && [ "$p1_had_supp" = 1 ]; then
        last_supp_event_at=$_now
    fi
    if [ "$PS_SUPP" -gt 0 ]; then p1_had_supp=1; else p1_had_supp=0; fi
    # wifidevicecontr **出现**（Qtopia 的网络栈刚起来 ⇒ 可能在建链）
    if [ "$PS_WIFI" -gt 0 ] && [ "$p1_had_wifi" = 0 ]; then
        last_qtopia_scan_at=$_now
    fi
    if [ "$PS_WIFI" -gt 0 ]; then p1_had_wifi=1; else p1_had_wifi=0; fi
}

# v6.8：运行期协作模式（spec §3.2 / §3.4）。
#   solo              = guard 全权自愈
#   coexist           = Qtopia 在场，guard 避让（不与它抢建链）
#   coexist(disabled) = 协作被人为关掉 ⇒ 行为上强制 solo，**但状态要能看出来**
#     （spec §3.6：少了这一态，远程看到 coexist 会误判「guard 在正常避让」，
#       实际是有人把它关了 ⇒ 排查方向完全相反）
coop_update() {
    if [ "$PS_QRUN" -gt 0 ]; then
        coop_enter=$((coop_enter + 1))
        coop_exit=0
        if [ "$coop_enter" -ge "$COEXIST_ENTER_ROUNDS" ]; then _cm=coexist; else _cm=solo; fi
    else
        coop_exit=$((coop_exit + 1))
        coop_enter=0
        if [ "$coop_exit" -ge "$COEXIST_EXIT_ROUNDS" ]; then _cm=solo; else _cm=coexist; fi
    fi
    if [ -f "$COEXIST_OFF" ]; then _cm="coexist(disabled)"; fi
    if [ "$_cm" != "$coop_mode" ]; then
        log "mode: $coop_mode -> $_cm (qtopia_run=$PS_QRUN qpe=$PS_QPE wifi=$PS_WIFI frozen=$PS_QFROZEN)"
        coop_mode=$_cm
    fi
}

# 一轮「Qtopia 探测」：扫进程 → 记边沿 → 算模式。廉价轮每 5s 调一次。
probe_qtopia() {
    proc_scan
    detect_edges
    coop_update
}

# 「最近 N 秒内 Qtopia 动过网络吗」（spec §3.2.2 的第二层判据）。
recent_net_activity() {
    _now=$(up)
    _last=0
    for _t in "${last_supp_event_at:-0}" "${last_lease_event_at:-0}" "${last_qtopia_scan_at:-0}"; do
        [ "${_t:-0}" -gt "$_last" ] && _last=$_t
    done
    [ "$_last" -gt 0 ] || return 1
    [ $(( _now - _last )) -lt "$COEXIST_ACT_WINDOW" ]
}

# ---------------------------------------------------------------------------
# v6.8：让位窗口（spec §3.2.2.1 + §3.3 + §3.5.1）
# ---------------------------------------------------------------------------
# 触发场景：wlan0 消失或 down —— **guard 自己从不拆 wlan0**（不变量 1）
#   ⇒ 它消失必然是外部（Qtopia 的 wifi 服务）干的 ⇒ 给它一点时间自己建链，
#   别在它正在建链的时候 insmod 去抢（2026-10-17 掉线的成因）。
#
# 两段式：
#   第一段：无条件短等 YIELD_SHORT_S（5–10s）。
#     理由不是「Qtopia 在不在管网络」，而是「wlan0 消失必然是外部动的」
#     ⇒ 避让很便宜 ⇒ 不必先判 B。
#   第二段：只有**看到 Qtopia 的建链进展**才延长到 YIELD_LONG_S（60s）。
#     B 条件是事后信号（Qtopia 动手的第一轮它还是假）
#     ⇒ 不能做成「B 不满足就 0s 接管 / B 满足就 60s」的二值判断。
#
# 返回：0 = 可以接管重建；1 = 链路已被 Qtopia 救回来了，不必重建。
#
# ⚠️ 每片等待结束都要刷新一次 status（spec §3.5.1）：
#   回滚看门狗靠 status 的**新鲜度**判守护存活（FRESH_SECS=90），
#   整段 sleep 60 会让 status 超时没更新 ⇒ 看门狗误判「守护已死」
#   ⇒ 把刚装上的 guard 回滚掉。
#
# ⛔⛔ **结论写在 YIELD_VERDICT 里，不用返回值表达**（2026-10-22 真机踩到）：
#   第一版用「返回 0 = 接管、返回 1 = 不用重建」，调用点写成 `if yield_window; then
#   不重建; else 重建; fi` ⇒ **整个语义反了** ⇒ 冷启动时 guard 判定
#   「Qtopia 把链接救回来了」⇒ **永远不重建** ⇒ wlan0 起不来 ⇒ 设备 20 分钟没网
#   （2026-10-22 22:47–23:05 实测，最后是用户切到原厂、Qtopia 自己建的链）。
#   ⇒ 现在：返回值恒为 0，结论看变量名 ⇒ 写不错。
#   同理：coexist_grace 的结论写进 GRACE_VERDICT。
yield_window() {
    YIELD_VERDICT=takeover
    # 开机首次（本次开机从未 healthy 过）⇒ 立即接管，**不进入任何等待**
    #   —— 否则冷启动的 up=≤25s 会退化成 up=85s（spec §5.1 指标 1/2）
    if [ "${boot_link_built:-0}" = 0 ]; then
        log "yield: no link built this boot -> take over immediately (no wait)"
        return 0
    fi
    _ystart=$(up)
    _ywaited=0
    _yprog=0
    _yprev_supp=$PS_SUPP
    _yprev_ip=$(ipof)
    _yprev_if=0
    [ -d "$SYS_NET/$IFACE" ] && _yprev_if=1
    while :; do
        snapshot coexist-wait
        keepawake
        sleep "$YIELD_SLICE_S"
        _ywaited=$(( $(up) - _ystart ))
        # 中途检查：Qtopia 已经把链接建好了 ⇒ 收工，不必重建
        if link_structured; then
            YIELD_VERDICT=recovered
            log "yield: link recovered by Qtopia after ${_ywaited}s -> no rebuild"
            return 0
        fi
        # 建链进展（spec §3.2.2.1 列的三个信号）：
        #   supplicant 重新出现 / wlan0 重新出现 / IP 变了
        proc_scan
        _yif=0; [ -d "$SYS_NET/$IFACE" ] && _yif=1
        _yip=$(ipof)
        if [ "$PS_SUPP" -gt "$_yprev_supp" ] || [ "$_yif" -gt "$_yprev_if" ]; then
            _yprog=1
        elif [ -n "$_yip" ] && [ -n "$_yprev_ip" ] && [ "$_yip" != "$_yprev_ip" ]; then
            _yprog=1
        fi
        _yprev_supp=$PS_SUPP; _yprev_ip=$_yip; _yprev_if=$_yif
        # 第一段结束 ⇒ 判要不要进第二段
        if [ "$_ywaited" -ge "$YIELD_SHORT_S" ]; then
            # 没有建链进展 ⇒ 收工（spec §3.2.2.1：不能白等 60s）
            [ "$_yprog" = 1 ] || break
            # 有进展 ⇒ 继续等到 YIELD_LONG_S
            [ "$_ywaited" -lt "$YIELD_LONG_S" ] || break
        fi
    done
    log "yield: gave Qtopia ${_ywaited}s (progress=$_yprog) -> taking over now"
    return 0
}

# ---------------------------------------------------------------------------
# v6.8：coexist 的「超阈值才介入」（spec §3.2.2 的模式表 ②）
# ---------------------------------------------------------------------------
# coexist 的语义是**避让**：Qtopia 在场时，它可能正在建链 ⇒
#   「L1 刚不齐」不等于「链路真的坏了」⇒ 先给一个短窗口，超阈值才介入。
# solo 的语义是「现状不变：全权建链、重建、重取租约」⇒ 不加这个宽限。
# ⚠️ 这是 solo 与 coexist **唯一**的行为差异 —— 没有它，coexist 就只是个
#   装饰性的状态字段，P1 等于没做（spec §3.2.2 的模式表就是在说这件事）。
#
# 返回：恒为 0；结论看 GRACE_VERDICT（intervene | recovered）——
#   理由与 yield_window 一样：**不要用返回值表达「要不要动手」**，
#   2026-10-22 在 yield_window 上踩过一次（语义写反 ⇒ 永远不重建）。
coexist_grace() {
    GRACE_VERDICT=intervene
    [ "$coop_mode" = coexist ] || return 0
    _cstart=$(up)
    _cwaited=0
    while [ "$_cwaited" -lt "$YIELD_SHORT_S" ]; do
        snapshot coexist-wait
        keepawake
        sleep "$YIELD_SLICE_S"
        _cwaited=$(( $(up) - _cstart ))
        if link_structured; then
            GRACE_VERDICT=recovered
            log "coexist grace: link recovered after ${_cwaited}s -> no intervention"
            return 0
        fi
    done
    log "coexist grace: L1 still broken after ${_cwaited}s -> intervening"
    return 0
}

# v6.2（2026-10-20 22:0x）—— **健康判据重构成三层，supplicant 降级为修复手段**。
#
# 起因（设备端 1 Hz 实测，见 docs/07-hardware/2026-10-20-teardown-rootcause-libwifi-bypasses-patch.md）：
#   `libwifi.so` 的 WifiAdapter::disable() 用 execvp 逐条直执行
#   `killall -9 wpa_supplicant` 等**裸命令**，我们的 shell 补丁拦不到
#   ⇒ Qtopia 每隔几十秒就杀一次 supplicant。
#   而实测证明：**supplicant 死了，链路照样是好的**：
#       0 t=16688.00 ip=192.168.1.8 flags=0x1003 carrier=1 supp=1 ug=1
#     → kill -9 supplicant →
#       5 t=16696.26 ip=192.168.1.8 flags=0x1003 carrier=1 supp=0 ug=1
#       …（14 秒里 ip / flags / carrier / 默认路由 全程不变）
#   ⇒ `kill -9` 不发 deauth，**802.11 关联还活着**，IP 和默认路由也还在。
#   v6.1 的 `healthy()` 把 `suppn > 0` 当硬判据 ⇒ **把一条完全可用的链路判成不健康**。
#
# 代价还不止"多跑一轮"：
#   每次误判 unhealthy ⇒ 走 start_vendor + run_dhcp ⇒ udhcpc 重新握手（会先
#   `deleting routers` 再装回）⇒ 路由在毫秒级抖一下 ⇒ 而 Qtopia 的
#   `WifiDog::checkApAvailable()` 判据恰好就是「默认路由在不在」
#   ⇒ **我们的重建动作本身可能正是下一次拆链的触发源**。
#
# ------------------------------------------------------------------
# 三层判据（v6.2）。**分层的原因**：ping 在这台机器上不可信 ——
#   AGENTS.md §0.2 第 6 条实测：开机后 373 秒的采样里对设备 IP 有 **42 次不可达**，
#   平均每 8.9 秒一次，最长连续 **60 秒**；决定性的一次是连续 14 秒全丢，
#   而同一窗口内 telnet 2323 正常执行了命令 ⇒ 那是 ICMP 层的丢包/限速。
#   ⇒ **ping 只能当辅助信号，不能当判据**（v6.1 把它当硬判据，是另一个隐患）。
#
#   L1 结构层（客观，不骗人）：carrier=1 且有 IPv4 且有默认路由
#       —— 这三条是"链路在"的事实证据。
#   L2 可达层（会骗人）：ping 网关。只在 L1 齐备但连续多轮 ping 不通时
#       才作为"真的要修了"的辅助信号，且要连续几轮才认。
#   L3 修复层：supplicant 进程。**它不是健康指标**，只是修链的手段。
# ------------------------------------------------------------------

# L1：结构层。链路在不在，看这三条。
link_structured() { have_carrier && have_ip && [ -n "$(gw)" ]; }

# L2：可达层。ping 网关 —— 会骗人（AGENTS.md §0.2 第 6 条），
#   所以**不参与判据**，只在完整检查轮记进 snapshot，作为诊断数据。
#   留着它是为了以后能直接回答"ping 到底骗不骗"，不必再专门做一次实验。
link_reachable() { have_link; }

# 健康 = L1 齐备。**不要求 supplicant 存在**（v6.1 的旧判据）。
#
# ⚠️ 但 L1 齐备时**不查 ping**：ping 会骗人（最长连续 60 秒不可达），
#   把一个不可信的信号放进健康判据，只会让"健康"的定义变得不稳定。
#   ping 改成**只用于升级判断**：L1 齐备但连续多轮 ping 不通 ⇒ 那是 L2 层的
#   异常，值得在日志里留痕，但**不触发重建**（重建 = 跑 udhcpc = 制造路由抖动）。
#   真断链的判据是 L1：carrier 掉了、IP 没了、默认路由没了 —— 这三条不会骗人。
healthy() { link_structured; }

# ---------------------------------------------------------------------------
# 跨重启链路熔断：健康事实（spec: docs/plans/2026-12-09-cross-reboot-link-fuse-spec.md）
# ---------------------------------------------------------------------------
#   这个 guard 只做一件事：**把「本次开机的链路事实」落盘**，给 wrapper 读。
#   它不决定要不要进保命模式（那是 wrapper 的判定）⇒ 两边不会打架。
#
#   文件：/user/r7s_link_ok = <boot_id> <link_seen> <ok> <healthy_since_uptime>
#     link_seen   = 本次开机**建起过链**（healthy 过至少一次）
#     ok          = 连续 healthy ≥ FUSE_OK_HOLD 秒（= 本次开机真的稳住了）
#     healthy_since = 第一次 healthy 的 uptime（**持久化** ⇒ guard 被重启不丢进度）
#
#   为什么 healthy_since 要落盘：guard 会被监督链退避重起、也会被
#   r7s_guard_watchdog.sh 杀掉重启 ⇒ 只放在内存里的话，「连续 120 s」在抖动环境里
#   永远攒不满 ⇒ 熔断永远等不到 ok。
#
#   为什么只在状态**变化**时写：`/user` 是正在变坏的卡（写一次 ≈1 s）⇒ 不能每轮写。
#
#   ⚠️ 默认关：开关文件不存在 ⇒ 本段完全不生效（不读、不写、零额外 I/O）。
FUSE_SWITCH=/user/r7s_link_fuse_on
FUSE_OKFILE=/user/r7s_link_ok
FUSE_MARK=/user/r7s_life_mode
FUSE_ARMED=/user/r7s_link_armed
# boot_id 的来源：设备上是 /proc/sys/kernel/random/boot_id。
# ⚠️ 可被环境变量改写 ⇒ **离线闸门能在 macOS 上真的跑 fuse_healthy**（这台机器
#    没有那个文件，不改路径就永远在第一行 return ⇒ 什么都测不到）。
FUSE_BOOT_ID=${R7S_FUSE_BOOT_ID:-/proc/sys/kernel/random/boot_id}
FUSE_OK_HOLD=${R7S_FUSE_OK_HOLD:-120}     # 连续 healthy 多久算「这次开机真好了」（秒）

fuse_healthy() {
    [ -f "$FUSE_SWITCH" ] || return 0
    _fb=$(cat "$FUSE_BOOT_ID" 2>/dev/null)
    [ -n "$_fb" ] || return 0
    _fu=$(up)
    # healthy_since：优先用上一次落盘的那份（guard 重启后不重新计时）
    if [ -z "${fuse_hs:-}" ]; then
        if [ -f "$FUSE_OKFILE" ]; then
            set -- $(cat "$FUSE_OKFILE" 2>/dev/null)
            if [ $# -ge 4 ] && [ "$1" = "$_fb" ]; then fuse_hs=$4; fi
        fi
        [ -n "${fuse_hs:-}" ] || fuse_hs=$_fu
    fi
    _fok=0
    [ $(( _fu - fuse_hs )) -ge "$FUSE_OK_HOLD" ] && _fok=1
    # 只在变化时写
    if [ "${fuse_written:-}" != "$_fb:1:$_fok:$fuse_hs" ]; then
        printf '%s 1 %s %s\n' "$_fb" "$_fok" "$fuse_hs" >"$FUSE_OKFILE.tmp" 2>/dev/null || return 0
        mv -f "$FUSE_OKFILE.tmp" "$FUSE_OKFILE" 2>/dev/null || return 0
        fuse_written="$_fb:1:$_fok:$fuse_hs"
        log "fuse: link_seen=1 ok=$_fok (healthy since ${fuse_hs}s, uptime ${_fu}s)"
    fi
    # 达成 ok ⇒ 本次开机不再是保命模式 ⇒ 删标记（wrapper 的等待循环会看到它消失）
    if [ "$_fok" = "1" ] && [ -f "$FUSE_MARK" ]; then
        rm -f "$FUSE_MARK" 2>/dev/null
        log "fuse: link healthy for ${FUSE_OK_HOLD}s -> life mode marker removed (normal path returns on the next boot)"
    fi
    # 达成 ok ⇒ 这台机器**证明过自己能把链路建起来** ⇒ 武装（允许熔断开始计数）。
    #   装机时也会写这个文件；这里补写是给**存量设备**的（早于这个机制的那些）。
    #   ⚠ 只在开关存在时才走到这里（fuse_healthy 开头就 return 了）⇒ 熔断关着时零额外 I/O。
    if [ "$_fok" = "1" ] && [ ! -f "$FUSE_ARMED" ]; then
        : 2>/dev/null >"$FUSE_ARMED"
        [ -f "$FUSE_ARMED" ] && log "fuse: armed (this device proved it can build a link)"
    fi
    return 0
}

# 真的需要动手修吗？
#   **不需要单独这个函数** —— v6.2 的减熵结论：
#   `healthy()` = L1，而主循环是"healthy 就 continue，否则走重建"。
#   ⇒ 走到重建分支时 **L1 必然不齐** ⇒ 不需要再判一次。
#   ⇒ "supplicant 没了但链路还在"这个情况**提前被 healthy() 挡掉了**
#     （L1 齐 ⇒ healthy ⇒ continue）⇒ 永远走不到重建分支。
#   （这里曾经有一个 `need_rebuild() { ! link_structured; }`，
#     加上一个"link intact without supplicant"死分支 —— 两者都删了。）

snapshot() {
    # v6.3：pfail = 当前这轮"连续 ping 失败"已经持续了多久（0 = 现在通）。诊断用。
    pfail_for=0
    [ "${pfail_since:-0}" != 0 ] && pfail_for=$(( $(up) - pfail_since ))
    # v6.8：mode= 三态（solo / coexist / coexist(disabled)）+ boot_link_built
    #   ⇒ 远程一眼能看出「现在是谁在管」「本次开机建过链没有」
    #   ⇒ 「coexist(disabled)」这一态不能省：少了它，远程看到 coexist
    #     会误判「guard 在正常避让」，实际是有人把它关了 ⇒ 排查方向完全相反。
    # v6.16：加 ctr= 字段（rx/tx 增量 + tx 冻结秒数）。
    #   为什么必须加进 status：**掉线时人在设备跟前，只能看这一个文件**
    #   ⇒ 它要能一眼分辨「网卡层死了」（ctr 的 tx 冻结）还是「只是 ICMP 不通」
    #     （ctr 的 rx 还在长）。这正是 SPEC §13.E 说缺的那个判据。
    echo "[$(date '+%F %T')] up=$(up)s $1 carrier=$(cat "$SYS_NET/$IFACE/carrier" 2>/dev/null) ip=$(ipof) supp=$(suppn) gw=$(gw) aw=${aw_state:-off} kills=${supp_kills:-0} pfail=${pfail_for}s heals=${supp_heals:-0} mode=${coop_mode:-solo} boot_link_built=${boot_link_built:-0} ctr=rx:${ctr_rx_delta:-0}/tx:${ctr_tx_delta:-0} txidle:${ctr_tx_idle:-0}s" >"$STATUS"
}

# v6.2：完整检查轮额外记一次 ping 结果（**纯诊断，不参与判据**）。
#   代价是每 20s 一次 ping（2 包，最坏 4s）—— 与 v6.1 相比没有增加开销
#   （v6.1 的 healthy() 里本来就有这个 ping）。
#   价值：能直接回答"ping 到底骗不骗"，不用再做一次专门实验。
# v6.3：同时维护"连续失败"计时 —— pfail_since = 本轮连续失败起始的 uptime
#   （0 = 当前通）。**返回值就是给调用方用的**：0 = ping ok，1 = FAILED，
#   健康路径据此决定要不要触发 v6.3 窄规则自愈。
snapshot_ping() {
    if link_reachable; then
        pfail_since=0
        echo "  ping gw=$(gw) ok" >>"$LOG"
        return 0
    fi
    [ "${pfail_since:-0}" = 0 ] && pfail_since=$(up)
    echo "  ping gw=$(gw) FAILED for $(( $(up) - pfail_since ))s (L1 still ok -> ignored)" >>"$LOG"
    return 1
}

# v5.7：挂起闸门的开关。只在**状态变化**时动文件 / 写日志。
#   注意：这里不再碰 /sys/power/wake_lock —— v5.6 实测无效（autosleep=off）。
# v5.9：判据改成 aw_wanted()，支持 ac 模式；状态机与日志带上"为什么"。
# v6.1：外接供电判据。本机三个节点谁都可能不报，必须**任一命中**才算在线：
#   ac/online=1          —— 某些适配器会把它拉起来（07:25 实测出现过）
#   usb/online=1         —— USB-C 充电器走这条（10:33 实测 present=1）
#   battery/status       —— Charging/Full 是充电 IC 的最终结论，兜底最可靠
#   ⚠️ 只用 ac/online 会在"充电器只报 usb"时误判离电，然后撤闸门睡死。
ext_power() {
    [ "$(cat /sys/class/power_supply/ac/online 2>/dev/null)" = "1" ] && return 0
    [ "$(cat /sys/class/power_supply/usb/online 2>/dev/null)" = "1" ] && return 0
    case "$(cat /sys/class/power_supply/battery/status 2>/dev/null)" in
        Charging|Full) return 0 ;;
    esac
    return 1
}
aw_mode() { tr -d '\r\n ' <"$AW" 2>/dev/null; }

# v6.17（2026-10-28）—— **电源遥测**。
#   ⚠️ 为什么不是「补跑一次 /opt/script/suspend_disable」：
#   2026-10-28 当天在设备上逐条查证，厂商的空闲挂起链**在本机全是空动作**：
#     ① /opt/script/screenlock_suspend → suspend_enable → /opt/script/misc_ctl 113
#        而 **misc_ctl 的 ELF e_machine = 0x0008（MIPS）**，本机是 ARM
#        ⇒ execve 必然 ENOEXEC ⇒ shell 退化成「把它当脚本跑」
#        ⇒ 报 `misc_ctl: line 1: syntax error: unexpected "("`、rc=2。
#        **不是调用方式的问题，是架构不匹配** —— 10-18 当年记的
#        「厂商另一条路 suspend_disable（misc_ctl 112）在本机是坏的」
#        （见文件头 v5.7）根因到今天才定死。
#        ⇒ 所以 suspend_disable / suspend_enable **永远不可能生效**，
#          照着它写进 guard 只会得到一个「看着在跑、其实什么都没做」的假闸门。
#     ② screenlock_suspend 里的两处 inputlock 路径（/proc/sys/inputlock、
#        /sys/kernel/zlsobject/inputlock）本机都不存在 ⇒ 兜底还是 misc_ctl 108，同样空动作。
#     ③ /opt/script/alarm_suspend（这个**是 ARM，能跑**）读的是
#        **/Settings/autopoweroff.conf**，而配置实际落在
#        **/home/Settings/autopoweroff.conf**（used=true length=2880，2880 分钟 = 48 小时）
#        ⇒ 它读不到文件 ⇒ 拿到 used=false length=-1 ⇒ 自动挂起调度是**关的**。
#     ④ 真会写 /sys/power/state 的是 alarm_suspend / shutdown_* / poweroff；
#        /opt/script/suspend 与 suspend_guowen 只做
#        「hwclock + disablewifi + autopoweroff wakeup」，且只被 power_button* 调用，
#        而 **power_button*（5 个变体）与 gotosleep_suspend 都认
#        /tmp/ignorepowerbutton 闸门** ⇒ 这条路已被 keepawake 堵死。
#   ⇒ 厂商空闲挂起在本机不成立 ⇒ 剩下的解释是**电池本身**：
#     实测 capacity=0、voltage_now=3.291V、current_now=36mA、usb/online=1
#     ⇒ 电池几乎是空的，设备全程靠 USB 供电。
#     插电 2h41m 稳定、纯电池 5~7 分钟就没，与「低电直接掉电」完全吻合。
#   ⇒ 本函数**不改变任何行为**，只把 ac/usb/batt/cap/v/i 记进 net.log：
#     下次再失联时，最后一行 pwr 就是当时的真实供电状态，
#     不用再像 10-28 那样「磁盘上已无法分辨是挂起还是掉电」。
#   代价：每 30s 6 次 cat（≈0.2 fork/s），量级可忽略。
PWR_STATE=/tmp/r7s_pwr_state
power_telemetry() {
    ac=$(cat /sys/class/power_supply/ac/online 2>/dev/null)
    usb=$(cat /sys/class/power_supply/usb/online 2>/dev/null)
    st=$(cat /sys/class/power_supply/battery/status 2>/dev/null)
    cap=$(cat /sys/class/power_supply/battery/capacity 2>/dev/null)
    mV=$(cat /sys/class/power_supply/battery/voltage_now 2>/dev/null)
    mA=$(cat /sys/class/power_supply/battery/current_now 2>/dev/null)
    sig="$ac/$usb/$st/$cap/$mV"
    prev=$(cat "$PWR_STATE" 2>/dev/null)
    if [ "$sig" != "$prev" ]; then
        echo "$sig" >"$PWR_STATE"
        log "pwr CHANGE ac=$ac usb=$usb batt=$st cap=$cap v=${mV}mV i=${mA}mA"
    elif [ $((tick % 60)) -eq 1 ]; then
        log "pwr ac=$ac usb=$usb batt=$st cap=$cap v=${mV}mV i=${mA}mA"
    fi
}

aw_state=""
aw_since=0
aw_mode_now=""
# v6.0：闸门状态在**本轮**是否发生了翻转（on→off / off→on）。主循环据此把下一轮
#   升级成完整检查 —— 电源刚到/刚走都是链路最可能已经断掉的时刻。
aw_edge=0
ac_off_since=0
keepawake() {
    want=off
    why="no flag"
    if [ -f "$AW" ]; then
        aw_mode_now=$(aw_mode)
        case "$aw_mode_now" in
            ac)
                if ext_power; then
                    want=on;  why="ext power online"
                    ac_off_since=0
                else
                    # v6.0 去抖：先记下"从什么时候开始连续离线"，未满 AC_OFF_HOLD 一律保持闸门。
                    now=$(up)
                    [ "$ac_off_since" = 0 ] && ac_off_since=$now
                    off_for=$((now - ac_off_since))
                    if [ "$off_for" -ge "$AC_OFF_HOLD" ]; then
                        want=off; why="ext power offline ${off_for}s"
                    else
                        want=on;  why="ext power offline ${off_for}s (<${AC_OFF_HOLD}s debounce)"
                    fi
                fi ;;
            debug)
                # v6.14：**调试档** —— 一直不睡，而且**不设 6h 自毁**。
                #   与「always」的区别只有自毁：调试的人知道自己在干什么，
                #   而「always」的空/其它内容是给临时手动用的，必须会自己消失。
                #   作用链：闸门 /tmp/ignorepowerbutton 常在 ⇒
                #   厂商的 /opt/script/gotosleep_suspend 第 3 行
                #   `[ -f /tmp/ignorepowerbutton ] && exit 0` ⇒ **原厂永不挂起**
                #   ⇒ 挂起切断网络那条路被彻底堵死（SPEC §13 故障 A）。
                want=on; why="debug flag (never expire)"
                ac_off_since=0 ;;
            *)
                want=on; why="flag always"
                ac_off_since=0 ;;
        esac
    fi

    if [ "$want" = on ]; then
        # 6h 自毁只对 always 模式：ac 模式拔电自动失效，debug 档由人自己管
        if [ "$aw_state" = on ] && [ "$aw_mode_now" != ac ] \
           && [ "$aw_mode_now" != debug ] \
           && [ $(( $(up) - aw_since )) -ge "$AW_MAX" ]; then
            log "keepawake EXPIRED after $(( $(up) - aw_since ))s -> rm $AW, drop gate"
            rm -f "$AW" "$AW_GATE"
            aw_state=off
            aw_edge=1
            return
        fi
        # v5.9：不只看状态，还要**确认闸门文件真的在**。开门后若有人删了它
        #   （手工清理 /tmp、别的脚本误删），旧逻辑会以为自己还开着而永不重建 ⇒
        #   下一次挂起就悄悄按原厂流程睡过去。这里做成幂等：缺了就补，补上才留日志。
        if [ "$aw_state" != on ] || [ ! -f "$AW_GATE" ]; then
            : >"$AW_GATE"
            if [ -f "$AW_GATE" ]; then
                if [ "$aw_state" != on ]; then
                    aw_since=$(up)
                    log "keepawake ON ($why): $AW_GATE created (gotosleep_suspend exits early)"
                    aw_edge=1
                else
                    log "keepawake GATE RESTORED ($why): $AW_GATE had disappeared"
                fi
                aw_state=on
            fi
        fi
    else
        # 幂等撤闸门：无论上一份 guard 是否留下残留文件，只要不该保通路就必须删掉
        rm -f "$AW_GATE"
        if [ "$aw_state" = on ]; then
            aw_state=off
            aw_edge=1
            log "keepawake OFF ($why): $AW_GATE removed (normal suspend restored)"
        fi
    fi
}

start_vendor() {
    log "start supplicant via vendor script"
    : >"$WPA_LOG"
    /opt/script/run_wpa_supplicant "$CONF" >>"$WPA_LOG" 2>&1
    sleep 6
    # v5.8：厂商脚本 `-B` 后台化，失败只落在 stderr，退出码永远是 0 ⇒ 必须自己验进程。
    #   没有这一条，失败和成功在日志里长得一模一样（历史上被误读成"已启动"）。
    if [ -z "$(supp_pids)" ]; then
        log "SUPPLICANT START FAILED: $(head -3 "$WPA_LOG" | tr '\n' ' ')"
    fi
}

# v6.8：dhcp_by_us = 「这次租约变化是 guard 自己造成的」
#   活动证据里有一条是「接口 IP 变了」（Qtopia 自己重取了租约），
#   但 guard 自己跑的 DHCP 也会让 IP 变 ⇒ 必须区分开，否则自己的动作
#   会被当成「Qtopia 在动网络」的证据。
run_dhcp() { log "dhcp"; dhcp_by_us=1; /opt/script/dhcp.sh >>"$LOG" 2>&1; dhcp_by_us=0; }

# ---------------------------------------------------------------------------
# v6.9（P2）：意图通道
# ---------------------------------------------------------------------------
# 为什么不让 UI 直接执行（spec §4.3）：KOReader 在这台机器上**就是 root**
#   ⇒ 「UI 不得跑 DHCP」只能是约定，而约定在赶时间/改代码时会破。
#   ⇒ 把网络动作收在 guard 这一个执行点：UI 写意图，guard 取走、校验、执行、写结果。

# 结果文件**原子写**（UI 在轮询它，绝不能让它读到半行）：写 .tmp ⇒ rename。
intent_result() {
    printf '%s\n' "$*" >"$INTENT_RESULT.tmp" 2>/dev/null \
        && mv -f "$INTENT_RESULT.tmp" "$INTENT_RESULT" 2>/dev/null
}

# SSID → network id。**必须由 guard 自己查**：wpa_cli 的 id 是**位置索引**，
#   Qtopia 界面增删网络后会漂 ⇒ UI 缓存 id 会切错网（spec §4.3）。
#   用 list_networks 的唯一取值集合当白名单（顺便完成「SSID 必须已保存」的校验）。
#   ⚠️ SSID 是输出的**第二个字段**（可能含空格）⇒ 必须按 tab 切，不能按空格切。
#   ⚠️⚠️ 但**不能**写 `awk -F'\t'`：这台机器的 awk 是 BusyBox v1.18.3（2016），
#      它的 -F 不解释反斜杠转义 ⇒ 分隔符变成字面的两字符 `\t` ⇒ **$2 恒为空**
#      ⇒ 匹配永远失败 ⇒ switch 永远报 "unknown ssid"（2026-10-23 真机实测：
#      list_networks 输出正常、字节是 0x09，但 awk 拆不出字段）。
#      ⇒ 分隔符必须在 awk 程序**内部**用 BEGIN{FS="\t"} 设定（那里的转义由
#      awk 自己解释，BUSYBOX 也认）。真机对照实验：-F"\t" → $2 为空；
#      BEGIN{FS="\t"} → $2 正确。
intent_net_id() {
    "$WPA_CLI" -i "$IFACE" list_networks 2>/dev/null \
        | awk -v want="$1" 'BEGIN{FS="\t"} NR>1 && $2 == want {print $1; exit}'
}

# `wpa_cli select_network <id>` 会在**运行期抑制其余 network**（spec §4.3 / F19）
#   ⇒ 切完必须把其余 network 重新 enable，否则「自动选网」能力被削掉。
#   ⚠️ 同一个 BusyBox awk 的坑（同上）：分隔符用 BEGIN{FS="\t"}，不要用 -F'\t'。
intent_enable_others() {
    "$WPA_CLI" -i "$IFACE" list_networks 2>/dev/null \
        | awk -v skip="$1" 'BEGIN{FS="\t"} NR>1 && $1 ~ /^[0-9]+$/ && $1 != skip {print $1}' \
        | while read -r _nid; do
            "$WPA_CLI" -i "$IFACE" enable_network "$_nid" >>"$LOG" 2>&1
        done
}

# ---------------------------------------------------------------------------
# v6.12：切到某个 SSID 的**全部**流程（抽成函数，`add-network` 也要走同一条路）
# ---------------------------------------------------------------------------
# 成功判据 = **当前关联的 SSID == 目标 SSID**（v6.11 的核心，宁可报错也不撒谎）；
# 失败 ⇒ 拉回原来的网 ⇒ 报 failed（并写明现在还连在哪个网上）。
# 成功/失败都通过 intent_result 回报。
do_switch() {
    _sw_rid=$1
    _sw_ssid=$2
    _sid=$(intent_net_id "$_sw_ssid")
    if [ -z "$_sid" ]; then
        intent_result "$_sw_rid" failed "unknown ssid \"$_sw_ssid\""
        return 0
    fi
    _t0=$(up)
    # 记住旧身份 —— 失败时要能把设备**拉回原来的网**，
    # 否则一次失败的切网可能把设备留在「没网」状态（生命通道没了）。
    _prev_id=$(cur_net_id)
    _prev_ssid=$(assoc_ssid)
    if assoc_is "$_sw_ssid"; then
        # 已经在目标网上 ⇒ **什么都不做**。
        # ⛔ 绝不 select_network：那是「断开再连」，白断一次链。
        log "intent: switch $_sw_rid -> already on ssid=\"$_sw_ssid\" (no select, no drop)"
        [ -z "$(ipof)" ] && { run_dhcp; last_dhcp_at=$(up); }
        intent_result "$_sw_rid" ok \
            "already on ssid=\"$_sw_ssid\" ip=$(ipof) gw=$(gw) elapsed=$(( $(up) - _t0 ))"
        return 0
    fi
    log "intent: switch $_sw_rid -> ssid=\"$_sw_ssid\" id=$_sid (from id=${_prev_id:-?} ssid=\"${_prev_ssid:-?}\")"
    "$WPA_CLI" -i "$IFACE" select_network "$_sid" >>"$LOG" 2>&1
    if wait_assoc "$_sw_ssid"; then
        # ✅ **真切走了** ⇒ 这时才 enable 其余 network。
        #   ⛔ 顺序不能反：先 enable 其余的，supplicant 会按
        #      network selection 立刻挑回原来那张网 ⇒ 切了又弹回
        #      （2026-10-23 真机现象：报 ok 但还在 <PEER_SSID>）。
        intent_enable_others "$_sid"
        run_dhcp
        last_switch_ssid=$_sw_ssid
        last_switch_at=$(up)
        last_dhcp_at=$(up)
        # 身份要重新建基线：下一次完整轮会记 baseline，不会误判成
        # 「换网 ⇒ 再跑一次 DHCP」（刚跑过了）。
        last_netid=""
        last_ip=$(ipof)
        intent_result "$_sw_rid" ok \
            "switched ssid=\"$_sw_ssid\" id=$_sid ip=$(ipof) gw=$(gw) elapsed=$(( $(up) - _t0 ))"
        do_full=1
        return 0
    fi
    # ❌ **没切走** ⇒ 拉回原来的网，再报 failed。
    _now_ssid=$(assoc_ssid)
    log "intent: switch $_sw_rid FAILED (still on \"${_now_ssid:-?}\") -> restoring id=${_prev_id:-?}"
    if [ -n "$_prev_id" ]; then
        "$WPA_CLI" -i "$IFACE" select_network "$_prev_id" >>"$LOG" 2>&1
        # ⛔ 必须等旧网**真的关联回来**再跑 DHCP：
        #    关联没落地就跑 dhcp.sh ⇒ 拿不到租约 ⇒ 设备还是没网。
        [ -n "$_prev_ssid" ] && wait_assoc "$_prev_ssid"
    fi
    intent_enable_others "$_sid"
    run_dhcp
    last_dhcp_at=$(up)
    # ⛔ 不写 last_switch_ssid/last_switch_at：
    #   失败的切网**必须能立刻重试**（用户会马上再点一次）。
    # ⚠️ 报给用户的是**恢复之后**的真相，不是失败那一瞬间的：
    #   失败瞬间往往已经掉关联了（"unknown"），而设备其实已经切回原网
    #   （2026-10-23 真机：报 still on "unknown"，其实已经在 <PEER_SSID> 上了）。
    _after=$(assoc_ssid)
    if [ -n "$_after" ]; then
        intent_result "$_sw_rid" failed \
            "switch to \"$_sw_ssid\" failed (still on \"$_after\")"
    else
        intent_result "$_sw_rid" failed \
            "switch to \"$_sw_ssid\" failed (not associated; previous network \"${_prev_ssid:-unknown}\" restored)"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# v6.12：往 supplicant 的配置里加一个 network 块（手动添加网络用）
# ---------------------------------------------------------------------------
# ⚠️ 这是**厂商的配置文件**（/home/wpa_supplicant.conf）—— 写坏了 ⇒ 设备连不上
#    任何已保存的网（连 guard 的自愈都救不回来）⇒ 写之前必须备份。
# ⚠️ 追加到临时文件再 mv（原子）：中途断电不会留下半个块。
# ⚠️ SSID/密码里的 " 和 \ 要转义（wpa_supplicant conf 的语法）。
# ⚠️ 写完必须 `wpa_cli reconfigure`（**不是** reload_config —— 本机没有那条命令，
#    见 v6.13），否则 supplicant 不知道新网络
#    （它启动时是 `wpa_supplicant -c/home/wpa_supplicant.conf`）。
PWDFILE=/tmp/r7s_net_pwd

_conf_escape() {
    # conf 里 "..." 只认 \" \\ \n \r \t \xNN 这几个转义。
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

add_network_conf() {
    _an_ssid=$1
    _an_psk=$2
    # 备份名跟着 CONF 走（测试时 CONF 会被指到假路径）。
    CONF_BAK="${CONF}.bak.r7s"
    if [ ! -f "$CONF" ]; then
        log "add-network: no $CONF"
        return 1
    fi
    cp "$CONF" "$CONF_BAK" 2>/dev/null || { log "add-network: backup failed"; return 1; }
    cp "$CONF" "$CONF.new" 2>/dev/null || return 1
    {
        printf '\nnetwork={\n'
        printf '\tssid="%s"\n' "$(_conf_escape "$_an_ssid")"
        if [ -n "$_an_psk" ]; then
            printf '\tpsk="%s"\n' "$(_conf_escape "$_an_psk")"
            printf '\tproto=RSN\n'
            printf '\tkey_mgmt=WPA-PSK\n'
        else
            printf '\tkey_mgmt=NONE\n'
        fi
        printf '}\n'
    } >>"$CONF.new" 2>/dev/null || return 1
    # 自检：新块里必须有那个 SSID（写坏了就别替换原文件）。
    grep -qF "ssid=\"$(_conf_escape "$_an_ssid")\"" "$CONF.new" 2>/dev/null || {
        log "add-network: the new block has no ssid -> keeping the old config"
        return 1
    }
    mv -f "$CONF.new" "$CONF" 2>/dev/null || return 1
    # ⚠️ **命令名**：本机 wpa_cli 只有 `reconfigure`；`reload_config` 不存在
    #    （真机实测回 "Unknown command 'reload_config'"）⇒ 配置没被重读 ⇒
    #    supplicant 不知道新网络 ⇒ 切网必然失败（v6.13 的根因）。
    _an_reload=$("$WPA_CLI" -i "$IFACE" reconfigure 2>&1)
    printf '%s\n' "$_an_reload" >>"$LOG"
    case "$_an_reload" in
        *"Unknown command"*)
            # 别处的 wpa_cli 可能叫 reload_config（老名字）。
            "$WPA_CLI" -i "$IFACE" reload_config >>"$LOG" 2>&1 ;;
    esac
    # 判据不是「命令跑完了」，而是**supplicant 真的知道这个网络了**。
    _an_id=$(intent_net_id "$_an_ssid")
    if [ -z "$_an_id" ]; then
        log "add-network: the supplicant still does not know \"$_an_ssid\" -> not switching"
        return 1
    fi
    log "add-network: added ssid=\"$_an_ssid\" (psk ${#_an_psk} chars), config reloaded, net id=$_an_id"
    return 0
}

# 一行意图的解析结果放 I_VERB / I_RID / I_ARG。
# ⛔ SSID = **第二个空格之后的整段余部**，原样保留（spec §4.3）：
#   已保存网络里有 `<OFFICE_SSID>` / `<PEER_SSID>` 这种带空格的名字，
#   按空格切 token 会把一个 SSID 拆成 3 个。
#   不剥引号、不做 shell 展开（UI 侧不加引号 ⇒ 两侧一致）。
I_VERB=""; I_RID=""; I_ARG=""
intent_split() {
    I_VERB=""; I_RID=""; I_ARG=""
    case "$1" in
        *' '*) ;;
        *) I_VERB=$1; return 1 ;;
    esac
    I_VERB=${1%% *}
    _rest=${1#* }
    # ⚠️ 第二步必须再判一次有没有空格：`check-now 7` 的 _rest 是 "7"，
    #   直接 `${_rest#* }` **匹配不到空格时会原样返回** ⇒ I_ARG 会错成 "7"。
    case "$_rest" in
        *' '*) I_RID=${_rest%% *}; I_ARG=${_rest#* } ;;
        *)     I_RID=$_rest;        I_ARG="" ;;
    esac
    return 0
}

# 每轮调一次。没有意图时只做一次 `[ -f ]`（shell 内建，0 fork）⇒ 廉价轮开销不变。
intent_poll() {
    # 1) 上一轮执行到一半 guard 被杀了 ⇒ .processing 还在。
    #    写一条 interrupted 结果然后**清掉，不重做**（spec §4.3）：
    #    重做会让 UI 收到两个结果，且 switch 重做没有意义（幂等但白跑一次 DHCP）。
    if [ -f "$INTENT_PROC" ]; then
        _iline=""
        read -r _iline <"$INTENT_PROC" 2>/dev/null
        if intent_split "$_iline"; then _irid=${I_RID:-0}; else _irid=0; fi
        intent_result "$_irid" interrupted "previous execution did not finish"
        rm -f "$INTENT_PROC"
        log "intent: interrupted from previous run ($_iline) -> dropped, not retried"
    fi

    # 2) 没有意图 ⇒ 什么都不做
    [ -f "$INTENT" ] || return 0

    # 3) ⭐ **先原子取走**（TOCTOU，spec §4.3）：同一 tmpfs 内 mv = 原子 rename
    #    ⇒ UI 此刻写的新意图是**另一份文件**，本轮的清理不会误删它。
    #    ⛔ 绝不能「读完最后删 ${INTENT}」—— 那会删掉 UI 刚写的新意图（第二次点击被吞）。
    mv -f "$INTENT" "$INTENT_PROC" 2>/dev/null || return 0
    _line=""
    read -r _line <"$INTENT_PROC" 2>/dev/null

    if ! intent_split "$_line"; then
        intent_result 0 failed "malformed intent"
        rm -f "$INTENT_PROC"
        return 0
    fi
    # req_id = UI 自增正整数（用于把结果对回请求）。坏 id ⇒ 拒绝。
    case "$I_RID" in
        ''|*[!0-9]*|0)
            intent_result "${I_RID:-0}" failed "malformed req_id"
            rm -f "$INTENT_PROC"
            return 0 ;;
    esac

    _verb=$I_VERB; _rid=$I_RID; _arg=$I_ARG
    case "$_verb" in
        switch)
            if [ -z "$_arg" ]; then
                intent_result "$_rid" failed "switch needs an ssid"
            else
                # switch **不受** DHCP_MIN_GAP 约束（换网本来就要重取租约）；
                #   但**同一目标 SSID** 的重复 switch 会被挡 ⇒ deferred（spec §4.3）。
                _since=$(( $(up) - ${last_switch_at:-0} ))
                if [ "${last_switch_ssid:-}" = "$_arg" ] \
                   && [ "$DHCP_MIN_GAP" -gt "$_since" ]; then
                    intent_result "$_rid" deferred \
                        "switch throttled, $((DHCP_MIN_GAP - _since))s to go"
                else
                    do_switch "$_rid" "$_arg"
                fi
            fi ;;
        add-network)
            # 手动添加一个网络（UI 手输 SSID/密码）⇒ 写进 supplicant 的配置再切过去。
            #   写配置的动作**只能**在 guard 这一个执行点做（不变量 2：UI 不碰网络栈）。
            if [ -z "$_arg" ]; then
                intent_result "$_rid" failed "add-network needs an ssid"
            else
                _psk=""
                [ -f "$PWDFILE" ] && _psk=$(cat "$PWDFILE")
                rm -f "$PWDFILE"        # 密码只读这一次 ⇒ 立刻删掉
                if add_network_conf "$_arg" "$_psk"; then
                    do_switch "$_rid" "$_arg"
                else
                    intent_result "$_rid" failed \
                        "could not add \"$_arg\" to the supplicant config"
                fi
            fi ;;
        refresh-lease)
            if [ -n "$_arg" ]; then
                intent_result "$_rid" failed "unexpected arguments"
            else
                # ⛔ 意图**不绕过**限频（spec §4.3 + 不变量 5）：
                #   「立刻」= 下一轮就处理（5s），不是无视 DHCP_MIN_GAP。
                _since=$(( $(up) - ${last_dhcp_at:-0} ))
                if [ "$DHCP_MIN_GAP" -gt "$_since" ]; then
                    intent_result "$_rid" deferred \
                        "refresh-lease throttled, $((DHCP_MIN_GAP - _since))s to go"
                else
                    run_dhcp
                    last_dhcp_at=$(up)
                    last_netid=$(cur_netid)
                    last_ip=$(ipof)
                    log "intent: refresh-lease $_rid -> ip=$(ipof) gw=$(gw)"
                    intent_result "$_rid" ok "refreshed ip=$(ipof) gw=$(gw)"
                    do_full=1
                fi
            fi ;;
        check-now)
            if [ -n "$_arg" ]; then
                intent_result "$_rid" failed "unexpected arguments"
            else
                if link_structured; then _ls=up; else _ls=down; fi
                log "intent: check-now $_rid -> link=$_ls ip=$(ipof) gw=$(gw)"
                intent_result "$_rid" ok "checked link=$_ls ip=$(ipof) gw=$(gw)"
                do_full=1    # 本轮立刻做完整检查，不等 20s 的完整轮节奏
            fi ;;
        *)
            intent_result "$_rid" failed "unknown verb $_verb" ;;
    esac
    rm -f "$INTENT_PROC"
}

# 厂商 stop 脚本匹配不上进程，所以这里自己清：先杀干净，再删 socket
kill_supp() {
    pids=$(supp_pids)
    if [ -n "$pids" ]; then
        log "kill supplicant: $pids"
        kill -9 $pids 2>/dev/null
    fi
    sleep 1
    rm -rf /var/run/wpa_supplicant
}

# v5.1：模式由 wrapper 显式给定 —— 不再靠"15s 内探到 qpe 没有"来猜（评审 S1）。
#   --expect-qpe : 本次开机走厂商链路，Qtopia 会起来 ⇒ 等 qpe + 让位（= v3 语义）
#   --no-qpe     : 本次开机不跑 Qtopia（KOReader 路径）⇒ 立即接管，不空等 120+180s
MODE=expect-qpe
for a in "$@"; do
    case "$a" in
        --no-qpe) MODE=no-qpe ;;
        --expect-qpe) MODE=expect-qpe ;;
    esac
done

# ---------------------------------------------------------------------------
# 离线自检的库入口
# ---------------------------------------------------------------------------
# tools/r7s_guard_check.sh 会 **source** 本文件，用假 /proc 树驱动真函数。
#   为什么必须能这样做：spec §6.1 明确写了「coexist 下不重建」这类判据
#   **不能真机验**（要触发它得删掉 wlan0 —— 那就是切断唯一生命通道，AGENTS.md §0.1）
#   ⇒ 只能用假树跑判定逻辑。而「跑真函数」比「在自检里另写一份模型」强得多：
#   模型只能证明**设计**自洽，证明不了**代码**真的这么判
#   （AGENTS.md §2.2：代码相似 ≠ 逻辑正确）。
#
# ⚠️ 位置很重要：**必须在单实例锁之前**。锁之后会写 /var/run、装 trap、
#   动挂起闸门（: > /user/r7s_wifi_hold）、跑 wait-qpe 与主循环 ——
#   那些是设备上才该跑的东西，source 时必须能"只拿函数与常量、立刻返回"。
if [ "${R7S_GUARD_LIB:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

# 单实例锁：开机 wrapper 与手工启动不会各起一份。
# v5.1 修正：还要确认锁里的 pid **确实是本守护**。pid 会被系统回收给别人，那时
# `kill -0` 成功会让本进程 exit 0，而 wrapper 把 rc=0 当"正常结束"⇒ 监督循环直接
# break ⇒ 设备上再无守护，且不报错。LOCK 落在 /tmp（/var/run 是它的软链）。
if [ -f "$LOCK" ]; then
    lpid=$(cat "$LOCK" 2>/dev/null)
    if [ -n "$lpid" ] && kill -0 "$lpid" 2>/dev/null; then
        case "$(tr '\0' ' ' 2>/dev/null <"/proc/$lpid/cmdline")" in
            *r7s_net_guard*)
                echo "already running (pid $lpid)" >&2
                exit 0
                ;;
        esac
        log "stale lock: pid $lpid alive but is not this guard -> take over"
    fi
fi
echo $$ >"$LOCK"

# v5.7：重启后 /tmp 是空的，闸门天然不存在；但**重新拉起**（wrapper 的监督循环）时
#   上一份闸门可能还在（进程被 kill -9 时 trap 不执行）⇒ 开关不在就必须撤掉，否则设备
#   永不睡、电池放干（对这台设备就是物理风险）。trap 覆盖正常退出 / 被 TERM。
# v5.9 修正：`trap 'action' EXIT INT TERM` 在 TERM 上**只执行 action、不终止进程**
#   （POSIX 语义）⇒ `kill <guard>` 既杀不掉它，又会顺手把闸门撤掉，等于**开着门让它睡**。
#   2026-10-19 07:07 实测：kill 旧实例(1415)后它仍在跑，锁却被新实例改写，两个实例并存。
#   ⇒ 分开写，TERM/INT 显式 exit。
[ -f "$AW" ] || rm -f "$AW_GATE"
trap 'rm -f "$AW_GATE"' EXIT
# v6.0：TERM/INT 必须**非零**退出。wrapper 的监督循环写着 `[ "$rc" = 0 ] && break`，
#   v5.9 的 `exit 0` 等于告诉它"守护正常干完了，别再拉起" ⇒ kill 之后设备上再无守护。
trap 'rm -f "$AW_GATE"; exit 143' INT TERM
keepawake

# v6.19：拉起**运行时看门狗**（`/user/r7s_guard_watchdog.sh`）。
# 为什么必须有（2026-11-17 隔夜尸检，SPEC 第 60 条）：深睡后设备异常醒来，
#   guard **活着但卡住**（全程零日志）⇒ 网络空了 11.5 h ⇒ 耗光电 ⇒ 只能人到现场。
#   而 guard 是唯一的自动修复者 ⇒ 它卡住 = 没人兜底 ⇒ 这里补「有人看着修复者」这一环。
# 为什么由 guard 拉（而不是改 /opt/script/startqpe）：
#   ① 生命周期跟着 guard 走 —— guard 死 ⇒ wrapper 的监督循环重拉它 ⇒ 它再拉看门狗
#      ⇒ 始终只有一个看门狗；
#   ② /opt/script/startqpe 是**开机引导链**，改动要重启才生效（AGENTS §3.4），
#      而 guard 的改动只需杀进程让监督循环重拉 ⇒ 开发期代价小得多。
# 幂等：看门狗自己有单实例锁（/var/run/r7s_guard_watch.pid）⇒ 重复拉起无害。
if [ -x /user/r7s_guard_watchdog.sh ]; then
    setsid /user/r7s_guard_watchdog.sh >/dev/null 2>&1 &
fi

# v6.22：拉起**唤醒取证助手**（`/user/r7s_wake_forensics.sh`）。
# 为什么由 guard 拉（而不是手起）：guard 是开机链里唯一的自动重拉者
#   （wrapper 的监督循环）⇒ 设备重启后取证助手仍在 ⇒ 下一轮深睡的
#   「自己醒了」的唤醒源不会漏抓。
# ⛔ 它只读设备状态、只往 /tmp 写 ⇒ 不会影响挂起/网络行为。
if [ -x /user/r7s_wake_forensics.sh ]; then
    setsid /user/r7s_wake_forensics.sh >/dev/null 2>&1 &
fi

# v5.5：**声明链路所有权**。`/opt/script/disablewifi` 头部已加补丁：
#   看到这个文件 + 锁里的 pid 还活着 ⇒ 只记一行日志、不执行 ifconfig down / rmmod。
#   为什么必须这样做：Qtopia 只在它自己认为「未连接」时才拆网卡（实测：用户在
#   Qtopia 里连上之后 20+ 分钟没有一次 `no wlan0`），而我们建的链路它认为"不是它建的"
#   ⇒ 周期性拆掉 ⇒ 我们重建 ⇒ 它再拆。这条争抢是本项目历次掉线的总根源。
#   锁里的 pid 已死时补丁会自动失效（不会把 WiFi 永久锁死）。
: > /user/r7s_wifi_hold

# v6.4：记住**启动时**的网络身份。
#   为什么要在启动时就记：主循环里的判据是「网络身份变了」，
#   而第一次读到身份时它**已经**是当前这张网了 —— 如果那时才建基线，
#   就分不清「刚启动」和「刚换网」⇒ 第一次换网会漏掉（基线是在换网之后才建的）。
#   ⇒ 启动时立刻取一次身份作为基线，之后每次变的就是真变化。
#   拿不到身份（还没关联上）时留空 ⇒ 主循环第一次拿到身份时只建基线、不触发重跑。
last_netid=$(cur_netid)
# v6.5：上一次"重取租约"的 uptime。0 = 还没重取过 ⇒ 第一次身份变化不会被限频挡住。
last_dhcp_at=0
# v6.9：上一次「意图通道 switch」的目标 SSID 与时间（同一目标重复 switch 的限频依据）。
last_switch_ssid=""
last_switch_at=0
# v6.6：跟 `last_netid` 配套的 **IP**（上一个身份对应的那个）。
#   它是判据的**参照系** —— 检测瞬间的 IP 可能已经被别人（Qtopia 的 wifi 服务）
#   换掉了，拿它当"旧 IP"会把「这次 DHCP 没换 IP」误判成「旧 IP 还留着」。
last_ip=$(ipof)
[ -n "$last_netid" ] && log "baseline network: $last_netid (ssid=$(cur_ssid), ip=$last_ip gw=$(gw))"

# v5.1：模式来自 wrapper（见上）。厂商路径**沿用 v3 语义**：
#   「等 qpe ≤120s（提前出现就提前结束）+ 让位 ≤180s」——只有这样才能保证
#   Qtopia 的 WiFi 服务初始化 wlan0 时我们不插手（2026-10-17 的教训）。
waited=0
found=0
wtick=0
if [ "$MODE" = expect-qpe ]; then
    while [ $waited -lt 120 ]; do
        for p in /proc/[0-9]*; do
            if [ "$(cat "$p/comm" 2>/dev/null)" = "qpe" ]; then
                found=1
                break
            fi
        done
        [ $found = 1 ] && break
        # 等 qpe 的这段也必须刷新 status（评审 S3 的另一半，v5.1 漏了）：
        # 回滚看门狗的判据是「status 新鲜度」，而这段最长 120s 不写 —— 万一 qpe
        # 迟迟不来（正是 E-1b 要测的场景），看门狗会误判「守护已死」并回滚一个
        # **完全正常**的 guard。每 5 轮 = 10s 一次：够新鲜，又不像每 2s 那样刷 flash。
        keepawake
        wtick=$((wtick + 1))
        [ $((wtick % 5)) -eq 0 ] && snapshot wait-qpe
        sleep 2
        waited=$((waited + 2))
    done
    if [ $found = 1 ]; then
        log "guard start: mode=expect-qpe, qpe seen in ${waited}s -> yield to Qtopia wifi service"
    else
        log "guard start: mode=expect-qpe, qpe not seen in ${waited}s -> yield anyway"
    fi

    # ---- 开机让位（v5.3 重写：出发点 = 无人值守下重启后必须自动有网）----
    #
    # 为什么要让位：2026-10-17 实测，guard 抢先 insmod 出来的 wlan0 会被 Qtopia 的
    #   WiFi 服务撤掉，udhcpc 报 "SIOCGIFINDEX: No such device"，之后进入退避，
    #   表现是「开机 WiFi 一直不连，必须手动打开」。**这个教训仍然有效，不能删。**
    #
    # 但旧实现把让位拉得**太长**，与出发点直接冲突：
    #   ① 原厂开机**本来就不联网**（startqpe_guowen_v6 的 check_mac() 只在 mac.txt
    #      不存在时 ins_wifi_mod，本机存在 ⇒ 永不执行；脚本里 run_wpa_supplicant /
    #      dhcp.sh 出现 0 次）。所以「等 Qtopia 来建链」等的是**不会发生的事**。
    #   ② 冷启动实测让位期耗了 **827 秒**（2026-10-18 21:26 那次），期间设备无网络、
    #      telnet 同断 —— 对「无人值守」而言这段空窗就是故障本身。
    #
    # v5.3 的取舍：**让位从「固定时长」改成「观察到 Qtopia 真的在建链就避让，否则立刻接管」**。
    #   判据用**已有证据**：Qtopia 侧真正会做的动作是 run_wpa_supplicant（libwifi.so 的
    #   WifiAdapter::enable 里有它）。所以让位期内只要**看到 supplicant 出现且 wlan0 在**，
    #   就认为 Qtopia 正在接管，继续让位；**看不到就只等一个很短的固定窗口**（GRACE_CAP）
    #   然后接管。这样既保留「不与 Qtopia 硬抢」，又不白等十几分钟。
    #
    # GRACE_CAP 默认 30s：足够 Qtopia 的 wifi 服务起进程，又不至于让开机空窗过长。
    # 若日后实测 Qtopia 建链需要更久，只调这一个数字即可（不必改逻辑）。
    # v5.5：gstart/grace 全部以 /proc/uptime 为准（墙钟在开机窗口内会被改写）
    gstart=$(up)
    grace=0
    grace_ok=0
    while [ "$grace" -lt "$GRACE_CAP" ]; do
        keepawake          # v5.6：让位期就举锁，别等接管
        snapshot yield
        if healthy; then
            log "boot grace: healthy after ${grace}s (uptime), hands off"
            grace_ok=1
            break
        fi
        # v5.3：**看到 Qtopia 真的在建链**（wlan0 在 + supplicant 已起）才继续让位；
        #   否则这 30 秒就是纯浪费 —— 原厂开机本来就不联网（§0.2）。
        #   注意 qtopia 起来时它自己还没 insmod，所以 wlan0 通常不在；
        #   我们抢先 insmod 后它再起 supplicant，就会命中这个分支让位给它。
        if [ -d "/sys/class/net/$IFACE" ] && [ "$(suppn)" -gt 0 ]; then
            log "boot grace: qtopia is building the link (supp=$(suppn)), still yielding"
            sleep 5
            grace=$(( $(up) - gstart ))
            continue
        fi
        sleep 10
        grace=$(( $(up) - gstart ))
    done
    [ "$grace_ok" = 0 ] && log "boot grace exhausted (${grace}s, uptime), taking over now"
else
    log "guard start: mode=no-qpe -> take over immediately (no Qtopia this boot)"
fi

state=""
fail=0
tick=0
# v6.2：统计 Qtopia 杀 supplicant 的次数（"从有到无"记一次）。
#   had_supp  = 上次检查时 supplicant 还在不在（1/0）
#   supp_kills= 累计被杀的次数
had_supp=0
supp_kills=0
# v6.3：连续 ping 失败的起始 uptime（0 = 当前没有连续失败）；窄规则自愈次数。
pfail_since=0
supp_heals=0
# v6.1：idle_watch 是生命线的眼睛（挂起/电源/GATE 证据）。它原先靠手工起，
#   重启就没了，于是"挂没挂"只能靠猜。这里由 guard 托管。
#   ⚠️ 上轮的实现插在循环末尾 `sleep 10` 之前 —— 而 healthy 快路径是
#   `sleep 5; continue`，**永远走不到那里**，实测 respawn 计数 0、观察器一直是死的。
#   现在改成循环顶部每 12 个 tick（≈60s）检查一次，任何 continue 都跳不过。
ensure_watch() {
    [ -f "$WATCH_SH" ] || return 0
    for _p in /proc/[0-9]*; do
        case "$(tr "\0" " " 2>/dev/null <"$_p/cmdline")" in
            *r7s_idle_watch*) return 0;;
        esac
    done
    setsid /bin/sh "$WATCH_SH" >/dev/null 2>&1 &
    log "idle_watch respawned (was missing)"
}

# v6.18：墙钟校准 —— 设备没有可持久化的 RTC，开机纪元是陈旧的（2017-06-08）。
#   见 build/r7s/r7s_time_sync.sh 头部注释（成因、可用校时源、+8h 坑）。
#
#   为什么由 guard 叫：guard 是**唯一知道「网通了」的角色**（它管链路与租约），
#   而校时源在公网 ⇒ 只有链路真的通才谈得上校时。
#   ⛔ 为什么后台跑：一次 wget 最长 8s；guard 的廉价轮每 5s 一次，
#     阻塞它就等于把自愈节奏拖慢 ⇒ 一律 setsid 甩到后台。
#   限频 30 分钟：脚本自己还会判偏差（小于 5 分钟就不动手），
#     这里限频是为了别每次健康检查都去发一个 HTTP 请求。
TIME_SYNC_SH=/user/r7s_time_sync.sh
TIME_SYNC_GAP=1800
time_sync_tick() {
    [ -x "$TIME_SYNC_SH" ] || return 0
    _tsu=$(up)
    if [ -n "${last_time_sync_at:-}" ] && [ $(( _tsu - last_time_sync_at )) -lt "$TIME_SYNC_GAP" ]; then
        return 0
    fi
    last_time_sync_at=$_tsu
    setsid /bin/sh "$TIME_SYNC_SH" >/dev/null 2>&1 &
}

while true; do
    tick=$((tick + 1))
    keepawake
    # v6.17：电源遥测（每 30s 一次；变化立刻记，5 分钟记一次全量）
    [ $((tick % 6)) -eq 1 ] && power_telemetry
    [ $((tick % 12)) -eq 1 ] && ensure_watch
    # v6.18：日志轮转（≈60 s 一次）。放在循环顶部 ⇒ **所有 continue 快路径都跳不过**。
    [ $((tick % LOG_ROTATE_EVERY_TICKS)) -eq 1 ] && rotate_log
    do_full=0
    [ $((tick % 4)) -eq 0 ] && do_full=1
    # v6.0：闸门刚翻转 ⇒ 立刻验链（电源沿之后 WiFi 很可能已经被厂商拆掉）
    if [ "$aw_edge" = 1 ]; then
        aw_edge=0
        do_full=1
    fi

    # 廉价轮（每 5s，0 fork）：看两件事 ——
    #   a) wlan0 这个设备还在不在（Qtopia 的 WiFi 服务撤掉的就是设备本身）；
    #   b) flags 的 IFF_UP 位还是不是 1（原厂 disablewifi 是**先 ifconfig down、
    #      后 rm_wifi_mod**；down 之后设备节点仍在，只看 (a) 会漏掉这一段）。
    # 两个判据都用 shell 内建（`[ -d ]`、`read`）⇒ 仍然 0 fork。
    # 不用 carrier 当判据：它在"开着但未关联"时也是 0，会把正常的未关联态
    # 每 5s 误判成故障并触发完整检查。
    # v6.8：每一轮都更新「Qtopia 在不在 / 在不在管网络」与活动证据。
    #   放在廉价轮（每 5s）里，且**不在** healthy 分支里 ——
    #   链路坏的时候恰恰最需要这个判据，而 healthy 分支那时根本进不去。
    #   代价：一次 /proc 全表扫描（零 fork，只用 read + case）。
    probe_qtopia

    # v6.20：深睡保持闸门 —— 睡眠期**故意**让网络断着 ⇒ 不重建链路。
    #   ⚠ 仍要按正常节奏刷新 status：运行时看门狗判的是 status 的 mtime
    #     ⇒ 不刷新 ⇒ 它会以为 guard 卡死 ⇒ **它会把 guard 杀掉**（反而害了自愈）。
    #   ⚠ 刷新节奏跟完整轮一致（每 4 轮 = 20 s）：`/user` 是正在变坏的 eMMC
    #     （写一次 ≈1 s）⇒ 不该每 5 s 就写一次。
    # ★ 「刚睡醒」判据：uptime 跳变 ⇒ 设备睡过（BOOTTIME 含挂起 ⇒ 睡多久都跳）
    #   ⇒ 打开「刚睡醒宽限窗口」：窗口内「闸门文件还在」就算数
    #     （见 `deepsleep_hold_active` 的注释：否则刚醒那一轮网络就回来了）。
    _up_now=$(up)
    _up_prev=${_up_prev:-0}
    if suspend_gap_detected "$_up_now" "$_up_prev"; then
        _wake_grace_until=$((_up_now + WAKE_GRACE_SEC))
        log "suspend detected (uptime jump $((_up_now - _up_prev))s) -> wake grace ${WAKE_GRACE_SEC}s"
    fi
    [ -n "$_up_now" ] && _up_prev=$_up_now
    hold_ticks=${hold_ticks:-0}
    if deepsleep_hold_active; then
        hold_ticks=$((hold_ticks + 1))
        if [ "${hold_logged:-0}" != 1 ]; then
            log "deep-sleep hold active -> NOT rebuilding the link (network stays down on purpose)"
            hold_logged=1
        fi
        [ $((hold_ticks % 4)) -eq 1 ] && snapshot deep-hold
        sleep 5
        continue
    fi
    if [ "${hold_logged:-0}" = 1 ]; then
        log "deep-sleep hold released or expired -> normal self-healing resumes"
        hold_logged=0
    fi
    hold_ticks=0

    # v6.9（P2）：意图通道 —— 每轮都轮询（5s 粒度）。
    #   放在**廉价轮**（do_full 短路之前），否则「立刻」会退化成 20s 粒度。
    #   没有意图时只做一次 `[ -f ]`（内建，0 fork）。
    #   它可能在 check-now 里把 do_full 置 1 ⇒ 下面的短路会跳过 ⇒ 本元立刻完整检查。
    intent_poll

    if [ ! -d "$SYS_NET/$IFACE" ]; then
        # v6.8：**先让位，再重建**。
        #   guard 自己从不拆 wlan0 ⇒ 它消失必然是外部（Qtopia）动的
        #   ⇒ 给它 5–10s 自己建链（看到进展才延长到 60s）；
        #   而「开机首次」不等待（保住冷启动 up=≤25s）。
        # ⛔ 判据是 **$YIELD_VERDICT**（takeover | recovered），**不是 yield_window
        #   的返回值** —— 第一版用返回值，语义在这两行写反了 ⇒ 冷启动时 guard
        #   永远不重建 ⇒ wlan0 起不来 ⇒ 设备 20 分钟没网（2026-10-22 真机）。
        yield_window
        if [ "$YIELD_VERDICT" = recovered ]; then
            log "no $IFACE but Qtopia brought the link back -> no rebuild needed"
            do_full=1
        else
            log "no $IFACE -> ins_wifi_mod + bring up link NOW"
            # v5.4（2026-10-18 22:14 冷启动实测后修）—— **这里曾经被改错过**。
            #   v5.2 把建链挂在「ins_wifi_mod 返回非零」上，理由是「返回非零 ⇒ 模块可能
            #   已经装上了」。**那个条件是错的**：ins_wifi_mod **只装模块，从来不建链**
            #   （读它全文：insmod + ifconfig up + 存 MAC，没有 supplicant、没有 dhcp）。
            #   ⇒ 返回 0 也一样没有链路。实测代价：22:24/22:27/22:32 三次 insmod 全返回 0，
            #   设备每次都只到 carrier=1、supp=0 就停住，直到人工连上才恢复。
            #   v3 的写法（insmod 之后**直接**建链）本来就是对的，是我改坏的。
            #   判据应是「链路通不通」，不是「insmod 成功不成功」。
            /opt/script/ins_wifi_mod >>"$LOG" 2>&1
            start_vendor      # insmod 后**立刻**起 supplicant，不等下一轮
            run_dhcp
            sleep 5           # 给模块一点时间起 carrier，免得紧接着的完整轮白跑
            do_full=1         # 刚建过链，本轮立刻做完整检查
        fi
    elif read -r fl <"$SYS_NET/$IFACE/flags" && [ -n "$fl" ]; then
        if [ $((fl & 1)) -eq 0 ]; then
            # v6.8：接口 down 同理先让位 —— 那也是外部动的
            #   （原厂 disablewifi 是「先 ifconfig down、后 rm_wifi_mod」）。
            yield_window
            if [ "$YIELD_VERDICT" = recovered ]; then
                log "$IFACE is down but Qtopia brought it back -> no rebuild needed"
                do_full=1
            else
                log "$IFACE is down (flags=$fl) -> ins_wifi_mod + bring up link"
                # v5.4 同上：原厂 disablewifi 是「先 ifconfig down、后 rm_wifi_mod」，
                #   停在 down 那一段时 insmod 无意义，直接重建链。
                /opt/script/ins_wifi_mod >>"$LOG" 2>&1
                start_vendor
                run_dhcp
                sleep 5
                do_full=1
            fi
        fi
    else
        log "cannot read $IFACE/flags -> full check"
        do_full=1
    fi

    # 完整检查（ifconfig + 扫 /proc + ping 网关，都贵）每 4 轮 = 20s 一次，
    # 与改动前节奏完全一致 ⇒ 稳态的 CPU / 射频开销没有增加。
    if [ "$do_full" = 0 ]; then
        sleep 5
        continue
    fi

    # v6.8：租约边沿 —— 接口 IP 变了，且**不是** guard 自己跑的 DHCP
    #   ⇒ 说明是 Qtopia 自己重取了租约（它在动网络）。
    #   放在完整轮、且在 healthy 分支**之外**：与 v6.2 同理 ——
    #   链路一坏就进不到 healthy 分支，而「旧 IP 残留」恰恰在坏的时候最要紧。
    #   放在这里而不是廉价轮：读 IP 要 ifconfig+sed+head（3 次 fork），
    #   廉价轮必须保持 0 fork（spec §3.2.3）。20s 的粒度对 30s 的窗口够用。
    _lip=$(ipof)
    if [ -n "$_lip" ] && [ -n "$p1_last_ip" ] && [ "$_lip" != "$p1_last_ip" ] \
       && [ "${dhcp_by_us:-0}" = 0 ]; then
        last_lease_event_at=$(up)
        log "activity: interface ip changed by another actor ($p1_last_ip -> $_lip)"
    fi
    p1_last_ip=$_lip

    # v6.16：采样接口收发计数（**每轮完整检查一次**，20 秒一次）。
    #   放在 healthy 分支**之外**：与 v6.8 的租约边沿同一个理由 ——
    #   链路一坏就进不到 healthy 分支，而「到底还有没有流量」恰恰在坏的时候最要紧。
    #   ⚠️ 采样必须在 snapshot_ping **之前**完成：本轮的判定要用「这一轮里 rx 有没有长」
    #     （那是 v6.16 的否决器），而 ping 是本轮之后才跑的。
    ctr_sample
    #   记一条诊断：tx 冻结（网卡根本没在发包）比 ping 失败更能说明「网卡层死了」。
    #   只在**从"动过"变成"不动了"的那一轮**记一次，避免每 20 秒刷屏。
    if [ "${ctr_tx_idle:-0}" -ge "$CNT_IDLE_S" ] && [ "${ctr_tx_idle_warned:-0}" != 1 ]; then
        ctr_tx_idle_warned=1
        log "counter: tx frozen for ${ctr_tx_idle}s (rx_delta=${ctr_rx_delta} tx_delta=${ctr_tx_delta} rx_seen=${ctr_rx_seen}) -> the NIC is not sending at all (not an ICMP-layer problem)"
    elif [ "${ctr_tx_delta:-0}" -gt 0 ]; then
        ctr_tx_idle_warned=0
    fi

    if healthy; then
        [ "$state" = ok ] || log "healthy: ip=$(ipof) gw=$(gw) supp=$(suppn)"
        state=ok
        fail=0
        # v6.8：**本次开机建过链了**。
        #   这是让位窗口的第一道闸：开机首次（从未 healthy 过）⇒ 立即接管，
        #   不等待 ⇒ 冷启动的 up=≤25s 才不会退化成 up=85s（spec §5.1 指标 1/2）。
        boot_link_built=1

        # 跨重启熔断：把「本次开机建过链 / 稳住了」落盘，给 wrapper 读。
        # 放在 healthy 分支里 ⇒ 判据与 healthy() 完全同一个定义（L1），不引入第二套。
        fuse_healthy

        # v6.18：墙钟校准（网络依赖）。
        #   放在 healthy 分支 ⇒ 只有链路真的通时才可能校时（校时源在公网）。
        #   不在这里同步等它 ⇒ 走后台（time_sync_tick 内部 setsid）。
        time_sync_tick

        # v6.4：SSID 变了 ⇒ 重新取租约（**这是"界面显示旧网段 IP"的修复点**）。
        #
        # 现象（2026-10-22）：连上新的 WiFi 后，Qtopia 网络设置里显示的还是
        # **上一张网**的 IP（例如公司热点 192.168.2.214，而实际已在 192.168.1.x）。
        # 根因链：
        #   1) 换网时 IP 必须是**新 DHCP 租约**，而旧租约只有在
        #      `disablewifi`（`ifconfig down` → `rm_wifi_mod` → udhcpc 重来）里才会被覆盖；
        #   2) 我们为了保生命通道**拦住了整个 `disablewifi`** ⇒ 旧 IP 一直留在接口上；
        #   3) Qtopia 的 `getIPAddress` 用 `ioctl(SIOCGIFADDR)` 问接口 ⇒ 拿到的还是旧地址。
        # ⇒ 所以**换网之后必须由 guard 主动重跑一次 DHCP**，把租约换成新网的。
        #
        # 为什么在 healthy 分支里做：链路是好的（L1 全绿）只是**旧网**的链路好，
        #   它不代表新网的租约已拿到。v6.2 把健康判据收敛到 L1 之后，
        #   "IP 属于哪张网"这件事**根本不在判据里** ⇒ 必须在这里单独看 SSID。
        #
        # 为什么用 SSID 而不是「IP 与网关不同段」：
        #   DHCP 给的地址可以合法地与网关不同段；而且两张网前三段相同时无法区分。
        #   SSID 是**确定变了**的信号。
        #
        # 为什么跑 DHCP 而不是拆网卡重建：
        #   `ifconfig down` + `rmmod bcmdhd` 会切掉唯一生命通道（AGENTS.md §0.1）。
        #   `udhcpc` 只是重发 DHCP 握手、拿到新租约并覆盖接口上的旧地址 ——
        #   `dhcpc.rc` 的 `bound` 分支会 `ifconfig $interface $ip ...`，
        #   **这一步就把旧 IP 冲掉了**，全程不碰网卡的存在性。
        #   代价：`dhcpc.rc` 会先 `deleting routers` 再装回 ⇒ 路由抖一下（毫秒级），
        #   而 Qtopia 的 `WifiDog::checkApAvailable()` 判据恰好是「默认路由在不在」
        #   ⇒ 这正是 v6.2 拼命避免的触发源。
        #   ⇒ **只在网络身份真的变了的那一轮跑一次**（不是每轮），
        #   且**跑完立刻验证租约是否真换了** —— 拿不到新租约就把旧的留着，不反复重试。
        #
        # v6.5：加限频（DHCP_MIN_GAP）。Qtopia 切网会来回振荡（实测 10:41–11:01 切了 6 次），
        #   每次都跑 dhcp.sh ⇒ 每次都 `deleting routers` ⇒ 路由抖 ⇒ 喂 Qtopia 的 WifiDog。
        #   ⇒ 身份变了但距上次重取不足 gap ⇒ **这次跳过**（且**不更新 last_netid**），
        #     这样 gap 一到仍会判定为"变化"并补跑一次 —— 不会把这次换网彻底漏掉。
        netid=$(cur_netid)
        if [ -n "$netid" ] && [ -n "${last_netid:-}" ] && [ "$netid" != "$last_netid" ]; then
            oldip=$(ipof)
            previp=${last_ip:-}
            # v6.6：**IP 已经被人换掉了 ⇒ 租约不是旧的 ⇒ 不用再跑 DHCP。**
            #   场景（真机 2026-10-22 13:44）：Qtopia 的 wifi 服务在切网后**自己**
            #   跑了 dhcp.sh ⇒ guard 这一轮看到时，接口上早就是新网的地址了。
            #   这时再跑一次 dhcp.sh 只会 `deleting routers` 抖一下路由
            #   ⇒ 正是 v6.2 拼命要避免的触发源 ⇒ **跳过**，只更新身份。
            if [ -n "$oldip" ] && [ -n "$previp" ] && [ "$oldip" != "$previp" ]; then
                log "network changed: ${last_netid} -> ${netid} (ssid=$(cur_ssid)): lease already refreshed by another actor (${previp} -> ${oldip}) -> skip re-acquire"
                last_netid=$netid
                last_ip=$oldip
                gap_warned=""
            else
            _since=$(( $(up) - ${last_dhcp_at:-0} ))
            if [ "$_since" -lt "$DHCP_MIN_GAP" ]; then
                if [ "${gap_warned:-}" != "$netid" ]; then
                    log "network changed: ${last_netid} -> ${netid} but only ${_since}s since last re-acquire (<${DHCP_MIN_GAP}s) -> deferred"
                    gap_warned=$netid
                fi
            else
            log "network changed: ${last_netid} -> ${netid} (ssid=$(cur_ssid), ip was ${oldip:-none}) -> re-acquire lease"
            run_dhcp
            sleep 4
            # ⚠️ 判据必须是「**租约换过了**」，不能只是「L1 还齐」——
            #   旧租约也满足 L1（carrier + IPv4 + 默认路由 全在）！
            #   `dhcp.sh` 用 udhcpc 的 `-n`（拿不到就退出、不续约），
            #   所以握手失败时**旧 IP 会原封不动留在接口上** ⇒ L1 照样全绿
            #   ⇒ 用 L1 判会误报"成功"，然后就再也重试不了（旧 IP 永远显示）。
            #   真正的判据：**/24 网段变了**（前三段不同）。
            #   ⚠️ 比较单位必须是**三段**不是两段：192.168.2.214 与 192.168.1.8
            #   的前两段都是 192.168 ⇒ 用两段比会永远判"没换"（这个坑踩过）。
            # v6.6：参照系是 **previp**（上一个身份对应的 IP），不是 oldip ——
            #   oldip 可能已经被别人换掉了，拿它比会永远判"没换"。
            newip=$(ipof)
            oldpfx=$(echo "${previp:-${oldip:-}}" | cut -d. -f1-3)
            newpfx=$(echo "$newip" | cut -d. -f1-3)
            if [ -n "$newip" ] && [ -n "$oldpfx" ] && [ "$newpfx" != "$oldpfx" ]; then
                log "lease re-acquired: ip ${previp:-${oldip:-none}} -> $newip gw=$(gw) (${netid})"
            else
                log "lease NOT switched (ip was ${previp:-${oldip:-none}}, now ${newip:-none}) -> old IP still on interface"
            fi
            last_netid=$netid
            last_ip=$newip
            last_dhcp_at=$(up)
            gap_warned=""
            fi
            fi
        elif [ -n "$netid" ]; then
            last_ip=$(ipof)
            # v6.7：**第一次**拿到身份时把基线记下来。
            #   启动那一刻通常还没关联上（链路是 guard 自己建的）⇒ 启动时的基线行是空的
            #   ⇒ 这里补记一次（只此一次，不刷屏），好让后面换网时有可对照的基线。
            [ -z "${last_netid:-}" ] && log "baseline network: $netid (ssid=$(cur_ssid), ip=$last_ip gw=$(gw))"
            last_netid=$netid
        fi

        # v6.3 窄规则：supplicant 已死 **且** ping 连续失败超过 PFAIL_HEAL_S
        #   ⇒ 只重新关联 supplicant。IP/租约/默认路由都还有效（00:03:58 人工恢复
        #   实测：Qtopia 重开开关时只重起了 supplicant，dhcp 都没跑），
        #   缺的只是 802.11 层的密钥续期。**不跑 dhcp、不动 ifconfig、不 kill_supp。**
        #   两个条件必须同时成立，理由见头部 v6.3。
        if ! snapshot_ping; then
            # v6.16：⭐ **计数否决器**（counter veto）—— 在窄规则动手**之前**问一句
            #   「网卡到底还在不在收帧？」
            #
            #   为什么需要它（这是 v6.16 唯一的动作性改动）：
            #     v6.3 窄规则的两个条件是「supp 死了」+「ping 连续失败 120 秒」。
            #     但 ping **只测 ICMP 层**、而且**会骗人**（AGENTS.md §0.2 第 6 条：
            #     实测最长连续 60 秒不可达而 telnet 正常；AP/网关过滤或限速 ICMP
            #     时会更长）。⇒ 一次「ICMP 不通 + supp 死」就可能让 guard 动手，
            #     而动手 = 重起 supplicant = **跑 DHCP ⇒ 路由抖一下**
            #     ⇒ Qtopia 的 WifiDog 判据恰好是「默认路由在不在」
            #     ⇒ **我们的重建动作本身可能正是下一次拆链的触发源**（SPEC §3.2.3）。
            #   ⇒ 而 rx_bytes 在增长 = **网络上真的有东西到达了本机**
            #     ⇒ 射频通路是通的 ⇒ 失败只发生在 ICMP 层
            #     ⇒ **这时候动手的代价比不动的代价大** ⇒ 否决。
            #
            #   ⚠️ 为什么只否决、不新增触发：
            #     「计数冻结 ⇒ 动手」这个动作没有真机证据（设备不在身边，
            #     且制造「网卡死了但 carrier 还是 1」必然切断生命通道）
            #     ⇒ 代价是动网卡，违反 AGENTS.md §0.1 ⇒ 不做（见头部 v6.16）。
            #   ⇒ v6.16 的动作性改动 = **只减动作，不加动作** ⇒ 风险面只会变小。
            #
            #   判据的边界（必须说清，否则会被误当成「链路活」的证明）：
            #     rx 在长 ⇒ **收到了帧** ⇒ 射频链路确实通。
            #     但它**不能**证明「到网关的 ICMP 通」—— 那正是 ping 在问的事。
            #     所以两者是互补的，不是替代关系。
            if ctr_link_alive; then
                log "ping failing but NIC is still receiving frames (rx_delta=${ctr_rx_delta}B) -> ICMP-layer problem only, NOT touching the link"
                # ⛔ 不清 pfail_since：ping 确实还在失败，继续计时；
                #   但只要 rx 还在长，下一轮就还会被否决 ⇒ 不会动手。
                #   （不清它是为了让日志里的 pfail 仍然如实反映 ICMP 失败时长。）
            elif [ "$(suppn)" -eq 0 ] \
               && [ $(( $(up) - ${pfail_since:-0} )) -ge "$PFAIL_HEAL_S" ]; then
                log "stale association: supplicant dead and ping failing for $(( $(up) - ${pfail_since:-0} ))s -> start supplicant only (no dhcp, no rebuild)"
                start_vendor
                pfail_since=0
                supp_heals=$((supp_heals + 1))
            fi
        fi
        # v6.2：**统计 Qtopia 杀 supplicant 的次数**。
        #   链路健在但 supplicant 进程没了 —— 这正是 Qtopia 拆链留下的痕迹。
        #   只在**从有到无的那一刻**记一次（避免每 20s 重复记同一件事）。
        #   这是判断"C 路线（掐掉触发源）有没有用"的唯一数据来源。
        #
        #   ⚠️ had_supp 必须在每次检查后**同步成当前值**，
        #      不能只置 1 不复位 —— 否则一旦见过一次 supplicant>0，
        #      之后每个 tick 都会重复记同一次死亡（实测 22:20–22:26 记了 20 次，
        #      实际只发生过 1 次）。计数必须是**边沿**，不是**电平**。
        # v6.3：supp_now 在**自愈之后**取 —— 刚被 start_vendor 拉起来的新进程
        #   不该被记成"又被杀了一次"。
        supp_now=$(suppn)
        if [ "$supp_now" -eq 0 ] && [ "$had_supp" = 1 ]; then
            log "supplicant gone but link intact (ip=$(ipof) gw=$(gw)) -> not rebuilding"
            supp_kills=$((supp_kills + 1))
        fi
        # POSIX sh（busybox ash）没有 `?:` 三元运算符，只能用 if/else。
        if [ "$supp_now" -gt 0 ]; then had_supp=1; else had_supp=0; fi
        snapshot healthy
        sleep 5
        continue
    fi

    state=bad
    # v6.3：L1 不齐 ⇒ "L1 绿但 ping 失败"这个计时窗口结束，重置。
    #   否则恢复健康后，会把断链前的失败时长算进新窗口，提前触发自愈。
    pfail_since=0
    # v6.2：走到这里就说明 **L1 不齐**（carrier / IPv4 / 默认路由 缺一）⇒ 链路真的坏了。
    #   这里不补 ping —— L1 已经不齐时，ping 结果不改变结论（要修），
    #   而原版多打的那一次 ping（最坏 +4s）正好压在"掉→恢复"这条最要快的路径上。
    log "unhealthy: carrier=$(cat "$SYS_NET/$IFACE/carrier" 2>/dev/null) ip=$(ipof) supp=$(suppn) gw=$(gw)"
    snapshot unhealthy

    # v6.8：coexist 模式下**先给一个短窗口**（spec §3.2.2 的模式表 ②：
    #   「链接**真的**坏了（L1 坏且超阈值）才介入」）。
    #   Qtopia 在场时它可能正在建链 ⇒ L1 刚不齐不等于链路真坏。
    #   solo / coexist(disabled) ⇒ 立刻介入（现状不变）。
    # ⛔ 判据是 **$GRACE_VERDICT**（intervene | recovered），不是返回值（同上）。
    coexist_grace
    if [ "$GRACE_VERDICT" = recovered ]; then
        # 等待期间自己好了 ⇒ 不介入
        state=ok
        fail=0
        snapshot healthy
        sleep 5
        continue
    fi

    # v6.2：重建流程**只在 L1 不齐时**才跑（原样保留 v6.1 的动作序列）。
    #   v6.1 在这里无条件 `if [ "$(suppn)" -eq 0 ]; then start_vendor; fi` + `run_dhcp`，
    #   而 suppn 是 Qtopia 隔几十秒就杀一次的**假信号** ⇒ 每被杀一次就重建一次，
    #   每次重建的 udhcpc 都会先删默认路由再装回 ⇒ 路由抖一下 ⇒
    #   而 Qtopia 的 WifiDog 判"网络坏不坏"看的正是默认路由 ⇒ **自激循环**。
    #   实测代价：net.log 里 `start supplicant` 累计 73 次，每轮约 13 秒。
    #
    #   v6.2 把"supplicant 没了但链路还在"这个情况**提前挡在 healthy() 里**了
    #   （L1 齐 ⇒ healthy ⇒ 直接 continue，永远走不到这里）⇒ 这里只剩真断链。
    if [ "$(suppn)" -eq 0 ]; then
        start_vendor
    fi
    run_dhcp
    sleep 4

    # v6.2：用 L1（结构层）判恢复，**不用 ping**。
    #   原来的 `have_link` 是 ping 网关，而 ping 在这台机器上会骗人
    #   （AGENTS.md §0.2 第 6 条：373 秒里 42 次不可达，最长连续 60 秒，
    #    同期 telnet 是通的）⇒ 一次 ICMP 丢包就会被当成"没恢复"，
    #    白等一轮、再累一次 fail。
    if link_structured; then
        log "recovered: ip=$(ipof)"
        state=ok
        fail=0
        snapshot healthy
        sleep 5
        continue
    fi

    fail=$((fail + 1))
    log "still down (fail=$fail)"

    # 连续三轮不通才做破坏性动作，且动手前再确认一次（避免 WiFi 瞬时抖动误杀）
    if [ $fail -ge 3 ]; then
        if link_structured; then
            log "link came back before force -> skip"
        else
            log "force reassociate"
            kill_supp
            start_vendor
            run_dhcp
        fi
        fail=0
    fi

    sleep 10
done
