# R7s 设备事实速查（SPEC）

> **定位**：AGENTS.md 的**参考篇**。AGENTS.md 只留「规则 + 路由表 + 指针」，本文件存**设备事实的完整版**。
> 改设备行为前先查这里；结论若变，**改本文件**，并在 AGENTS.md 的指针处同步。
> 权威与更细的专项文档：
> - 显示路径：`docs/reviews/2026-10-19-fb0-display-path-retest.md`
> - 拆链根因：`docs/07-hardware/2026-10-20-teardown-rootcause-libwifi-bypasses-patch.md`
> - guard 版本演进：`docs/07-hardware/README.md`
> - 前光 + 电池：`docs/07-hardware/SPEC-frontlight-and-battery.md`
> - 断电救援：`docs/02-device/2026-10-19-offline-rescue-channels.md`
> - 移植踩坑：`docs/debug/2026-10-17-koreader-porting-debug-handbook.md`

---

## 1. 设备身份

| 项 | 值 |
|---|---|
| MAC | `<DEVICE_MAC>`（**地址是 DHCP，任何笔记/脚本/prompt 都别写死 IP**） |
| 定位 | `python3 tools/r7s_find.py`（先信 ARP 缓存）；`--export` 可导出 `R7S_HOST` |
| 命令通道 | telnet **2323**（root，走 wlan0）—— **唯一生命通道** |
| 内核 | 4.9.56 sun8i（`sun8iw15p1`） |
| 架构 | armel **软浮点** ⇒ 必须用 kindle 官方包（kobo 的 armhf 包浮点全错且不崩） |
| KOReader | `v2026.07.1`，安装在 `/user/koreader` |

⚠️ 别用「UDP connect 8.8.8.8 取本机 IP」推网段：有 VPN/代理时会返回隧道地址（实测 `198.18.0.1`），扫的是跟局域网无关的段。

## 2. WiFi 通路：结构事实

读脚本 + grep 全量确证过的结论，**别再重复推错**。

### 2.1 原厂开机本来就不联网

- 生效的 `/opt/script/startqpe_guowen_v6` 全文**只有一处**碰 wifi（第 101 行 `ins_wifi_mod`），且在 `check_mac()` 的 **`else` 分支**里 —— 只有 `mac.txt` **不存在**才执行。本机该文件存在 ⇒ **每次开机都跳过**。
- 该脚本里 `run_wpa_supplicant` 与 `dhcp.sh` 出现 **0 次**：即使 insmod 成功也**不会联网**。`ins_wifi_mod` 本身只 `insmod` + `ifconfig up` + 存 MAC。
- ⇒ **原厂开机本来就不联网**（Qtopia 起来后要人工在设置里连）。
- ⇒ **「开机有网」完全依赖 `/user/r7s_net_guard.sh`**（insmod + supplicant + dhcp），它是唯一且**已验证**的建链者。**没有它 = 没有网络 = 失联**。
- ⚠️ **别被 boot.log 骗**：`ins_wifi_mod`→`udhcpc`→`Lease obtained` 那段「完整链路」是**我们自己的旧 wrapper**（`/opt/script/startqpe.bak.20261017` 第 2 步）打的，不是原厂。
- `/opt/script/check_wifi.sh` 是个 `while[1]` 的 enable+download+disable 死循环，**但无人调用**，别去跑它。

### 2.2 Qtopia 关 wifi 的调用链（已闭合）

`libwifisettingwidget.so` 的 `autoConnectTimer` + `QTimer::start(int)`（间隔 = `autoshut.conf` 的 `value`，本机 3 = 两小时，**最大档**）
→ `libwifi.so` 的 `WifiAdapter::disable()`
→ `/opt/script/disablewifi`
→ `rm_wifi_mod` = **`rmmod bcmdhd`**。

`wifidevicecontroller`（qpe 子进程）**只是 sendto 消息中继**，自己不关 wifi。
⇒ 「Qtopia 会不会关 wifi」等价于「这个定时器到点没到」，**开机 2 小时内不会自动关**。

### 2.3 disablewifi 补丁：原理上就拦不全

`/opt/script/disablewifi` 已补丁化（**唯一被改的厂商脚本**，原件 `/user/disablewifi.orig.20261018`）：
`/user/r7s_wifi_hold` 存在**且**锁里的 guard pid 还活着时，只往 `/user/r7s_net.log` 记一行 `disablewifi BLOCKED`，**不执行** down/rmmod。
guard 死后补丁自动失效 ⇒ 不会把 WiFi 永久锁死。要临时恢复原厂行为：`rm -f /user/r7s_wifi_hold`。

⛔ **但补丁只能拦住六条命令里的一条** —— `libwifi.so` 的 `WifiAdapter::disable()` 用 `fork`+`execvp`（**不是** `system`/`popen`）**逐条直接执行**：

| 命令 | 形式 | 拦得住吗 |
|---|---|---|
| `killall -9 wpa_supplicant` | 裸命令 | ❌ |
| `rm -rf /var/run/wpa_supplicant` | 裸命令 | ❌ |
| `wpa_cli terminate` | 裸命令 | ❌ |
| `ifconfig %s down` | 裸命令 | ❌ |
| `rmmod gspi8686` / `gspi8xxx` / `gspi` | 裸命令 | ❌ |
| `/opt/script/disablewifi` | **脚本** | ✅（补丁在这里） |

⇒ **「补丁拦住了 down/rmmod」是事实，但 supplicant 照样死** —— 死在第一条裸命令上。
⇒ 还有**第二条独立的绕过路径**：`wifidevicecontroller`（13 336 B）**不含** `disablewifi` 字符串，却**直接引用** `/opt/script/cancel_wifi_connecting.sh`（它会 `wpa_cli terminate` / `killall -9 wpa_supplicant` + `killall -9 udhcpc`）⇒ 天然绕过脚本补丁。
⇒ **别再往「补丁没拦全」方向想** —— 能改的只有「被当作脚本调用的路径」。
⇒ 命令表可复核：`python3 tools/r7s_lwifi_cmds.py artifacts/probes/libwifi.so --interesting`。
⇒ 三条修法（guard 侧降级 / PATH 劫持 / 掐掉触发源）见 `docs/07-hardware/2026-10-20-teardown-rootcause-libwifi-bypasses-patch.md`。

### 2.4 guard 的健康判据演进

| 版本 | 判据 | 要点 |
|---|---|---|
| v6.2 | **L1 结构层**：carrier=1 且有 IPv4 且有默认路由 | L1 齐备时即使 supplicant 没了也**什么都不做** —— 重建要跑 udhcpc，路由会抖一下，而 Qtopia 的 `WifiDog::checkApAvailable()` 判据恰好是「默认路由在不在」⇒ **我们的重建动作本身可能正是下一次拆链的触发源**（自激循环） |
| v6.3 | 加一条窄规则：**supp 已死 且 ping 连续失败 >600 s ⇒ 只重启 supplicant 重新关联** | 不跑 dhcp、不动 ifconfig —— IP/租约/默认路由都还有效，缺的只是密钥续期。**L1 是必要不充分条件** |

⇒ **supplicant 是「修复手段」，不是「健康指标」**（见 §5.8）。
⇒ 历史代价：v6.1 之前每次重建约 13 秒、`start supplicant` 累计 73 次。

### 2.5 选网没有优先级 —— `wpa_supplicant.conf` 里 **9 个** `network=`

`/home/wpa_supplicant.conf` 里有 **9 个 `network=`**，supplicant 带 `-c /home/wpa_supplicant.conf` 启动：

| id | SSID | 备注 |
|---|---|---|
| 0 | `<GUEST_NET>` | 开放网络 |
| 1 | `NEX` | |
| 2 | `iPhone` | |
| 3 | `<CARRIER_HOTSPOT>` | |
| 4 | `black` | |
| 5 | `<PEER_SSID>` | |
| 6 | `<OFFICE_SSID>` | 公司热点 |
| 7 | `<HOME_SSID>` | 家 |
| 8 | `<PEER_SSID>` | **2026-10-22 当天用手机热点时由 Qtopia 界面写入的** ⇒ 这才是「9 比 8 多出来的那一个」；`<HOME_SSID>` 本来就在前 8 个里 |

**没有一个带 `priority`** ⇒ 选网靠「扫描 + 配置顺序」的组合，**不可预测**。
⇒ 待办：每个 `network=` 补 `priority`（家 > 公司 > 热点），并验「关掉当前网络后设备按优先级切到下一个」（`r7s_net.log` 有记录）。
⇒ 2026-10-22 实测印证：同一天两次让 supplicant 重新选网，一次落到 `<PEER_SSID>`、一次落到 `<OFFICE_SSID>`。

⚠️ **`priority` 真正要解决的是什么（2026-10-22 订正）**：
- **无 priority ⇒ 选网靠「扫描结果 + 配置顺序」**，不可复现（2026-10-22 同一天两次重新选网
  落到不同 AP：`<PEER_SSID>` vs `<OFFICE_SSID>`）⇒ **这是加 priority 的正理由**。
- ⚠️ **先前写的「加 priority 前必须先解决 `select_network` 禁用其余 network 的副作用」不准确**：
  ① `priority` 只在**自动选网**时生效，`select_network` 是**运行期手动指定**，两者**不冲突**；
  ② `select_network` 的运行期压制在 **supplicant 重启后消失** ⇒ 不是永久副作用；
  ③ 此前引用的证据 `8  <PEER_SSID>  [DISABLED]` **证明的是另一件事**
  —— **supplicant 连续握手失败 4 次会自动禁用该 network**，**不能**用来支持「select_network
  禁用其余 network」（这条语义**本机尚未实测**，待补）。
- ⇒ 所以 priority 的**真实风险**是：**厂商界面改写 conf 时会不会覆盖 `priority`**（**未验证**），
  以及 `select_network` 的运行期压制会让 priority **在该次会话内看不到效果**。
（详见 `docs/07-hardware/SPEC-network-single-owner.md` §4.3 的 `switch` 意图为什么传 SSID 不传 id、
F19/F20/F21 三条事实，以及 §8 待办 6/7。）

⚠️ **历史文档里的「8 个」是当时的快照，不是笔误**：`docs/02-device/2026-10-19-offline-rescue-channels.md`
（2026-10-19，`<HOME_SSID>`+`<GUEST_NET>`+`NEX`+`iPhone`+`<CARRIER_HOTSPOT>`+`black`+`<PEER_SSID>`+`<OFFICE_SSID>`）
与 `docs/07-hardware/2026-10-22-stale-ip-in-qtopia-ui.md` §4.1（2026-10-22 早些时候）都写 8 个
⇒ 那是 `<PEER_SSID>` 被写进 conf **之前**的实测值，留作历史记录不改。

### 2.6 ⛔ 无线只支持 2.4GHz（硬件事实）

```
iw phy phy0 info  →  Band 1 only: 2412–2472 MHz (信道 1–13)
Band 2 数量 = 0
```

⇒ **没有 5GHz**。任何 5G 热点（Mate 60 Pro 个人热点默认 5G、iPhone 个人热点等）
**设备根本扫不到**。
⇒ 表现极具误导性：Qtopia 里能「添加」、显示「已保存」，但**永远连不上** ——
看起来像密码错、像驱动问题、像 supplicant 坏了，**其实它压根没收到这个 AP 的任何帧**。
⇒ **排查「连不上某个 WiFi」时，第一件事是确认那个热点开在 2.4GHz。**
⚠️ 同时会有两个干扰项，别混淆：SSID 含中文/空格；supplicant 连续握手失败 4 次会自动
`[DISABLED]` 该 network（`wpa_cli list_networks` 看得到，`enable_network <id>` 可恢复）。
⇒ 证据：`docs/07-hardware/2026-10-22-v6.4-live-verification-and-supplicant-blindspot.md` §4

### 2.7 ⛔ `wpa_cli status` 反映的是 supplicant 的认知，不是内核的真值

`wpa_cli status` 读的是 **supplicant 进程的内存状态**。**supplicant 一重启，认知即丢失**：

```
Qtopia 死 → supplicant 跟着死 → 手工拉起新的 →
  ps: wpa_supplicant -Dwext -iwlan0 -c/home/wpa_supplicant.conf -B -dd   ← 进程在
  wpa_cli scan_results → 空（一个 AP 都没扫到）
  wpa_cli status       → wpa_state=DISCONNECTED，无 ssid/bssid
  carrier=1、IPv4 还在、默认路由还在、ping 网关 ok      ← 内核层旧关联还活着
```

⇒ **内核层旧关联活着、supplicant 却以为没连上** ⇒ 两者不一致时，
**`wpa_cli status` 不能作为「当前连的是哪张网」的判据**。
⇒ 两个直接后果：
1. 任何以 `wpa_cli status` 为输入的逻辑（**guard v6.4 的 `cur_netid` 就是**）会**静默失效**；
2. guard 的 `healthy()`（L1 = carrier + IPv4 + 默认路由）此时**全绿**，
   但设备对外实际不通 ⇒ **「健康」是假的**。
⇒ **Qtopia 每隔几十秒就杀一次 supplicant** ⇒ 上面这个状态在正常使用中是常态，不是边缘情况。
⇒ 证据与影响面：`docs/07-hardware/2026-10-22-v6.4-live-verification-and-supplicant-blindspot.md` §3.2 / §3.3

### 2.8 `iw dev <if> link` 是可用的内核真值来源（不碰射频）

```
/usr/sbin/iw dev wlan0 link
  → Connected to <PEER_BSSID> (on wlan0)
            SSID: <OFFICE_SSID>
            freq: 2412
            signal: -27 dBm
            tx bitrate: 65.0 MBit/s
未关联时 → Not connected.
```

- **`iw` 在 `/usr/sbin/iw`** —— guard 的 PATH 不保证含 `/sbin` ⇒ **必须用绝对路径**。
- 走 ioctl 查询（`NL80211_CMD_GET_LINK`），**不触发射频扫描**
  ⇒ 与被明令禁止的 `iwlist wlan0 scan`（`SIOCSIWSCAN`，会挂死 bcmdhd）**不是一回事**；
  实测在**已关联**状态下多次调用**不挂驱动**。
- **用途**：当 `wpa_cli status` 因 supplicant 重启而失明时（§2.7），读内核侧的真实关联对象。
  guard v6.5 用它做身份兜底 ⇒ 见 `docs/07-hardware/2026-10-22-guard-network-identity-and-lease-verdict.md` §3 / §5.1。

### 2.9 busybox `ps` 的 `[name]` 是「cmdline 为空」，**不是僵尸**

```
$ ps
 6468 root     [qpe]              ← busybox 的 ps 输出
$ cat /proc/6468/status
Name: qpe     State: S (sleeping)   PPid: 20550
$ cat /proc/6468/cmdline            ← 空
```

⇒ busybox `ps` 读不到 cmdline 时退化成显示 `[comm]`（和内核线程一样的渲染）。
⇒ **据此误判过一次**：「以为 Qtopia 被 `killall qpe` 杀掉了」，实际上 **Qtopia 全程活着**
   （`qpe` / `wifidevicecontroller` / `networksetting` / `bookreader` 都在跑）。
⇒ **判断进程死活只看 `/proc/<pid>/status` 的 `State`**：`Z` 才是僵尸，`S` / `R` 都是活的；
   `ps` 里的方括号**不能**当僵尸证据。
⇒ 证据：`docs/07-hardware/2026-10-22-guard-network-identity-and-lease-verdict.md` §5.5.2

### 2.10 ⭐ guard 能在**运行中换网络**时自愈（2026-10-23 真机实测，无人介入）

设备被带到新地方（掉出旧 AP 覆盖范围）时，**不需要人碰设备**，guard 自己把链路救回来：

```
09:17:49  stale association: supplicant dead and ping failing for 4889s -> start supplicant only (no dhcp, no rebuild)
09:18:21  network changed: <ROUTER_BSSID> -> <PEER_BSSID> (ssid=<OFFICE_SSID>, ip was 192.168.1.8) -> re-acquire lease
09:18:21  dhcp  →  Lease of 192.168.2.214 obtained, lease time 3599
09:18:26  lease re-acquired: ip 192.168.1.8 -> 192.168.2.214 gw=192.168.2.195
```

三段接力，每段都是已有机制，**没有新增代码**：

1. **v6.3 stale-association 自愈**（§2.4）：supplicant 死 + 网关 ping 不通持续 4889 s ⇒ **只重启 supplicant**，不重建网卡、不动 DHCP；
2. **supplicant 重新关联**到当时唯一在范围内的 AP ⇒ BSSID 变了；
3. **guard 识别 BSSID 变化** ⇒ 自己重跑 DHCP ⇒ 拿到**新网段**的新租约。

⇒ 这是 AGENTS.md §0.0 那条核心目标（「不碰设备，多久 telnet 可达」）在真机上的**第一次验证**，
   而且验的是更难的一档：**不是开机，是运行中换网络**。
⇒ 证据：`docs/handoff/2026-10-23-device-back-and-unattended-network-change-heal.md` §2。

**⇒ 由此订正一条曾经的误判**：2026-10-23 07:42 曾判「设备失联（supplicant 僵尸态拆链）」并以为设备掉线了。
   实际上**设备从未重启**（uptime 连续 10.5 h，`up=` 全程单调），链路也**从未被拆**
   （`carrier=1`、IP 在、guard 连续 BLOCKED 住 Qtopia 的 `disablewifi` 十余次）。
   07:42 的 `nc -z` 失败是**代理 ARP 假阳性**（旧路由器代答 ARP ⇒ `arp` 里在 ≠ 设备在 ⇒ TCP 根本到不了设备）。
   ⇒ **判「设备在不在」只能用 `tools/r7s_find.py`（它问主机自身 MAC），不能用 ARP 表，也不能用 `nc -z` 单独下结论。**

> ⚠️ **guard 日志的墙钟不可信，`up=` 才可信**：日志行 11059–11191 的时间戳偏了 **+8 h**（本地时与 UTC 混了），
> 差点被读成「另一次开机」。**任何跨时段推理都只能以 `up=` 为准**（AGENTS.md §0.2 规则 5）。
>
> ⭐ **2026-10-23 又确认了成因：冷启动后设备时钟就是偏 +8 h 的，而只有 Qtopia 启动时才会被校正。**
> 那次开机走的是「记住 koreader」⇒ **Qtopia 整场没起来** ⇒ 时钟一直偏着：
> boot log 写 `Fri Oct 23 19:46:48`，真实时间是 11:46。上一次开机也是同样形态（偏移在 qpe 起来的时刻消失）。
> ⇒ 影响面：`date` 写出来的日志时间戳偏 8 小时、KOReader 里显示的时钟也偏；**`up=` 永远准**。
> ⇒ 判断时序、算「过了多久」，一律用 `up=`，不要用墙钟。
>
> ⭐⭐ **2026-10-31 把这条彻底查穿了（订正上条：那只是症状之一，真相更严重）。**
>
> | 事实 | 证据（真机） |
> |---|---|
> | **设备没有可持久化的 RTC**：`/dev/rtc0` 在，但 `/proc/driver/rtc` 不存在；`/sys/class/rtc/rtc0/` 齐全（`since_epoch`/`time`/`date`/`hctosys`） | always-on 域不接电池 ⇒ 整机断电后纪元丢失 |
> | RTC 里存的是 **UTC**（`since_epoch` == `date +%s`）；而 busybox `hwclock` **默认按 localtime 读写** ⇒ 少一个 `-u` 就 **+8h** | `hwclock -r` 与 `hwclock -u -r` 实测差 8h；**这正是「`since_epoch` 比 `date +%s` 大 28801 秒」的成因**（原厂 `init_time()` 里的 `hwclock -s` 就是这么把钟挪歪的） |
> | 开机时墙钟 = **陈旧纪元 + 当下的时分秒** ⇒ **连年份都是错的** | 两次开机日志都是 `Thu Jun  8 … CST 2017`；用厂商 HTTP 时间源配对量得总偏差 = **3431 天 + 2h43m22s** |
> | 原厂**唯一**的校时脚本 `/opt/script/get_private_time`（HTTP 取时间 → `setsystemtime` → `hwclock -w`）**只在 Qtopia 路径里跑** | 走「记住 koreader」时 Qtopia 整场不启动 ⇒ **时钟从来没被校过** ⇒ KOReader 里显示的时钟、guard 日志里的时间戳全是错的 |
> | **NTP 这条路走不通** | 无 `ntpd`/`ntpdate`；busybox 1.18.3 的 `rdate` 只用 UDP/37（`ntp.aliyun.com` → refused，`time.cloudflare.com` → timeout；它的 `-p` 是「打印」不是「换端口」）；busybox `wget` **没有 `-S`** ⇒ 读不到 HTTP `Date:` 头；设备上**没有 `nc`** ⇒ 也无法裸 socket 读 `Date:` 头 |
> | **唯一可用的校时源** = 厂商自己那个 | `http://e.dangdang.com/media/api.go` → `{"data":{"systemDate":"<epoch 毫秒>"}}`（实测活着且准；`worldtimeapi.org` → no response、`ip-api.com` → 超时，均不可用） |
> | ⚠️ **busybox ash 的 `$(( ))` 是 32 位的** | 真机实测 `X=1793377880000; echo $((X / 1000))` → **0** ⇒ **13 位 epoch 毫秒在 `$(( ))` 里会溢出成 0**（本项目第一版校时脚本就栽在这：算出 `srv=0`，差点去 `settimeofday 0`）。`expr` 是 64 位的（`expr 1793376680764 / 1000` → 1793376680 ✓）⇒ **本机凡 epoch 级算术一律用 `expr`，别用 `$(( ))`** |
>
> ⇒ **修法（2026-10-31 已装机）**：`build/r7s/r7s_time_sync.sh` —— guard v6.18 在链路健康时后台调一次（偏差 > 300s 才动手，改完用 `hwclock -u -w` 写回 RTC，让下一次开机能直接对上）。设备端 md5 `b1038e58c0def3cc6776b3d4636b37ee`，实机两条路径都验过（正常阈值 → `clock ok`；强制阈值 → 改钟 + 写 RTC，残余 0 s）。
> ⇒ **推论（比 +8h 严重）**：走「记住 koreader」这条路时，**`date` / `date +%s` 一律不可信**（年份都可能是 2017）⇒ 跨文件比时间只能用 `up=`；KOReader 里的 `os.time()` 同样不可信。
> ⇒ 完整证据链：`docs/handoff/2026-10-31-device-clock-epoch-rootcause.md`。

## 3. 环境变量：自己拉起的进程不会继承 `run_env`

**规则**

1. **环境变量是进程私有的**。`/opt/image/run_env` 里的 `HOME` / `LD_LIBRARY_PATH` / `PATH` / `WIFIPATH` 只在**source 过它的那条进程链**里存在。我们的 guard、wrapper 兜底分支、探针是从 init / telnetd 起的，**一个都继承不到**。Qtopia 能跑通 ≠ guard 能跑通。
2. **每次让 guard 调厂商脚本前，先读那个脚本要什么变量**（`grep '\$[A-Z_]*'`），逐个显式 export，**并在注释里写明出处行号**（例如 `# run_env:69`）。别等失联了再猜。
3. **不要 `source /opt/image/run_env`**：它会写文件（`/tmp/zlscharset`）、改 `PATH`、按机型分支启动 python 环境，副作用比收益大。只补需要的变量。
4. **失败往往是静默的**：厂商脚本 `-B` 后台化 + `exit 0`，进程没起来也返回成功 ⇒ 调完必须**自己验进程存在**，失败要写日志（`SUPPLICANT START FAILED:` 就是为此）。
5. **`/proc/<pid>/environ` 不能用来验证脚本里 `export` 的变量**：它反映的是 `exec` 那一刻的初始环境，脚本内部再 export 不会出现在里面。验证要靠**行为**（起子进程打印）或看实际结果。

**已踩的两个实例**

| 版本 | 缺的变量 | 依赖它的东西 | 现场症状 |
|---|---|---|---|
| v5.2 | `HOME=/home`（`run_env:82`） | `ins_wifi_mod` 的 `save_mac()` → `$HOME/Settings/Network/mac.txt` | 路径变 `//Settings/...` ⇒ 写失败 ⇒ 脚本非零退出 |
| v5.8 | `LD_LIBRARY_PATH`（`run_env:69`，含 `/opt/image/opt/Qtopia/lib`） | `wpa_supplicant` → `libnl-3.so.200` | **进程压根没创建**，DHCP 反复 `No lease`，20 分钟无网络 |

> v5.8 的现场报错原文：`wpa_supplicant: error while loading shared libraries: libnl-3.so.200: cannot open shared object file`（对照实验：不设变量 → 复现同一行；设 `LD_LIBRARY_PATH=/opt/image/opt/Qtopia/lib` → `wpa_supplicant v2.5` 正常）。
>
> guard 里的 supplicant 配置路径**写死**为 `CONF=/home/wpa_supplicant.conf`（`build/r7s/r7s_net_guard.sh:197`）⇒ 它**依赖 `HOME=/home`**（即 v5.2 那一行）⇒ 改 HOME 之前先看这一行。

**为什么这类 bug 特别贵**：设备全程在线（ping 通、telnet 端口开），坏掉的只有「建链」这一环；廉价探活看不出来，等完整轮报 `unhealthy` 时已经失联十几分钟。
⇒ **判据要落到「能 ping 通网关」，不能只看设备在不在**（但 ping 本身也会骗人，见 §5.7）。

> v5.8 的修复已实测在位（`r7s_wpa.log` 里 libnl 报错 0 次，冷启动全程零 `SUPPLICANT START FAILED`）。取证：`docs/handoff/2026-10-19-supplicant-rootcause-ld-library-path.md`

## 4. 冷启动与 guard 的运行契约

- **开机拉起来的 guard 由 `/opt/script/startqpe` 决定**，不是由 `/user` 下脚本的版本决定。⇒ **改 `/user` 下的脚本不等于改了设备行为。**
- **`trap 'action' EXIT INT TERM` 在 TERM 上不会终止进程**（POSIX：只执行动作然后继续跑）。旧版 guard 因此**杀不掉**：`kill <pid>` 只是把闸门撤掉、进程照跑，等于「开着门让它睡」。必须写成 `trap '...' EXIT` + `trap '...; exit 0' INT TERM`。
- **guard 的退出码是语义，不是细节**：wrapper 监督循环写的是 `[ "$rc" = 0 ] && break` ⇒ guard 任何「正常结束」路径都必须给**非零**码，否则 `kill` 一次就再也无人接管。TERM → `exit 143`。
- **让位期（boot grace）**：开机先让 Qtopia 跑一会再接管 WiFi。历史上出现过 180s / 827s 的空窗 —— 那属于**旧逻辑**，不是设计。⇒ 凡是会让开机后网络空窗拉长的设计，都是在**制造**故障。

> ⭐ **2026-11-06 14:15 冷启动验收：第一次把「重启后多久 telnet 可达」钉成数字** ——
> 冷启动探针（`/user/r7s_coldboot.log` 本次块，`ep` 与 `up` 都是当时采样值）：
>
> | up= | 事实 |
> |---|---|
> | 6 s | wrapper 起来（`/user/r7s_boot.log`：`wrapper start`）；wlan0 还没（`w=0`）、KOReader 还没（`ko=0`） |
> | 11 s | **wlan0 up + carrier=1 + supplicant 在 + KOReader 已活**（`ko=1 own=koreader`） |
> | **21 s** | **拿到 IP（DHCP 完成）⇒ telnet 从此刻起可达** |
> | 全程 | `qp=0` ⇒ **原厂 Qtopia 一次没起来**；guard 在跑；`last_reader=koreader` ⇒ 直接起 KOReader |
>
> ⇒ **「重启后不碰设备，多久 telnet 可达」= 约 21–25 秒**（AGENTS §0.0 那条标准第一次有数字）。
> ⇒ **时钟在开机第一秒就准**（探针头 `ep=1793945757` = 2026-11-06 14:15:57，与 wrapper 首行同一时刻；
> RTC `since_epoch` 此刻 = `date +%s`）。
>
> ⚠️ **但开机路径没有 KOReader 日志**：wrapper 直接 `/user/koreader/koreader-launch.sh` 且**不重定向 stdout**
> ⇒ `/proc/<pid>/fd/1 -> /dev/console` ⇒ **`/tmp/ko.out` 根本不存在**
> ⇒ 开机后的端口自检行、阈值行、**崩溃栈**全都看不到（本次是靠冷启动探针 + 面板账本绕过去的）。
> ⇒ reload 路径（`r7s_ko_switch.sh reload`）有 `> /tmp/ko.out` ⇒ **两条路径的日志可见性不一致**。

## 5. 保通路、电源与探活：会误导人的事实

1. **「插上了」≠「供上电了」**，`ac/online` **不可靠**（实测过充电器插着、`battery/status=Charging`、`current_now` 为负，而 `ac/online=0`、`ac/present=0`）⇒ **判外部供电用 `usb/online` + `battery/status`**，guard 的 `ext_power()` 就是三者取或。
2. **撤掉闸门的代价不是「睡过去」，而是「先拆 WiFi 再睡」**。`gotosleep_suspend` 放行后厂商链先 `disconnect_wifi`（→ `wifidevicecontroller`）再 `alarm_suspend`；实测出现过**睡失败**（uptime 无跳变、dmesg 无 `enter standby`）却已经把 WiFi 拆了 ⇒「拔电几秒又插回」必须有 AC 去抖（`AC_OFF_HOLD=20`），否则每次抖动都掉一次网。
3. **`always` 模式会让电源键「失灵」，且这个标志写在 flash 上**。闸门就是 `gotosleep_suspend:3` 的 `exit 0` ⇒ 表现为**点电源键不锁屏**；`/user/r7s_keepawake` 不随重启消失 ⇒ 设备被带出门后仍然不会睡。⇒ `always` 只用于「插着电、人在旁边」的桌面调试，收工/带走前必须 `echo ac > /user/r7s_keepawake`（或 `rm -f`）。唯一兜底是 `AW_MAX`（4h 自毁，到点 `rm` 掉标志本身）。
4. **挂起 `timeout: 0` = 不会自己醒**，只有触摸/按键才恢复 ⇒ 睡眠期间 telnet 一定不可达，这是电源策略问题不是网络问题。醒来后是谁重连的，查 supplicant 的 `/proc/<pid>/stat` 第 22 字段（启动 tick），**别靠猜**（`ppid` 没用，supplicant 会 daemonize 成 ppid=1）。
5. **⛔ 开机阶段任何计时都不能用 `date`**：挂起期间墙钟照走而 `sleep`（monotonic）不走，差值 = 挂起时长；`startqpe_guowen_v6:init_time()` 的 `hwclock -s` 还会在开机 ~8 s 处整体改一次时钟。⇒ **一律用 `/proc/uptime`**（boottime，不可被设置）。开机 ~2 分钟内的 `date` 时间戳还**偏 +8 小时**（RTC 存本地时间、内核当 UTC 读）⇒ 读开机日志只信 `up=` 秒数。（**量化与复现**：`/sys/class/rtc/rtc0/since_epoch` 比 `date +%s` 大 **28801 秒** = 8 h + 1 s ⇒ 差值恒定，不是随机漂移。）
6. **⛔ `dmesg` 不能当挂起记录**：环形缓冲很小（约 440 行，往往只剩最近 2 分钟），`grep -c "Suspended for"` 返回 0 **不代表没挂起**。只信 uptime 跳变检测（`/user/r7s_coldboot.log` 的 `SUSPECT` 行，或 `/user/r7s_idle_watch.sh` → `/user/r7s_idle.log`）。
7. **⛔ `ping` 通不通不能单独当「设备在不在」的判据**。实测开机后 373 秒采样里对设备 IP 出现 **42 次不可达、最长连续 60 秒**，而同一窗口内 telnet 2323 正常执行了命令 ⇒ 这是 ICMP 层的丢包/限速（AP 或省电策略）。⇒ 判「设备在不在」要用**能建 TCP**：`nc -z $IP 2323`，或直接跑一条命令看回显。**单包 `ping -c 1` 一定会骗人。**
8. **⛔ 判「链路好不好」不要看 supplicant 进程在不在**。`kill -9` 不发 deauth，**802.11 关联还活着** ⇒ 实测 supplicant 死后 14 秒内 `ip`/`flags`/`carrier`/默认路由**全程不变**。⇒ **supplicant 是「修复手段」，不是「健康指标」**（详见 §2.4）。
9. **⛔ 厂商的「空闲自动挂起」在本机是**空动作** —— 三条事实合起来才看得出来（2026-10-28 逐条在设备上查证）：
   - `/sys/power/autosleep` = `off`；`/home/Settings/autopoweroff.conf` = `length=2880 / used=true`（2880 分钟 = 48 小时）—— 这两个都**不是**「30 秒级空闲挂起」的解释，别拿它们当解释。
   - ⭐ **`/opt/script/misc_ctl` 是 MIPS ELF**（ELF 头 `e_machine = 0x0008`），本机是 ARM ⇒ `execve` 必然 ENOEXEC ⇒ shell 退化成「把它当脚本跑」⇒ 实测报 `misc_ctl: line 1: syntax error: unexpected "("`、rc=2。而 `/opt/script/suspend_enable` / `suspend_disable` 走的正是 `misc_ctl 113 / 112`（本机没有 `/sys/power/auto_suspend`，走 else 分支）⇒ **这两个脚本在本机永远不可能生效**。2026-10-18 当年记的「厂商另一条路 `suspend_disable`（`misc_ctl 112`）在本机是坏的」，根因到 2026-10-28 才定死 = **架构不匹配**，不是调用方式问题。
   - `screenlock_suspend` 的两处 `inputlock` 路径（`/proc/sys/inputlock`、`/sys/kernel/zlsobject/inputlock`）本机都不存在 ⇒ 兜底还是 `misc_ctl 108`（同样空动作）；`alarm_suspend`（这个**是 ARM、能跑**）读的是 `/Settings/autopoweroff.conf`，而配置实际落在 `/home/Settings/` ⇒ 它读到 `used=false length=-1` ⇒ 自动挂起调度**是关的**。
   - ⇒ 真会写 `/sys/power/state` 的只有 `alarm_suspend` / `shutdown_*` / `poweroff`；`/opt/script/suspend` 与 `suspend_guowen` 只做「hwclock + `disablewifi` + `autopoweroff wakeup`」，且只被 `power_button*` 调用，而 **`power_button*`（5 个变体）与 `gotosleep_suspend` 都认 `/tmp/ignorepowerbutton` 闸门** ⇒ 这条路已被 keepawake 堵死。
   - ⇒ **结论：厂商空闲挂起在本机不成立**；「电池上开机 5～7 分钟整机就没」的真因是**电池本身**（实测 `capacity=0`、`voltage_now=3.291 V`、`current_now=36 mA`、`usb/online=1` ⇒ 电池几乎是空的，设备全程靠 USB 供电；插电 2 h 41 min 稳定）。⚠️ 别再往「厂商挂起」方向加推理，除非先证明某个 ioctl 真的落进了内核。
10. **libnl 取证的日志在 `/user/r7s_wpa.log`**（guard 把 supplicant 的 stderr 重定向到这里）；`net.log` 里只有一行漂亮的 `start supplicant`，因为厂商脚本 `-B` 后台化 + `exit 0` ⇒ **失败与成功在日志里长得一模一样**。
11. **禁睡（`/tmp/ignorepowerbutton`）实测有效**（probe 243 个样本零 uptime 跳变），**但禁睡会掐掉 Qtopia 的 resume 重连** ⇒ 不要用禁睡当兜底。
12. **设备地址是 DHCP 的**（见 §1）。
13. **断电/挂起的现场要靠抓内核日志，不是看屏幕**：e-ink 断电后保留最后一帧 ⇒ 「断电成功 / 没反应 / PMIC 只切了电池」三种情况**屏幕完全一样**。⇒ 用 `build/r7s/koreader-port/pwr-cap.sh`（1 s 一次采样）抓 `/user/pwr_cap/kmsg.<tag>.log`（内核日志，断电前最后一条就是现场）+ `/user/pwr_cap/state.<tag>.log`（时间/uptime/供电/电量）。判据：末行是 `Power down` / `System halted` ⇒ 断电执行；是 `Restarting system` ⇒ 是复位（会自己起来）；**戛然而止** ⇒ 电被硬切。⚠️ `/proc/kmsg` 同一时刻只能有一个读者；脚本必须 `trap '' TERM` 后再 exec，否则关机时 init 把捕获进程 TERM 掉、`Power down` 那行永远读不到。

14. **判「guard 还活着」要看 status 的时间戳在推进，不是看日志安静**。guard 只在**状态翻转**时写日志（`[ "$state" = ok ] || log ...`）⇒ 「日志安静」既可能是健康、也可能是循环死了。实测 `/user/r7s_net.status` **每 25 s 一拍**（4 tick × 5 s，加 `healthy()` 约 5 s：`ifconfig` + 扫 `/proc` + `ping -c 2 -W 2`，对丢包链路最坏 4 s）⇒ **活体证据 = status 的 timestamp 推进**。
15. **`/user/r7s_net.log` 里有 NUL 空洞**（实测 offset 21388 处 122 字节连续 NUL，10-18 的历史残留）⇒ `wc -l` 与 `awk 'END{print NR}'` 会差 122 ⇒ **取日志用 awk / 时间戳，不要用 `wc -l` 或行号**。
16. **⛔ 这张网是代理 ARP（proxy ARP）⇒ 设备真实 MAC 永远不会进本机 ARP 表**。实测（2026-10-22）：Mac 上 `arp -an` 里 `192.168.1.8` / `.74` / `.133` / `.203` **四个 IP 全指向同一个 MAC** `<ROUTER_MAC>`（路由器代答）；设备自己看到 `.74` 是 `<ROUTER_MAC>`（同厂商）；而 R7s 真实 MAC `<DEVICE_MAC>` 在 Mac 的 ARP 表里**一条都没有** —— 可 `telnet 192.168.1.8 2323` 打开的分明是 R7s（`/proc/uptime`、`/sys/class/net/wlan0/address`、`/user/r7s_net.status` 全是它自己的）。⇒ **只按 MAC 查 ARP 的定位方式在这张网上必然假阴性**：`tools/r7s_find.py` 曾据此报「设备不在」，而设备就在 `.8` 上、链路健康。⇒ 现在它带兜底：扫 2323 端口 → 向候选主机问 `cat /sys/class/net/wlan0/address` → 比对 MAC（正例 3.5 s 命中，错 MAC 正确报未找到）。⚠️ 顺带记一笔：**telnet 的 IAC 协商会吞掉命令** —— 裸 socket 不拒绝选项（`nc` 会自动拒绝）⇒ 命令不会执行；必须先回 WONT/DONT 再发命令。

17. **⛔ 判「在不在充电」只能看 `battery/charge_counter`（µAh）** —— 2026-10-28 实测定死：
    - `battery/status` = `Charging` **只反映「USB 口插着」**，**不代表在充电**。实测：插着电、`status=Charging`，而 `charge_counter` 连续 90 s **一直是 0**、电压纹丝不动。
    - `battery/current_now` 是**噪声**：实测在 ±6～74 mA 之间随机跳、符号都翻 ⇒ **不能当电流判据**。
        - ⚠️ **订正（2026-11-02）**：这条**只对充电态成立**。**放电态它是稳的** —— 连续 21 个样本全为负、落在 −164～−226 mA，均值 ≈ **−180 mA**，与 `charge_counter` 斜率算出的 **−188 mA** 吻合（差 4 %）⇒ **判放电电流可以用 `current_now`；判充电电流只能用 `charge_counter`**。（另：guard 日志里的 `i=-182000mA` 单位标错了，那是 **µA** = 182 mA。）
    - `battery/capacity` 是**驱动用电压估的**（节点里**没有** `charge_now`/`charge_full`/`energy_now`/`cycle_count` ⇒ 没有电量计 IC）⇒ 会在 0/1 之间乱跳（同一轮开机里读到过 1 和 0）⇒ 只能当粗略指示。
    - ⭐ **`battery/charge_counter` 是唯一真实的电荷计数器**（µAh）：0 → 843000 即「充进去了 0.843 Ah」。
18. **⛔ 这台机器上「开着充不进电、关着才能充」**（2026-10-28 实测，同一个充电器、同一条线）：
    - **开机时**：输入电流被系统负载（WiFi 关联 + e-ink + KOReader）吃光 ⇒ **电进不去，且电池在缓慢亏**：实测开机后 4 分钟 `charge_counter` 843000 → **838000**（净 **−23 mA**）、电压 3.796 → 3.776 V ⇒ USB 只挡住大部分负载，仍有约 23 mA 缺口在吃电池 ⇒ **插着电开着用，电池照样慢慢放空**。
    - ⚠️ **订正（2026-11-02 实测）**：上面那个 −23 mA 是**开机 4 分钟内的活动峰值**，不是稳态。插电 + KOReader **空闲**时实测 6 分钟 `charge_counter` **恒定 808000**、电压稳在 3.78 V ⇒ **净电流 ≈ 0**（|I| < 11 mA，`charge_counter` 分辨率 1 mAh）⇒ **不增不减，但也不涨** ⇒ 「充电必须关机」这条规则**不变**（净 0 ≠ 充进去），只是**没有想象中掉得那么快**。⇒ 完整审计见 `docs/handoff/2026-11-02-suspend-idle-power-audit.md`。
    - ⛔ **2026-11-02 顺带钉死**：`cat /sys/power/wakeup_count` 在本机**永久阻塞**（两次独立复现，其中一次直接卡死 telnet shell）⇒ **任何脚本都不要读这个节点**；判「挂起过」用 `dmesg | grep -i 'PM: suspend'` / `r7s_idle.log` 的 `SUSPEND DETECTED` / `r7s_suspend.count`。
    - **关机插电 ~70 min**：`charge_counter` 0 → **843000 µAh**、`voltage_now` **3.351 V → 3.796 V**、`capacity` 0 → 28% ⇒ **平均充电电流 ≈ 0.7 A** ⇒ **充电器和电池都是好的**。
    - ⇒ **使用规则：要给这台机器充电，必须关机充**（开机插电 ≈ 白插，还会让电池慢慢放空）。
    - ⇒ ⭐ 而且**充电不依赖 qpe**：2026-10-27 17:05→22:47 在 **KOReader 独占模式**下电池从 96% 充到 100% ⇒ 充电是硬件自动的，没有 Qtopia 参与（这反而是好事，见下条）。
19. **⛔ 厂商那条「充电控制」通路在本机整体不可用（三重失效）**：
    - 真正的充电状态在 `/dev/misc` 的 ioctl（`CHARGING=140` / `DCIN=141` / `VOLTAGE=120`，见 `/opt/script/readpower.c`），而 **`/dev/misc` 在这台机器上根本不存在**；
    - `readpower` 与 `misc_ctl` **都是 MIPS ELF**（`readpower.c` 里还留着 `/sysdeps/mips/elf/start.sh`）⇒ 即使有设备节点也 exec 不了（`misc_ctl` 的 `syntax error: unexpected "("` 就是这么来的，见 §5 第 9 条）；
    - `/opt/script/misc_notifier`（参数含 `lowpower start_charge stop_charge`）**没有任何调用者**，而且它靠 `msgnotifier` → qpe ⇒ **KOReader 模式下是死路**。
    - ⇒ 结论：**别指望能用厂商工具查充电状态**；用 `charge_counter` + `voltage_now` 代替。**也正因如此，充电不依赖 qpe，KOReader 独占模式下照常能充**（这与「空闲挂起」的通路正好相反 —— 后者依赖一个 MIPS 二进制）。
20. **`/user/r7s_idle.log` 是「电源历史」最强的证据源**（跨重启保留）：它连续记录 `pwr=`（外部供电有无）与 `cap=%`。用它一次就把「昨晚到底插没插电」定死了：
    - `[2026-10-27 22:47:43] PWR changed 1 -> 0 (ac=0 usb=0 batt=Discharging cap=100%)` ⇒ 22:47 拔电，当时 **100%**；
    - 之后到 10-28 15:14 **连续 33 条 `alive pwr=0`** + 4 次开机都是 `pwr=0`，**中间零条 `PWR changed 0 -> 1`** ⇒ **整夜没插过电**；
    - ⇒ 「电池从 100% 放到 0%」的真因 = **整夜脱电运行 + 期间重启 6 次**（每次重启都要重起 KOReader + 重关联 WiFi）。⚠️ 别把这段时间的失联当成「厂商挂起」。
21. **`battery` 节点的元数据是厂商 stub，别当规格书用**：`technology=LiFe` 但 `voltage_max_design=4350000`（4.35 V，典型 Li-ion）⇒ 自相矛盾；`voltage_min_design=3300000`（3.30 V）；`energy_full_design=3000`（单位与 `charge_counter` 不同源）；`temp=300`（30.0 °C）；`health=Good`。⇒ 唯一能拿来判「电还有多少」的是 `voltage_now`（实测 3.35 V ≈ 5～10%、3.80 V ≈ 28%）。
22. **`/opt/script/startqpe` 里有一条陈旧字符串**：`echo "[$(date)] coldboot probe v3 started"`（仓库源 `build/r7s/startqpe-wrapper.sh:22` 同）⇒ 探针本体早已是 v5（`/user/r7s_coldboot.log` 里是 `==== probe v5 start`），**boot log 里的 "v3" 是假的**。⚠️ 改它要动引导链（`/opt` 需 remount rw + 要重启才生效）⇒ 属「未经同意不动」的范畴。
23. **⛔ 「开机能充电」与「telnet 常在线」在原厂逻辑里本来就互斥** —— 这是本项目的核心取舍，2026-10-28 才把链条闭合：
    - **原厂会自己睡**：`QPEScreenSaver::save` → `/opt/script/gotosleep` → `gotosleep_suspend` → **真挂起 + `disablewifi` 拆网卡**（`docs/debug/evidence/` 的反汇编记录）。挂起后负载≈0 ⇒ **电池在充**；但**挂起期间 telnet 也不可达**，且唤醒路径没有可靠归属。
    - **我们的端口故意不睡**：`device-r7s.lua:442` `supportsScreensaver() return false`、`canSuspend = no`、`Device:suspend()` 是空实现（10-21 的决定，理由见 `docs/06-koreader-port/2026-10-21-power-key-and-lock-screen-rootcause.md` §6.3）⇒ **设备永远满负载** ⇒ 开机时电池净电流 ≈ 0（2026-10-28 实测 **−23 mA**，见第 18 条）。
    - ⭐ **2026-11-02 补上的第二层根因（比上一条更硬）**：**原厂挂起链在 KOReader 模式下根本不会被触发** —— 触发器是 `qpe` 里的 `QPEScreenSaver`，而 KOReader 模式下 `qpe` 进程**不存在**（`ps` 里只有 `qpeservice`/`bookreader`/`luajit reader.lua`）⇒ `/opt/script/gotosleep` 永远不被调。⇒ 实测：本次开机 29.6 h **零挂起**；11-01 21:56→11-02 10:12 拔电闲置 **12 h 15 m**，keepawake 闸门**已经撤掉**（`r7s_net.log` 有 `keepawake OFF ... normal suspend restored`），设备**照样没睡** ⇒ 拔电放电流 **≈ −180 mA**（≈6 %/h，≈17 h 续航）。⇒ 完整审计：`docs/handoff/2026-11-02-suspend-idle-power-audit.md`。
    - ⇒ 「原厂能开机充电」这个观察**机制上成立，但代价是原厂也会自己失联**；我们按 AGENTS.md §0.0 的目标（无人值守 telnet 可达）选了后者。
    - ⭐ **2026-11-02 实测钉死：省电的两个「便宜招」全是 0 效果**（拔电 + 短按电源键 ⇒ 锁屏，随后 12 min 采样）：
        - **息屏/锁屏不省电**：锁屏态 `charge_counter` 斜率 **−188 mA**，不息屏 **−179 mA** ⇒ 噪声内一致。前光确实灭了（`/sys/kernel/debug/pwm` 的 lcd 通道 `duty: 0 ns`）、e-ink 静态本就不耗电 ⇒ 省的是「本来就不耗的屏」。
        - **降 CPU 频率不省电**：`/proc/stat` 实测 **idle 87.6 %**，且 `scaling_cur_freq` **本来就常驻 480000**（`interactive` 在低负载下自己降频）⇒ 切 `powersave`（480 kHz）三段电流分别是 −184 / −183 / −179 mA，**完全不变** ⇒ **CPU 不是耗电主体**（这是对 10-28 那次「降频无效」实验的**修正版**：那次在充电态量净电流≈0，等于没量）。
        - ⇒ 剩下的 ~190 mA 只能是 **WiFi 射频常连 + 板上静态电流 + eMMC 的 RTO 重试风暴**；而**关 WiFi = 断 telnet** ⇒ **「telnet 常在线」与「长续航」在本机本质互斥**，省电的唯一开关恰好就是生命通道本身。
        - ⭐ **2026-11-02 追加：厂商有两条挂起入口，在 KOReader 模式下都被 `pidof qpe` 挡住** ⇒ 设置里那个「**仅插电保活**」档（`/user/r7s_keepawake`=`ac`）**本身生效**（闸门建/撤都对、时延 2~30 s），但**在 KOReader 独占模式下是空档**：
            - 入口① 空闲自动挂起：触发器 `QPEScreenSaver`（`qpe.conf [Screensaver] Interval=300`）**在 qpe 里** ⇒ qpe 不在 ⇒ 永不触发；
            - 入口② 电源键：udev `ACTION=="change", KERNEL=="zlspower"` → `/opt/script/power_button` → `power_button_eink_v2`，其**第一道闸**就是 `hasqpe=\`pidof qpe\`` ⇒ **无 qpe 即 `exit 0`**（实测 `pidof qpe` rc=1），第二道才是 `[ -f /tmp/ignorepowerbutton ]`；
            - ⇒ **「仅插电保活」≡「一直保活」**（都不睡、都不失联、都不省电）；真正"拆网卡"的 `disconnect_wifi`/`disablewifi` 在 `gotosleep_suspend` 里，要走到那儿必须先过上面两道闸；
            - ⇒ **这个开关只对原厂模式（`last_reader=factory`，qpe 在前台）有意义**：那时拔电 5 分钟后原厂锁屏 → 挂起（先拆网卡 ⇒ telnet 断 ⇒ 再真挂起）。⇒ 菜单里「允许挂起」那档写的"省电/可充电，但 telnet 会断"**在 KOReader 模式下是误导性的**（它不会睡、也不会断）。
    - ⇒ **别把「让设备空闲时睡一会儿」当成一个便宜的修复**：厂商挂起链会拆网卡 ⇒ 挂起期间我们联系不上它 ⇒ 与 §0.1「唯一生命通道」直接冲突；且挂起后能否被可靠唤醒未经验证 ⇒ 风险是设备变砖（只能人到跟前物理断电）。
    - ⇒ **代价量化**：无人值守模式下**开机时电池只出不进** ⇒ **充电必须关机**（关机充 ~70 min 得 28%，满电约 4 h）。
    - ⚠️ 一个必须记住的反例：2026-10-27 17:05→22:47 那次「96%→100%」的充电，探针**每一轮 boot 的 `qp` 都是 0** ⇒ **原厂界面全程没参与** ⇒ **我们的模式当时就在充电**（虽然很慢，≈ +21 mA，与今天的 −23 mA 同一量级）⇒ **不要拿「原厂才能充」当既有事实**。
24. **KOReader 里做「多选一」的菜单，正确写法是 `sub_item_table` + `checked_func` + `radio = true`**（**每一条都要 `radio = true`**，不是只给第一条）：
    - 模板抄 `frontend/ui/elements/screen_dpi_menu_table.lua`；渲染路径 `frontend/ui/widget/touchmenu.lua:84`（`item.radio` ⇒ 用 `RadioMark` 而不是 `CheckMark`）；
    - 父项想显示当前档位 ⇒ 给父项 `text_func`（`Menu.getMenuText` 优先用它，见 `frontend/ui/widget/menu.lua:1578`）；父项自己也可以带 `sub_item_table`（**二级子菜单可用**，`filemanagermenu.lua` 的 developer_options 就是这么嵌套的）；
    - 二次确认用 `ConfirmBox:new{ text=, ok_text=, cancel_text=, ok_callback=, cancel_callback= }`（`frontend/ui/widget/confirmbox.lua`）。
    ⇒ 「往设置页加自己的条目」三件事（2026-10-26 定，10-28 复核仍成立）：① 包住 `MenuSorter.mergeAndSort` ② 条目 id **必须同时追加进 `order.setting`**（否则是孤儿，会被加 `NEW: ` 前缀丢进第一个菜单）③ 第二次开菜单要能去重。⇒ 离线自证用 `tools/r7s_settings_probe.lua`（不重启、不碰屏，直接看合并后的菜单结构）。
25. **⛔ 本机「重启 KOReader」天然带着「把屏交还原厂、拉起 Qtopia」的风险** —— 2026-10-28 实测链条：
    - `build/r7s/koreader-launch.sh` 最后一行是 `exec "$KOREADER_DIR/luajit" "$KOREADER_DIR/reader.lua"` ⇒ **KOReader 进程 = 启动脚本进程**（pid 不变，`ps` 里看到 `luajit reader.lua` 的 ppid 是 wrapper）；
    - 而它又是引导 wrapper `/opt/script/startqpe` 的**前台子进程** ⇒ **reader.lua 一退出，wrapper 立刻往下走**：清卡死计数 → 杀掉散落的 reader.lua → `exec /opt/script/startqpe_guowen_v6` ⇒ **Qtopia 启动**；
    - ⇒ 在 A 路径（wrapper 拉起 KOReader）下，**重载一个 userpatch 会顺带启动 Qtopia** ⇒ 触发 `wifidevicecontroller` 那条「拆网卡」的老路（§13.E）⇒ **可能失联**。⚠️ 近几轮开机都没走过这条路（`last_reader=koreader` ⇒ 直接进 KOReader，Qtopia 从未起来）。
    - ⇒ **解法（本次实测可用）**：先把 wrapper **SIGSTOP 冻住**（`kill -STOP <wrapper pid>`，可逆），再杀 reader.lua ⇒ wrapper 不会往下走 ⇒ Qtopia 不起来；然后手动起新的 KOReader（`setsid env KO_DONT_GRAB_INPUT=true ./koreader-launch.sh`）。设备因此停在 **B 路径**（AGENTS.md §3.4 推荐的开发态）；**整机重启即自动回到 A 路径**（wrapper 每次开机都是新进程）。恢复办法：`kill -CONT <wrapper pid>`（但那就等于触发交还原厂）。
26. **⛔ 冻结 wrapper ⇒ 老 reader.lua 变僵尸 ⇒ 老 ko-watch 不退出、还挂着 reboot 授权**（2026-10-28 实测）：
    - reader.lua 的父进程被冻 ⇒ 子进程退出后**没人 reap** ⇒ `/proc/<pid>` 还在、state = **Z**；
    - `ko-watch.sh` 的退出判据是 `[ ! -d /proc/$PD ]` ⇒ **僵尸让这个判据永远为假** ⇒ 老 watcher 一直活着；
    - 它带着 `action=reboot` ⇒ 一旦那个 pid 被**复用**给别的进程，而那个进程恰好连续 3 次卡在 `DISP_EINK_UPDATE2`（`0x406`）⇒ **它会去重启整机**。
    - ⇒ **重载 KOReader 后必须 `kill -9` 掉老的 ko-watch**（用 `ps | grep ko-watch` 比对 pid）。
    - 附带坑：`ko-watch.sh` 与 KOReader **共用 `/tmp/ko_watch.log`** ⇒ 新实例启动时 `: >$LOG` 会把上一个实例的日志截断成空洞。
27. **降 CPU 频率救不了「开机充电」**（2026-10-28 实测，**负结果**）：把 `scaling_governor` 在 `interactive`（1800 MHz）→ `ondemand` → `powersave`（480 MHz）之间轮换，每档采 5 次 `scaling_cur_freq` / `charge_counter` / `voltage_now`：
    - `powersave` 档确实把频率钉在 480000 Hz，但 `charge_counter` 在 60 s 窗口内**恒为 834000 µAh（零增长）**，`voltage_now` 纹丝不动（3790～3793 mV）；`interactive`/`ondemand` 档同样停在 834000。
    - ⇒ **降频没有把净电流推正** ⇒ 开机时的耗电主体不是 CPU ⇒ **不值得加「省电模式」这一档**（减熵）。
28. **`/user/r7s_keepawake` 的内容 = 保活档位**（guard v6.9/v6.14，guard 侧 `aw_mode()` = `tr -d '\r\n '`）：

    | 文件状态 | guard 行为 |
    |---|---|
    | 内容 `debug` | 一直保闸门、**不设 6h 自毁** |
    | 内容 `ac` | 只在插着外接电源时保闸门（拔电 20 s 去抖后撤） |
    | 内容空 / 其它 | 一直保闸门，但 **6 h 后自毁**（连开关一起删） |
    | **文件不存在** | 撤闸门 ⇒ 原厂挂起链恢复（挂起期间失联） |

    ⚠️ **「不保活」必须删文件，不能写空串**（空串 = always + 6 h 自毁，是另一个意思）。
    ⇒ 实测响应：写/删文件后 **9 s 内** guard 就在 `/user/r7s_net.log` 记下 `keepawake ON/OFF ...`（主循环 2 s 一轮，且**只在状态翻转时记** ⇒ 没变化就没日志行，别拿「没日志」当「没生效」）。
    ⇒ 2026-10-28 已在 KOReader「设置」里做成**三档 radio + 两个独立勾选**（实现见 `build/r7s/koreader-port/r7s-debug.lua` 与 `r7s-settings-patch.lua`）。
29. **⛔ 这版 KOReader 没有 `UIManager:repaint()`；菜单回调里抛异常 = reader.lua 直接死**（2026-10-28 真机踩死，用户现场表现为「点了开关之后卡住」）：
    - `frontend/ui/uimanager.lua` 只有 `UIManager:show(widget, refreshtype, refreshregion, x, y, refreshdither)`，**没有 repaint 方法**（文件里出现的 "repaint" 全是注释）；
    - 在菜单回调里调 `UIManager:repaint()` ⇒ `attempt to call method 'repaint' (a nil value)` ⇒ 异常从 `touchmenu.lua:895 onMenuSelect` 一路冒到 `uimanager.lua:1585 run` ⇒ **reader.lua 退出** ⇒ e-ink 屏停在最后一帧 ⇒ 现场看起来像「卡死」；
    - **ko-watch 不会救这种死**：它的判据是「卡在 `DISP_EINK_UPDATE2` 的 ioctl 里」，进程消失时它直接 `exit 0`（`[ ! -d /proc/$PD ]`）。
    - ⇒ 两条纪律：**① 这版要重画就用 `UIManager:show(widget)`（它自己会安排重画），不要调 repaint；② 所有菜单回调一律 pcall 包起来** —— 回调抛异常等于杀进程，没有任何兜底。
    - ⇒ 附带发现：`touchmenu.lua` 的 `onMenuSelect` 对**带 `checked_func` 的条目**会自动 `self:updateItems()` 且**不关菜单** ⇒ radio 组的勾选状态本来就会自动刷新，**根本不需要手动 repaint**。
30. **字体**：KOReader 的字体目录 = **`/user/koreader/fonts/`**（`frontend/fontlist.lua` 的 `fontdir = "./fonts"`（相对安装目录）+ `font_settings.lua` 的 Linux 用户字体路径 `home/koreader/fonts`）；扩展名白名单 `ttf/ttc/cff/otf/woff/woff2`；缓存 = `/user/koreader/cache/fontlist/fontinfo.dat`。
    ⚠️ **别对 `fontinfo.dat` 用 grep 找字体名** —— 它是 **zstd 压缩**的（`Persist:new{ codec = "zstd" }`）⇒ 必须解出来看（`Persist:new{ path = ..., codec = "zstd" }:load()`），键是**相对路径**（例：`./fonts/FangZhengShengShiKaiShuJianTi-Da-2.ttf`）。
    ⇒ 验「某个字体进没进 KOReader」的正确姿势 = 解缓存后按路径查键；本机缓存里 36 个字体（含 `noto/NotoSerif-Italic.ttf` 等）。本项目装入的 `方正盛世楷书`（文件 `FangZhengShengShiKaiShuJianTi-Da-2.ttf`，FreeType 报的 family = `FZShengShiKaiShuS-EB-GB`）**已在其中**；仓库侧放在 `build/r7s/koreader-port/fonts/`，由 `apply.sh` §1j 装进 `$KO/fonts/`。
31. **⛔ KOReader 的中文界面要 `l10n/<lang>/koreader.mo`，而我们装的 Kindle 包 `l10n/zh_CN/` 是空目录** ⇒ **光改语言偏好没有任何效果**（2026-10-28 实测清出来的一条链）：
    - `frontend/gettext.lua:35-36`：`dirname = "l10n"`、`textdomain = "koreader"`；`:177` 拼出 `l10n/<lang>/koreader.mo` ⇒ KOReader 读的是**编译过的消息目录**，不是 `.po`；`loadMO` 失败即**静默回英文**（`current_lang` 保持 `"C"`）；
    - ⚠️ **订正（2026-10-28 实测）**：`l10n/` 本身**存在**，带 ~60 种语言的 `.mo`（`LICENSE` + `README.md` + 61 个语言目录，时间戳 Jul/Oct 2026），**唯独 `zh_CN/` 是空目录** —— 此前写的「Kindle 包根本没有 `l10n/`」是错的，别再沿用；
    - `reader.lua:56`：`local lang_locale = G_reader_settings:readSetting("language")` ⇒ 键名 `language`，值就是目录名（`zh_CN`）；
    - ⚠️ **订正（2026-10-28 实测）**：`G_reader_settings` 打开的是 **`<data dir>/settings.reader.lua`**（`reader.lua:34-36` 直接 `getDataDir().."/settings.reader.lua"`，**不走** `getSettingsDir()`）⇒ 语言设置在 **`/user/koreader/settings.reader.lua`**（实测 `:144` 就是 `["language"] = "zh_CN"`）；`settings/` 目录里放的是 gestures/collection 等别的设置文件、**没有 `settings.lua`** —— 此前写的「设置文件是 `settings/settings.lua`」是写反的，`zh-cn-install.sh` 已按此订正；
    - ⚠️ **写 `language` 时 KOReader 必须停着** —— 它退出时会整体重写 settings 文件，运行中写进去的值会被覆盖。
    - 翻译源在**另一个仓库**：KOReader 的 `l10n/` 是 submodule ⇒ `github.com/koreader/koreader-translations` 的 `zh_CN/koreader.po`（上游仓库根目录**没有** `locale/`，别去那儿找）。Mac 侧 `msgfmt` 编译成 466 KB 的 `koreader.mo`。
    ⇒ 配方（已实测跑通）：`build/r7s/koreader-port/zh-cn-fetch.sh`（Mac）+ `zh-cn-install.sh`（设备）。
    ⇒ **装机复验通过（2026-10-28 晚，真实进程 dump）**：`Settings->设置`、`language=zh_CN`、字体菜单 11 个 face 含 `FZShengShiKaiShuS-EB-GB | 方正盛世楷书简体_大`（`.mo` md5 `fc3d924064f067f56da1ffc4324b556e`）。
32. ⛔ **「唤醒」那一下手势不会进 userspace** ⇒ **醒来后还要再动一次**（2026-11-15 两次实测）：
    - 14:19:11 与 14:39:00 两次从挂起醒来，`/tmp/ko_r7s.log` 里**只有**一行「电源键 => 已在锁屏，忽略」—— 而那行其实是**「挂起恢复后强制上锁」**打的（`device-r7s.lua` 的 `r7s_suspend_resumed_lock` → `lock_screen()` 提前返回），**不是**按键事件（那句文案陈旧，注释里已记过它把「自动上锁」写成「电源键」⇒ 误导过人一轮）；
    - 整个会话里 KOReader 只收到 **2 次** `code: 116 (Power)`（都在 12:56:35 —— 那次是 P6 深睡后按电源键 ⇒ **正常解锁**）；
    - ⇒ **用来唤醒的那一下（按键或触摸）被内核的唤醒路径吃掉了**，evdev 里没有 ⇒ 设备醒着但**仍锁着** ⇒ **要再按一次电源键 / 再点一下屏**才解锁；
    - 推测机制（**未证伪，别当定论**）：按键在挂起窗口里**按下又松开** ⇒ 驱动在 resume 时看到的状态与挂起前相同 ⇒ 不上报变化。
    ⇒ 使用说明里必须写：**深睡醒来后若没自动解锁，再动一次。**
33. ⛔ **「短睡」（WiFi 不断的那种）的时长不可预测** —— 别把它当 45 秒：
    - 2026-11-14 实测：请求 900 s，实睡 **2 s / 47 s / 44 s**；
    - **2026-11-15 15:01:02 实测：实睡 451 s**（`idle.log`：`SUSPEND DETECTED: uptime jumped +451s`）⇒ **那 7 分半设备完全不可达**（telnet/ping 都不通），差点被误判成「掉链 / guard 没自愈」—— 其实是 guard **一次都没动手**（`heals=0 kills=0`）；
    - ⇒ **失联时先看 uptime 跳变**（`/user/r7s_idle.log` 的 `SUSPEND DETECTED`），再怀疑链路；
    - ⇒ 短睡不能当「省一点电」的手段：**既不长、也不可预测，还会在最不该断的时候断链**。唯一形态化的省电形态是**深睡**（断网 + 48 h + 电源键/触摸唤醒）。
34. ⚠️ **挂起恢复后 `r7s_user_present` 停在 false** ⇒ 空闲判定**不再触发** ⇒ 设备不会自己再睡（直到人动一次）：
    - 空闲判定的入口是 `if threshold > 0 and r7s_user_present` ⇒ 「不在场」时整块被跳过；
    - 而「挂起恢复后强制上锁」只上锁、**不**把在场状态置回 true ⇒ **第二次**判定永远不发生；
    - 实测：15:08:29 醒来后到 16:55 **再没有挂起过**（`idle.log` 只有 `alive` 行）；
    - ⇒ 实际产品节奏 = **「人动一下 → 5 分钟后睡 → 醒（还锁着）→ 人再动一下 → …」**，一轮一轮；**不是**「一直睡到人回来」。
35. ⛔ **framework 锁屏样式有两个坑，K 图案那条路没有**（2026-11-15 19:13 真机实录）：
    - **现场**：`r7s_lock_style = framework`；用户 19:12:58 点一下 ⇒ `close widget: ScreenSaver`（框架屏保 `onTap = onClose` ⇒ **一点就解锁**）⇒ 微信读书界面出现；19:13:08 按电源键 ⇒ 端口按「开关式」语义**上锁** ⇒ 锁屏画出来（19:13:09）⇒ **19:13:10 锁屏自己被关掉**（1 秒后）⇒ 19:13:11 广播 Resume ⇒ **KOReader 其实已解锁**，可 e-ink 屏上**还留着锁屏那一帧** ⇒ 用户看到「屏幕像锁着、其实醒着」。
    - **根因一（谁关的）**：`onAnyKeyPressed` 与 `ExitScreensaver` 在框架 Lua 里**没有任何调用点**（2026-11-15 全树 grep 确认）⇒ 它们由 **C 模块 `libs/libkoreader-input.so`** 派发。而 framework 那条路的 `Screensaver:show()` 要做 **e-ink 整屏 GC16 刷新**（≈1 s 的 SD I/O）⇒ **输入线程被阻塞** ⇒ 电源键事件的「派发给顶层 widget」那一段，等**锁屏 widget 建好之后**才跑 ⇒ **这个键把它自己刚建的锁屏关了**。
    - **根因二（为什么留残帧）**：框架的关闭路径是 `ScreenSaverWidget:onClose` → `UIManager:close(self)` —— **不带刷新参数** ⇒ `_refresh(nil)` ⇒ **一个像素都不重画** ⇒ e-ink 保留最后一帧。（我们自己的 K 子类重绑成 `UIManager:close(self, "full")` 就是为了避开这条。）
    - **K 图案为什么免疫**：① 我们的锁屏走 **PARTIAL** 局部刷新（不闪、几乎不阻塞输入线程）⇒ 键事件的派发段在 widget 存在**之前**就跑完 ⇒ 键碰不到它 ⇒ **锁得住**（11-05 真机复验「锁屏后只有 Suspend、再无 Resume」就是这条）；② 关闭带 `"full"` ⇒ 会重画 ⇒ 不留残帧。
    - ⇒ **结论：framework 那条路必须把它的 widget 也重绑**（见第 36 条）—— 2026-11-15 已修。
36. ✅ **framework 锁屏的两个坑已修**（2026-11-15，**用户拍板：不要 K 锁屏，默认按 KOReader 原生那套处理**）：
    - **改法全在 widget 实例上，不改框架源码**（`device-r7s.lua` 的 `r7s_rebind_framework_lock`）：
        ① **关闭重绑成带 `"full"`** ⇒ 关掉会重画 ⇒ **不留残帧**（同时修好了「点屏解锁留残帧」—— 框架的 `onTap = onClose` 也是无参 close）；
        ② **「电源键上锁」后 4 s 宽限期**：忽略按键与点屏 ⇒ 上锁那一下按键碰不到它 ⇒ **不会自我反锁**；
        ③ 实例上遮住框架基类的三个**赋值**绑定（`onAnyKeyPressed` / `onExitScreensaver` / `onTap`）—— 框架派发走的是实例字段 ⇒ 遮住即生效。
    - **宽限期只给「电源键上锁」**（`lock_screen({key_lock=true})`）：自动上锁是定时器触发的、没有按键在途 ⇒ 用户随后点一下应该能**马上**解锁。
    - **宽限期 4 s 的依据**：框架 `Screensaver:show()` 的整屏 GC16 刷新实测 ≈1–2 s（19:13:08.04 按键 → 19:13:10 才派发到 widget）⇒ 4 s 留余量。**残余风险**：那张 SD 卡在变坏，刷新超过 4 s 时旧毛病会复现。
    - **框架屏保默认内容**：`screensaver_type` 停在上锁时若为 "disable" ⇒ 端口会**写成 "cover"（书封面）** ⇒ 这就是用户要的那张「锁屏壁纸」；用户之后可在框架的「Sleep screen」菜单里换成随机图 / 阅读进度 / 文字。
    - ⇒ **「倒计时到点就画锁屏壁纸」本来就是我们的行为**：空闲判定（`/user/r7s_idle_seconds`，默认 300 s）到点 ⇒ 判离开 ⇒ **同一刻上锁并画出壁纸** ⇒ 60 s 后才二次核对要不要整机挂起（2026-11-15 19:54:27 实录：`空闲 321 秒 ⇒ 判为用户离开 ⇒ 并自动上锁`）。误差 = **tick 粒度 60 s**（`R7S_IDLE_TICK_SEC`）。
37. ✅ **「待挂起被误取消」这个故障已消失**（2026-11-15 21:12:45 真机）：
    - 时间线：`21:11:45 空闲 335 秒 ⇒ 判为用户离开 ⇒ 并自动上锁` → `21:11:45 已判用户离开 ⇒ 待挂起（60 秒后二次核对）` → `21:12:45 触发整机挂起（厂商链 /opt/script/gotosleep）up=788` ⇒ **60 s 窗口走完，日志里一条「待挂起已取消」都没有**；
    - 挂起**真的发生**了：`dmesg` 有完整 suspend/resume（`PM: noirq resume` / `PMIC0: resume from sleep` / `PM: suspend exit 2026-11-15 13:12:54.523754211 UTC`）；`21:12:54 从整机挂起恢复（uptime 跳了 9 秒）⇒ 强制上锁`；
    - **网络确实断了**：guard 在 `21:13:04` 记 `no wlan0 -> ins_wifi_mod + bring up link NOW` ⇒ 睡的那几秒里 `wlan0` 确实没了；
    - **厂商时长配置也还原了**：`/home/Settings/autolockkey.conf` 与 `.r7sorig` 逐字节一致。
    - ⚠️ **但这一轮还不足以证明修复本身**：窗口内**零输入**（见第 38 条）⇒ 「锁屏期间不刷活动戳」那条腿**根本没被触发**。要真正验收，必须让一次触摸落在 **60 s 窗口之内**。
38. ⭐ **触摸是唤醒源** —— 手指在**挂起期间**碰到屏就把 CPU 叫醒（2026-11-15 21:12:53 实录）：
    - 厂商 `alarm_suspend` 自己打的 trace：`do_suspend before supend suspend_time(1794748371) alarm_time(1794921171)` ⇒ 闹钟比当前时间**晚 172800 s = 48 h 整** ⇒ **不是闹钟叫醒的**；
    - 而 KOReader 收到的 `BTN_TOUCH` 事件时间戳是 `1794748373.573191`（= suspend_time + 2.6 s，**落在挂起窗口内**），坐标 `X=1620 Y=235` ⇒ **手指在设备睡着时还搭在屏上** ⇒ 触摸芯片把 CPU 叫醒 ⇒ `do_suspend wakeup ... current(1794748374)`、`dur=3`；
    - ⇒ **「只睡 3 秒」是人的手指造成的，不是缺陷**。无人触碰时它会睡满 48 h（P4–P7 已验过 844 s / 4530 s）。
    - ⇒ **产品含义**：深睡不是「谁碰都不醒」，而是「**碰一下就醒**」⇒ 想要「深度不被打扰」就得靠**关机**而不是深睡。
39. ⭐ **厂商 `alarm_suspend` 的 RTC 闹钟是可信的**（2026-11-15 21:12:50 实录）：
    - 它的 trace 会打印 `get_enabled filename=/home/Settings/autolockkey.conf ⇒ used = true length= 2880` ⇒ **它读的就是我们改的那份配置** ⇒ 我们把 `length` 改成 2880（分钟）确实换来了 **48 h** 的闹钟；
    - 同一次 trace：`do_suspend dur=3 variation=172797` ⇒ 实睡 3 s、剩余 172797 s；
    - ⇒ **深睡的「48 小时」不是我们口头承诺，是厂商闹钟实测值**。
40. ⚠️ **「挂起恢复后强制上锁」会被排队的那次触摸立刻解掉**（2026-11-15 21:12:54）：
    - 恢复后端口先 `lock_screen()`（强制上锁），紧接着**挂起期间攒下的那次触摸**被送上来 ⇒ 框架 `onTap = onClose` ⇒ `close widget: ScreenSaver` ⇒ **又解锁了**；
    - ⇒ **触摸唤醒的结局 = 已解锁**（人来了，合理）；**RTC 闹钟唤醒的结局 = 仍锁着**（没人来，合理）；
    - ⇒ 代价：唤醒瞬间会连着刷**两屏整屏**（锁屏壁纸 → 界面）⇒ 可见的闪一下。若要消掉，得让强制上锁也带宽限期（代价：醒来要动两次）。
41. ℹ️ 厂商 `gotosleep_suspend` 里的 `/opt/script/disconnect_wifi` 会返回 **254**（qpe 不在 ⇒ 它的 IPC 没有服务端）—— **无害**：我们自己已经先跑过 `disablewifi` 断网了（`/user/r7s_net.log` 证实 `no wlan0`）。别把这个 254 当成「断网失败」。
42. ✅ **「无人干扰深睡」整轮通过（2026-11-15 21:39–21:51，真机）**：
    - `21:39:46 空闲 360 秒 ⇒ 判为用户离开 ⇒ 并自动上锁` → `21:39:46 已判用户离开 ⇒ 待挂起` → **`21:40:46 触发整机挂起`（正好 60 秒整，零取消行）** → `21:40:51 深睡准备 true 时长:length=2880 断网:0`；
    - **无人干预睡了 10 分 27 秒**：`idle.log` 记 `SUSPEND DETECTED: uptime jumped +623s (prev=495 now=1118)`，端口记 `从整机挂起恢复（uptime 跳了 627 秒）⇒ 强制上锁`；
    - 睡着的 10 分钟里**完全不可达**（Mac 侧 ARP `incomplete` / ping 100% 丢 / 2323 CLOSED）⇒ 这就是深睡该有的样子；
    - 醒来后 guard 自愈（`healthy carrier=1 ip=192.168.1.8 supp=1 kills=0 heals=0`）⇒ 生命通道自己回来了。
43. ⭐ **这一轮的唤醒源是「触摸」，不是电源键**（2026-11-15 21:51:14）：
    - `/tmp/ko.out` 里**没有任何** `code: 116 (Power)` 事件，只有 3 条 `BTN_TOUCH`；
    - ⇒ 与第 32 条（「唤醒那一下手势被内核吃掉」）**不完全一致**：这次触摸事件**被送到了 userspace**，而且因为它是「点一下」⇒ 触发了框架 `onTap = onClose` ⇒ **刚强制上锁的锁屏被立刻解开** ⇒ **触摸唤醒的结局 = 已解锁**（与第 40 条互相印证）；
    - ⇒ 所以「醒来后要再动一次」不是铁律，**取决于唤醒源**：电源键唤醒可能需要再动一次，触摸唤醒直接就是解锁态。
44. ✅ **「待挂起被误取消」的修复通过真机验收**（2026-11-15 23:26–23:32）：
    - `23:26:27 已判用户离开 ⇒ 待挂起（300 秒后二次核对）`（窗口 = 文件 `/user/r7s_suspend_confirm` 定的 300 s）；
    - `23:31:27`（窗口走完）⇒ **没有任何「待挂起已取消」行** ⇒ 真的挂起了；
    - `idle.log`：`[23:32:15] up=1376s SUSPEND DETECTED: uptime jumped +43s (prev=1333 now=1376)`；
    - **网络真断了**：guard 在 `23:32:17` 记 `no wlan0 -> ins_wifi_mod + bring up link NOW`（⇒ 睡的时候 `wlan0` 确实没了），`23:32:28` 拿到 DHCP；
    - ⇒ 锁屏期间的输入**既没有取消挂起、也没有刷新活动戳** ⇒ 修复生效。
45. ⛔ **uinput 注入这条路走不通（除非改开机链）**（2026-11-15 23:27 实测）：
    - 注入器（`build/r7s/koreader-port/r7s-touch-inject.lua`）工作正常：虚拟设备建出来（`/dev/input/event7`），事件也写进去了（`[r7s-touch] swipe (300,700) -> (900,700) hold=600ms steps=12`）；
    - 但 **KOReader 一个字节都没收到** ⇒ 根因：**它的输入模块只在启动时枚举 `/dev/input/event*`** ⇒ **启动之后创建的节点它根本不认识**；
    - ⇒ 想无人注入，必须让注入器**在 KOReader 之前**起（开机链里）⇒ 那是改 `/opt/script/startqpe` 的事（AGENTS §3.4），本轮不做；
    - ⇒ **结论：P8 这类「需要一次真实触摸」的验收，没法靠注入自动化** ⇒ 只能靠人划屏，或把注入器进开机链。
46. ⭐ **「深睡 48 小时」的真实语义 = 厂商 RTC 闹钟的兜底**（2026-11-15 用户拍板订正）：
    - 厂商 `alarm_suspend` 的 trace：`alarm_time = suspend_time + 172800`（**正好 48 小时**）⇒ 闹钟到点 ⇒ **设备自己醒** ⇒ guard 把网络装回来 ⇒ **网络会恢复**（用户原话：「超过 48 小时网络又恢复了？不符合逻辑吧」）；
    - ⇒ 用户要的是「**深睡就是断网，睡到人按键/触摸醒**」⇒ 端口的 `R7S_DEEPSLEEP_MINUTES` 从 **2880（48 h）改成 43200（30 天）** ⇒ 兜底还在，但正常情况下它一直睡到你碰它；
    - ⇒ 菜单里那一项的文案也从「离开后深睡（断网 48 小时）」改成「**深睡（断网，睡到人按键/触摸醒）**」。
51. ⭐ **「30 天」是厂商 RTC **闹钟**（=「自己醒」的兜底），不是 RTC 时钟**（2026-11-16 00:30 用户提问引出）：
    - 机制：`r7s_deepsleep_prepare()` → `r7s_lockkey_set_minutes(R7S_DEEPSLEEP_MINUTES)` 把分钟数写进 `/home/Settings/autolockkey.conf` 的**最后一个** `length=` ⇒ 厂商 `alarm_suspend` 读它（`get_enabled filename=/home/Settings/autolockkey.conf ⇒ used=true length=2880`）⇒ 在挂起前设 RTC 闹钟 `alarm_time = suspend_time + length×60`；
    - ⇒ 闹钟到点 = **设备自己醒** ⇒ guard 把网络装回来 ⇒ **网络会恢复**（用户 11-15 反对的正是这件事）；
    - ⛔ **和「时钟」是两件事**：这台机器**没有接电池的 RTC**（`/dev/rtc0` 是 sunxi always-on 域，断电就丢纪元）⇒ 时钟是**联网时重新校准**的（guard 的 `r7s_time_sync.sh`）⇒ **这个数字与时钟精度无关**；
    - ⚠⚠ **闹钟「响得起来」这件事从来没验过**：只证明了「闹钟被正确设上了」（厂商 trace 里的 `alarm_time`），**从未观测到它到点真的把设备唤醒** —— P5 那轮特意把闹钟推到 +3 h 来证明「醒的是按键不是闹钟」，所以闹钟那条唤醒路径**至今零证据**；
    - ⇒ **推论：今天讨论「30 天还是 7 天」在证据上是空的** —— 如果闹钟那条路不可靠，两个数字都只是摆设；**先验闹钟能不能叫醒，再决定数字**。
52. 📏 **「电池撑不到闹钟」这个担心在数量级上不成立**（2026-11-16 00:30 算账）：
    - 电池设计容量 **3000 mAh**（`energy_full_design=3000`）；
    - 醒着放电流实测 ≈ **−180 mA**（6 %/h ⇒ 满电只撑 ≈17 h）—— 这才是「放着不管就死」的原因；
    - 深睡时 WiFi 被拆、CPU 停、e-ink 静态 ⇒ 挂起电流应是**亚 mA 级**（旁证：关机插电 70 min 能进 0.843 Ah ⇒ 关机负载 ≈ 0，板上静态电流极小）；
    - 换算成「几天放平」：**要 7 天把电放平，挂起电流得接近 18 mA**；要 30 天放平得 4.2 mA ⇒ 两者都比「醒着的 180 mA」低一个数量级 ⇒ **30 天和 7 天都远不到「电池平」**；
    - ⚠ **但这是推算，不是实测**：本机**从没测过跨天的挂起耗电**（只有 34 min / 627 s / 4530 s / 255 s 这几轮）⇒ 真数字只能靠「记 `charge_counter` → 睡 → 再读」（`charge_counter` 是**唯一**真实的电荷计数器，µAh；`current_now` 在充电态是噪声）。
53. ✅ **产品形态在真机上自己跑通了**（2026-11-16 00:16 / 00:24 两轮，无需人工干预）：
    - `00:15:58 空闲 360 秒 ⇒ 判为用户离开 ⇒ 并自动上锁` → `已判用户离开 ⇒ 待挂起（10 秒后二次核对）` → `00:16:58 触发整机挂起（厂商链 /opt/script/gotosleep）up=489`；
    - `00:23:08 空闲 347 秒 ⇒ …` → `00:24:09 触发整机挂起 … up=919`；
    - `idle.log`：`00:28:30 up=1180s SUSPEND DETECTED: uptime jumped +255s (prev=925 now=1180)` ⇒ **实睡 255 s**，由人碰醒；
    - ⇒ 反悔窗口回到内部 10 秒后，**「5 分钟空闲 → 上锁 → 10 秒 → 整机挂起 + 断网」这条链完全按设计走**，无人干预。
54. 🔌 **插电后它不再自动睡**（2026-11-16 00:29 实测，符合预期但值得记）：
    - `idle.log`：`00:29:10 up=1221s PWR changed 0 -> 1 (ac=1 usb=0 batt=Charging cap=56%)` ⇒ `00:29:15 GATE changed 0 -> 1 (mode=ac)`；
    - ⇒ 保活闸门按「插电档」建起来 ⇒ **插电时设备不会进深睡**（要睡得先拔电或把 `/user/r7s_keepawake` 改成允许挂起档）；
    - 充电实测：`current_now` **+864 mA**（输入）、`charge_counter` 每 10 s +3 mAh（**净进电池 ≈ 0.3 A**）、电压 3.942 → 3.946 V ⇒ 56 % 起按 0.3 A 净充 **≈4.4 h 满**；
    - ⚠ `usb/online` 仍是 **0** 而 `ac/online` 变 1 ⇒ 又一次印证「判外部供电要 `usb/online` + `battery/status` 取或，单独看 `usb/online` 会误判成没插电」。
55. 🔴 **「插电 → 拔电」这条路径上，设备会永远醒着**（2026-11-16 09:00 真机实录 + 代码级根因）：
    - **实录**：11-15 23:34 开机 → `00:34:28 空闲 340 秒 ⇒ 判为用户离开 ⇒ 并自动上锁` → `00:35:29 待挂起已取消（闸门在 ⇒ 保活档位不允许睡）`（**充电线 00:29 才插上**）→ `07:19:49 keepawake OFF (ext power offline 20s)`（拔电）→ **8 h 46 min 零挂起**，电量反而充到 **91%**，`ko.out` 里 **00:34 之后再没有一次「判为用户离开」**；
    - **根因（三处，纯代码可证）**：
      ① `lock_screen()` 末尾 `r7s_set_user_present(false)` ⇒ **上锁就把「在场」置 false**（:2109）；
      ② 空闲 tick 的「判为用户离开」整块被 `if threshold > 0 and r7s_user_present` 包着 ⇒ **一旦上锁就永久进不去**（:2739）；
      ③ `r7s_suspend_try` 在检查阻断条件**之前**就 `r7s_suspend_pending_at = nil` ⇒ 被闸门/供电取消时**连武装状态一起销毁**，而 ①② 又保证**没有任何路径能重新武装**；
    - ⇒ **「插电时不睡（免得拔电即断电没电用）」这条规则，把设备永久卡在「永远不会睡」** —— 而这正是「无人值守」最常见的使用方式（夜里充电、白天拔电带上路）；
    - ✅ **修复**（`426c5f1` + `5073d0b`）：闸门 / 外接供电 / 原厂 qpe 这三个**持续性**条件改成「**暂缓**」而不是「取消」⇒ **保留武装**，条件一解除就挂起；空闲 tick 增加「已判离开但武装丢了 ⇒ **重新武装**」的兜底；阻断原因只记一次日志（不刷屏）；
    - ⚠ **状态机教训（写给以后）**：**「暂缓」与「取消」必须分开** —— 前者等条件解除、后者是终态；而且**「在场」这个广播状态不能拿来当判定条件**（上锁会改它）。这两条合起来就是「设备醒着但永远不会睡」的配方。
56. ✅✅ **RTC 闹钟真的能自己把设备叫醒 —— 这条腿从「零证据」变成硬证据**（2026-11-16 21:48–21:58 真机实测，修复版 `67a08da2…`）：
    - **前置**：`21:48:01` 用户手动长按断电 + 短按开机（唯一合法的重载方式，AGENTS §0.1）⇒ 新进程 pid 1469、端口文件 md5 `67a08da2…` ⇒ **跑的是修复版**；guard 的保活闸门在开机瞬间被拉起（20 s 去抖还没判完外接供电），`21:48:28` `keepawake OFF (ext power offline 26s)` 撤掉 ⇒ `/tmp/ignorepowerbutton` 不存在；`ac=0`、Discharging ⇒ **两条阻断条件都不成立**；
    - **链路（`/tmp/ko.out`，本次全新进程）**：
      - `21:49:03 空闲停报阈值 = 300 秒（来源 /user/r7s_idle_seconds）`、`空闲自动挂起 = on（已武装：拔电 + 空闲到点会真挂起）`；
      - `21:55:03 空闲 360 秒 ⇒ 判为用户离开 ⇒ 并自动上锁` → `21:55:04 已判用户离开 ⇒ 待挂起（10 秒后二次核对）` → `21:56:04 触发整机挂起（厂商链 /opt/script/gotosleep）up=488`；
      - `21:56:09 深睡准备：RTC 兜底时长 = 2 分钟` + `深睡准备 true 时长:length=2 断网:0` ⇒ **文件钩子 `/user/r7s_deepsleep_minutes` 生效**（写 2 就用 2，不重启）；
      - `21:58:10 从整机挂起恢复（uptime 跳了 126 秒）⇒ 强制上锁`；
    - **网络真断了**：醒来后 MAC 在 LAN 上**完全扫不到**（`r7s_find.py` ⇒ device not found）+ 2323 端口关 ⇒ 整机深睡期间 `wlan0` 确实没了；
    - **内核侧（这次是全新内核 ⇒ 环形缓冲没被 SD 卡 RTO 刷掉，终于读得到）**：
      - `PMIC0: resume from sleep`；
      - `Suspended for 117.370 seconds`；
      - `PM: resume of devices complete after 221.058 msecs`；
      - `PM: suspend exit 2026-11-16 13:58:10.547239125 UTC`；
      - **`alarm_release: clear pending alarms 1`**（内核在 resume 后释放那个 pending 的闹钟）⇒ 唤醒源就是它；
    - ⭐ **怎么排除「是人碰醒的」**（这一步是本条结论的全部重量所在）：`ko.out` 在 `21:58:10` **没有任何一行「广播 Resume」** —— 而**任何**触摸/按键输入都会经输入钩子广播 Resume（第 51 条同款判据）⇒ **那一下没有任何输入** ⇒ 唤醒源只能是 RTC 闹钟；再加上实睡 **117–126 s ≈ 设定的 120 s（误差 ~1 s）**；
    - ⇒ **同一次验收顺带把第 55 条验成了**：旧代码在「已上锁 + 无供电 + 闸门已撤」这个场景下**永远到不了「触发整机挂起」**（第 55 条的 ①②③），而修复版在同样条件下 **21:56:04 准时挂起** ⇒ 「插电→拔电 ⇒ 永远醒着」这个产品级 bug **已修复并现场复验**；
    - ⚠ **但「30 天」这个长时程仍未验**：本次验的是 **2 分钟**。上一轮（11-16 凌晨，旧代码）设的是 **43200 分钟 = 30 天**，厂商二进制自己记 `dur=4841 variation=2587159` ⇒ **只睡了 80.7 min 就自己醒**（当时排除了插电：唤醒在插电前 36 s）⇒ **长时程闹钟守不住**这件事**仍未解释**（dmesg 当时已被冲掉）。⇒ 现在这台设备正以**默认 30 天**睡着（`r7s_deepsleep_minutes` 已删 ⇒ 端口读回 43200）⇒ 若它在 ~80 min 后自己醒，就是**长时程不可靠**的复现（届时是全新内核，能抓到唤醒源）；若它一直睡下去 ⇒ 昨晚那次的早醒另有原因（不是闹钟）。
57. 🔧 **调试期间必须先关掉「空闲自动挂起」**（2026-11-16 22:1x 用户拍板 ⇒ 已写进 `.agents/skills/r7s-device-debug/SKILL.md`）：
    - **事实**：插电时保活闸门（`/tmp/ignorepowerbutton`）在 ⇒ **不睡**；**拔电后一个 idle tick 内就可能睡**（默认阈值 300 s）⇒ **telnet 会当场被切断**；
    - **不是假设**：11-16 21:56:04 那一睡就把当轮的验证通道切断了（2 min 后才自己回来）；
    - ✅ **解法（零重启）**：`/user/r7s_suspend` **不缓存、每个 tick 现读** ⇒ `echo off > /user/r7s_suspend` **运行时立刻生效** ⇒ 调试前执行、收工 `echo on > /user/r7s_suspend` 复原；
    - ⚠ **对比**：`/user/r7s_idle_seconds`（阈值）**只在第一个 tick 读一次**（坏卡，别每分钟读）⇒ **远程改它要重启才生效** ⇒ 屏上菜单改则是「写文件 + 更新内存」⇒ 立即生效。⇒ **远程调试只能用 `r7s_suspend` 这一个开关**；
    - 📏 **电流消耗改成常规记录**（同日用户拍板）：每次探测顺手读 `current_now`（瞬时 µA，**充电态是噪声**）与 `charge_counter`（累计 µAh，**唯一可信**）⇒ 形成时间序列；**睡眠期根本读不到**（设备睡着 ⇒ telnet 断）⇒ **睡眠平均电流只能按 Δcharge_counter / Δ时间 算**（第 52 条）；
    - 📋 **取消「30 天长时程闹钟」的专项观测**（同日用户决定）：闹钟机制本身已在 21:58 用 2 分钟档验成（第 56 条 ⇒ 硬证据）⇒ 30 天量级不再单独盯 ⇒ 观测器降级为「睡眠/醒来取证 + 电流记录」；
    - ⚠ **顺带一条产品侧的已知风险**（待观察，不阻塞）：**无人值守 + 有人回家碰屏** ⇒ 触碰会把 `present` 翻回 true ⇒ 设备再睡 ⇒ **用户摸到的第一屏是锁屏而不是书页**。
58. 🔴 **P8「窗口内有触摸也不取消挂起」在 framework 锁屏下不成立 —— 命题要重写**（2026-11-16 23:30 真机实录）：
    - **实测链路**（`/tmp/ko.out` + dmesg 交叉）：
      ```
      23:30:18 INFO  r7s: 空闲 339 秒 ⇒ 判为用户离开 ⇒ 并自动上锁
      23:30:18 INFO  r7s: 广播 Suspend ⇒ 插件 suspended= true state= suspended
      23:30:18 INFO  r7s: 已判用户离开 ⇒ 待挂起（ 300 秒后二次核对；期间有输入就取消）
      23:30:35 INFO  r7s: 广播 Resume ⇒ 插件 suspended= false state= stopped   ← 同一秒 dmesg: gtp_touch_down: 367 644（×3）
      23:35:18 INFO  r7s: 待挂起已取消（用户回来了：已解锁 ⇒ 在场状态变回 true）
      ```
      （窗口 = `/user/r7s_suspend_confirm`=300，23:30:03 写、23:30:18 武装那一刻才读 ⇒ 正好赶上）
    - **发生了什么**：framework 锁屏被那一下**划掉了**（KOReader 原生 screensaver：任何交互即关）⇒ 走到 `onCloseWidget` → `r7s_lock_screen_closed()` → `r7s_set_user_present(true)` ⇒ **`present` 翻回 true** ⇒ 窗口走完时 `r7s_suspend_try` 走 ① 分支 ⇒ **取消挂起**；
    - ⭐ **这不是 11-05 那个 bug，也不是 11-15 修复的回归**：11-15 的修复（`da30de1`）堵的是「**不产生解锁**的锁屏输入不刷活动戳」；而这次是**真的解锁了** ⇒ 语义上「人确实回来了」⇒ **取消挂起是正确的**（反悔窗口的本意就是「人回来就别睡」）；
    - ⇒ **P8 的命题必须重写**：在 framework 锁屏下，**真人的任何能解锁的触摸都会取消挂起**（所以「窗口内有触摸也不取消挂起」**无法用真人触摸构造**）。真正的命题应是：「**不能解锁锁屏的输入**（电源键——按 I9 不算「用户回来」；或不解锁的幽灵触摸）在窗口内**不**取消挂起」；
    - 🔴 **由此暴露一个与已修 bug 镜像的产品风险**：**无人值守时，一次误触/幽灵触摸 ⇒ 解锁 ⇒ `present=true` ⇒ 取消挂起 ⇒ 设备不睡**（今天刚修的那个是「武装被销毁」，这个是「武装被取消」）⇒ **framework 锁屏下「幽灵触摸 ⇒ 永远醒着」这条路依然存在**（K 锁屏下划屏不解锁 ⇒ 没有这条路 —— 这也是当年选 K 的理由之一）。⇒ **待定方案**：锁屏期把「解锁」与「在场」解耦（解锁不翻 `present`，只有电源键/明确手势才算「人回来」）—— 但这会改动 SPEC I6/I9 的语义，**需要产品决策，暂不动代码**；
    - 📏 **顺带把「电流消耗」测出了第一组数**（同日，用户要求常规记录）：
      - 醒着时：`current_now` 与 `Δcharge_counter` **互相印证** ⇒ 23:28:02→23:32:18 实测 **211 mA**（Δcc=15,000 µAh / 4.27 min）；
      - **睡眠期的电流读不到**（设备睡着 ⇒ telnet 断）⇒ 只能用 Δcc 跨睡眠段反推；而这一段里醒着的 158 min 与睡着的 79 min 混在一起，**醒时电流 150–215 mA 的波动噪声（±30 %）压过了睡眠段的量** ⇒ **这一轮给不出可信的睡眠电流**（粗算落在 0–40 mA 的宽区间里，什么都证明不了）；
      - ⇒ **要拿到可信数字，只有「睡前读一次 cc、睡醒后再读一次」这一种办法**（SPEC 第 52 条）⇒ 观测器把 cc 写进每 10 min 的心跳行 ⇒ 任何一次睡眠的前后读数都自动在案；当前基准：**cc=2,444,000 µAh @ 23:36:40**（cap 82 %）。
59. 🔧 **判别「幽灵触摸」的方法已经就位：ko.out 的「广播 Resume」× dmesg 的 `gtp_touch_down` 逐秒对照**（2026-11-16 23:36–23:46 实测）：
    - **为什么需要它**：第 58 条说「framework 锁屏被划掉 ⇒ 解锁 ⇒ `present=true` ⇒ 取消挂起」⇒ 若某次「取消挂起」**没有**对应的触摸事件 ⇒ 就是**幽灵触摸**（无人碰屏却解锁）⇒ 那条「设备永远醒着」的路就被实证了。**dmesg 本来就记每一次触摸的坐标与次数** ⇒ 不需要新代码，只要把两个时间轴对起来。
    - ⭐ **对时方法**：dmesg 的时间戳是 **monotonic**（挂起期间**不前进**）⇒ 跨睡眠比较必须**减去累计挂起秒数**；而**同一段不跨睡眠**的事件，直接用 dmesg 的**相对差值**即可（本轮就靠它定位）。
    - **本轮实测（23:36:18 起的一整轮）**：
      ```
      ko.out 23:36:18 空闲 344 秒 ⇒ 判为用户离开 ⇒ 并自动上锁
      ko.out 23:36:18 广播 Suspend
      ko.out 23:36:19 已判用户离开 ⇒ 待挂起（ 300 秒后二次核对）
      ko.out 23:39:24 广播 Resume                     ← 解锁
      ko.out 23:41:19 待挂起已取消（用户回来了：已解锁 ⇒ 在场状态变回 true）
      ko.out 23:45:19 空闲 355 秒 ⇒ …并自动上锁 / 广播 Suspend
      ko.out 23:45:19 已判用户离开 ⇒ 待挂起（ 10 秒后二次核对）   ← 默认窗口回来了
      ko.out 23:45:22 广播 Resume                     ← 3 秒后又被解锁
      ko.out 23:46:19 待挂起已取消（用户回来了：已解锁 ⇒ 在场状态变回 true）
      dmesg  [1961.375] gtp_touch_down: 682 592   ×2   ← 对应 23:39:24 的解锁
      dmesg  [2320.073] gtp_touch_down: 219 352   ×3   ← 对应 23:45:22 的解锁
      ```
      （dmesg 的 [1961]−[1432]=529 s ⇒ 23:30:35 + 529 = **23:39:24** ✓；[2320]−[1432]=888 s ⇒ **23:45:22** ✓）
    - ⇒ **两次「解锁取消挂起」都对应真实的触摸事件** ⇒ **幽灵触摸这条路：有机制、尚无实证**；
    - ✅ **用户确认**（2026-11-16 23:5x）：23:39 与 23:45 那两下是**他本人在设备跟前试锁屏时碰的** ⇒ 本轮**幽灵触摸确认无实证** ⇒ **语义不改**（I6/I9 一行不动）⇒ 改用**证据盯**（下条）；
    - ⇒ **风险的真实边界**（别把它想得太大）：**单次**误触只会延迟**一个循环**（上锁→武装→取消 ⇒ 约 6 分钟后再来一轮）；能让设备**一直**醒着的是**持续性**误触源（屏边受潮/静电/坏点/一直压着的边角）⇒ 属于「低概率、后果明确」；
    - ⇒ **因此暂不改代码**（减熵）：**机制不改**，改用**证据**盯 —— 以后任何一次「取消挂起」，去 dmesg 里对一下有没有 `gtp_touch_down` ⇒ 没有 ⇒ 就是幽灵触摸 ⇒ 再动 I6/I9 语义；
    - 📏 **顺带三条实测事实**（都写下来免得再踩）：
      - **窗口长度确实在「武装那一刻」读一次**（第 58 条的设计）：23:36:19 武装时读到 **300 s**（尽管 23:36:40 已把钩子文件删了）⇒ 下一轮 23:45:19 武装才回到默认 **10 s** ✓；
      - `/user/r7s_suspend.count`（本轮读到 **61**）是**既有计数文件**，与本轮无关 ⇒ 别把它当开关；
      - dmesg 里 `sunxi-mmc sdc1: … err, cmd 52, RTO !!` 刷屏 ⇒ **⚠ 不是「SD 卡在坏」**：`sdc1` 是 **WiFi 的 SDIO 芯片**（SDIO 不产生 block 设备），**这台设备没有在用的外置 SD 卡**；这些 RTO 行是**整机挂起期间** MMC 主机打不通 WiFi 芯片留下的（§13.C 已两次订正）⇒ **它是挂起的「后果」，不是原因**；但它**确实会把 dmesg 环形缓冲刷掉 ⇒ 取证要趁早**（第 56 条同款教训）；
    - 🛠 **telnet 通道的两条新坑（观测器今晚栽过）**：
      - **长命令会被回显折行吃掉中段** ⇒ 探测命令一律**拆成每行 < 80 列的短行**（实测 160 字符单行仍安全，但不赌）；
      - **解析要用字段匹配**：`awk '$1=="ST"…'` ⇒ 用 `/ ST /` 会**匹配不到行首就是 ST 的输出** ⇒ 探测永远失败 ⇒ 观测器**误报「DEVICE WENT DOWN」**（已修：改字段匹配 + **连续两次失败**才判「睡下」）。
60. 🔴🔴 **隔夜「深睡」实测：醒来变半活态 —— 设备当天耗光电、19:08 插电才重新开机**（2026-11-16 23:51 → 2026-11-17 19:08 的完整尸检）：
    - **一句话**：昨晚它**真的睡下了**，但**今天早上 07:35 自己醒了**，醒来后**网络没回来、界面不动、guard 和设备侧心跳都没复活** ⇒ 设备以「半活僵尸态」空耗 **11.5 小时** ⇒ **电量耗尽被 PMIC 断电** ⇒ 屏幕冻在最后一帧（文件管理器界面）⇒ 用户看到的就是「卡死 + 应该是没电了」；
    - **时间线（全部来自设备自己的日志 + 观测器）**：
      | 时刻 | 事件 | 证据 |
      |---|---|---|
      | 11-16 23:51:37 | 睡前最后一次读数：**cc=2,398,000 µAh**、180 mA、ac=0 | 观测器心跳行 |
      | 11-16 23:51:55 | **guard 最后一条日志**（`pwr CHANGE … cap=80`） | `/user/r7s_net.log` |
      | 11-16 23:47:23 | 设备侧心跳最后一条 | `/user/r7s_idle.log` |
      | 11-16 ~23:52 | **深睡**：断网 + 挂起（RTC 兜底 30 天）⇒ 此后整机不可达 | 观测器连丢 19 h |
      | 11-17 07:35 | **设备自己醒了**：KOReader 写 `settings.reader.lua`（`.old` 是 11-16 23:31 那份）⇒ **KOReader 进程确实恢复了** | `/user/koreader/` 的 mtime |
      | 11-17 07:35→19:08 | **没有任何日志**：guard 无、net.log 无、idle.log 无 ⇒ **网络没重建** | 两份日志都断在 11-16 23:51 / 11-17 19:09 |
      | 11-17 ~19:00 | **电量耗尽** ⇒ PMIC 断电（屏幕保持最后一帧 ⇒ 看着像「卡住」） | cc 归零 |
      | 11-17 19:08:37 | 用户插上充电器 ⇒ **PMIC 自动上电** ⇒ 全新内核（RTC 还没校时，日志时间戳是 `1970-01-01 11:39:18`） | 观测器 `REBOOT DETECTED: uptime 7423 → 37` |
      | 11-17 19:09 起 | 正常：guard `healthy`、KOReader pid 1471 在跑、868 mA 充电 | `r7s_net.status` |
    - 📏 **耗电账（本项目第一次拿到「深睡期」的数）**：
      - Δcc = 2,398,000 − 36,000 = **2,362,000 µAh**，跨度 **69,468 s（19.3 h）** ⇒ **平均 122 mA**；
      - ⚠ **这不是「睡眠电流」**：19.3 h 里只有 ~7.7 h 是挂起，剩下的 ~11.5 h 是**半活空耗** ⇒ **这个 122 mA 是「睡眠 + 僵尸」混合值**，**纯睡眠电流仍未测出**；
      - ⇒ 但**已经足够推翻「深睡 30 天」**：即便按乐观的 30 mA 算，3000 mAh 也只够 **88 h ≈ 3.7 天**；
    - 🔴 **30 天 RTC 闹钟第二次失效**（第一次是 11-16 凌晨的 80.7 min）：请求 30 天，**实际只睡了 7.7 h** ⇒ 与第 56 条的 `dur=4841 variation=2587159` 同一形态（`variation` = 请求时长 − 实际时长）；
    - ⚠ **元凶锁定在「guard 醒来后没能回到它的循环」**（2026-11-17 20:0x 订正上一版推断）：
      - ⛔ **先否掉一个错误前提**：`/user` 在 **eMMC**（`/dev/mmcblk0p1`，25.9 GB，17 % 已用）上，**不是** SD 卡；dmesg 刷屏的 `sdc1` 是 **WiFi 的 SDIO 芯片**（SDIO 不产生 block 设备）⇒ **没有在用的外置 SD 卡** ⇒ 「坏 SD 卡把写卡进程拖进 D 状态」**不成立**（§13.C 早已两次订正，今天又差点复活 ⇒ 记下来）；
      - ⇒ **真正的事实只有一条**：醒来后 **guard 与设备侧心跳都没有产出任何日志**（不是「日志写坏了」，因为 KOReader 在同一时刻**成功写过** `/user/koreader/settings.reader.lua` ⇒ 盘是能写的）⇒ ⇒ **它们是被卡住（D 状态）还是根本没从挂起里回来**，这才是要查的；
      - ⭐ **最像的机制**：guard 醒来第一件事就是恢复链路（`ins_wifi_mod` 重新插模块 + 起 supplicant + dhcp）⇒ **WiFi 的 SDIO 芯片在挂起期间正是 MMC 主机打不通的那个**（RTO 风暴的来源）⇒ 若它在挂起后处于异常态，**模块插入/拔除就可能挂死** ⇒ guard 卡在 `insmod`/`rmmod` ⇒ **它永远回不到写日志的那一步** ⇒ 网络没了、日志没了、设备成了僵尸；⚠ **与「KOReader 活着但界面不动」也吻合**（Lua 侧不碰 WiFi 模块）；
      - ⇒ **这解释了「有时能自愈、有时不能」**：11-16 那晚 21:58 / 22:12 / 23:24 三次醒来 guard 都正常自愈过（`no wlan0 -> ins_wifi_mod + bring up link NOW`）⇒ **这条路径是概率性失败的**，不是必然失败 ⇒ **需要一条「guard 卡死」的看门狗**（判据现成：它每轮都写 `/user/r7s_net.status` ⇒ **该文件 mtime 超时 ⇒ guard 卡死 ⇒ 杀掉重启**）；
    - ⇒ **产品结论：当前「深睡」形态不可交付** —— ① 闹钟守不住 30 天；② 醒来可能变半活僵尸（无网 + UI 死 + 耗光电）；③ 「睡到人按键/触摸醒」在挂起路径上**不可靠**；
    - ⇒ **下一步的关键实验（必须做，且要短）**：**受控 20 分钟深睡**（`/user/r7s_deepsleep_minutes`=20）⇒ RTC 闹钟 20 分钟后自己醒 ⇒ **这次 dmesg 一定还在**（不被重启冲掉）⇒ 能一次看清「谁没回来」：suspend/resume 的完整序列、哪个设备没 resume、**WiFi 模块在那一步发生了什么** ⇒ **把 19 h 的黑箱变成 20 min 的白盒**。⚠ 前提：**电量充足 + 人在设备旁边**（半活态无网络 ⇒ 只能人到跟前长按断电 + 短按开机）。
      - 💡 **保险已就位**（2026-11-17 20:09 装机）：`/user/r7s_capture.sh`（后台跑）监视 `/proc/uptime` 的**跳变**（= 从整机挂起恢复）⇒ 立刻把 dmesg 尾部 + idle/net 日志落到 **`/tmp/r7s_capture.log`（RAM）**与 **`/user/r7s_capture.log`（eMMC，重启也不丢）** ⇒ **即使醒来就是僵尸、随后被断电重启，证据仍在盘上**。
61. ✅ **受控 20 分钟深睡：挂起-恢复是干净的，RTC 闹钟精确到 ±2 s，guard 自愈成功**（2026-11-17 22:08 → 22:29 真机实录，dmesg 完整抓到）：
    - **实验设计**：`/user/r7s_deepsleep_minutes`=20 ⇒ 22:02 拔电 ⇒ 22:03:54 闸门撤 ⇒ 22:08:54 挂起 ⇒ 22:28:47 恢复 ⇒ **22:32:51 又睡回去**（恢复后自动上锁 ⇒ 再武装 ⇒ 再挂起，**属正常产品行为**）；
    - ⭐ **dmesg 完整序列（本项目第一次拿到没被冲掉的挂起现场）**：
      ```
      [10818.474704] [cedar] standby suspend
      [10818.498688] PM: suspend of devices complete after 59.156 msecs
      [10818.503058] PM: noirq suspend of devices complete after 2.072 msecs
      [10818.596134] gt9xx_can_suspend: 1
      [10818.627593] PM: noirq resume of devices complete after 1.427 msecs
      [10818.629344] PM: early resume of devices complete after 1.347 msecs
      [10818.629602] MBUS_PMU ... resume okay
      [10818.629606] disp_resume finish
      [10818.630918] G2D: g2d_resume succesfully.
      [10818.644313] PMIC0: resume from sleep
      [10818.645364] Suspended for 1197.701 seconds          ← 实睡 19.96 min
      [10818.646499] goodix_ts_resume not deep sleep
      [10818.853488] PM: resume of devices complete after 224.123 msecs
      [10819.196464] PM: suspend exit 2026-11-17 14:28:47.551099334 UTC
      [10819.197234] alarm_release: clear pending alarms 1   ← ★ 闹钟叫醒（pending=1）
      ```
      ⇒ **没有一条报错**：`suspend of devices complete` → `noirq` → `early resume` → `PMIC0: resume from sleep` → `resume of devices complete`（224 ms）⇒ **一次教科书级的干净挂起-恢复**；
    - ⭐⭐ **RTC 闹钟在「分钟量级」精确**：请求 **20 分钟** ⇒ 实睡 **1197.701 s = 19.96 min**（**误差 2 s**）⇒ **闹钟机制本身没问题**；⇒ 结合第 60 条（30 天档两次只睡 7.7 h / 80.7 min）⇒ **失效的是「长时程」，不是「闹钟」** ⇒ ⚠ **「深睡 30 天」必须改成分段续期**（每 ≤ N 小时醒一次续约；N 的上限待测）；
    - ⭐ **guard 这次自愈成功**：22:29:40 与 22:30:41 观测器两次探测都通 ⇒ 醒来后链路自己回来了 ⇒ ⇒ **昨晚的「半活僵尸」不是必然现象**（昨晚那次**不像闹钟唤醒** ⇒ 怀疑是**非闹钟的异常唤醒**把系统带进了坏状态）⇒ **「异常唤醒」才是要查的下一个点**；
    - 📏 **纯挂起段耗电（粗估，区间仍偏宽）**：
      - 总账：Δcc = 2,494,000 − 2,478,000 = **16,000 µAh**（22:07:56 → 22:29:40，含睡前 58 s + 醒后 53 s 的清醒时间）；
      - 扣掉两段清醒（各按 ~180 mA 折 ≈ 2,900 + 2,650 µAh）⇒ **挂起段 ≈ 10,400 µAh / 1197 s ⇒ ≈ 30 mA**；
      - ⇒ **3000 mAh ÷ 30 mA ≈ 100 h ≈ 4.2 天** ⇒ **30 天仍然不成立**（差 ~7 倍）；
      - ✅ **2026-11-26 复核：本条当时是对的**（第 64 条的「订正」才是单位错，详见第 76 条）⇒ **≈30 mA / 4.2 天** 这一档更接近真值。
      - ⭐ **头号嫌疑：WiFi 芯片在挂起期仍带电**（`sdc1` 正是挂起期间 MMC 主机打不通的那个 SDIO 芯片 ⇒ 它可能处于「通电但不被访问」的高功耗态）⇒ 要 30 天就得**把 WiFi 芯片真正断电**，而不仅是卸载模块；
    - ⚠ **取证上的坑**：设备醒来 **~3 分钟**就会自动再睡 ⇒ 想从容抓日志，必须在醒来的第一时间 `echo off > /user/r7s_suspend`（**该文件不缓存、运行时即生效**，第 57 条）把它按住。

62. ⭐⭐ **「长时程闹钟失效」这个说法要改成「被异常唤醒」—— 厂商闹钟链的源码级真相**（2026-11-18 上午，设备上意外有 `/opt/script/alarm_suspend.cpp` **源码**，626 行，读完直接定性）：
    - ⭐ **它读的正是我们改的那份配置**：`get_home_path()` 返回 `/home` ⇒ `lockkey_file = /home/Settings/autolockkey.conf` ✔；`get_enabled()` 取**最后一个** `length=` ✔（与端口 `r7s_lockkey_set_minutes` 的假设一致）。
    - ⭐ **闹钟是「绝对时间」**：源码 `alarm_time.tv_sec = time(NULL) + suspend_mins*60` ⇒ **拿墙钟去设 RTC 时基的闹钟** ⇒ 两个时基一旦不一致就会早醒/晚醒（实测此刻 `date +%s` 与 `/sys/class/rtc/rtc0/since_epoch` 只差 **1 s** ⇒ 当前不是这条）。
    - ⭐⭐ **厂商二进制自己就带着「是不是闹钟叫醒的」判据**：
      `dur = wakeup_time − suspend_time`；`variation = |dur − mins*60|`；`variation < MAX_INACCURACY` 才认定「闹钟叫醒的」并执行唤醒动作。
      ⇒ **30 天那次的 `dur=4841 variation=2587159` 恰好 = |4841 − 2592000|** ⇒ **厂商自己就判定「不是闹钟叫醒的」** ⇒
      ⇒ **闹钟设对了（variation 是「偏差」不是「剩余」），设备是被别的东西叫醒的** ⇒ ⚠ **第 61 条里「失效的是长时程」要订正为「长时程档被异常唤醒打断」** ⇒ **「分段续期」解决不了它**（续期只是让闹钟再响一次，异常唤醒照旧）⇒ 优先级改为「**找出异常唤醒源**」。
    - ⭐ **「用户闹钟会压缩睡眠时长」这条路径存在但当前无效**：`get_closely_suspend_mins()` 取 min(我们的分钟数, `/home/Settings/alarm.conf` 里所有用户闹钟的最近值) ⇒ 装了闹钟就会把深睡压短 ⇒ **本机该文件不存在**（实测）⇒ 当前不触发，**换机/装了闹钟就必须复查**。
    - ⭐⭐ **两次「不是闹钟」的唤醒已经抓到 dmesg 现场**（11-17 23:24:13 → 23:32:06，只睡 **470.188 s**）：
      ```
      enter standby, wakesrc:0x99f000, timeout: 0
      platform wakeup, standby wakesource is:0x10000
      PMIC0: resume from sleep
      Suspended for 470.188 seconds
      alarm_release: clear alarm, pending 0     ← ★ 没有待发闹钟（对比第 61 条的 pending 1）
      ```
      ⇒ **两个独立证据都指向「不是闹钟」**：内核的 `alarm_release` 走了另一条路径（pending=0 ⇒ 压根没有待发闹钟），且实际唤醒源是 `0x10000`（= 允许集合 `0x99f000` 里的 bit 16，**另一个源**）。
      ⇒ ⚠ **`0x10000` 具体是哪个源（触摸 IRQ / 电源键 / PMU GPIO）尚未解码** ⇒ 下一个受控实验的靶子。
    - ⚠⚠ **订正第 61 条的「头号嫌疑」**：**「WiFi 芯片在挂起期仍带电」多半不成立** —— 深睡路径 `disablewifi` → `rm_wifi_mod` 会打 `wifi_platform_set_power = 0` 与 **`PULL WL_REG_ON(-1) LOW!`**（dmesg 实录）⇒ **芯片其实已被断电** ⇒ **「做 WiFi 芯片真正断电实验」多半是白做**；那 ~30 mA 更可能来自 SoC 挂起本底 + PMIC + AON/RTC 域 + e-ink 面板。
63. ⭐⭐⭐ **RTC 闹钟的「长时程失效」其实是「日期算错」—— 用 `/proc/driver/rtc` 直接看到了**（2026-11-18 上午，设备实测）：
    - ⭐ **唤醒源位掩码已解码**（Allwinner `pm.h` 的 `CPUS_WAKEUP_*`，逐位核对全中）：
      ```
      LOWBATT 0x1000 | USB 0x2000 | AC 0x4000 | ASCEND 0x8000
      DESCEND 0x10000 | IR 0x80000 | ALM0 0x100000
      ```
      ⇒ 实测 `wakesrc:0x99f000` = LOWBATT|USB|AC|ASCEND|**DESCEND**|IR|ALM0|0x800000（每一位都对得上）✓
      ⇒ 实测 `standby wakesource is:0x10000` = **CPUS_WAKEUP_DESCEND** ⇒ **不是 RTC 闹钟（ALM0 = 0x100000）**
      ⇒ 且内核同时报 `alarm_release: clear alarm, pending 0`（**压根没有待发闹钟**）⇒ **两条独立证据都指向「不是闹钟叫醒的」** ✔✔
    - ⭐⭐⭐ **`/proc/driver/rtc` 里挂着一个「已经过去的闹钟」，而且它就是那次 30 天深睡设的**（实测 2026-11-18 07:34）：
      ```
      rtc_time  : 23:34:04    rtc_date : 2026-11-17      ← 注意：RTC 比墙钟慢 8 h（§5：RTC 存 UTC 语义）
      alrm_time : 15:52:37    alrm_date: 2026-11-17      ← 换算成墙钟 = 11-17 23:52:37
      alarm_IRQ : no           alrm_pending : no
      ```
      ⇒ **15:52:37 正是 11-16 23:52:37 那次「30 天」深睡的设闹钟时刻** ⇒ 那次我们要求「睡到 12-16 23:52」，
      **RTC 里却被写成了 11-17 23:52（差 29 天）** ⇒ ⭐ **闹钟被设到了「一天后」，而不是「30 天后」**
      ⇒ ⇒ **长时程闹钟不是「守不住」，是驱动把日期算错了** ⇒ 那个闹钟（11-17 23:52）早已过期
      ⇒ ⇒ **它永远不会再响 ⇒ 30 天档等于「没有闹钟」** ⇒ 与「30 天档两次都提前醒」的现象完全自洽 ✔✔✔
    - ⚠ **但第 64 条把这个结论限定住了**：**2 小时档分毫不差**（`dur=7201 variation=1`）⇒ **时长丢失只发生在「30 天」那个量级，不是所有长时程** ⇒ 「日期算错」是 **30 天档特有**的问题（边界未知 ⇒ 下一步用 24 h 档探）。
    - ⚠ **同时测出两个时基的实时差**：`date +%s` 与 `/sys/class/rtc/rtc0/since_epoch` 只差 **1 s**
      （**墙钟与 RTC 一致**）⇒ **当前不是「两个时基错位」那条路**；真正错位的是**闹钟驱动内部的换算**。
    - ⇒ **新的自洽解释（待 120 min 实验终判）**：闹钟走的是 CPUS 的 **DESCEND 定时器**（而不是 RTC 的 ALM0），
      **时长 → 绝对时间的换算在跨天/跨月时有偏差** ⇒ 分钟量级（20 min）恰好算对（实测 ±2 s），
      长时程（30 天）算错 29 天 ⇒ ⇒ **「分段续期」也不是解**（续期仍然用同一个换算），
      **正解是「不要依赖长时程闹钟」**：深睡要「睡到人碰它为止」⇒ 闹钟只当**短周期安全网**。
    - ⭐ **取证升级**：取证助手 v4 起**每 4 秒记一条 `/proc/driver/rtc` 快照**（`/tmp/r7s_rtc_watch.log`，
      醒来时一并落盘到 `/user/`）—— 理由：闹钟是在**挂起前 ~1 秒**才被设上的，稀疏采样必然错过
      ⇒ 只有连续记录才看得到「厂商到底把闹钟设成了什么」。
64. ✅✅✅ **120 分钟受控深睡：一次教科书级的成功 —— 闹钟准到 1.8 s、唤醒源是 ALM0、纯挂起电流 6.4 mA**（2026-11-18 07:36:46 → 09:36:53，真机）：
    - ⭐ **取证一次抓全**（`/user/r7s_capture.log`）：
      ```
      VERDICT: ALARM (slept 7204s, armed 120min)
      platform wakeup, standby wakesource is:0x100000      ← ALM0 = 真正的 RTC 闹钟
      Suspended for 7198.248 seconds                      ← 请求 120 min ⇒ 误差 1.8 s
      alarm_release: clear pending alarms 1               ← 有待发闹钟被清掉
      do_suspend before supend suspend_time(1794958612) alarm_time(1794965812) current(1794958612)
      do_suspend wakeup    suspend_time(1794958612) wakeup_time(1794965813) current(1794965813)
      do_suspend dur=7201 variation=1                     ← 厂商自己的偏差判据：1 秒
      PM: suspend exit 2026-11-18 01:36:53.551042208 UTC
      ```
    - ⭐⭐ **唤醒零输入**：端口日志 `09:36:53 从整机挂起恢复（uptime 跳了 7208 秒）⇒ 强制上锁`，而**下一行「广播 Resume」直到 20:06:31（用户碰屏）才出现** ⇒ 那一下没有任何输入 ⇒ **唤醒源只能是闹钟**（与第 56 条同一套判据）；
    - ⭐⭐⭐ **位掩码解码被反向验证**：这次是 `0x100000`（ALM0 = RTC 闹钟），而 11-17 那次异常唤醒是 `0x10000`（DESCEND）⇒ **两次是不同来源，DESCEND 那次确实不是闹钟** ✔；
    - ⭐⭐⭐ **纯挂起电流 = 6.4 mA**（比第 61 条估的 ≈30 mA 低 4.7 倍 ⇒ **那个估计把清醒段扣重了**）：
      - 睡前最后一个清醒读数 cc=2,990,000 µAh（07:37:01）；醒来后第一个读数 cc=2,932,000 µAh（09:37:50）⇒ **Δ=58,000 µAh / 7249 s**；
      - 扣掉两段清醒（睡前 ~15 s + 醒后 ~57 s，均按 165 mA ≈ 11,900 µAh）⇒ **46,100 µAh / 7198 s ≈ 6.4 mA**；
      - ⇒ **3000 mAh ÷ 6.4 mA ≈ 469 h ≈ 19.5 天** ⇒ ⚠ **「深睡 19 天」是当前可信数字**；**30 天仍差 1.55 倍**（需要 ≤4.2 mA）；
    - ⛔⛔⛔ **2026-11-26 深夜订正（见第 76 条）：本条的「6.4 mA ⇒ 19.5 天」是【单位换算错误】，作废。**
      `Δcc(µAh) ÷ Δt(s)` 得到的是 **µAh/s**，要换成 **mA 必须 ×3.6** ⇒ 6.4 µAh/s = **23.1 mA**，
      扣掉清醒段后是 **≈27.4 mA** ⇒ **3000 mAh ≈ 111 h ≈ 4.6 天**，不是 19.5 天。
      ⇒ **第 61 条的「≈30 mA ⇒ 4.2 天」当时是对的**，是本条把「µAh/s」当成了「mA」。
    - ⭐⭐ **guard 自愈成功**：醒来后 guard 立刻重建链路（`no wlan0 -> ins_wifi_mod + bring up link NOW`），网络在 09:38 前后就恢复 ⇒ **「醒来后自愈」在闹钟唤醒这条路上是成立的**；
    - ⭐ **看门狗已装机并验证**：`build/r7s/r7s_guard_watchdog.sh`（pid 17257）+ guard v6.19（md5 `93f9e4f4…`）+ 装机回滚看门狗判定「keeping new guard」⇒ **本轮它一次都没触发（guard 一直健康）⇒ 不误伤**；
    - ⚠⚠⚠ **我自己踩的坑（不是产品缺陷）**：取证助手 v3/v4 为了「醒来后从容取证」写了 `echo off > /user/r7s_suspend`（**挂起总开关**）⇒ 醒来后设备**永远醒着**（总开关关了就不再武装）⇒ **空耗 10.5 h × 165 mA ⇒ 电量 100% → 38%**。
      ⇒ **教训**：冻结实验状态**绝不能碰主开关** ⇒ 改用 `/user/r7s_suspend_confirm`（每次武装时现读、上限 3600 s）⇒ **按住是「最多再醒 1 h 然后自己会睡」的有界行为**；取证助手已升到 v5 并装上。
      ⇒ **也正因如此，这一轮「醒来后 10.5 h 一直醒着」不能算作「深睡醒来后永远醒着」的产品缺陷证据** —— 那是脚手架按死开关造成的。
    - ⇒ **下一步探针**：① **24 小时档**（1440 分钟）—— 30 天那档的时长被丢掉（RTC 落到「明天同一时刻」），而 2 小时档分毫不差 ⇒ **边界未知 ⇒ 用 24 h 档试一次**；② 若 24 h 可靠 ⇒ 「深睡 = 每天醒一次续约」⇒ 30 天只需 30 次唤醒（≈5 % 电量开销）⇒ **30 天从「差 1.55 倍」变成「只差电平」**；③ 剩下的 ~6 mA 去向（SoC 挂起本底 / PMIC / AON-RTC 域 / **e-ink 面板驱动**）—— 面板那一路最可能是可切的那几 mA。
    - ⚠ **但「切面板电」这条路在本机基本走不通**（2026-11-18 查证）：
      - 挂起序列里 **DISP 驱动的 `disp_suspend / disp_suspend finish` 跑了，但没有 `set_eink_power_state: 0`** ⇒ 面板驱动**没有显式断电**（但驱动的内部动作不可见，不能据此断定它带电）；
      - 端口已知的面板相关 ioctl 只有 **前光**那两个（`DISP_CMD_LCD_SET_BRIGHTNESS 0x102` / `GET 0x103`，`r7s-powerd.lua`）⇒ **没有「面板断电」ioctl**；
      - ⇒ 要真切面板电得改 DT/驱动 = **要内核**（内核树未到手，SPEC §「内核重编」仍是 Paused）⇒ **不现实**；
      - ⇒ ⇒ **因此「深睡 19 天（挂起）」就是本机能给的上限**；要 30 天以上只能走**关机式深睡**（0 mA，但只能电源键醒、开机 ~21 s、且有 eMMC fsck 风险）⇒ 这是产品取舍，不是工程 bug。
    - ⇒ **行动项**：
      1. **guard 运行时看门狗**（正对第 60 条的元凶「guard 卡在 `ins_wifi_mod` 里出不来」）：`build/r7s/r7s_guard_watchdog.sh` —— 判据 = `/user/r7s_net.status` 的 **mtime 超 180 s 没刷新**（稳态实测 20 s 一跳；让位期每轮都刷新；最长空档 = 重建链 ≈60~90 s）+ **连续 3 轮**；⛔ **只在链路已断时才动手**（杀一个链路健康的 guard 可能掐断唯一通道，AGENTS §0.1）；由 **guard 自己在启动时 `setsid` 拉起**（幂等单实例锁）⇒ 不动 `/opt/script/startqpe`（开机引导链，改了要重启）。
      2. **受控长睡眠实验**（`/user/r7s_deepsleep_minutes`=120）：一次同时拿到 **纯挂起电流**（Δcc/Δt）、**闹钟在 2 小时尺度到底算不算对**（RTC 快照每 4 s 一条）、以及**异常唤醒源的现场**（取证助手 v4 会把「厂商闹钟 trace + 两个时基 + 唤醒源 + 闹钟释放 + RTC 闹钟连续快照」一次落盘）。
65. ✅✅✅ **厂商 `alarm_suspend` 是「带持久化 step 的两级阶梯」⇒ 深睡时长会被悄悄换档；20:12 那次不是「厂商没读到 `length=120`」，而是它走的是第 1 档（48 小时后自动关机）**（2026-11-18 20:13 真机 + 源码级定位）：
    - ⭐⭐⭐ **源码在设备上**：`/opt/script/alarm_suspend.cpp`（**626 行 / 14 404 B**，md5 `65c85192…`，与设备端逐字节一致）⇒ 已入库 `artifacts/vendor-src/alarm_suspend.cpp` ⇒ **厂商休眠链的行为从此不用再靠猜/反汇编**；
    - ⭐⭐⭐ **机制（源码行号）**：
      - `load_screensaver_queue()`（L361）：队列 = **第 0 档 `autolockkey.conf`（锁键盘）** + **第 1 档 `autopoweroff.conf`（关机）**；两份配置都用 `get_enabled()`（L240）**整文件扫**，**最后一个 `length=` / 最后一个 `used=` 生效**；
      - `suspend()`（L542）：`cur_step = get_step()`（读 **`/tmp/alarm_suspend_step`**，L34/L154）⇒ **只取 `screensaver_queue[cur_step]` 这一档**；
      - `do_suspend()`（L467）：`alarm_time = suspend_time + 该档 minutes×60` ⇒ 设 `/dev/alarm` 闹钟 → `system_suspend()`；
      - 醒来后：`variation = |dur − 该档 minutes×60|`，**`MAX_INACCURACY = 5`（L36）** ⇒ `variation < 5` ⇒ 认为是闹钟叫醒 ⇒ **`save_step(++cur_step)`（阶梯前进一档）**并调该档的 `wakeup_func`；否则 ⇒ `save_step(0)`（**阶梯复位**）；
      - ⛔ **第 1 档的 `wakeup_func` 是 `poweroff()`（L101）⇒ `system("/opt/script/autopoweroffnotifier")` = 自动关机**；第 0 档是 `lockkey()` ⇒ 锁键盘。
    - ⭐⭐⭐ **两次运行逐项对照（同一台机器、同一份配置）**：

      | 时刻 | `step` | 取哪一档 | `alarm_time − suspend_time` | 醒来 | 结局 |
      |---|---|---|---|---|---|
      | 07:36:52 | **0** | lockkey = **我们写的 `length=120`** | **+7 200 s（120 min）** | 闹钟（ALM0 `0x100000`） | `variation=1 < 5` ⇒ **`save_step(1)`**（阶梯被推进） |
      | 20:13:00 | **1** | poweroff = **`autopoweroff.conf` 的 `length=2880`** | **+172 800 s（48 h）** | **21 s 后被电源键叫醒**（DESCEND `0x10000`） | `dur=21 variation=172779` ⇒ **`save_step(0)`**（阶梯复位） |

      ⇒ **「厂商没读我们的 `length=120`」是误判** —— 它读到了，只是**取的是另一档**（`autopoweroff.conf` = `[global] length=2880 used=true`）⇒ **实测那 48 h 就是 `2880×60`**；
    - ⭐⭐ **所以真正的缺陷是「阶梯会被推进」**：
      - **一次成功的闹钟唤醒，就会把下一次深睡换成 48 小时** ⇒ 我们的 30 天兜底（43200 分钟）在第 1 档**完全失效**；
      - 更糟：第 1 档醒来后厂商会调 **`poweroff()` = 自动关机** ⇒ 「深睡醒来后强制上锁」那条逻辑**根本轮不到执行**（设备已经被关了）；
      - ⇒ **修法**：**每次深睡前把阶梯复位到第 0 档** —— 写 `/tmp/alarm_suspend_step` = `0`（等价于厂商自带的 `alarm_suspend save_step reset`，L586），**必须在调用 `/opt/script/gotosleep` 之前**（厂商读 step 发生在挂起前 ~0.5 s ⇒ 我们先写、厂商后读 ⇒ 顺序确定）；
      - ⇒ **当前的 `/tmp/alarm_suspend_step` = 0**（20:13 那次失败唤醒自己复位了）⇒ **下一次深睡会正常用 120 分钟** ⇒ 这条修复**不急在这一轮**，但**必须做**，否则「成功一次 ⇒ 后续全变 48 h + 自动关机」；
      - ⇒ ⚠ **不推荐**「把 `autopoweroff.conf` 的 `used` 改成 false」：队列只剩 1 项时，`cur_step ≥ size` 会走 `longtime_alarm_suspend()`（L529）⇒ **时长被硬编码成 2000 分钟（33.3 h）** ⇒ 比现在更不可控。
    - ⭐⭐⭐ **附带结论：短按电源键能叫醒「深睡中的设备」**（本次新证据，两条独立）：
      - dmesg：`platform wakeup, standby wakesource is:0x10000`（**DESCEND**）⇒ 与 ALM0 不同源；
      - KOReader 日志：resume 的**同一毫秒**（`time: 1795004001.015814`）收到 `key event => code: 116 (Power), value: 1` ⇒ **一次真实的短按**（按下→抬起仅 36 ms）；
      - ⇒ **人短按电源键 ⇒ 设备从整机挂起里醒来**（正是我们要的产品形态「睡到人按键/触摸醒」）⇒ **11-17 那次 DESCEND「异常唤醒」大概也是人按了电源键，不是设备自己抽风** ⇒ 「找出异常唤醒源」这条**降级**（不再是未知威胁）；
      - ⇒ ⚠ **别把它和「插电唤醒」混为一谈**：这次插上充电器（20:13:38 检测到 `ac=1`）**不是**唤醒源（USB/AC 应是 `0x2000`/`0x4000`）。
    - ⭐ **附带结论：「醒来后自愈」已有产品级证据**（补上第 64 条留下的缺口）：20:13:21 端口日志 `从整机挂起恢复（uptime 跳了 26 秒）⇒ 强制上锁` + `广播 Resume`；20:13:38 guard 检测到 `ac=1` 并重建链路，**20:15 我就能 telnet 进去** ⇒ **不冻结任何开关的一轮深睡，醒来后自愈成立**；
    - ⚠ **本轮还发现一个取证缺口**：厂商 `alarm_suspend` 的 trace **几乎全在 `stderr`**（`get_enabled filename=…` / `used = … length= …` / `save_step …`），而端口只重定向了 stdout ⇒ `/tmp/ko.out` 里**只剩 `do_suspend` 那几行**（`get_enabled filename=…` 是另一处 stdout 打印）⇒ **下次要连 stderr 一起抓**，否则「厂商读到了什么」只能靠源码反推。
66. ✅ **「深睡全程断网」落地：阶梯复位 + 保持闸门 + 分段续约**（2026-11-18，用户拍板后实现 + 装机）：
    - ⭐ **用户 2026-11-18 拍板的三件事**：① 兜底时长 = **24 小时（1440 分钟）**；② 阶梯复位 = **端口改一行**（触发 gotosleep 之前写 `/tmp/alarm_suspend_step` = `0`）；③ **做**「深睡保持闸门 + 端口分段续约」（网络在整个睡眠期保持断着）；④ 设备**保持插电**，本轮只改代码与文档。
    - ⭐⭐⭐ **三份「外部契约」（源码级依据：第 65 条 + `artifacts/vendor-src/alarm_suspend.cpp`）**：

      | 谁 | 契约 | 为什么 |
      |---|---|---|
      | 端口 `device-r7s.lua` | 写 `/tmp/alarm_suspend_step` = `0`，**在调 `/opt/script/gotosleep` 之前** | 厂商是**两级阶梯**：一次「闹钟准点叫醒」会把阶梯推到第 1 档（`autopoweroff.conf` 的 2880 min = 48 h，且那一档醒来调 `poweroff()` = **自动关机**）⇒ 必须每次复位。⚠ 顺序确定：厂商读 step 在它启动之后，而厂商链启动到真挂起之间有 ~5 s 前置动作 ⇒ 我们先写、厂商后读 |
      | 端口 `device-r7s.lua` | 写/删 `/tmp/r7s_deepsleep_hold`（内容 = **到期 uptime 整秒**） | 让 guard 在睡眠期**故意不重建链路** ⇒ 网络全程断着（用户 11-15 的形态要求） |
      | guard `r7s_net_guard.sh` | `deepsleep_hold_active()`：**只在要重建链路时**让位 | 闸门**必须带有效期**（端口崩了 ⇒ 到期即恢复自愈 ⇒ 不会把设备变成砖，AGENTS §0.1） |

    - ⭐⭐ **端口改动的四个挂点**（`build/r7s/koreader-port/device-r7s.lua`，+137/−4）：
      1. `r7s_deepsleep_prepare()`：**先写闸门（20 分钟）再断网** ⇒ 断网后到真挂起之间的 ~10 s 里 guard 不会把网卡装回来 ⇒ **WiFi 芯片整程保持断电** ⇒ 11-15 实录的「挂起 45 秒被 SDIO 中断叫醒」被结构性堵住；
      2. `r7s_suspend_try()`：**调 gotosleep 之前**复位厂商阶梯（每档都复位 ⇒ 连「非深睡的普通挂起」也不会推进阶梯 ⇒ 顺带修掉一个潜伏 bug：普通挂起同样会推进到 48 h + 自动关机）；
      3. 恢复后：**真的睡过**（uptime 跳变 > 8 s）⇒ 续写闸门（15 分钟宽限）；**没睡过**（gotosleep 立刻返回）⇒ **撤销闸门** ⇒ 让 guard 把网络装回来（否则设备醒着却没网 = 失联 ⇒ 这是新闸门自带的新风险，必须堵）；
      4. `r7s_set_user_present(true)`（**用户真的回来 = 解锁**，本文件 I6 的唯一入口）⇒ **撤销闸门** ⇒ guard 20 s 内把网络装回来。
    - ⭐⭐ **「分段续约」几乎不用新写逻辑**：恢复后强制上锁 ⇒ `r7s_user_present=false` ⇒ 空闲 tick 的「**重新武装**」分支（11-16 为修「永远醒着」加的）就会重新武装 ⇒ 10 秒二次核对窗口内**没人碰** ⇒ 端口自动再睡 ⇒ **下一轮闹钟自动续上** ⇒ 网络在整程睡眠期都断着。⚠ 锁屏期间的触摸**不刷活动戳**（I14）⇒ 幽灵触摸不会误取消续约；人**解锁**才会取消。
    - ⭐⭐⭐ **看门狗的两处加固**（`build/r7s/r7s_guard_watchdog.sh`）—— **都是真机踩到才写的**：
      - **睡醒判别**：深睡 24 h 后醒来，`status` 的 mtime 是 24 h 前 ⇒ `stale()` 判「守护卡死」⇒ 而睡眠期链路**本来就该是断的**（`link_ok` 假）⇒ 看门狗会**杀掉 guard**（把唯一的自愈者弄丢）。⇒ 判据只能用 **`/proc/uptime` 的值跳变**（BOOTTIME，**不冻结**）：⚠ 看门狗自己的 `sleep 30` 在挂起期间是冻结的 ⇒ 墙钟差值只有 ~30 s ⇒ **测不出「睡过」**；
      - **锁语义**：上一个实例被 TERM 后，它的 trap 要等 `sleep 30` 返回才执行 ⇒ **锁最长被占 30 s** ⇒ guard 拉起的新实例看到锁还在就**静默 exit 0**（不报错）⇒ 真机实测「guard 起来了却没有看门狗」。⇒ 改成**等它真的消失再接管**（最多 40 s，看命令行而不是只看 pid），且**释放锁时只删自己持有的那一份**（否则上一实例的延迟 trap 会把新主人的锁删掉 ⇒ 锁形同虚设 ⇒ 可能起第二个看门狗）。
    - ⭐⭐ **离线回归**（真函数，不是模型）：`tools/r7s_deepsleep_check.sh` **17/17 通过**
      （闸门六种状态 / 看门狗睡醒判据三种 / 静态不变量 / 端口契约接线）；
      既有 `tools/r7s_guard_check.sh` **308/308 全绿**（v6.20 没打破任何旧判据）；
      `tools/r7s_boot_sim.py` **10/10 场景全绿**。
    - ✅ **装机状态（2026-11-18 21:21–21:27）**：

      | 件 | 设备路径 | md5 | 状态 |
      |---|---|---|---|
      | guard v6.20 | `/user/r7s_net_guard.sh` | `058e45e4…` | **已生效**（pid 29195，链路 healthy） |
      | 运行时看门狗 | `/user/r7s_guard_watchdog.sh` | `64d14f2d…` | **已生效**（pid 2935，单实例、锁归它） |
      | 端口 | `/user/koreader/frontend/device/r7s/device.lua` | `93670b0d…` | **已落盘，下次开机生效** |
      | 兜底时长 | `/user/r7s_deepsleep_minutes` | = `1440` | **已生效**（该文件在准备深睡那一刻读一次 ⇒ 不用重启） |

      ⇒ ⚠ **端口要整机重启才生效**：当前是**开机路径 A**（reader.lua 是 wrapper 的子进程）⇒ 杀它等于交棒给原厂 ⇒ 只能重启（需「人在旁边 + 白天 + 备份可查 + 口头同意」）。
    - ⛔ **本轮未做**：24 h 档的真机验收（要拔电 + 睡满 24 h + 人碰屏醒）。
67. ⭐⭐ **20:13 那次 DESCEND 唤醒其实不需要人按键**（用户证词）⇒ 而它暴露了一个真缺陷：**恢复瞬间补发的「伪电源键」把刚强制上锁的设备又解锁了**（已修）：
    - ⭐⭐⭐ **用户证词（2026-11-18 21:46）**：用户明确表示**不记得**在 20:13 前后按过电源键 ⇒ 之前「人按了电源键」的推断**撤回**；
    - ⇒ **重新解释**：那个 `key event => code: 116 (Power), value: 1` → **36 ms** 后 `value: 0`（与 resume **同一毫秒**）是**驱动在恢复瞬间补发的电平**（phantom），**没人按键也会出现** ⇒ **11-17 那次 DESCEND 同样自解释**（不用再追「谁在挂起中设了 DESCEND 定时器」这条线）；
    - ⇒ **厂商那条链也自洽了**：**远期**目标（48 h）被 A64 的 RTC 闹钟驱动**退化成了 DESCEND 倒计时** ⇒ 21 秒后自己响（唤醒源 `0x10000`）；而**当天**目标（20 min / 120 min）是 **ALM0 绝对闹钟**（`0x100000`）⇒ 分毫不差 ⇒ ⇒ **「远期 ⇒ 退化」与「30 天档日期被丢」是同一族问题** ⇒ **24 h 档（跨天）正好在边界上 ⇒ 必须真机验**；
    - ⛔⛔ **新缺陷（真机实录，已修）**：恢复后端口 `lock_screen()` **强制上锁** ⇒ 紧接着补发的伪电源键走**我们自己的** `Device:onPowerEvent` ⇒ **把刚上的锁解开**（日志：`close widget: ScreenSaver`）⇒ **「深睡醒来强制上锁」被输入事件打败** ⇒ 醒来是**解锁态**（文件管理器裸露）⇒ 违反第 40 条定的意图（「**RTC 闹钟唤醒 = 仍锁着**」）。
      - **修法 = 唤醒后输入隔离窗（5 s）**：恢复时置 `r7s_resume_quarantine_until = now + 5`；
        `onPowerEvent` 的**唤醒分支**在窗内**不解锁**（只记一行日志）⇒ 醒来仍是锁着的。
      - ⚠ **知情取舍**：**人按键叫醒**的场合，醒来后要**再按一次**才解锁 ⇒ 与第 43 条的结论一致（「电源键唤醒可能需要再动一次」）。
      - ⚠ **触摸唤醒不解封**（触摸 = 「人真的在」⇒ 解锁合理）⇒ 而且我们**改不了**：KOReader 的**事件调整钩子不能丢事件**
        （`frontend/device/input.lua:423` 的钩子链 `old(this, ev); hook(this, ev)` **忽略返回值**）⇒ 框架 `onTap = onClose` 绕不过去 ⇒ 只能靠「触摸本来就不该被封」这条语义。
    - ✅ **装机**：端口 md5 `292a9a86…` 已落盘（21:51）⇒ **下次重启生效**（21:38 那次重启只带上了阶梯复位 + 保持闸门，**没带上这个隔离窗**）。
    - ⓘ **顺带排掉一个嫌疑**：厂商 `gotosleep_suspend` 在挂起前会跑 `/opt/script/alarm_check_low_power 1`（只在 `/tmp/keypadlocked` 存在时）
      ⇒ 它往 `/home/Settings/alarm.conf` 写一条 `check_low_power=HH:MM`（**now + 4 h**）⇒ 而厂商的 `get_closely_suspend_mins()` **会去读这个文件**
      ⇒ ⚠ **一旦那条记录存在，它会把我们的睡眠时长压到 ~4 h**（潜伏风险）。
      本机当前 `/home/Settings/alarm.conf` **不存在**、且 `/tmp/keypadlocked` 也不存在 ⇒ 该路径**当前不触发**（20:13 那次的 `alarm_time` 确实是 +172800 s，与「被压到 4 h」不符 ⇒ 反证它没触发）。
      ⇒ 但它是一个**真隐患**：将来若 `/tmp/keypadlocked` 出现（厂商 `lockkey()` 留下的），我们的 24 h 深睡会被悄悄压成 4 h ⇒ **值得在深睡前把那条记录清掉**（待办）。
68. 🔴✅ **「深睡保持闸门」**从来就没生效过** —— 根因是 busybox `read` 的返回值（2026-11-19 真机实证 + 装机修复）：
    - **现象**：11-19 14:12 那次醒来，**网络整程断着但一醒来就回来了**（实测约 1 分钟）⇒ 「整个睡眠期都断着」这条契约**形同虚设**。
    - ⭐⭐⭐ **根因（真机实测，不是理论）**：端口写闸门用的是 `f:write(tostring(until_))` ⇒ **不带换行**；
      而 busybox `read` 读到 EOF 时**返回 1**（**但内容其实已经读到了**）：
      ```
      printf '12345' > f; read -r B < f     ⇒   rc=1  但  B=12345
      ```
      ⇒ 旧写法 `read -r _dh <"$F" || return 1` **每一次都把闸门判成「无效」** ⇒ guard 照常重建链路。
    - ⇒ **为什么离线测试没抓住**：旧测试用 `echo` 写闸门（**带换行** ⇒ `read` 返回 0）⇒ **测的是另一种格式** ⇒ 把真 bug 放过去了。
      ⇒ 教训：**回归用例必须复现生产里的真实字节格式**，不是「差不多」。（现已改成 `printf '%s'` 无换行。）
    - ✅ **修复（guard v6.21）**：① 忽略 `read` 的返回值，只校验内容是不是纯十进制整数；
      ② 「刚睡醒」从**一次性标志**改成**时间窗口**（`_wake_grace_until`，默认 180 s）——
      因为睡了几小时后**睡前的闸门早就过期了**，而端口要等 `gotosleep` 返回才重写（15 分钟宽限），
      ⇒ 这段竞态窗口内若判成「过期」⇒ guard 立刻把链路装回来 ⇒ **每次醒来网络都回来**。
      **一次性标志只覆盖 guard 的第一轮**（下一轮 5 s 后就失效）⇒ 不够。
    - ⚠ **「文件在」仍是硬门槛** ⇒ 用户解锁 ⇒ 端口删文件 ⇒ 网络 20 s 内回来（契约③不受窗口影响）；
      窗口一过 ⇒ 端口若崩了没人重写 ⇒ 恢复自愈 ⇒ **不会把设备变成砖**。
    - ✅ **真机验收（19:42）**：写入**无换行**的闸门 ⇒ guard 日志立刻出现
      `deep-sleep hold active -> NOT rebuilding the link` ⇒ 删掉 ⇒ `deep-sleep hold released or expired -> normal self-healing resumes`。
      **旧代码下这一模一样的测试不会有任何日志。**
69. ✅ **`check_low_power` 的 4 h 钳制在 KOReader 模式下**不可能发生**（2026-11-19 源码级追平，第 67 条留下的隐患已定性）：
    - **钳制链路（源码行号）**：`gotosleep_suspend` 在 `alarm_suspend` **之前**跑 `alarm_check_low_power 1`（**仅当 `/tmp/keypadlocked` 存在**）
      ⇒ 往 `/home/Settings/alarm.conf` 写 `check_low_power=now+4h` ⇒ 厂商 `load_alarms()`（L294）读到它
      ⇒ `str_to_alarm_item()`（L265）算出「到点还有几分钟」⇒ `get_closely_suspend_mins()`（L344）取**队列里所有项的最小值**
      ⇒ **睡眠时长被压成 4 h**。⚠ `alarm_check_low_power 0`（醒来后）会把那条记录删掉 ⇒ 所以它在**醒来后看不见**（本机 `/home/Settings/alarm.conf` 现在不存在）。
    - ⭐ **为什么它在本机不会触发**（三步追平）：
      1. `alarm_check_low_power` 只在 **`/tmp/keypadlocked` 存在**时才跑；
      2. `/tmp/keypadlocked` 由**厂商的键盘锁**产生 —— `prepare_lockkey()`（L107）是**空函数**，
         真正建文件的是 `lockkey()`（L144）调的 `/opt/script/lockkey`，而那个脚本只做
         `msgnotifier "showLockKeypad()"` ⇒ **需要 Qtopia 在场**才可能落地；
      3. KOReader 模式下**没有 qpe** ⇒ `/tmp/keypadlocked` **永不出现** ⇒ `alarm_check_low_power` 永不执行。
      ⇒ 实测印证：11-19 两次深睡是 **7.03 h / 6.54 h**，**既不是 4 h 也不是 24 h** ⇒ 既没被钳制，也不是闹钟叫醒的。
    - ⇒ **「醒来后网络会回来」这个现象与 `check_low_power` 无关**（那是被第 68 条的 `read` bug 解释的）。
    - ⚠ **这条隐患在 Qtopia 模式下会复活**（若厂商链看到 `/tmp/keypadlocked`）⇒ 届时必须在下一次深睡前清掉 `alarm.conf`。
71. ✅✅ **24 h 档真机首轮（2026-11-19 21:46:47 → 2026-11-20 19:41:54）**：**闹钟一直是好的；「自己醒」不是电源键**
    （⚠ **2026-11-22 深夜订正**：本条原标题写的是「「自己醒」全是电源键」——**已被证伪**，
    详见本条末尾的第三次订正与第 73 条：**「自己醒」走的是 `0x800000` 那条路，真人按键走 `0x10000`**）：
    - ⭐⭐⭐ **厂商 trace（`/tmp/ko.out`，stdout 也带了 stderr ⇒ 抓得到！）**：
      ```
      do_suspend before supend suspend_time(1795095987) alarm_time(1795182387) current(1795095987)
      do_suspend dur=78927 variation=7473
      ```
      ⇒ **`alarm_time − suspend_time = 86400 s = 24 h`（闹钟 armed 得完全正确）**；
      `dur=78927`（实际睡了 21.92 h）⇒ `variation=7473 ≫ MAX_INACCURACY(5)`
      ⇒ 厂商判「不是闹钟叫醒的」⇒ **`save_step(0)`（阶梯没被污染，实测 step=0）**。
    - ⭐⭐⭐ **⚠ 订正第 70 条之前的误判**：「RTC 上没闹钟 ⇒ 厂商没 arm」是**读错了对象**——
      厂商写的是 **`/dev/alarm`（android alarm，`alarm_suspend.cpp` L39/L41 `DEV`）**，
      **不是** sunxi RTC 芯片自己的闹钟寄存器（`/proc/driver/rtc` 的 `alrm_time/alrm_date`
      与 `/sys/class/rtc/rtc0/wakealarm` 都是**另一个闹钟**，实测它们仍是「开机 +24 h」那个陈旧值）。
      ⇒ **别再用 `/proc/driver/rtc` 判断厂商有没有 arm 闹钟**；看 `/tmp/ko.out` 的 vendor trace。
    - ⭐⭐⭐ **唤醒源抓到了**：`standby wakesource is:0x800000` ⇒ 曾判为 **= 电源键（PMU/gpio keys）**
      （对照：同日端口日志 `19:41:54 电源键 => 已在锁屏，忽略` ⇒ 这次是**人真的按了**）。
      ⚠⚠ **2026-11-22 订正：这条解码已被证伪 —— `0x800000` 不是「电源键」的专属标记。**
      ⚠⚠⚠ **2026-11-22 深夜再订正：上面那句「人真的按了」本身也是错的** ——
      那行 `电源键 => 已在锁屏，忽略` **不是按键事件**（它是「恢复强制上锁」的副产品，详见下方第三次订正）
      ⇒ **11-20 19:41 那次实为「设备自醒」**，不是人按的。
      五次唤醒实测（`/tmp/r7s_forensics/wake_*/dmesg_tail.txt` + 端口日志）：

      | 唤醒 | wakesource | 用户态输入事件 | 判定 |
      |---|---|---|---|
      | 11-20 19:41（人按的） | `0x800000` | 有 | 真人按键 |
      | 11-21 10:01（人按的） | `0x10000`(DESCEND) | 有 | 真人按键 |
      | 11-22 16:58（人按的） | `0x10000`(DESCEND) | 有（完整按下→松手轨迹） | 真人按键 |
      | **11-22 11:19（无人）** | `0x800000` | **无** | **设备自己醒** |
      | **11-22 12:20（无人）** | `0x800000` | **无** | **设备自己醒** |

      ⇒ **真人按键既给过 `0x10000` 也给过 `0x800000`** ⇒ **wakesource 位不能用来判「是不是人按的」**。
      ⇒ **可靠的判别器 = 「有没有任何输入事件到达用户态」**（无输入的唤醒**连事件都没有**：
        端口日志从「触发整机挂起」直接跳到恢复强制上锁，中间一片空白）。
      ⚠⚠⚠ **2026-11-22 深夜第三次订正（本条推翻上表「用户态输入事件 = 有」那一列）**：
        上表把「端口日志里出现 `电源键 => 已在锁屏，忽略`」当成「有按键事件」——
        **这是读错了那行日志的来源**。查代码定案：
        * 那行字**只有一个出处**：`Device:lock_screen()` 的**早退分支**
          （`device-r7s.lua:2007-2010`：`if self.r7s_lock then r7s_log("电源键 => 已在锁屏，忽略") return end`）；
        * 而**恢复强制上锁路径复用的就是 `lock_screen()`**（`r7s_suspend_resumed_lock` → `dev:lock_screen()`，
          `device-r7s.lua:2675`）⇒ **恢复那一刻设备本来就锁着** ⇒ 必然走早退分支 ⇒ **必然打出这行**；
        * ⇒ **这行字是「恢复强制上锁」的副产品，不是按键事件**（措辞误导，源码问题见第 73 条）。
        * ✅ **判别法（可复用）**：**真按键会打「按下 → 松手」成对轨迹**（`电源键：按下（起监视器）` →
          `电源键：松手（按住 N ms）`）；**只有恢复路径才只有「已在锁屏，忽略」孤零零一行**。
        * ✅ **实测对拍（同一份日志，两种形态）**：

          | 唤醒 | 端口日志形态 | 有无「按下→松手」 | 判定 |
          |---|---|---|---|
          | 11-22 **21:29:36**（**真人按键**，已验收一次解锁） | `⚠ 电源键：自整机挂起恢复后 0 秒内到达 ⇒ 解锁` → `解锁（WiFi 全程未动）` | **有**（`松手（按住 1 ms）`） | 真人按键 ✓ |
          | 11-22 **11:19:44**（曾判「无人」） | `电源键 => 已在锁屏，忽略`（**孤行**） | **无** | **设备自醒** ✓ |
          | 11-22 **12:20:19**（曾判「无人」） | `电源键 => 已在锁屏，忽略`（**孤行**） | **无** | **设备自醒** ✓ |
          | 11-20 **19:41:54**（曾判「人按的」） | `电源键 => 已在锁屏，忽略`（**孤行**） | **无** | ⚠ **实为设备自醒**（原判有误） |

        ⇒ **订正后的结论**：11-22 11:19 / 12:20 **仍然是「设备自醒」**（结论不变，**证据更硬**了：
          不是「没找到按键」，而是「按对拍格式核对过、确实一个按键事件都没有」）；
          ⚠ **但 11-20 19:41 那次的「人按的」判定要改成「设备自醒」** —— 它是本项目**第一次**自醒，
          也是那次 24 h 档（睡 21 h 55 min）被提前打断的真正原因。
        ⇒ ⭐ **新的量化结论（2026-11-22 版，⚠ 已被 11-23 推翻，见下）**：`0x800000` 与「无人操作」严格相关
          （11-19 19:25、11-19 14:12、11-20 19:41、11-22 11:19、11-22 12:20 五次自醒**全是 `0x800000`**；
          而**当时所有确证的人按唤醒**（11-21 10:01、11-22 16:58、11-22 21:29）**全是 `0x10000` DESCEND**）
          ⇒ ⇒ 曾判「**`0x800000` 就是那个「非输入硬件唤醒源」**（真人按键走 `0x10000` 这条独立的路）」。
          ⇒ ⚠ 那时只标了「统计推断（5 : 3），不是单次因果证明」—— **这个保留是对的，它救了这个结论**。
      ⚠⚠⚠ **2026-11-23 订正：上面那条 5 : 3 推断被推翻 —— `0x800000` 也可以是「人按的」**
        **新数据（11-23，同一台设备、同一套日志）**：
        | 唤醒 | 谁叫醒的 | wakesource | 端口日志形态 |
        |---|---|---|---|
        | 11-23 **19:34:37** | **人按电源键** | **`0x10000`** DESCEND | `电源键：按下` → `松手（按住 0 ms）` → `唤醒分支` → `解锁`（**成对**） |
        | 11-23 **20:30:32** | **人按电源键**（用户当场确认「我刚唤醒了」） | **`0x800000`** | `电源键 => 已在锁屏，忽略`（**孤行**，**无**「按下→松手」） |
        ⇒ ⇒ **同一个物理动作（人按电源键），既可能给 `0x10000`、也可能给 `0x800000`** ⇒
          **「`0x800000` ⇔ 无人操作」这条关联不成立** ⇒ **我昨天那条推断错了**（保留意见救了这个结论）。
        ⇒ ⭐⭐ **⇒ 真正可靠的判别器只有一个：「有没有用户态按键事件到达」**（成对轨迹 = 有；孤行 = 没有）。
          ⚠ **wakesource 位本身判不了「是不是人按的」** —— 这条现在有 **2 : 3 : 4** 三组反例。
        ⇒ ⭐⭐⭐ **⇒ 由此得出一个更重要的结论（这才是真相）**：
          **11-22 那几次「自醒」很可能也是「人按的」，只是按键事件没到达用户态。**
          理由：11-23 20:30 那次**就是人按的**，但 wakesource 给 `0x800000` **且用户态零事件** ⇒
          ⇒ **`0x800000` = 「按下了键、但事件没进用户态」这条路**，
             而 `0x10000` = 「按下了键、且事件正常进用户态」这条路。
          ⇒ ⚠⚠ **⇒ 那「设备会自己醒」这个前提本身就要重新审视**：
          它可能不是「有个神秘硬件源在叫他」，而是「**有按键发生了，但事件丢了**」——
          而按键事件丢失，恰恰是**驱动在挂起窗口里的经典行为**（按下去又松开 ⇒ 恢复后回读状态相同 ⇒ 不上报）。
          ⇒ ⇒ **下一步的靶子换了**：不是「找那个非输入硬件源」，而是
          **「按键事件为什么会丢」+「到底有没有人碰过」**（后者需要能区分「真按」与「幽灵按键」）。
      ⚠⚠ **2026-11-22 晚订正（回查原始日志后推翻了我自己的中间结论）**：
        「驱动补发的伪事件**没有**轨迹」是**错的** —— 11-21 10:01:12 那次**有**完整轨迹：
        `电源键：按下（起监视器）` → `电源键：松手（按住 0 ms）` → `电源键事件`。
        而它的**内核唤醒源是 `0x10000` DESCEND（真人按键的源）** ⇒ **那不是伪事件，就是用户按的那一下**，
        只是被驱动恢复时压缩成 held=0 ms（用户已松手 / 驱动回读状态）。
        ⇒ ⚠ **⇒ 隔离窗吞掉的其实是用户的真实按键。**
        ⇒ ⚠ **⇒ 「伪事件」这个前提在「人按电源键唤醒」这条路上不成立**；
          而隔离窗真正要防的「闹钟唤醒」场景**根本不会产生任何按键事件**
          ⇒ 隔离窗在那条路上**不必要**，在「人按键唤醒」这条路上**有害**。
        ⇒ **正确的业内做法 = 「消费掉那一个事件」**（consume-once），不是「屏蔽一段时间内的所有输入」。
    - ⭐⭐⭐⭐ **⇒ 「睡 5~7 h 就自己醒」的真相（2026-11-22 定案）：设备**确实会自己醒**，而且是硬件/PMIC 级。**
      完整时间线（全部出自设备端账本）：
      * 11-21 **23:57:10 拔电**（`PWR changed 1 -> 0`）→ 23:57:35 保活闸门释放 → **23:58:14 触发整机挂起**；
      * **11-22 11:19:44 自己醒了**（睡了 **40881 s = 11.36 h**）⇒ **端口日志在这 11.36 h 里一片空白**
        （最后一行是「触发整机挂起」，下一行直接是恢复强制上锁）⇒ **没有任何人碰过**；
      * 11:25:44 自动上锁 → 11:26:44 再睡 → **12:20:19 又自己醒了**（3206 s = 53 min）⇒ 同样零输入事件；
      * 12:27:19 再睡 → **16:58:19 有人按电源键**才醒（16251 s = 4.51 h，`0x10000` + 完整轨迹）。
      ⇒ ⚠ **11:19 那次的 `gtp_touch_down: 372 1329`（5 次同坐标）是恢复后的残留，不是唤醒源** ——
        **12:20 那次完全没有触摸** ⇒ 触摸解释不了这两次。
      ⇒ **「幽灵唤醒」坐实（PMIC/硬件级，非输入设备）**：有一个**与按键无关**的唤醒源会把它叫醒。
      ⇒ ⭐⭐ **2026-11-22 深夜升级：那个唤醒源就是 `0x800000`（bit 23）** ——
        把它与「真人按键」彻底分开，靠的是**日志形态对拍**（见上表）：
        **五次自醒全是 `0x800000`，三次确证人按全是 `0x10000` DESCEND** ⇒ 两条**不同的路**。
      ⇒ ⚠ **这成了 24 h 档验收的前置阻塞项**：最长只睡到 **11.36 h** 就被打断 ⇒
        **厂商的 24 h 闹钟一次都没获得机会** ⇒ 「24 h 全程无人碰」那轮**从未真正跑过**。
      ⇒ ⚠ 「幽灵电源键」这个说法**要改口**：不是「电源键自己按了」，是「某个非输入的硬件唤醒源」。
      ⇒ ⚠ **bit 23 在 Allwinner 公开位表里没有名字**（公开表只到 `ALM0 = 0x100000`，
        **不含 bit 23** ⇒ 它是本机 `sunxi_pm` 的**私有/扩展位**，不是通用位）⇒
        ⇒ **不要再假设「`0x800000` = 电源键」**（已证伪）；要定性它**只能靠设备侧实测**：
        ① `dmesg` 里 `sunxi_pm` 驱动的 `power status as follow:`（内核里**有**这串打印，但**至今没在 dmesg 里出现过**）；
        ② `/sys/kernel/debug/wakeup_sources`（内核带 `wakeup_sources` debugfs）；
        ③ `/sys/power/wakeup_count`（⚠ **本机永久阻塞，禁止读**）。
    - ⭐⭐⭐ **⇒ 「深睡醒来强制上锁」的隔离窗吞掉了用户的连续按键（2026-11-22 用户体感「按了好几下才解锁」）**
      * **实测（11-22 16:58:19 → 16:58:25，6 次按键）**：
        `19.04`(1 ms) `21.53`(703 ms) `22.72`(457 ms) `23.12`(167 ms) `23.45`(354 ms) **全部被判
        「恢复后 5 秒内 ⇒ 视为唤醒伪事件，忽略」** ⇒ 第 6 下 `25.12`（= 唤醒后 **6.08 s** > 5 s）才解锁。
      * **根因**：`device-r7s.lua:236-239` 的 `R7S_RESUME_QUARANTINE_SEC = 5` 是**时间窗**，
        **不是「一次性」** ⇒ 窗口内的**每一次**按键都被吞。
      * ⚠ **代码自己的注释就写明了意图**：「要盖住 resume 后驱动补发事件的那一瞬（**实测 <1 s**），
        **又不至于把用户之后的正常按键也吞掉**」⇒ **实现（5 s）违背了自己声明的意图**；
        那次事件的实测长度只有 **36 ms**（`code:116 value:1` → 36 ms 后 `value:0`）——
        ⚠ 但**「补发」这个解读是错的**，见下面。
      * ⚠ **回查原始日志推翻了「伪事件」这个前提**：11-21 10:01:12 那次 `held=0 ms` 的
        「补发」**有**完整轨迹，且**内核唤醒源是 `0x10000` DESCEND（真人按键的源）**
        ⇒ **它就是用户按的那一下**（被驱动恢复时压缩成 0 ms 按住时长）⇒ 窗口吞的是**真实按键**。
      * ⇒ 窗口真正要护的「**闹钟唤醒 = 仍锁着**」**根本不产生按键事件**
        ⇒ 撤掉窗口，那条不变量**照样成立**。
      * ⇒ 顺带：唤醒键与 resume **同一毫秒**到达（实测 16:58:19.04）
        ⇒ **任何 >0 的窗口都会吞掉它** ⇒ 要「按一下」就**只能不吞**（调短窗口做不到）。
      * ✅ **2026-11-22 定案并已实现（待装机）**：**撤掉隔离窗** ⇒ **一次按键即解锁**（与原厂一致）。
      * **实现**：`device-r7s.lua` 删掉 `r7s_resume_quarantine_until` /
        `R7S_RESUME_QUARANTINE_SEC` 与唤醒分支里的窗口判定；改记 `r7s_last_resume_at`
        ⇒ 解锁时若紧跟 resume 之后，打一条醒目日志（**观测「厂商闹钟唤醒会不会也发按键事件」**
        —— 24 h 档在 KOReader 模式下**从未被观测过**，这是唯一的未知）。
      * **代价：零额外刷新** —— 挂起前设备**已经锁着** ⇒ resume 后的强制上锁走
        `lock_screen()` 的**早退分支**（「已在锁屏，忽略」）⇒ **不重画**
        ⇒ 一次按键 ⇒ 一次解锁 ⇒ **一次整屏刷新**（实测 CLEAR dt=66 ms）。
      ⇒ **需要重启 KOReader（不用重启设备）**。
>    * ✅ **2026-11-22 19:46–21:29 真机验收通过**（重启装新码 → 拔电 → 深睡 → **按一次**）：
>      * 端口日志：`21:29:36 已在锁屏，忽略本次上锁请求（来源：整机挂起恢复后强制上锁）`
        → `电源键：松手（按住 1 ms）`
>        → `电源键 => 唤醒分支` → **`⚠ 电源键：自整机挂起恢复后 0 秒内到达 ⇒ 解锁`**
>        → **`解锁（WiFi 全程未动）`**（up 6185.86 → 6185.89 ⇒ **延迟 0.03 s**）
>        ⇒ **一次按键即解锁** ✓；**无**「恢复后 5 秒内 ⇒ 视为唤醒伪事件，忽略」那行 ✓
>      * ⚠ **注**：上面第一行在**当时的设备码**里长这样 —— `电源键 => 已在锁屏，忽略`；
>        文案在 2026-11-22 深夜才改成带「来源」的版本（见第 73 条）⇒ **历史日志按当时原样保留**，
>        别拿它和现在的日志逐字比对。
>      * 帧迹：整屏刷新 **只有 1 笔**（`S#5 CLEAR xywh=0,0,1872,1404 flash=true`，
>        `R#5 dt=66`）⇒ **无双闪** ✓（与预测一致：强制上锁走 `lock_screen()` 早退分支）
>      * 闸门链条完整：`19:49:30 keepawake OFF` → `19:55:40 deep-sleep hold active`
>        → 睡眠 **5627.7 s = 93.8 min** 网络整程断着（Mac 侧 19:56:45 记 DEVICE WENT DOWN）
>        → `21:29:36 suspend detected` → `21:29:42 deep-sleep hold released`
>        ⇒ 网络在**人解锁后 6 s 内**回来 ✓
>      * 唤醒源 `0x10000` DESCEND = **真人按键** ✓；`/tmp/alarm_suspend_step` = 0（阶梯已复位）✓
    - ✅ **「醒来后网络仍断着」验收通过**（闸门修复后的第一次真机生效）：
      guard 日志 `19:41:55 suspend detected (uptime jump 78930s) -> wake grace 180s`
      ⇒ 闸门**挡住了重建**；`19:42:17 deep-sleep hold released` ⇒ **用户解锁 ⇒ 端口撤闸门 ⇒ 网络才回来**
      ⇒ **网络整程断到「人解锁」那一刻**（22 s）⇒ 契约③成立。
    - ✅ **睡眠期网络整程断着**：Mac 侧连续 **1206 次**不可达（21:46:47 → 19:42）⇒ 网卡真拆了。
    - ⭐ **睡眠电流复测（22 h 窗口，端到端）**：睡前 `cc=2980000` ⇒ 醒来 `cc=2387000` ⇒ Δ=**593 000 µAh / 78 934 s**；
      扣掉睡前 46 s 清醒（≈180 mA）与醒来 85 s 清醒（≈250 mA）⇒ 睡眠段 ≈ **7.1 mA**（上次 6.4 mA，同量级）
      ⇒ 3000 mAh ÷ 7.1 mA ≈ **17.6 天**（对外仍按「≥15 天」报，不吹 19 天）。
      - ⛔⛔ **2026-11-26 深夜订正（见第 76 条）：「7.1 mA ⇒ 17.6 天 / ≥15 天」作废。**
        7.46 µAh/s × 3.6 = **26.9 mA** ⇒ 3000 mAh ≈ **111 h ≈ 4.6 天** ⇒ **对外的「≥15 天」也要撤**。
    - ⏳ **未验**：① **闹钟准点醒**（被人的按键提前 2 h 5 min 打断）② **没人碰自动再睡**（分段续约）
      ③ **幽灵唤醒源**（⚠ 原写「幽灵电源键」—— 措辞已订正，见第 73 条）。
73. ⭐⭐⭐ **「非输入唤醒源」定性到「哪条路」了 —— 并修掉了那个把人带偏的日志**（2026-11-22 深夜）
    - ⭐⭐⭐ **核心成果：`0x800000` 与真人按键是「两条不同的路」，可以分开判了**
      | 组 | 唤醒次数 | wakesource | 端口日志形态 |
      |---|---|---|---|
      | **设备自醒** | 5 次（11-19 14:12 / 11-19 19:25 / 11-20 19:41 / 11-22 11:19 / 11-22 12:20） | **全是 `0x800000`** | 只有孤行「已在锁屏，忽略」，**无**「按下→松手」 |
      | **真人按键** | 3 次（11-21 10:01 / 11-22 16:58 / 11-22 21:29） | **全是 `0x10000` DESCEND** | 有完整「按下 → 松手」轨迹 |
      ⇒ ⇒ **`0x800000` = 那个非输入唤醒源**；真人按键**从不**走它。
      ⇒ ⚠ **老问题「`0x800000` 是不是电源键」由此彻底翻转：它恰恰是「不是电源键」的那个源。**
      ⇒ ⚠ **口径**：5 : 3 的**统计关联**，**不是单次因果证明**（要坐实还需设备侧实验，见下）。
    - ⭐⭐⭐ **判别法的来源：一次「读错日志」逼出来的订正**（本条最重要的一条教训）
      * **旧日志文案**：`lock_screen()` 的早退分支写的是 `电源键 => 已在锁屏，忽略`；
      * **但 `lock_screen()` 有三个调用方**：① 电源键上锁（真按键）② **恢复强制上锁**
        （`r7s_suspend_resumed_lock` → `dev:lock_screen()`）③ 空闲自动上锁；
      * ⇒ ② 走进来时**设备本来就锁着** ⇒ **必然**走早退分支 ⇒ **恢复路径也会打出「电源键」三个字**；
      * ⇒ 于是「日志里出现『电源键』」被误当成「有按键事件」⇒ **11-20 19:41 那次被判成「人按的」（错）**。
      * ⚠ **同一个坑 2026-11-15 就踩过一次**（`docs/handoff/2026-11-15-suspend-cancel-fix-and-weread-done.md`
        当时就写了「那两行不是按键事件」），11-19/11-22 又误读回去 ⇒
        **光在文档里记一次不够 ⇒ 必须让代码自己说清楚**（下面就是）。
      * ✅ **可复用的判别法**：**真按键 = 「电源键：按下」+「电源键：松手」成对出现**；
        **恢复/自动路径 = 只有「已在锁屏，忽略」孤零零一行**。
    - ✅ **修复（已落代码 + 离线闸门）**：早退日志改成**带调用来源**——
      `已在锁屏，忽略本次上锁请求（来源：…）`，三个调用方分别传
      `from = "电源键"` / `"整机挂起恢复后强制上锁"` / `"空闲自动上锁"`；
      ⇒ **以后一眼可分，不用再靠推理**（本次差点把我也带偏 ⇒ 教训直接落成代码）。
      ⇒ 离线闸门 `tools/r7s_deepsleep_check.sh` 新增 **4 条**不变量守住它（含「旧文案不得残留在代码行」）
      ⇒ **45/45 全绿**（另两套：guard **308/308**、boot sim **10/10**）。
    - ⭐⭐ **下一步（要坐实「`0x800000` 到底是什么」）—— 只有三条设备侧的路**（都不能离线做）：
      ① `dmesg` 里 `sunxi_pm` 驱动的 `power status as follow:`（**内核里确有这串打印**，
         但**至今没在任何一次 dmesg 里出现过** ⇒ 可能只在上电路径打）；
      ② `/sys/kernel/debug/wakeup_sources`（内核带 `wakeup_sources` debugfs）；
      ③ `/sys/power/wakeup_count`（⚠ **本机永久阻塞，禁止读**）。
      ⇒ ⚠ **但这三条都只能「看见名字」，不能「关掉它」** ⇒
        **24 h 档能不能跑成，关键不在「定性」，在「能不能抑制」** ——
        这是下一轮要回答的问题（候选：PMIC 侧的 `wakeup-source` 掩码 / 触摸控制器 IRQC / RTC 闹钟源）。
    - ✅ **2026-11-23：探针已做好并「已装机」（取证助手 v7 + event_count 自动对比）**
      * **为什么必须「自动」采**：设备**自己醒**的时刻**我们不可能在场**
        ⇒ 探针只能挂在设备上、醒来那一瞬间自己抓（取证助手本来就是干这个的）。
      * **采什么**：① `/sys/kernel/debug/wakeup_sources`（**本机 debugfs 确实在用** ——
        `/sys/kernel/debug/pwm`、`/sys/kernel/debug/dispdbg` 都实测读得到 ⇒ 挂载正常）
        ② `/proc/interrupts`（看哪个 IRQ 的计数在涨）③ 内核自己的
        `Last active Wakeup Source: <名字>`（**这行带真名** ⇒ 是给 bit 23 取名的直接途径）。
      * ⛔⛔ **绝不读 `/sys/power/wakeup_count`**（本机**永久阻塞**，两次复现、一次直接卡死 telnet shell）
        ⇒ 读它会**挂死取证助手** ⇒ 丢掉唯一的自动取证通道 ⇒ **宁可少一条信息**。
        ⇒ 已加**离线不变量**（只查代码行、不查注释）守住这条红线。
      * **只读保证**：新加的全是 `cat`/`grep`/`dmesg` ⇒ **不碰设备状态、不改被观测的行为**。
      * ⭐ **2026-11-23 装机完成**：用户按电源键唤醒后热替换（**不重启设备**）⇒
        设备端 md5 `e21d3bbdcc1daa9d88689b2d37b04004` = Mac 端期望值；`sh -n` 通过；
        回滚件 `/user/r7s_wake_forensics.sh.pre-v7b`；新实例 pid 11877 在跑。
        ⇒ **下一次醒来**就会自动产出 `wakeup_probe.txt`（含**带名字**的源表）
        和 `wakeup_diff.txt`（**逐源 event_count 增量** ⇒ 直接点名涨了的那个源）。
      * ⚠ **装机时抓到的第一手数据**：`wakeup_sources` 表里**每个源都带名字** ——
        `gpio-keys` / `bmu1760_wakeup_source` / `pmu1736_wakeup_source` / `alarm` / `rtc` /
        `alarmtimer` / `usb` / `ac` / `battery` / `input3` / `usb_connecting` / `mmc2:0001:2` …
        ⇒ **有名字可比对**（比位掩码猜名字强得多）；
        `/proc/interrupts` 里也有 **`222: axp`（PMIC 中断，计数 9）** 与 **`36: Goodix-TS`（触摸，2718）**。
      * ⚠ **装机时抓到的反向证据**：`bmu1760` / `pmu1736` 两个 PMIC 唤醒源的
        `event_count` **都只有 2**、且 `last_change` 相同（很早以前）⇒
        **它们不是本次唤醒的来源**；`gpio-keys` 的 `event_count` = **0** ⇒
        ⇒ **`0x800000` 这次唤醒没有在 Linux 的 wakeup_source 层留下任何 event_count 增量**
        ⇒ **它不是 Linux 层登记的源，而是 CPUS/PMU 层的位** ⇒ 这也解释了
        **为什么 `wakeup_sources` 的名字可能对它无效**（下次的 diff 会给出答案）。
    - ⚠ **顺手排掉一个伪线索**：`gt9xx_can_suspend: 1`（Goodix 触摸控制器）**与 `wakesource` 同一毫秒**打印，
      看着很像元凶 ⇒ 但它在观测日志里**出现次数 = 挂起次数（9 = 9）** ⇒
      **每次恢复都打，是伴随行，不是唤醒源** ⇒ 触摸解释不了这几次自醒（与第 71 条「12:20 那次完全没有触摸」一致）。
    - ⭐⭐⭐ **⚠⚠ 2026-11-23 重大订正（本条与第 71 条的结论都要改）**：
      **「`0x800000` = 非输入硬件唤醒源」这个说法已被推翻** ⇒ 见第 71 条末尾的「11-23 订正」。
      ⇒ 简版：**同一个物理动作（人按电源键）既能给 `0x10000`（事件进用户态）、
      也能给 `0x800000`（事件丢了）** ⇒ **位掩码判不了「是不是人按的」**。
      ⇒ ⇒ **真正的问题从「找那个神秘硬件源」变成了「按键事件为什么会丢」**
      ⇒ 而「丢事件」恰恰是**驱动在挂起窗口里的经典行为**（按下又松开 ⇒ 恢复后回读状态相同 ⇒ 不上报）。
      ⇒ ⇒ **「设备会自己醒」这个前提本身需要重新审视** —— 可能根本没有「幽灵硬件源」，
      而只是**按键事件在挂起窗口里丢了**，连同「有没有人碰过」也一起丢了。
    - ⭐ **对 24 h 档验收的影响（重新评估）**：**24 h 档「全程无人碰」那轮仍然没跑成**，
      但**原因链又变了**：从「不知道是谁叫醒的」→「知道是 `0x800000` 这条路、且它拦不住」
      → 再到「**连『是不是自醒』都还没坐实**」。
      ⇒ ⚠ **仍然阻塞 24 h 档验收**，但**下一步的方向再次明确**：
      不再追「那行日志为什么长这样」，也不再追「那个神秘硬件源」，
      而是去问「**按键事件在挂起窗口里为什么会丢**」+「**怎么证明当时到底有没有人碰过**」
      （后者需要能区分「真按」与「幽灵按键」的独立证据）。
74. ⭐⭐⭐ **2026-11-24：`0x800000` 的定性 —— 「设备自己醒」至今零实证；bit 23 = CPUS 层唤醒位**
    （取代第 71/73 条里「`0x800000` = 非输入硬件源」的说法）
    - ⭐⭐⭐ **一句话**：**`0x800000`（bit 23）= 「某个硬件信号把系统从 standby 叫醒了，
      但 Linux input 层没有上报任何输入事件」**
      ⇒ 它既可能是**触摸**（Goodix 唤醒期间不深睡 ⇒ 触摸能叫醒），
      也可能是**在挂起窗口里被吞掉的电源键** ⇒ ⇒ **它判不了「是不是人按的」**。
    - **11-24 20:28:36 那次唤醒的完整证据链**（睡了 8.93 h，醒来后全程可查）：
      | 证据 | 观测值 | 含义 |
      |---|---|---|
      | `dmesg` | `enter standby, wakesrc:0x99f000` + `platform wakeup, standby wakesource is:0x800000` | 唤醒位 = **bit 23**（`0x99f000` = 允许唤醒 standby 的位掩码，含 bit 23） |
      | 端口日志 | **只有孤行**「电源键 => 已在锁屏，忽略」；**无**「按下→松手」 | **没有电源键事件进用户态**（`PowerPress` 事件处理器一次都没跑） |
      | `wakeup_sources` 逐源 `event_count` 差分（基线 = 入睡前那轮） | 只有 `usb` / `ac` / `battery` 各 **+1**（PM 电源事件）；**`gpio-keys` / `input3` / `alarm` / `rtc` / `alarmtimer` 全是 0** | **没有任何 Linux 层登记的输入源被唤醒** |
      | `/proc/interrupts` | `222: axp` 仍是 **9**（没涨）；`36: Goodix-TS` 3114（采样窗口内零增长） | PMIC 中断没动；**触摸发生在唤醒那一刻，早于所有采样** ⇒ 单次快照看不出 |
      ⇒ ⇒ **「触摸唤醒」这一条完全解释得通**（用户事后确认就是点屏幕）
      ⇒ 且**不需要任何「幽灵硬件源」**。
    - ⭐ **三次 `0x800000` 的归因（两次有用户在场确认）**：
      | 时刻 | 用户在场？ | wakesource | 端口日志 | 判定 |
      |---|---|---|---|---|
      | 11-23 20:30:32 | **在**（当场确认按了电源键） | `0x800000` | 孤行 | 人按，事件被吞 |
      | 11-24 11:25:49 | 未记录 | `0x800000` | 孤行 | 同上（推定） |
      | 11-24 20:28:36 | **在**（用户事后确认：**点屏幕**，不是按电源键） | `0x800000` | 孤行 | **触摸唤醒**（触摸事件照常到达用户态） |
      ⇒ ⇒ **三次 bit 23 现场都有人碰过** ⇒
      **「设备自己醒」至今没有任何一次实证** ⇒ 第 71 条标题、探针提示文案里的
      「设备自醒」写法**必须删**（已删，见 `build/r7s/r7s_wake_forensics.sh` 的 `ws_hint`）。
      ⇒ ⚠ **11-24 当天先写成了「人按电源键、事件被吞」** —— 用户事后回忆是**点屏幕**
      ⇒ ⇒ **结论已订正**：bit 23 是 **CPUS/PMU 层的唤醒位**，**触摸**与**被吞掉的电源键**
      都会落在它上面 ⇒ **它判不了「是不是人按的」**。
    - ⛔ **推论：位掩码判不了「是不是人按的」，但「有没有输入事件到达用户态」能判**
      ⇒ **24 h 档「全程无人碰」的验收判据应该是「端口有没有收到输入事件」**，
      而不是「wakesource 位是什么」⇒ 探针 v7 的 `event_count` 差分正是这条判据的自动化。
      ⇒ ⚠ **但它只覆盖「输入类唤醒源」**：`wakeup_sources` 只在**唤醒事件**时 +1，
      **触摸若不是唤醒源就不涨** ⇒ 判触摸必须另外看 **`/proc/interrupts` 里
      `36: Goodix-TS` 的 IRQ 计数**（11-24 那次就是触摸：`wakeup_sources` 全 0，
      而触摸 IRQ 确实涨了）⇒ **探针要补 interrupts 差分**（见下）。
    - ✅ **「醒来后解锁」不是漏洞，是触摸的正确行为**（2026-11-24 用户确认后订正）
      * 硬证据 ①：guard 日志 **20:28:41**（唤醒后 5 s）打出
        `deep-sleep hold released or expired` ⇒ 端口调了 `r7s_set_user_present(true)`
        ⇒ **「用户真的回来了」被判成真** ⇒ 深睡保持闸门被撤 ⇒ **网络立刻回来**。
      * 硬证据 ②：唤醒后 6 min 的 **20:34:37** 打出的是**完整上锁**路径
        `上锁（框架 screensaver 栈；…）`（**不是**早退分支）⇒ `self.r7s_lock` 已是 nil
        ⇒ **锁屏 widget 在这 6 分钟内被关掉了** ⇒ 设备是**解锁**的。
      * ⭐ **用户亲眼确认：唤醒后屏幕上是 KOReader 文件管理器** ⇒ **就是触摸把锁屏点掉了**
        ⇒ **解锁完全正确** ⇒ ✅ **「没人碰 ⇒ 醒来仍然锁着」这条安全不变量没有被打破**
        （此前那版「⚠ 可能的安全性漏洞」的推测**作废**）。
      * ⇒ ✅ **「一次按键即解锁」在**触摸**这条路上是成立的**（11-24 20:28 实测：
        点一下 ⇒ 唤醒 + 解锁 + 网络回来）；**在电源键那条路上可能不成立**
        （事件被吞时只唤醒、不解锁）—— 待单独验。
        ⇒ ✅ **2026-11-25 凌晨已单独验完（两轮）**：23:56:34 与 00:31:28 两次**电源键**唤醒，
        端口都记「电源键 => **已在锁屏，忽略**」⇒ **只唤醒、不解锁**；
        而 22:29:30 那次**触摸**唤醒记的是「电源键 => 唤醒分支 ⇒ 解锁」
        ⇒ ⇒ **触摸路径：唤醒即解锁 ✓；电源键路径：被吞时只唤醒不解锁**（不是 bug，是事件丢失）。
        ⇒ 端口新码（待重启）会把这两条日志带上 `from=` ⇒ 以后一眼能分。
      * ⇒ 同形态第二例：**11-24 11:25:49 → 11:31:50**（同样先撤闸门、同样走完整上锁）
        ⇒ 那次大概率也是**有人触摸**（用户当时在场与否未记录）。
    - 🔧 **顺手修掉的探针 bug：基线选取吃 glob 字典序**（2026-11-24）
      * 旧写法 `for _p in "$DIR"/sleep_*/wakeup_probe.txt; do _prev_probe="$_p"; done`
        —— 取循环里的**最后一个** ⇒ glob 是**字典序** ⇒ `"sleep_143180" < "sleep_89463"`（`'1' < '9'`）
        ⇒ **旧一轮**的快照被当成本轮基线 ⇒ 差集**跨了两轮睡眠**
        ⇒ 实测虚报一个源 **`deleted` +1328**（它其实在上一轮就涨完了）。
      * ✅ 改成 `pick_baseline_probe()`：**取目录名里的 uptime 整数比大小**；
        离线闸门造 `sleep_143180` + `sleep_89463` 两个目录跑**真函数**守住它
        ⇒ 深睡回归 **51/51**（另两套：guard 308/308、boot sim 10/10）。
      * ⇒ ⛔ **教训复现**：同一类错误（**在、逻辑错**）在 11-23 已经犯过一次
        （把 `event_count` 取成 `$4`）⇒ 「查字符串存在」的闸门**抓不到**这种错 ⇒
        **凡是要验「选谁/取哪列」的逻辑，一律造真数据跑真代码**。
75. ⛔ **2026-11-24 21:0x：「设备自己醒」—— 【已作废，见下方 22:5x 深夜订正】**
    （原结论：「坐实了，根因是闹钟之外的东西」。**用户 11-24 深夜确认：那两轮「短睡」都是人碰屏幕唤醒的**
    ⇒ **「自醒」至今零实证**；但**厂商闹钟的读法**与**IRQ 差分的坑**这两条仍然有效，保留在下面。）
    - ⭐⭐⭐ **当时记的「硬证据」（11-24 20:38:55，睡了 189.6 s；当时以为「人不在场」）**
      | 证据 | 观测值 | 含义 |
      |---|---|---|
      | 厂商 trace（`/tmp/ko.out`） | `do_suspend before supend suspend_time(1795523742) alarm_time(1795610142)` | **alarm_time − suspend_time = 86400 s = 24 h ⇒ 厂商闹钟设定是【对的】** |
      | 同上 | `do_suspend wakeup suspend_time(1795523742) wakeup_time(1795523935)` / `dur=193` | **实际只睡了 193 s** ⇒ **不是闹钟叫醒的**（闹钟在 24 h 后） |
      | dmesg 滚动摘要 | `[2827.563066] platform wakeup, standby wakesource is:0x800000` | 唤醒位 = **bit 23**（**不是** ALM0=0x100000） |
      | 端口日志 | 只有孤行「电源键 => 已在锁屏，忽略」 | **看起来**没有任何输入事件到达用户态 |
      | `/proc/interrupts` 差分（21:01 那轮） | **`36: Goodix-TS` 涨 +221**（其余为定时器/网络） | ⛔ **这条是「基线取错」的产物**（差集跨了一整天）⇒ **不能证明睡眠期有触摸中断** |
      ⇒ ⇒ **当时的结论「不是 RTC 闹钟，是别的硬件信号（bit 23）叫醒的」—— 作废**
      （那 189.6 s 是**人碰屏幕**；用户 11-24 白天就说过「那次是点屏幕」，夜里又确认了第二轮）。
    - ⭐⭐ **厂商 trace 的读法（可复用）**：`/tmp/ko.out` 里
      `do_suspend before supend suspend_time(X) alarm_time(Y)` ⇒ **Y − X = 厂商实际采用的闹钟时长**；
      `do_suspend wakeup … wakeup_time(Z)` + `dur=` ⇒ **实际睡了多久** ⇒
      **「实际睡时长」远小于「闹钟时长」⇒ 就是闹钟之外的东西叫醒的**。
      ⇒ 六轮历史 `dur`：33032 / 2929 / 53291 / 32141 / **193** / **906**
      ⇒ ⇒ **只有最后两轮是「短睡 + bit 23」**；前四轮都是长睡（被触摸或闹钟叫醒）。
    - ⛔ **触摸控制器没进 deep sleep ≠ 它发了中断**：dmesg 每次都打 `goodix_ts_suspend **not deep sleep**`
      ⇒ 触摸 IC 在挂起期间**保持工作** ⇒ **它有能力**把 CPU 叫醒（**这条仍然成立**）；
      ⛔ 但**「最可能的自醒来源」这个推断作废** —— 22:5x 那一轮里**把人唤醒的那次触摸，
      `36: Goodix-TS` 计数一点都没涨**（22638 → 22638）⇒ **IRQ 36 既不能证明、也不能证否触摸**
      （触摸脉冲在挂起窗口被 PMU 抓走唤醒，CPU 起来时电平已消失 ⇒ 内核不再投递那个中断）。
      ⇒ 对策方向里只有 ③ 还值得考虑：端口在「醒来且无输入事件」时**自动再睡**（治标，能把 24 h 档跑成）；
      ①② 都要牺牲「点屏幕唤醒」，在没有自醒证据之前**不值得动**。
    - 🔧 **取证助手的唤醒阈值从 300 s 降到 60 s**：189.6 s 那轮**整个被漏掉**（连 wake 快照都没有）
      ⇒ 只剩 dmesg 滚动摘要里那两行 ⇒ **任何一次「睡→醒」都必须留下完整快照**。
    - ✅ **装机（2026-11-24 21:0x）**：探针 md5 `385495d3487ff5a926689e26f39c6fd1`（新实例 pid 17691）；
      端口 `device.lua` md5 `45e0469aa363a691c434bbeece45cf50`（**待重启生效**）；
      回滚件 `/user/r7s_wake_forensics.sh.pre-v7c` + `device.lua.pre-20261124-fromsource`。
      ⇒ ⛔ **重启前必须抢救 `/tmp/r7s_forensics`**（tmpfs ⇒ 重启即失）
      ⇒ 已存 `/user/r7s_evidence/`（5 个文件：dmesg 滚动摘要 + 唤醒源行 + 事件流水 + 差分）。
    - ⛔⛔⛔ **2026-11-24 22:5x 深夜订正（最终版）：两轮「短睡」都是人碰屏幕唤醒的 ⇒ 「自醒」零实证**：
      - **事实**：22:26:10 睡 → 22:29:22 醒（`Suspended for 183.288 seconds` / `wakesource 0x800000` /
        `enter standby, wakesrc:0x99f000, timeout: 0`）；**用户确认那次是碰屏幕唤醒的**
        ⇒ 端口日志也在 22:29:30 记下 `电源键事件：ev=Power mode=screen` +
        `⚠ 电源键：自整机挂起恢复后 8 秒内到达 ⇒ 解锁` ⇒ 与证词一致。
      - ⭐ **加上 11-24 20:38:55 那轮（用户当时也说是点屏幕）⇒ 两轮短睡全是人为触摸
        ⇒ 「设备自己醒」至今零实证** ⇒ 「深睡 = 睡到人碰为止」**没有被打破**；
        唯一有效的 24 h 档证据仍是 **11-19→11-20**（21.92 h、全程无人碰、闹钟叫醒）。
      - **不是 RTC 闹钟**（这半条仍然成立）：厂商 trace `alarm_time − suspend_time = 86400`（= 24 h 档正确）；
        且 `variation = 86400 − dur` ⇒ **这一栏是「离闹钟还剩多久」**（六轮全部自洽）⇒ 早醒与闹钟无关。
      - ⭐ **方法论（本条最值钱）：IRQ 差分判不了「有没有人碰」** —— 这一轮 IRQ 差分**基线干净**
        （`sleep_182382` = 紧邻那次入睡）⇒ **`36: Goodix-TS` 增长 0（22638 → 22638）**，
        而**这次触摸确实把人叫醒了** ⇒ **「没涨」不能证明没人碰**（触摸脉冲在挂起窗口被 PMU 抓走唤醒，
        CPU 起来时电平已消失 ⇒ 内核不再投递那个中断）。
        ⇒ 反向也不成立：11-24 那轮的 **+221** 是**基线取错**（21:01 那轮拿的是 11-23 20:37 的快照 ⇒
        差集跨了一整天 ⇒ 同一个 bug 也造成假阳性 `deleted +2324`）。
        ⇒ **判「有没有人碰」的优先级**：① **用户证词** ② **端口日志**（有没有「恢复后按键事件 ⇒ 解锁」）
        ③ IRQ 差分（只能排除大面积异常，**不能**证明/证否触摸）。
      - **睡眠期真正在动的 IRQ**（干净基线）：`twi0 +343`、`twi1 +16`、`sunxi-mmc +84/+14/+1`、
        `bma250 +3`、`uart0 +1`、`audio jack +1`；而 `sun4i_timer0 +4034` / `arch_timer +4058`
        ≈ **800 Hz × 入睡前那 5 秒**（厂商链拆 WiFi 的窗口）⇒ **睡眠期内 timer 是停的** ✓。
      - ⚠ **保持闸门这一轮没被检验**：端口上锁日志写的是「**WiFi 全程未动**」⇒ 厂商链**没拆 WiFi**
        ⇒ 闸门**没有东西可挡** ⇒ 「人解锁才回网」这条契约本轮未触发
        （它真正被检验过的是 11-19→11-20：闸门挡住重建 22 s、人解锁才回网 ✓）。
      - ⇒ **产品含义（改写）**：**不是「自醒把深睡破了」**，而是
        **「24 h 全程无人碰」这一轮**（11-24 20:35 起）**被人为触摸打断 ⇒ 那轮作废**，
        **需要重跑一轮**（期间不要碰设备；醒来后先拉 `/tmp/r7s_forensics/` 再重启 — tmpfs 会丢）。
      - 完整记录：`docs/handoff/2026-11-24-short-sleep-rounds-were-human-touches.md`。
76. ⛔⛔⛔ **2026-11-26 深夜订正：「纯挂起电流 6.4–7.1 mA ⇒ 深睡 15–19.5 天」整条链是【单位换算错误】—— 真实 ≈ 27 mA ⇒ 深睡 ≈ 4.6 天**
    —— **本条推翻第 64 / 72 条的对外数字，并把第 61 条恢复为正确值**：
    - ⛔ **错在哪**：`Δcharge_counter`（µAh）÷ `Δt`（s）得到的是 **µAh/s**，要换成 **mA 必须 ×3.6**。
      第 64 条写「46,100 µAh / 7198 s ≈ 6.4 mA」⇒ 那个 6.4 是 **µAh/s**；
      正确值 = 6.4 µAh/s × 3.6 = **23.1 mA**（扣清醒段前 28.8 mA）。
      同一条里「165 mA ≈ 11,900 µAh」是同一个错：165 mA × 72 s = **3,300 µAh**（不是 11,900）。
      ⇒ **第 61 条（≈30 mA ⇒ 4.2 天）的换算是对的**，第 64 条的「订正」才是错。
      ⭐ **换算因子的推导（2026-11-29 补，第 78 条）**：1 µAh/s = 1e-6 A·h ÷ 1 s
      = 1e-6 A × 3600 s/h = **3.6e-3 A = 3.6 mA** ⇒ **µAh/s × 3.6 = mA**。
      ⚠ 本条与第 64/72 条的**文字**曾把因子误写成 **×3600**（差 1000 倍），
      **但报出的数字全是用 ×3.6 算的 ⇒ 数字一直是对的**。
    - ⭐ **三次独立实测，全部指向 ≈27 mA（互相吻合到 3%）**：
      | 来源 | 睡眠段电荷 / 时长 | µAh/s | **mA（×3.6）** |
      |---|---|---|---|
      | 第 64 条（11-18，2 h 受控） | 54,700 µAh / 7198 s | 7.60 | **27.4** |
      | 第 72 条（11-22，22 h） | 585,700 µAh / 78,803 s | 7.43 | **26.8** |
      | **本轮（11-22→11-26，93 h）** | 2,522,500 µAh / 334,942 s | 7.53 | **27.1** |
    - ⭐⭐⭐ **本轮是一次「跨 4 天的端到端总账」（三条独立数据源互相闭合）**：
      - **窗口**：11-22 19:49:05 拔线（`cap=100%`）→ 11-26 19:41:27 插线（`cap=0%`）= **95.87 h**；
      - **睡 / 醒**：取证 24 轮的 uptime 跳变给出 **睡 93.04 h**；`r7s_idle.log` 的 5 分钟心跳
        在窗口内只有 **34 条** ⇒ **醒 2.83 h**（两种算法互相印证）；
      - **电荷**：`Δcharge_counter` = **2,990,000 µAh**（满刻度 ≈ 2,990,000 µAh ⇒ 电池 **2990 mAh**，
        与 `energy_full_design=3000` 一致）；⚠ `capacity`% 是驱动用电压估的、会跳 ⇒ **不用它**；
      - **闭合**：睡 93.04 h × **26.9 mA**（第 72 条独立测得）= 2,522 mAh ＋ 醒 2.83 h × **165 mA**
        （项目实测清醒电流）= 468 mAh ⇒ **合计 2,990 mAh，与观测差 0.0%**；
        ⇒ 反解睡眠电流 = **27.1 mA**，与前两次一致 ⇒ **闭合且无自由参数**。
    - ⇒ ⛔ **对外数字订正**：
      | | 旧（错） | 新（实测） |
      |---|---|---|
      | 纯挂起电流 | 6.4–7.1 mA | **≈ 27 mA** |
      | 3000 mAh 能睡 | 15–19.5 天 | **≈ 111 h ≈ 4.6 天** |
      | 11-22→11-26 那 43 h 睡眠的耗电 | 275 mAh（9%） | **≈ 1,160 mAh（39%）** |
    - ⇒ **产品含义（口径要改）**：
      * **「深睡 19 天」不能再报**（此前对外按「≥15 天」报 ⇒ 同样要撤）；
      * **「睡到人碰为止 + 24 h 闹钟兜底」仍然成立，且兜底代价可忽略**：
        每天一次唤醒 ≈ 5 min × 165 mA ≈ **14 mAh ≈ 0.5%** ⇒ 24 h 档一天净耗 ≈ **22%**；
      * ⇒ **真正的大头是「醒着」**：165–180 mA（第 52 条早就实测过）⇒ **放着不管 17 h 就没电**
        ⇒ **电池不经用的原因是清醒电流，不是深睡**；
      * ⇒ **省电的下一步应该盯「醒着时的 ~165 mA」**（WiFi 关联 / e-ink 刷新 / KOReader），
        而不是「深睡的 27 mA」⇒ 第 61 条提的「WiFi 芯片挂起期仍带电」**仍是头号嫌疑**
        （但它最多解释 27 mA 里的几 mA，**不是**「6 mA」那个量级）。
    - ⇒ **本条也修正了 11-26 那条「电池不是元凶」的措辞**：竖条纹**仍然**不是电量造成的（那半条不变），
      但「43 h 只耗 9%」要改成「≈39%」。
    - ⇒ 证据链：`docs/handoff/2026-11-26-power-budget-correction.md`。
77. ⭐⭐⭐ **2026-11-29：「24 h 档『全程无人碰』」这一轮【成立】—— 一次不间断的 86,400.569 s 长睡、闹钟准到 0.57 s；并拿到一个【能判「有没有人碰」】的设备侧判据**
    —— **本条关掉第 71/75 条留下的那条 open（11-24 那轮作废），并给第 74 条的 bit 23 之谜补上判据**：

    - ⭐⭐⭐ **这一轮与 11-24 那轮（作废）的关键区别：它是一段【不间断的长睡】，中间一次都没醒过**
      —— guard 是独立证人（`/user/r7s_net.log` 的 `suspend detected` 行）：
      ```
      [2026-11-27 21:22:20] up=87753s suspend detected (uptime jump 6060s)
      [2026-11-28 21:24:25] up=174278s suspend detected (uptime jump 86406s)   ← 两行之间【一条都没有】
      ```
      ⇒ 86,406 s 的 uptime 跳变里**没有任何中间唤醒**
      ⇒ 11-24 那轮是「被触摸打断 ⇒ 短睡 ⇒ 再睡」（作废），**这一轮不是** ⇒ **「全程无人碰」成立**。

    - ⭐⭐ **厂商自己的 trace 判定「就是闹钟叫醒的」**（`/tmp/ko.out` = 厂商 `alarm_suspend` 的 stderr）：
      ```
      do_suspend before supend suspend_time(1795785864) alarm_time(1795872264) current(1795785864)
      do_suspend wakeup suspend_time(1795785864) wakeup_time(1795872265) current(1795872265)
      do_suspend dur=86401 variation=1
      ```
      ⇒ `alarm_time − suspend_time` = **86,400 s = 恰好 24 h** ⇒ 厂商闹钟**设得准**；
      ⇒ `dur=86401`，**`variation=1`**（< 厂商 `MAX_INACCURACY=5`）⇒ **厂商自己判定「是闹钟叫醒的」**；
      ⇒ 内核侧独立同证：`platform wakeup, standby wakesource is:0x100000`（**ALM0 = RTC 闹钟**），
        `Suspended for 86400.569 seconds` ⇒ **24 h 闹钟准到 0.57 s**。
      ⇒ ⭐ 对照第 63 条的位掩码解码：**ALM0 = 0x100000** 再次被实测坐实。

    - ⭐⭐⭐ **本轮 6 次挂起的完整账**（唤醒源来自内核 `standby wakesource`；`variation` 来自厂商 trace；
      「网络有没有回来」来自 guard 闸门日志）：
      | # | 入睡 | 醒来 | 睡了 | 唤醒源 | `variation` | 网络回来？ | 判定 |
      |---|---|---|---|---|---|---|---|
      | 1 | 11-27 00:38:57 | 11-27 09:03:50 | 30,284.5 s | `0x800000` bit23 | — | **是**（09:03:56 撤闸门） | ⭐ **有人碰**（触摸） |
      | 2 | 11-27 09:10:55 | 11-27 19:39:17 | 37,693.7 s | `0x800000` bit23 | 48,703 | 否 | 无人态 |
      | 3 | 11-27 19:41:21 | 11-27 21:22:18 | 6,054.6 s | `0x800000` bit23 | 80,345 | 否 | 无人态 |
      | 4 | **11-27 21:24:22** | **11-28 21:24:25** | **86,400.6 s（24.00 h）** | **`0x100000` ALM0** | **1** | 否 | ⭐ **闹钟（24 h 档验收）** |
      | 5 | 11-28 21:26:29 | 11-28 22:13:25 | 2,813.6 s | `0x800000` bit23 | 83,586 | 否 | 无人态 |
      | 6 | 11-28 22:15:29 | 11-29 09:45:45 | 41,413.4 s | `0x800000` bit23 | 44,986 | **是**（09:45:50 撤闸门） | ⭐ **人按电源键**（端口有按键事件） |
      ⇒ ⭐ **`variation` 是厂商自己的判决**：只有第 4 轮 < 5 ⇒ 只有第 4 轮被厂商认成「闹钟叫醒的」
      ⇒ 其余 5 轮**都是别的东西叫醒的**（第 6 轮已知是人按电源键）。

    - ⭐⭐⭐⭐ **新的设备侧判据：「网络有没有回来」= 「有没有输入事件到达用户态」** —— 这是本条最有价值的副产品：
      - **深睡保持闸门 `/tmp/r7s_deepsleep_hold` 只有 `r7s_set_user_present(true)` 会删**
        （`device-r7s.lua:2545` 的 `r7s_deepsleep_hold_clear` = `os.remove`；**唯一调用点**是
        `r7s_set_user_present` 的 `if present then` 分支，`device-r7s.lua:404`）；
      - 而 `r7s_set_user_present(true)` 的两条来路**都是真实输入**：
        ① 解锁（框架屏保 widget 被点掉 ⇒ `r7s_lock_screen_closed`）；② 输入钩子的 `not locked` 分支
        （`device-r7s.lua:662-671`，**任何**输入事件都会走到）；
      - 闸门的写：入睡前 `R7S_HOLD_PREPARE_SEC=1200`、恢复后 `R7S_HOLD_RESUME_SEC=900`
        （`device-r7s.lua:2866`）⇒ 醒来后 15 分钟内网络本就该断；
      - guard 侧 `deepsleep_hold_active()`（`r7s_net_guard.sh:741`）：文件不在 / 内容坏 / 已过期
        ⇒ 无闸门 ⇒「恢复正常自愈」⇒ **网络回来**；但**「刚睡醒 180 s 宽限窗」内**过期也算数 ⇒ 网络仍断；
      - ⇒ **判据**：唤醒后几秒内 guard 打出 `deep-sleep hold released or expired` ⇒ **有输入到达用户态**
        ⇒ **有人碰过**；没有 ⇒ **没有任何输入到达用户态**。
      - ⇒ **据此，第 1 轮（11-27 09:03:50）可以【纯设备侧】判定「有人碰过」**（触摸，不是电源键 ——
        端口日志里那 6 分钟内**没有任何按键事件**，但闸门在 09:03:56 被撤了 ⇒ 有输入事件到达）；
      - ⇒ ⚠ **但它判不了「没人碰过」**：按第 74 条，挂起窗口里被 PMU 抓走的触摸**不会**上报到用户态
        （实测 Goodix 计数 22638 → 22638 一点没涨）⇒ 「无输入」与「被吞的触摸」**在设备侧同形**
        ⇒ 要绝对确定仍需**用户证词**（判据优先级：用户证词 > 端口日志 > IRQ 差分）。
      - ⭐ **附带的产品结论（重要）**：第 2/3/5 轮这种「没人态的唤醒」**没有把网络带回来**
        ⇒ **「深睡期间网络整程断着」这条不变量，连【自发唤醒】都守得住** ✓

    - ⭐⭐⭐⭐ **IRQ 差分（取证探针的原始快照 `/tmp/r7s_forensics/*/wakeup_probe.txt`）—— 本轮新增的最硬证据**：
      - ⚠ **先说清一个坑**：探针只保留了 2 个 `sleep_*` 目录（`sleep_13151` / `sleep_43871`）⇒
        后 4 轮的差分**基线都是 `sleep_43871`（11-27 09:10:59）** ⇒ 那是**累积差分**，不是逐轮窗口。
        ⇒ 但**累积**在这里**更强**：它一次覆盖了 37 小时。
      - ⭐ **原始计数（`/proc/interrupts` 的 `36: Goodix-TS` 行）**：
        | 快照 | 时刻 | `36: Goodix-TS`（触摸） | `222: axp`（PMIC） | `32: PAGEDOWN` | `33: bma250`（加速度计） |
        |---|---|---|---|---|---|
        | `sleep_13151` | 11-27 00:38 | **3523** | 3 | 1 | 1 |
        | `wake_43443` | 11-27 09:03（**人碰**，触摸） | **4221**（+698） | 3 | 1 | 3 |
        | `sleep_43871` | 11-27 09:10 | **5202** | 3 | 1 | 6 |
        | `wake_174278` | 11-28 21:24（**24 h 闹钟**） | **5202**（+0） | 3 | 1 | 9 |
        | `wake_177218` | 11-28 22:13 | **5202**（+0） | 3 | 1 | 13 |
        | `wake_218758` | 11-29 09:45（**人按电源键**） | **5202**（+0） | **3**（+0） | **1**（+0） | 15 |
      - ⇒ ⭐⭐⭐ **触摸 IRQ 从 11-27 09:11 一直到 11-29 09:45（48.5 h）零增量**
        ⇒ **那 24 h 长睡窗口 + 三次唤醒期间，触摸控制器一次都没响**
        ⇒ ⇒ **「24 h 全程无人碰」现在有了一条硬件级旁证**（触摸是「人碰」最常见的形态）。
      - ⇒ ⭐⭐ **「电源键这条路在 standby 里 Linux 侧完全不可见」被本轮实测坐实**：
        11-29 09:45 那次**确证的人按电源键**（端口有完整「按下→松手」成对轨迹 + 5 s 后网络回来），
        **`axp` IRQ 3→3、`PAGEDOWN` IRQ 1→1、`gpio-keys` event_count 全零** ⇒
        **电源键是被 PMU 直接抓走唤醒的，Linux 侧一个计数都不涨**
        ⇒ ⇒ **第 71 条那条「`0x800000` = 按下了键但事件没进用户态」的解释，
        现在有了 Linux 侧的机理解释（PMU 直抓 ⇒ 绕过 GIC ⇒ 计数不涨）**。
      - ⇒ ⇒ **那三次「没人态的 bit 23 唤醒」的指纹，与「人按电源键」完全一致**：
        `0x800000` + Goodix/axp/PAGEDOWN/`gpio-keys` **全部零增量** + 无任何用户态事件。
        **触摸假说已被排除**（触摸一定会让 Goodix 涨，第 74 条那次「被 PMU 吞掉的触摸」是唯一的例外形态）。
        ⇒ ⚠ **但仍判不了「人按」还是「纯自醒」**：两者在 Linux 侧**同形**（都是 PMU 层、无痕）。
        ⇒ ⇒ **最终判定仍按判据优先级：用户证词 > 端口日志 > IRQ 差分**；
          用户 11-29 答「记不清了」⇒ **这条 open 保持开着，但已从「毫无线索」升级为「指纹指向电源键」**。
      - ⇒ ⭐ **产品层面：无论那三次是谁按的，现状行为都是对的**
        （没人碰 ⇒ 124 s 后自己睡回去且**网络整程断着**；人按了 ⇒ 唤醒但端口**仍然上锁**、不解锁）
        ⇒ ⇒ **不需要为了「自醒」立项改代码**；11-24 §7 的方案 (a)（醒来无输入就立刻再睡）**已经实现**（124 s）。

    - ⭐ **唤醒后 124 s 没人管就再睡**（第 1 轮是 425 s，其余 4 轮一律 **124 s**）：
      醒来 → 强制上锁 → 整屏重画 → 没人碰 ⇒ 124 s 后再次整机挂起 ⇒ **「睡到人碰为止」的循环成立**
      ⇒ 且每次再睡都重新把厂商闹钟设成 **24 h**（厂商 trace 里 `alarm_time − suspend_time` 恒 = 86,400 s）✓

    - ⭐ **v17.1 的「唤醒后强制整屏重画」6/6 次全部执行**（端口日志）：
      ```
      2026-11-27 09:03:54 ... 唤醒后强制整屏重画 true（睡了 30293 秒）
      2026-11-27 19:39:21 ... 唤醒后强制整屏重画 true（睡了 37702 秒）
      2026-11-27 21:22:22 ... 唤醒后强制整屏重画 true（睡了 6057 秒）
      2026-11-28 21:24:29 ... 唤醒后强制整屏重画 true（睡了 86403 秒）
      2026-11-28 22:13:29 ... 唤醒后强制整屏重画 true（睡了 2816 秒）
      2026-11-29 09:45:49 ... 唤醒后强制整屏重画 true（睡了 41416 秒）
      ```
      ⇒ **睡醒第一眼发灰**那条（v17.1 的目标）在 24 h 尺度上**没有被推翻**；
      ⇒ 用户 11-29 人眼：**锁屏深色区没有变浅** ⇒ 屏保发灰那条 open 可关。

    - ⭐ **耗电：第四次独立互证 —— 27.09 mA**（窗口 11-27 00:37:50 拔线 → 11-29 09:46:11 插线 = **57.14 h**；
      `Δcc` = 2,990,000 → 1,442,000 µAh = **1,548,000 µAh** ⇒ 1,548,000 / 205,704 s × 3.6 = **27.09 mA**）：
      | 轮次 | 睡眠窗口 | **mA** |
      |---|---|---|
      | 11-18（2 h 受控） | 7,198 s | 27.4 |
      | 11-22（22 h） | 78,803 s | 26.8 |
      | 11-22→11-26（93 h） | 334,942 s | 27.1 |
      | **11-27→11-29（57 h）** | **205,704 s** | **27.09** |
      ⇒ 与第 76 条的「≈27 mA ⇒ 3000 mAh ≈ 4.6 天」一致 ⇒ **对外口径不变**。

    - ⇒ **证据链**：`docs/handoff/2026-11-29-24h-deep-sleep-round-acceptance.md`
      （原始件：`/user/r7s_forensics.log`、`/user/r7s_net.log`、`/user/r7s_idle.log`、`/tmp/ko.out`）。
78. ⭐⭐⭐ **2026-11-29：「µAh/s → mA」的换算因子是 ×3.6（不是 ×3600）；并把耗电计量做成【日常使用中自己长出来的台账】**
    —— **本条订正第 76 条的「文字」（数字一直是对的），并正面回答「休眠到底能撑多久」**：

    - ⛔⛔⛔ **换算因子订正（本项目栽过两次的坑）**：
      - **推导**：1 µAh/s = 1e-6 A·h ÷ 1 s = 1e-6 A × 3600 s/h = **3.6e-3 A = 3.6 mA**
        ⇒ **µAh/s × 3.6 = mA**；
      - ⛔ 第 76 条、第 64/72 条的订正文字、两个旧 handoff，**都把因子写成了 ×3600**（差 1000 倍）；
        **但它们报出的数字全是用 ×3.6 算的** ⇒ **数字一直是对的**（27.4 / 26.8 / 27.1 / 27.09 mA
        ⇒ ≈27 mA ⇒ 3000 mAh ≈ 4.6 天 ⇒ **对外口径不变**）；
      - ⚠ **它为什么能潜伏这么久**：**没有任何一处拿真函数跑过这个换算** ⇒「公式看着对」成了唯一保障
        ⇒ 2026-11-29 新写的台账第一版**立刻**在同一处栽了第二跤（**符号写反**，见下）⇒
        ⇒ **教训：凡是「单位换算」，必须有真函数级回归**（第 76 条的数字对，不代表公式对）。

    - ⭐⭐⭐ **新装件：睡眠耗电台账**（`build/r7s/r7s_idle_watch.sh` v2 → `/user/r7s_idle_watch.sh`）
      —— 用户 2026-11-29 原话：「**休眠的时候耗电量怎么样，是 24 小时还是 30 天？
        这个以后在日常使用中，你加上日志，我们实际使用时再看就行了。**」
      - **为什么落在这个脚本**：它是**唯一**已经在检测「挂起→恢复」的角色
        （每 5 s 采样 uptime，靠 **MONOTONIC 与 BOOTTIME 的差**判出挂起时长）
        ⇒ 睡眠的两个端点它本来就有，**只差没读 `charge_counter`** ⇒ 改动面最小；
      - **新增计量**：读 `charge_counter`（µAh，**唯一真实的耗电量计量**，第 17 条）⇒
        | 台账行 | 含义 | 字段 |
        |---|---|---|
        | `SLEEP` | **一次挂起→恢复**的纯睡眠账 | `slept=` `cc0=` `cc1=` `dcc=` `mA=` |
        | `CYCLE` | **一次「拔电→插电」**的整轮离电账（睡 + 清醒） | `unplugged_secs=` `cc0=` `cc1=` `drained=` `avg_mA=` |
        | `START` | 观察器启动时的 cc 锚点 | `pwr=` `cc=` |
      - **落点**：`/user/r7s_sleep_power.log`（**单独一个小文件** ⇒ 日常要看续航时 `cat` 它就够，
        不用翻 500 KB 的 `r7s_idle.log`）；`r7s_idle.log` 的 `PWR changed` 与 5 分钟 `alive` 心跳
        也各自带上 `cc=` ⇒ **清醒段**的耗电同样有时间序列；
      - ⭐ **「CYCLE 行」就是用户日常要的那个数**：一次拔电到插电掉了多少电、平均多少 mA
        ⇒ **续航不再靠离线推算，直接读**；
      - ⛔ **边界都写进代码了**：
        (a) **插电时的挂起不算耗电账**（那时 cc 往上走 ⇒ mA 是假的）⇒ 单独标 `on_ext_power`；
        (b) **计数器往上走 ⇒ 不记账**（重启 / 充电）⇒ 不产出假数；
        (c) ⚠ **放电时 cc 是往下走的** ⇒ 耗掉的量 = **前 − 后**。
            **第一版两处都写反了**（SLEEP 与 CYCLE）⇒ 会「安静地算不出数」且**不报错**
            ⇒ 这就是为什么必须真跑（见下）；
        (d) 写 `/user` 一天几行 ⇒ **不磨 flash**（第 47 条的 eMMC 教训）。

    - ⭐⭐⭐ **它带出一个【可复用的测试缝】，也让离线闸门第一次能端到端验这条链**：
      - `R7S_WATCH_UPFILE` / `R7S_WATCH_CCN` / `R7S_WATCH_PWRFILE` / `R7S_WATCH_LOG` /
        `R7S_WATCH_PWRLOG` / `R7S_WATCH_SLEEP` / `R7S_WATCH_MAX_LOOPS`
        —— **只换输入源，判据一字不改**（跟 guard 的 `R7S_GUARD_LIB=1` 同款做法）；
      - `tools/r7s_watch_ledger_test.sh`：**让真观察器吃假输入、真算一遍、真出行、再断言那几行**；
        **Mac 与设备 busybox 各跑一遍**（busybox 的 awk/printf 与 Mac 不同 ⇒ 只在 Mac 验过不算数）
        ⇒ 真机实测 **8/8**；
      - 离线闸门 `tools/r7s_deepsleep_check.sh` 第 7 节：**63/63**（新增 11 条，含端到端那条）
        ⇒ 换算因子、符号方向、台账行格式**全被守住**。

    - ⇒ **证据链**：`docs/handoff/2026-11-29-sleep-power-ledger-and-unit-factor-fix.md`
79. ⭐⭐⭐ **2026-11-30：台账的第一轮【日常使用】数据 —— 深睡电流与实验室吻合，但【清醒段 ≈230 mA】才是续航的真瓶颈 ⇒ 真实续航 ≈3.6 天（不是 4.6 天）**

    - ⭐ **用户提问**（2026-11-30 20:14）：「**查下最近的耗电量，是否符合预期**」
      ⇒ 这是台账上线后（上一条）的**第一份真实日常数据**。

    - ⭐⭐⭐ **结论：睡眠电流符合预期，但续航口径要往下修**：
      | 口径 | 实测 | 与实验室的关系 |
      |---|---|---|
      | **纯睡眠电流** | **27.4 mA** | ✅ 与四次受控实验（27.4 / 26.8 / 27.1 / 27.09）**完全吻合** |
      | **整轮离电平均** | **35.25 mA**（22.73 h / 801,000 µAh） | 日常真实值（含清醒） |
      | **清醒段电流** | **≈213 mA** | ⚠ **是深睡的 7.8 倍** ⇒ 续航的真正瓶颈 |
      | **真实续航** | **846 mAh/天 ⇒ ≈3.5 天** | 3000 mAh 电池 |

    - ⭐⭐⭐ **⭐ 台账自己的 `CYCLE` 行出来了**（用户 11-30 20:26 插回充电器）
      —— 这是 `CYCLE` 行**第一次被真实数据验证**（此前只有离线推演）：
      ```
      [2026-11-30 20:26:12] up=343585s CYCLE unplugged_secs=81811 cc0=3047000 cc1=2246000 drained=801000uAh avg_mA=35.25
      ```
      ⇒ **整轮离电 = 81,811 s（22.73 h）/ 801,000 µAh ⇒ 35.25 mA**
      ⇒ **846 mAh/天 ⇒ 3000 mAh ≈ 3.55 天**（**这才是用户日常的那个数**）。
      - ⭐ **独立手算交叉验证**（按拔线时刻 21:42:41 的 cc 差值）得 81,191 s / 781,000 µAh
        / **34.63 mA** ⇒ 与台账**差 1.8%**（拔线/插线的采样时刻不同）
        ⇒ **台账行是权威，手算是交叉验证** —— 两者独立闭合。

    - ⭐⭐ **那 22.73 h 是怎么分的**（按台账自己的 CYCLE 窗口拆，三段加总严丝合缝）：
      | 段 | 时长 | 耗电 | 电流 | 可信？ |
      |---|---|---|---|---|
      | **两条长觉**（54,073 + 23,759 = 77,832 s，占 **95.1%**） | 21.62 h | 593,000 µAh | **27.43 mA** | ✅ 与实验室吻合 |
      | **两次短觉**（114 + 444 = 558 s） | 9.3 min | 6,000 µAh | — | ⛔ **不可信**（清醒开销淹没） |
      | **清醒段** | **3,421 s（57 min）** | 202,000 µAh | **≈213 mA** | ⚠ **是深睡的 7.8 倍** |
      - ⭐⭐ **清醒段只占 4.2% 的时间，却吃掉 25.2% 的电** —— 这就是真瓶颈所在；
      - ⭐ **清醒电流比第 64/72 条的 165–180 mA 还高** —— 因为这一轮的清醒段**人真的在用**
        （翻页、整屏刷新、WiFi 关联）⇒ 实验室的 165 mA 是「空载挂着」的**下界**。
      - ⚠ **口径订正**：草算里的「27.24 mA / 240 mA / 3.6 天」是**分子分母混用 + 手算窗口**
        （睡眠段的**电量**只含两条长觉，**时长**却含了两次短觉；且窗口边界与台账不同）
        ⇒ 本条改成**以设备台账行 `CYCLE` 为准**的口径。

    - ⭐ **对外口径**（比此前更保守、更真实）：
      - 「**深睡**能撑多久」= **≈27 mA ⇒ 4.6 天**（实验室 + 日常两个独立来源一致）；
      - 「**日常**能撑多久」= **≈846 mAh/天 ⇒ ≈3.5 天**（这才是用户关心的数）；
      - ⛔ **不再拿「24 小时 / 30 天」当续航说** —— 那是**闹钟档位**（睡多久醒一次），不是续航。

    - ⚠⚠⚠ **⭐ 本次顺手抓到的台账自身的一个坑：短睡的 mA 不可信**
      - 实测**三个实例全是假的**：睡 **114 s 报 63.16 mA**、睡 **444 s 报 32.43 mA**、
        睡 **286 s 报 25.17 mA**（最后这个甚至**低于**真实睡眠电流 27 mA ⇒ 纯噪声）；
      - **根因**：挂起前后各有几秒是**清醒**的（~180–213 mA）⇒ 短睡里那点睡眠耗电被清醒开销
        **完全淹没** ⇒ 真实睡眠电流只从 **≥ 600 s（10 min）** 的觉里取
        （本次两条长觉：27.23 / 27.88 mA ✅）；
      - ⇒ **对策**（`build/r7s/r7s_idle_watch.sh`）：`< 600 s` 的觉只报 `dcc=`，`mA=` 标成
        `unreliable(short sleep: awake overhead dominates)` ⇒ **宁可不给数，也不给假数**；
      - ⇒ **回归**：新增 4 条断言（短睡必须标 unreliable、仍如实报 dcc、长觉仍给数字 mA）
        ⇒ `tools/r7s_watch_ledger_test.sh` **8/8 → 12/12**（**Mac 与设备 busybox 各 12/12**）；
        离线闸门仍 **63/63**、guard **308/308**；
      - ✅ **已装机**（11-30 20:31）：`/user/r7s_idle_watch.sh` = `998b4dd0…`（回滚件
        `.pre-v3unrel`）、`/user/r7s_watch_ledger_test.sh` = `df521c45…`
        ⇒ 走「临时名 → `sh -n` → `mv` → `chmod 755` → kill 旧实例让 guard 的 `ensure_watch()`
        重拉」（**绝不覆盖正在运行的脚本**）⇒ 新实例 pid 5373 已起，台账打出新的 `START` 锚点。

    - ⭐⭐⭐ **顺带把「三次 bit 23 唤醒」的证据又推进一格**（IRQ **逐睡眠窗口**隔离，不再是累积差分）：
      | 睡眠窗口 | `36: Goodix-TS` | `33: bma250` | 判定 |
      |---|---|---|---|
      | 11-29 22:01 → 22:08（444 s） | **+188** | 动过 | 窗口内**被摸过**（触摸 IRQ 确实发生），但唤醒源仍是 **bit 23** |
      | 11-29 22:16 → 11-30 13:17（15 h） | **+175** | 动过 | 同上 |
      | 11-27 09:10 → 11-28 22:13（37 h） | **0** | 动过 | 非触摸 |
      | 干净的 24 h 闹钟那一觉 | **0** | **+0** | ⭐ 全程无人碰（对照基准） |

      - ⭐ **`33: bma250`（加速度计）是「设备被物理动过」的独立证人**：
        干净的 24 h 闹钟觉 **+0**；而每个 bit 23 自醒窗口都 **+1 / +3 / +7**
        ⇒ 那三次**不是「凭空自醒」，是设备被人拿起来过**
        （最可能：人按电源键、事件被吞 —— 与第 74 条的指纹一致）；
      - ⛔ **`222: axp` 对电源键系统性为 0**（11-29 09:45 与 21:45 两次「确证的人按」Δ 都是 0；
        11-30 20:00 那次 Δ=+1）⇒ **axp 计数不能当电源键判据**（PMU 直抓电源键、绕过 GIC）；
      - ⇒ 结论方向不变：**现状行为正确**（人碰它就该醒）⇒ **暂不改代码**，
        继续按判据优先级（用户证词 > 端口日志 > IRQ 差分）等用户证词。

    - ⇒ **证据链**：`docs/handoff/2026-11-30-daily-power-ledger-results.md`
72. ✅ **「厂商闹钟 trace 抓得到」的入口**（第 65/71 条两次踩坑后定位）：**`/tmp/ko.out` 里就有**
    —— `os.execute()` 跑 `/opt/script/gotosleep` 时，厂商 `alarm_suspend` 的 `stderr` **被合并进了 stdout**，
    所以 `before supend suspend_time(...) alarm_time(...)` / `dur=… variation=…` / `NOTIFY:…` 全部可读。
    ⇒ **不需要改 `/opt`、不需要包一层 tee**（早先担心的「厂商 trace 抓不到」是伪问题）。
    ⇒ ⚠ 但它**随 KOReader 进程而活** ⇒ 抓它要趁 KOReader 还在跑（深睡醒来后它就在）。
70. ⭐ **唤醒取证助手 v6**（2026-11-19 新增，`build/r7s/r7s_wake_forensics.sh` → `/user/r7s_wake_forensics.sh`）：
    - **为什么必须自动抓**：**dmesg 环形缓冲只有 442 行**，而这块 eMMC 正在刷 RTO 错误（实测**每秒一条**）
      ⇒ 缓冲只撑 **~7 分钟** ⇒ 事后去看，11-19 14:12 那次的 `wakesource` 已经滚掉了。
    - **三个触发器**：① **uptime 跳变 > 300 s** ⇒ 睡过 ⇒ 抓「醒来」证据（判据用 BOOTTIME，墙钟被拨过不能用）；
      ② **`/tmp/r7s_deepsleep_hold` 出现** ⇒ 端口准备深睡 ⇒ 抓「入睡前」证据（**唯一**能抓到「厂商还没写 RTC 闹钟」的时刻）；
      ③ 每 60 s 一条 dmesg 尾部摘要（兜底）。
    - **落盘内容**：dmesg 全文+尾部、`/proc/driver/rtc`（含 `alrm_time`）、`ps`、厂商三份配置、阶梯文件、
      `/tmp/wakeup_time`、端口的 `/tmp/ko_r7s.log`、`standby wakesource is:0x…` 原值 + 已知位提示。
    - ⛔ **它只读设备状态、只往 `/tmp` 写**（外加 `/user/r7s_forensics.log` 一份持久追加）⇒ **不影响挂起与网络行为**；
      且**绝不碰** `/user/r7s_suspend_confirm`（碰了会把入睡推迟最多 1 h ⇒ 白等一轮）、`r7s_suspend`、`r7s_idle_seconds`、`/tmp/keypadlocked`。
      这条由 `tools/r7s_deepsleep_check.sh` §6 的**离线不变量**守住。
    - **由 guard 拉起**（v6.22）⇒ 设备重启后仍在 ⇒ 下一轮深睡的唤醒源不会漏抓。
    - ⭐ **怎么用它判「厂商实际采用的时长」**：入睡前快照的 `rtc.txt`（旧 `alrm_time` + 当时 `rtc_time`）
      与醒来快照的 `rtc.txt`（新 `alrm_time`）相减 = 厂商**真正**写进 RTC 的时长 ⇒ 直接判定「有没有被 `alarm.conf` 钳制」。

47. ✅ **eMMC `/` 97% 满 = 出厂分区布局，没有可清的东西**（2026-11-15 23:00 诊断）：
    - `/` = `/dev/mmcblk0p5`（**rw** ext4，549.7 MB）⇒ 其中 **476.9 MB 是 `/opt_orig`**（`/opt` overlay 的 lowerdir，工厂镜像）⇒ 531 MB 里没有水分；
    - 近 30 天在 p5 上被改动过的文件**只有 5 个**（`koreader-launch.sh` / `r7s-network.lua` / `r7s-network-patch.lua` / `r7s_ko_switch.sh` / `.ash_history`），**合计 55 KB**；
    - `/var/log` → 软链到 `/tmp`（tmpfs 459 MB）⇒ **日志根本不在 eMMC 上**；
    - ⇒ **真正在写的是 `/user`（**eMMC** `/dev/mmcblk0p1`，25.9 GB，已用 17 %）和 `/tmp`（tmpfs，459 MB）** ⇒ 根分区 eMMC 无风险，别去清。
    - ⚠ 唯一真问题：`/user/r7s_net.log` **5.8 MB / 133,355 行**，**无上限、不轮转**，约 285 KB/天，写在 eMMC 上（**不是 SD 卡** —— `/user` 从来不在 SD 卡上，§13.C 两次订正）。
48. ✅ **设置菜单的结构可以「不重启就机器验证」**（2026-11-15 23:56）：
    - 依据：userpatch 是 **`dofile` 执行的**（不是启动时编译进内存的）⇒ 探针只要 `dofile("/user/koreader/patches/2-r7s-settings.lua")`，加载的就是**设备上此刻那一份**文件；
    - 工具：`tools/r7s_settings_tree.lua`（在设备上 `cd /user/koreader && ./luajit /tmp/r7s_settings_tree.lua`）⇒ 沿用 `r7s_settings_probe.lua` 的桩件，把 `MenuSorter:mergeAndSort` 的结果**递归转成树**打印；
    - ⇒ **装机后立刻能验**「三组结构对不对、每个组里是哪几个条目、有没有残留旧条目」，不必等重启、更不必人眼看屏（旧探针只能判「条目在不在设置页」，看不见内部结构）；
    - 本轮实测：三组 = 「锁屏与睡眠 / 电源与网络 / 调试」，空闲只剩**一个数字**（「空闲多久后睡下去」，5 档），两个开关合成一个「深睡（断网，睡到人按键/触摸醒）」。
49. ✅ **guard v6.18：日志轮转（只管文件大小，不碰网络逻辑）**（2026-11-15 23:50–23:58）：
    - 补丁：`build/r7s/r7s_net_guard.sh` —— `rotate_log()`：超过 `LOG_MAX_BYTES`（1 MB）就把 `/user/r7s_net.log` 挪成 `.1` 再开新的；主循环每 12 tick（≈60 s）调一次，**放在循环顶部 ⇒ 所有 `continue` 快路径都跳不过**；
    - **失败必须什么都不做**（读不出大小 / `mv` 失败 ⇒ 原样保留），宁可日志长，也不能因轮转出错而让生命通道脚本出错；
    - 验证：设备 busybox `sh -n` 通过 + 四路沙箱用例（超限→轮转 / 未超限→不轮转 / 文件不存在→静默 / 目标是目录→不崩）全过 + `tools/r7s_boot_sim.py` **10/10 场景全绿**；
    - ✅ **2026-11-16 00:19 已装机**：`.bak` = 旧版 `a0956b04…` → 原子换入 `135fcdaf…`（执行位保住）→ `kill` 旧实例（TERM ⇒ `exit 143` ⇒ wrapper 的监督循环带**新文件**重拉，pid 1417 → 15699）→ 回滚看门狗首轮 `locked=0 age=10s`、15 s 后 `OK at 15s: guard alive (pid 15699), status age 7s` ⇒ 放行；
    - ✅ **轮转在生产上实测生效**：00:20 起 `/user/r7s_net.log` = **508 B**，旧史（5.86 MB，从 2026-10-17 起）进 `/user/r7s_net.log.1` ⇒ 占用被钉死在 ~2 MB；
    - ⚠ 装机顺序的坑：**看门狗不能先于换文件启动** —— 它的首轮判定是「有活着的 guard + status 新鲜」，旧 guard 还没死时会**立刻**判「OK，不用回滚」⇒ 保护形同虚设。正确顺序 = 备份 → 换文件 → `kill` 旧实例 → **再**起看门狗（首轮必然 `locked=0`）。
    - ⚠ 另一坑：设备在深睡时下载会**静默截断** —— 实测一次 `/tmp/guard_new.sh` 只下了半截（md5 不符）而 `sh -n` 仍通过（截断在语句边界上）⇒ **装机前必须核 md5 + 字节数**，不能只看语法。

50. ⛔ **「装机了」≠「跑起来了」——两者必须分别取证**（2026-11-15 23:49 踩到）：
    - 装机（写文件到磁盘）只改**磁盘**；正在跑的进程**早就把旧版读进内存**了 ⇒ 要生效必须重启 KOReader（或整机）；
    - 判据（别用 mtime 猜、也别用 pid 大小）：`/proc/<pid>/stat` 第 22 字段 = 进程启动时的 uptime（单位 100 Hz）⇒ 除以 100 得到「开机后第几秒起的」；**和文件 mtime 比**：文件比进程新 ⇒ 跑的还是旧版；
    - 本轮实例：设备 `23:35:29` 开机、reader.lua 起于 `up=6.34 s`；新端口文件 `23:44` 才写进磁盘 ⇒ **跑的仍是 23:08 那版**；
    - ⚠ 当前是**开机路径（A）**：reader.lua 是 wrapper 的子进程 ⇒ 杀它等于主动交棒给原厂 ⇒ **只能整机重启**（AGENTS §3.4 硬规则 5）。

> `always` 模式的语义与实测：`docs/handoff/2026-10-19-keepalive-ac-mode.md`；guard 版本演进与判据：`docs/07-hardware/README.md`
> 本轮（挂起取消修复 / 唤醒手势 / 短睡时长 / 微信读书整本）完整实录：`docs/handoff/2026-11-15-suspend-cancel-fix-and-weread-done.md`

## 6. 显示路径：fb0 是死路，屏幕不能回读

> 一句话：**面板的像素不来自 `/dev/fb0`**。fb0 是个退化节点 —— 读全零、写无效，只能读元数据。真正的画面走 **ION/Y8 buffer + `/dev/disp`**（`DISP_EINK_UPDATE2`）。
> ⇒ 「写 fb0 画界面」和「读 fb0 抓屏」这两件事，在这台设备上**都不成立**。

### 6.1 证据（三条独立，缺一不可）

| # | 证据 | 实测 |
|---|---|---|
| 1 | 厂商 UI 明明在屏上，fb0 却全零 | `dd if=/dev/fb0` 共 21,026,304 B（=1872×2808×4），**非零字节 0**，两次独立测量 md5 相同 |
| 2 | 写 fb0 + `FBIOPAN_DISPLAY` 是**空操作** | 填满整页 `0xff`（回读确认写进去了），`PAN` 返回 rc=0，**屏上毫无变化**，dmesg 无新增 `set_eink_power_state` |
| 3 | 厂商进程「持有但不写」 | `bookreader` / `quicklauncher` / `obooktrackdraw` 的 `/proc/*/fd` 都开着 `/dev/fb0` + `/dev/disp`，但像素区恒零 ⇒ fb0 对它们只是 **ioctl 句柄** |

> 第 2 条是**正对照**，专门堵「也许面板恰好是纯白，所以全零看着像对」这个口子：屏上是彩色 UI（非纯白），写进去的 `0xff` 又没上屏 ⇒ 唯一解释是 fb0 不在显示路径上。

### 6.2 真正在显示路径上的东西

- **Qtopia**：`/dev/disp` 的图层（ION buffer），不是 fb0。
- **KOReader**：`framebuffer_ion` 后端 + `DISP_EINK_UPDATE2` —— 本机已验证能出图（正文就是它画的）。
- **第三方独立印证**：同 SoC（B300）的 InkPalm5 在 TWRP 里明确写「E Ink 需要 Y8 buffer + `/dev/disp` 的 `DISP_EINK_UPDATE2`，**不是 fb0**」，并用 `LD_PRELOAD` 绕过（`docs/02-device/2026-10-19-allwinner-sdk-and-community-repos.md:216-224`）。
- **fb0 只能读元数据**：`virtual_size=1872,2808`、`bits_per_pixel=32`、`line_length=7488`，外加若干属性节点（`rotate` 可写，但**不改几何**，不要指望它转屏）。其它 fb（`fb1~fb3` = 800×960）**都不是主屏**。

### 6.3 由此推出的四条硬规则

1. **不要用 fbink / fbdepth / 直写 fb0 画界面。** `chooser.sh`（现已归档到 `build/r7s/archive/`）的原始路线就是因此作废的；开机选择器改为「复用 KOReader 的 ion/disp 后端画一张图 + 一次 `UPDATE2`」。
2. **不要用 `dd if=/dev/fb0` 抓屏。** 屏上内容的真实位置是 `qpe` 的 `anon_inode:dmabuf` 映射（约 10.5 MB，看 `/proc/<qpe pid>/maps`），fb0 是零填充桩。⇒ 抓屏只有两条路：**人眼**，或写一个能 map 那块 dmabuf 的 helper（尚未做）。
3. **「屏上还有画面」≠「进程还活着」。** e-ink 保持最后一帧，帧的寿命与进程无关。实测例子：选择器超时回落之后，屏上仍停在原厂笔记页 —— 那不是卡住，是 Qtopia 重绘了它最后那个 app。⇒ 判断进程状态只看 `/proc`（`reader.lua` 在不在、`comm`、`state` 是不是 `T`）。
4. **判断「到底刷没刷」要用机器判据**，别用屏上残留：真刷一次面板，dmesg 里 `try set_eink_power_state: 1` / `set_eink_power_state: 0` 会在约 0.4 秒内**成对**出现 ⇒ 没有新增对 = 没刷。⚠️ 它不是严格 60 秒定时器，「这一分钟没有」不能当反证；只认「写操作前后有没有新增」。⚠️⚠️ **必须按时间戳增量比，不能拿 dmesg 时间戳跟 `/proc/uptime` 对齐**（两个时钟不同源），也**不能比总数**（环形缓冲区会被挤掉）—— 详见 **§6.5**。

### 6.3.5 ⛔ 开机选择器在真机上崩过一次（2026-11-13）—— `unschedule(nil)`

- **现象**：选择器**正常弹出、正常被点中**（`chooser: chose koreader`），然后**白屏等了 20 秒**，
  最后**回原厂 Qtopia**（用户点的明明是 KOReader）。
- **根因**：`r7s-chooser.lua` 写的是 `local timer = UIManager:scheduleIn(...)`，但 KOReader 的
  `UIManager:scheduleIn()` **没有 return**（`uimanager.lua:333`）⇒ `timer` 恒为 `nil`；
  而 `UIManager:unschedule(action)` 是按 `task_queue[i].action == action` 匹配的
  （`uimanager.lua:443`）⇒ 必须传**回调函数本身** ⇒ `unschedule(nil)` 撞上
  `assert(action ~= nil)`（`uimanager.lua:451`）⇒ chooser 的 pcall 捕获 ⇒ `os.exit(0)`
  ⇒ wrapper 收到 rc=0 ⇒ 交棒原厂。**用户点的按钮其实生效了**（日志里 `chose koreader` 在前）。
- **顺带解释「白屏等了好久」**：`UIManager:runOnce()` 走的是**真主循环**（`self:run()`），
  队列里还有 task 就继续跑 ⇒ 用户点完之后 timeout 任务**没被取消** ⇒ 干等到 20 秒超时
  （这期间对话框已 close ⇒ 屏上只剩白屏）。
- ⇒ **修法**：timeout 回调提成局部变量，`scheduleIn`/`unschedule` 都传**函数本身**，
  并在 `finish()` 里**先取消 timeout、再关闭对话框**。
- **教训**：`D1=A` 的离线验证只做了「接线文本字节复现」，**没跑过运行时** ⇒
  选择器的运行时必须有独立单测（`tools/r7s_chooser_test.lua`，用**忠实复刻 KOReader 行为**的桩：
  `scheduleIn` 不返回值、`unschedule(nil)` 会断言、`runOnce` 是真主循环）。

### 6.4 旧结论订正（已被推翻，别再引用）

- `docs/handoff/2026-10-17-koreader-port-first-run.md`：「Qtopia 自己就是直写 fb0 的」—— **错**。它打开 fb0 只做 ioctl/元数据，像素走 `/dev/disp`。
- `docs/06-koreader-port/2026-10-16-deployment-selector-and-custom-boot.md` §5 选 fbink 的理由「直接操作 `/dev/fb0`」—— **前提不成立**。

> 权威出处：`docs/reviews/2026-10-19-fb0-display-path-retest.md`（§3 证据、§3.3 正对照、§4 影响）

### 6.5 ⭐ `qpe` 是合成器：它每 60 s 抢一次画面（2026-10-25 实测）

**现象**：从原厂 launcher 点进 KOReader，KOReader 确实把全屏画面提交给了驱动、**屏上也确实出现了 KOReader**；
但**过一会儿又变回原厂界面**，用户以为「没进去」。

**根因（两次独立实验 + 一次生产路径复现，结论一致）**：

| # | 证据 | 实测 |
|---|---|---|
| 1 | **`qpe` 握着一块 54.5 MB 的 dmabuf** | `/proc/11010/maps` → `ada0b000-ae412000 rw-s anon_inode:dmabuf`（≈ 1872×2808×4 的画布）⇒ **`qpe` 是 Qtopia 的合成器**，它把整个原厂界面合成进去再提交给 disp |
| 2 | **`qpe` 活着时，dmesg 里 e-ink 刷屏严格每 60.0 s 一跳** | 采样 20 分钟，逐跳时间戳 3225.08 → 3285.54 → 3345.11 → 3405.13 → …，间隔恒为 60.0 s，每跳是 `X.0` + `X.44` 一对（1/0 两个 power state，0.44 s） |
| 3 | **冻住 `qpe` 后，那条 60 s 节律完全停止** | 冻结后 171 s 窗口内「新增刷屏对 = 0」；冻住 KOReader 运行期间 168 s 内 `eink_ts` 冻结在 5079.999 一格不动 |
| 4 | **KOReader 自己只提交 2 帧** | `/user/ko_submit.log`：`S#1`/`S#2` 各是一次 `mode=0x80000004 flash=true nomerge=true` 的全屏提交（`xywh=0,0,1872,1404`），之后因为画面不变就不再重绘 |

⇒ **原厂和 KOReader 用的是同一个 disp 图层 ⇒「最后提交者赢」⇒ `qpe` 每 60 s 提交一帧就把 KOReader 盖回去。**
⇒ **冻 `qpe` 是必须的。** 只冻 `qpe` 时（`qpeservice`/`qpeentry`/`wifidevicecontr` 照常活着）：
Mac → 设备 ping **30/30 全通**、telnet 2323 始终 OPEN、整个冻结窗口内 `disablewifi` **一次都没被触发**。

#### ⛔ 订正：「冻 qpe 会断网」是**归因错误**（2026-10-25）

- 旧结论说「冻 qpe ⇒ QPE IPC 无人应答 ⇒ `wifidevicecontroller` 跑 `disablewifi` ⇒ `wlan0` 消失 ⇒ telnet 断」。
  **实测不成立**：冻 `qpe` 期间 `r7s_net.log` 里 `disablewifi` 一次都没被触发过（guard 挡着，且根本没触发）。
- **真正的病灶是旧 `stop-ui` 把 `qpeservice` / `qpeentry` 一起冻了** —— Qtopia 的网络服务住在 **service 层**，
  service 没人应答 ⇒ 网络栈半死（同网段 ping 不通）。
- ⇒ **硬规则：冻画屏的一律冻，但 `qpeservice` / `qpeentry` / `wifidevicecontr` 永远不冻。**
  当前 painter 集合见 `build/r7s/koreader-port/r7s_ko_switch.sh` 的 `painter_pids()`：
  `qpe` `bookreader` `quicklauncher` `obooktrackdrawe`。

#### ✅ 验收（2026-10-25 19:44，真机双向切换）

| 环节 | 证据 |
|---|---|
| 进入 | `ko_entry: mode=real args= uptime=6732.91`；`ko_submit.log` S#1/S#2 两次全屏 flash |
| 静止不被顶回 | e-ink 时间戳从 18:58:28 冻到 19:43:14 = **2695 秒零刷新**（原来每 60.0 s 必跳一格） |
| 人眼 | 用户 19:38 到设备旁目视：**「现在是 KOReader」** |
| KOReader 内交互 | `ko_submit.log` 记到 **R#15** ⇒ 翻页/菜单都真的重绘过 |
| 回程 | `ko_entry: koreader exited rc=0`；`reader.lua count=0`；5 个画屏进程全部恢复 **S**；原厂 60 s 节律**回来了** |
| 网络全程 | Mac → 设备 ping **20/20 + 12/12 零丢包**、telnet 2323 **OPEN**、guard 持续 ping 网关 ok、`disablewifi` **零触发** |

#### ⚠️ comm 名要写内核截断后的 15 字符

`obooktrackdrawer` 是 **16** 字符 ⇒ 内核 `/proc/<pid>/comm` 里是 **`obooktrackdrawe`**。
写全名 ⇒ 这一项**从来没匹配成功过** ⇒ 它一直活着、一直握着 `/dev/disp` ⇒ 也是一个潜在画屏者。
（同类：`wifidevicecontroller` → `wifidevicecontr`。）

#### ⛔ 别用 dmesg 判断「KOReader 画没画」—— 用 `ko_submit.log`

- **dmesg 的内核时间戳与 `/proc/uptime` 不是同一个时钟**，本机实测两者相差 ~1660 s 且**不是固定偏移**
  ⇒ 拿 dmesg 时间戳跟 uptime 对齐会得出「KOReader 从来没刷过屏」的错误结论（2026-10-25 踩过）。
- 而且 dmesg 环形缓冲区会被 **sdc1（WiFi 的 SDIO 芯片）** 的 RTO 行刷屏挤掉 ⇒ **计数也会失真**
  （⚠️ 别把 sdc1 当成 `/user` 所在介质 —— `/user` 在 **eMMC** 上，见 §13.C 三次订正）。
- ⇒ **判据要分层**：
  1. **KOReader 有没有提交帧** → 看 `/user/ko_submit.log` 的 `S#` / `R#` 行（`fb_sunxi.device.lua` 的 trace）。
     ⚠️ **路径是 `/user` 不是 `/tmp`**：2026-10-25 23:3x 曾挪到 `/tmp`，**当天就改回来了** ——
     理由是「/user 在 sdc1 上、sdc1 在刷 RTO 风暴」**这个前提是错的**（RTO 风暴是整机挂起期间
     MMC 主机打不通卡的副作用，不是我们写卡写出来的）⇒ 正常运行时这张卡是好的；
     而且 `/tmp` 会被原厂 `clearqpe` 的 `rm -rf /tmp/*` 清掉 ⇒ **取证日志必须放 `/user`**。
     （2026-10-27 订正：§6.5 这一行曾写错成 `/tmp`。）
  2. **面板有没有真的刷** → 看 dmesg 里有没有**新增**的 `set_eink_power_state` 对（按**时间戳增量**比，不是比计数）。
  3. **原厂有没有在抢画面** → 看那条 60 s 节律还在不在。
  4. **面板读不出像素时，想知道 KOReader 到底画了什么** → 取它的缓冲：
     `/tmp/ko_ko.log`（KOReader 的 stdout 落盘，崩溃栈/警告都在里面）、
     `/proc/<pid>/maps` 里的 `anon_inode:dmabuf` 映射（**就是那个 ION 缓冲**；
     ⚠️ `/proc/<pid>/mem` 会被内核拒，`EIO`）、或开 `R7S_DUMPPNG=` 逐帧 dump。
     ⚠️ **`ko_submit.log` 的 `xywh` 是驱动画布坐标**（1872×1404 横），换算成 KOReader 的
     逻辑坐标（1404×1872 竖）是 `canvas_x = logical_y`、`canvas_y = logical_x`、
     `canvas_w = logical_h`、`canvas_h = logical_w` ⇒ **面板像素 = 逻辑像素**。
     详见 `.agents/skills/r7s-device-debug/SKILL.md` 的
     「Where KOReader's own state is recorded」。

#### ⛔ 别覆盖正在执行的脚本

2026-10-25 实测：用 `wget -O` 覆盖 `/user/r7s_ko_entry.sh` 时，旧入口脚本正阻塞在它的前台调用上；
POSIX sh 是**按偏移增量读脚本文件**的，文件内容一换 ⇒ 它恢复执行时读到的是**新旧拼接的乱码** ⇒
**又拉起了一个 reader.lua** ⇒ 双画屏（2026-10-24 那次 e-ink worker 卡死的配方）。
⇒ **部署前先确认目标脚本没有在跑；必须换文件时用「写新名 + mv 原子替换」。**
⚠️ **同一条坑的另一半：`wget -O` 造出的是 0644，`mv` 覆盖后执行位会丢** ⇒
`if [ -x /user/r7s_net_guard.sh ]` 判成「不可执行」⇒ 开机走 DEGRADED 分支 ⇒ **开机没有 guard**。
详见 §13.F.1。

### 6.6 ✅ 「原厂与 KOReader 能否共存」的答案：**不能**（2026-10-26 用户实测 + 真机取证）

用户现象：**屏上是原厂界面，点右上角或其他位置会刷出 KOReader 的部分界面。**

⇒ **答案：不是「两层共存」，是「同一个 disp 图层、最后提交者赢」。** 证据链：

| 证据 | 内容 |
|---|---|
| dmesg 的 e-ink 节律 | `set_eink_power_state` 严格每 **60.03 s** 一对；09:29 与 09:40 两次采样计数 **24 → 26** ⇒ 期间**只有 qpe 在刷**（KOReader 没交互） |
| `ko_submit.log` | 9:21:24 全屏 `S#17` + 9:21:25 **局部** `S#18`（`xywh=319,137,484,1131`）⇒ **那一下点击，KOReader 重绘了一块，于是闪在原厂帧上面** |
| `/dev/disp` 的持有者 | 本次 boot 只有 KOReader（pid 1499）持有 ⇒ 原厂没起来时**不存在抢画** |

⇒ **混合态的成因（已钉死）**：`stop-painters` **确实生效**（`/tmp/ko_entry.out`：
5 个 painter 全部 `state=T`），**紧接着两次 `restore-painters` 又全放回 `state=S`**
⇒ 冻结被「退出即还屏」的自动路径推翻了。
⇒ guard **没有**解冻逻辑（设备上的 v6.15 与仓库里都只有注释命中 `kill -CONT`）⇒ 排除 guard。
⇒ 唯一会调它的是入口脚本：`trap … EXIT` + 脚本末尾显式调一次 ⇒ **一次退出就是两次**。
⇒ **已修（结构性）**：新增 `restore-painters-if-idle` ——
**屏上只要还有 KOReader，就不解冻原厂**；入口脚本的 trap 与末尾回程都改用它。
⇒ 真机已验：`KOReader 仍在运行 (pids=1499) ⇒ 不解冻原厂（屏归 KOReader）`。

⇒ **架构含义**：想真共存，必须给 KOReader 一个**优先级更高的图层**
（`sunxi_disp_layer_get_config2` 的 GET 侧结构体在 ioctl ABI 里存在，**从没试过**）；
**当前架构下做不到** ⇒ 正确路线是**互斥**（冻 painter）+ 把交接做扎实。

#### ⭐ 2026-10-27 晚复核：**「开机自动 stop-painters」是伪需求**；「两系统并存」几乎从不是真的

复核起因：用户问「stop painter 是什么问题」。把 `r7s_ko_switch.sh`、
`r7s-stock-entry-patch.sh`、wrapper 三处读完之后，得到三条**推翻既有待办**的结论。

**① `stop-painters` 本体没问题**（2026-10-25 已实测，这里只做确认）：
它冻结 `qpe`/`bookreader`/`quicklauncher`/`obooktrackdrawe`（内核 15 字符截断名），
**不碰** `qpeservice`/`qpeentry`/`wifidevicecontr` ⇒ 不拆链；
冻住 qpe 后 dmesg 里每 60 s 一次的 e-ink 刷屏节律**完全停止**（171 s 窗口新增刷屏对 = 0）
⇒ 它确实是**盖屏的凶手**，机制上没问题。

**② 「开机进 KOReader 后自动 `stop-painters`」这条待办是伪需求**（两条独立理由）：

- **纯 KOReader 开机路径里原厂压根没起来**（`ps` 里没有 qpe / qpeentry / qpeservice；
  boot.log 记着 `remembered choice = koreader -> starting KOReader directly`）
  ⇒ **没有 painter 可冻** ⇒ 那句自动调用是**空操作**；
- 反过来，若在「原厂确实在跑」的场景冻 painter：**对生命通道是负收益** ——
  `PS_QRUN` 只数 `qpe` 与 `wifidevicecontr`，**且 T/Z 状态不算**
  （`r7s_net_guard.sh` 的 `qtopia_active()`：`冻结(T)与僵尸(Z)都不算「在管」`）
  ⇒ `qpe` 冻成 T 不计数，但 `wifidevicecontr` 照旧在跑
  ⇒ **`PS_QRUN` 仍 >0 ⇒ guard 停在 `coexist` ⇒ 链路真坏时不自愈**。

**③ 「两系统抢屏又抢电」几乎从不是真的并存**：

- wrapper 的交接顺序是**先杀光 reader.lua（§4b）→ 再 `exec` 原厂（§5）**
  ⇒ 原厂起来时 KOReader **已经死了** ⇒ 屏上没人画 ⇒ **不存在抢屏**；
- 2026-10-26 那次混合态的根因是 `restore-painters` 竞态（**已修**，见上节）；
- 2026-10-27 通勤那次是 **KOReader 先被 kill（rc=137）→ 原厂接管 → 人以为还在测 KOReader**
  ⇒ **不是并存，是「KOReader 已死而无人知道」**。

⇒ ⇒ 剩下的**真问题只有两个**，都很小，都不需要动原厂：

| # | 问题 | 性质 | 处理 |
|---|---|---|---|
| P1 | **设备缺少一条「安全的重启 KOReader」路径** | 开发期效率 | 现状：`killall -9 luajit` 会**连带杀掉 wrapper 的子进程**（`koreader-launch.sh:224` 是 `exec` 换映像、pid 不变 ⇒ 子进程就是 reader.lua）⇒ wrapper 立刻走 §4b+§5 **把原厂复活**；随后手起 KOReader 必须带 `R7S_ALLOW_WITH_QPE=1` **显式绕过** `koreader-launch.sh:154` 那道「qpe 活着不许起」的闸（exit 79）⇒ **并存是命令自己要求的**。⇒ 菜单里的「Restart KOReader」同样会交接 ⇒ **改完代码只能整机重启**（长按断电+短按开机 ⇒ `last_reader=koreader` ⇒ 21 s 干净起来）。<br>⭐ **不用改引导链就有安全解法**：**原厂按钮那条路已经验证过安全**（`/user/r7s_ko_entry.sh`：先 `stop-painters` ⇒ 再带 `R7S_GRAB_INPUT=1 R7S_ALLOW_WITH_QPE=1` 前台起 ⇒ `trap restore-painters-if-idle EXIT`），2026-10-24/25/26 三轮实测：ping 30/30、telnet 全程 OPEN、冻结窗口内 disablewifi 一次没触发；且**qpe 冻住 ⇒ 原厂的 udev 断电链也断了** ⇒「松手=取消」语义成立。<br>⇒ ★ **关键只有一条：`R7S_ALLOW_WITH_QPE=1` 只在 qpe 已被冻住时才安全**（qpe 活着时用它 = 显式要求两系统并存）。⇒ 开发期手起按**正确顺序**：`killall -9 luajit` → 等原厂起来 → `setsid sh /user/r7s_ko_entry.sh &`（或 `stop-painters` → 带 `ALLOW_WITH_QPE` 起）；最省事仍是**整机重启**（21 s，零副作用）。<br>⚠️ 代价：原厂在场时 `PS_QRUN>0` ⇒ guard 停在 `coexist` ⇒ 链路自愈降级（这是这条路的固有代价，纯 KOReader 路径没有） |
| P2 | **「屏归谁」不可一眼判定** ⇒ 人/agent 反复误判（10-27 通勤那次 + 10-27 晚那次「假失联」） | 可观测性 | 冷启动探针已在记 `qpe`/`guard` 状态 ⇒ 加一条断言/更醒目的日志即可（**不改行为**） |

⇒ ⚠️ **「取消自动交接」（KOReader 退出就不再起原厂）这条路已被否**：
退出 KOReader → 原厂自动起来，是用户用原厂设置界面 / 网络设置的**正常路径**
（退出提示就写着「正在启动原厂系统 / 约需 15 秒」）⇒ 砍掉它是倒退。

⇒ ⇒ ⇒ **正确的不变式只有一条**（§6.6 已立过，这里再钉一次）：
**屏上只要有 KOReader，原厂就不许画；KOReader 一死，原厂随时可以接管。**
（两个执行点：工厂→KOReader = 入口脚本 `stop-painters` + `restore-painters-if-idle`；
KOReader→工厂 = wrapper §4b 杀光 reader.lua + §5 `exec` 原厂。）

## 7. 输入：MT-A 协议与 evdev 重放

### 7.1 触摸：MT-A，`BTN_TOUCH` 存在

`goodix-ts`（`event3`）报 `ABS_MT_POSITION_X/Y`、`ABS_MT_TOUCH_MAJOR`、`ABS_MT_WIDTH_MAJOR`、`ABS_MT_TRACKING_ID`，收尾 `SYN_MT_REPORT`(0x2) + `SYN_REPORT`(0x0)；**`BTN_TOUCH`(0x14a) 存在**，每次点击 1 按 1 抬；`ABS_X/ABS_Y`、`ABS_MT_SLOT` **不存在**（MT-A 靠 `SYN_MT_REPORT` 分帧）。
量程 X 0..1872 / Y 0..1404（`tools/r7s_verify.py touchprobe` 实测）。
⇒ 等 `ABS_X` 的代码永远收不到事件；等 `BTN_TOUCH` 的代码**能**收到。
**教训**：`EVIOCGABS` 只报轴、不报键，判 `BTN_TOUCH` 要看 `EVIOCGBIT(EV_KEY)` / `capabilities/key`（本内核按 32 位字、高位在前打印：`400 0 0 …` ⇒ 首字 `0x400` = bit 330）。

### 7.2 `SIGSTOP` 冻结客户端 ⇒ 解冻后「界面自己动」

- **现象**：手测时把 Qtopia `SIGSTOP` 掉去测选择器，退出解冻后，屏幕**自己点进了原厂的一个笔记**。
- **根因**：停的是**进程**，不是内核的输入队列。冻结期间触摸照样被写进该客户端的 evdev ring buffer，`SIGCONT` 后一次性排空 backlog ⇒ **冻结期间点几下，解冻后就重放几下**。
- **已实测（非推断）**：冻结窗口内 9 次按下（18 条 `BTN_TOUCH`），`SIGCONT` 后屏上**依次响应了这几下**；采集 6960 B / 435 事件 / 69 帧，冻结窗口内 251 事件。
- **别拿点击数预测动作数**：每个 client fd 的缓冲有上限（`hint_events_per_packet × 8` 取 2 的幂，最小 64）；本机一次点击约 30 个事件，几十下以内完整重放，再多会丢事件并插 `SYN_DROPPED`，表现从「重放 N 下」变成「跳到中间某个状态」。
- **判据**：界面「自己动」，且动的位置 ≈ 你冻结期间点过的位置 ⇒ **先怀疑重放，别先怀疑逻辑**。
- **规避**：① 手测优先走**零点击路径**（超时回落）—— 没有点击就没有重放；② 冻结/解冻只匹配**精确 `comm`**（`/proc/<pid>/comm`），不要用会误伤 guard 的模糊匹配；③ 真机启动路径里 `--no-qpe` 根本不启 Qtopia，这条不会发生；④ 测这个现象时冻结窗口必须**长于人的反应延迟**（前两次用 2 分钟，读数 0 字节，看起来像「冻结没生效」）。
- **附带结论**：qpe 被冻 2 分 30 秒，telnet 2323 全程未断 ⇒ **冻结 GUI 不影响生命通道**。

### 7.3 evdev 节点清单与 grab 的边界

`event0=pmu1736-powerkey`(KEY_POWER=116)、`event1=audiocodec`、`event2=mygpio-keys`(侧键 104/109)、`event3=goodix-ts`、`event4=goodix-pen`、`event6=switch`；qpe 持有 0/1/2/3/4/6。

- ⚠️ **节点号不是契约（2026-11-12 补）**：上面这套编号由**驱动注册顺序**决定，**会变** ——
  触摸驱动已经从厂商的 `gt9xx` 换成 `goodix-ts`（10-29 那次「输入全哑」的产物），
  `event3` 之所以还对，**只是碰巧**（新驱动也排在第 3 位）。
  ⇒ 端口里 `device-r7s.lua` 写死的 `touch_dev=/dev/input/event3` / `power_dev=event0` / `keys_dev=event2`
  **是隐患**：一旦驱动重载或内核换枚举顺序，端口会去读**错的节点**（比如 `event1` 音频插孔）
  ⇒ **静默失效**：屏能看、点不动，KOReader 自己不报错。
  ⇒ 正解是**按名字反查**：`/proc/bus/input/devices` 里 `Name="goodix-ts"` / `Name="pmu1736-powerkey"` /
  `Name="mygpio-keys"` 各自的 `Handlers=eventN`（或 `/sys/class/input/eventN/device/name`）⇒ 按 `Name=` 找 `eventN`。
- ✅ **2026-11-12 已实现（代码层）**；**2026-11-13 已装机并真机验证**：端口不再写死节点号 —— 新增
  `build/r7s/koreader-port/r7s-input-dev.lua`（装到 `/user/koreader/frontend/device/r7s/input_dev.lua`，
  **`device.lua` 与 `r7s-powerkey.lua` 的硬依赖**）：读 `/proc/bus/input/devices` 按 `Name=` 反查
  （触摸 = goodix/gt9xx；电源键 = powerkey；侧键 = gpio-keys），名字不认识时按**能力**兜底（唯一带 `EV_ABS`
  的设备 = 触摸屏），**任何降级都 `logger.warn`**（「碰巧还能用」和「已经坏了」在日志里能分开）；
  打开节点**之前**还扫一遍 `/proc/*/fd` ⇒ **有别的 reader 开着就告警**
  （2026-10-29 那次残留 `dd if=/dev/input/event3` 抢事件）。逻辑是纯函数，锁在
  `tools/r7s_input_dev_test.lua`。
- ⚠️ **「goodix」子串会同时命中手指触摸和笔触摸**（2026-11-13 真机）：本机同时挂着
  `Name="goodix-ts"`（**手指**，event3）与 `Name="goodix-pen"`（**笔**，event4）⇒ 两个都命中候选名
  ⇒ 落到「取第一个 + 告警」的降级分支。**那次结果是对的（event3 排在前面），但那是运气**：
  驱动加载顺序一变就会选中 `goodix-pen` ⇒ **笔设备不报手指事件 ⇒ 触摸整个失灵**。
  ⇒ 手指触屏角色必须**排除笔/触控笔类设备**（排除串用 `-pen` / `-stylus` 这种带分隔符的子串，
  裸 `pen` 会误伤 `open` 之类）；**能力兜底也要排除**（笔同样带 `EV_ABS`）。
  排除后本机是**精确命中、无告警**：`R7s input: touch=/dev/input/event3 power=/dev/input/event0 keys=/dev/input/event2`。
  ⚠️ 改动要**整机重启**才生效（KOReader 跑在开机 wrapper 路径下 ⇒ 不能 kill/restart）。
- ⛔ **设备端命令行长度上限 ≈ 1000 字符**（2026-11-13 真机实测）：telnet 过去的**单行**命令超过约 1000 字符会被
  **静默截断**（busybox ash 的行缓冲）⇒ 命令只执行前半截，**不报错**；表现为「后面的文件没有 md5 / 像是不存在」。
  ⇒ 批量命令必须按长度分块（装机器用 600 字符的预算）。
- ⛔ **设备端批量传输的三个坑**（2026-11-13 首次真机装机踩全，逐条有现场证据）：
  1. **前台 `wget` 会随 telnet 连接一起死**：19 MB 字体在 30 s 内只下了 **9,550,304 / 19,036,974** 字节
     （≈318 KB/s，只有 HTTP 实测 1.17 MB/s 的三分之一），`nc -w 30` 一断，下载也断了，
     `.part` 停在**恰好一半**。⇒ 大文件必须 `setsid` 脱离会话、Mac 侧另开会话轮询结果。
  2. **一次会话推多个文件，尾部会丢**：一个会话里连发 42 个 heredoc，设备只回了前 58 个文件的 md5，
     丢的正是**字母序最后**的几个（touch-trace / weread×2 / zh-cn×2）⇒ 设备没处理完连接就关了。
     ⇒ 每批 12 个 + 缺失自动重试（`r7s_shell.TelnetBackend.push_many`）。
  3. **别重复搬运已经一致的大文件**：4 个中文字体共 31.4 MB，设备上早已与仓库**字节一致**
     （`a95540aa` / `a385f737` / `360c7f26` / `48d656ed`）⇒ 装机器前先查 md5，一致就不进暂存区。
     （`apply.sh` 的字体段是 `if [ -d "$STAGE/fonts" ]` ⇒ 暂存区没有字体目录 = 设备字体原样保留。）
- ✅ **2026-11-12 现场盘点（KOReader 独占开机路径）**：`/proc/bus/input/devices` 共 7 个节点
  （event0 电源键 / event1 音频插孔 / event2 侧键 / event3 goodix-ts / event4 goodix-pen / event5 bma250 / event6 switch），
  **全机只有 KOReader（pid 1471）持有 event0/event2/event3** ⇒ 今天**没有别的 reader 抢**事件。

- 只 grab `event3` **不影响电源键**（电源键走 event0）。反过来，`SIGSTOP qpe` 会把它对 event0 的读取一起冻住：冻结期间按电源键既不响应，松手后还会补投一次按键 ⇒ **冻结窗口里别碰电源键**。若将来 grab 全部节点，长按断电是否仍有效取决于 PMIC 是否硬件级，**本机未验证**。
- grab 是**跨 fd 独占**：握着期间其他客户端（含选择器自己）全部收不到事件 ⇒「先 grab 再点按钮」必然「点了没反应」。

#### ⛔ 2026-10-26 真机证实：**grab 全部节点 = 抢走电源键** ⇒ 原厂锁屏按电源键没反应

用户现象：**原厂锁屏界面，点电源键没法唤醒**（当时 KOReader 还活着）。

- 真机 fd 快照（pid 1499）：KOReader **同时开着** `/dev/input/event0`、`event2`、`event3`
  ⇒ `libkoreader-input.so` 对**每个**打开的节点都 `EVIOCGRAB` ⇒ **电源键（event0）被抢走**
  ⇒ 原厂锁屏收不到任何按键。
- **抓不抓由三档决定**（`KO_DONT_GRAB_INPUT` 存在即完全不抓 → `R7S_GRAB_INPUT=1` → `/user/r7s_grab_input` 存在；默认 **off**），
  **上游没有「只抓触摸」的开关** ⇒ 全有全无。
- **两条路径的实测值**（`/user/r7s_ko_input.log`）：

  | 路径 | grab | 日志 |
  |---|---|---|
  | wrapper 直接起 KOReader（`--no-qpe` 那条） | **off** | `18:07:45 input grab=off (default) pid=1499` |
  | stock 入口 `/user/r7s_ko_entry.sh`（带 `R7S_GRAB_INPUT=1`） | **on** | `00:16:44 input grab=on (R7S_GRAB_INPUT=1) pid=12669` |

- ⇒ **KOReader 进程一死，fd 关闭 ⇒ grab 自动释放 ⇒ 原厂电源键立刻恢复**。
  ⇒ **交还原厂的正确做法是「退出 KOReader」，不是「KOReader 留着、只把屏还回去」。**
- ⇒ 推论：§6.6 的混合态（KOReader 活着 + 原厂也活着）**必然**导致原厂按电源键没反应 ——
  两个现象是**同一个病**。

> 记录：`.agents/skills/r7s-boot-safety/references/traps.md` §5

### 7.4 ⛔ 同一个触摸节点可以同时有两个读者 —— 除非有人 grab

`/dev/input/event3` 是**可多读**的：谁 `open` 它谁就收到事件，**内核不做独占**。
而 KOReader 默认**不 grab**（`KO_DONT_GRAB_INPUT` 只要存在就一个节点都不抓，见 §7.3 与
`build/r7s/koreader-launch.sh` 的 grab 段）⇒ **qpe 与 reader.lua 可以同时读同一份触摸事件。**

2026-10-23 真机实测（公司热点环境）：

```
/proc/11027 qpe    -> /dev/input/event3
/proc/11060 luajit -> /dev/input/event3     ← 同一个节点，两个读者
```

⇒ **同一个点击，两边都响应**：用户在原厂界面点右上角，原厂的菜单和 **KOReader 的菜单一起弹出来**。
   （KOReader 的书架把右上角当作菜单键。）

⇒ **推论（当硬规则用）**：
1. **任何时刻只能有一个 event3 读者。** 原厂 UI 在屏上时，KOReader 必须不在；
   反之亦然。判据：`for p in /proc/[0-9]*; do ... readlink $p/fd/* | grep event3; done`
   —— **必须只有一个结果**。
2. **KOReader 与 Qtopia 同时活着 = 两个读者 + 两个画屏者**（两个进程同时往 disp 图层
   提交图像，`koreader-launch.sh` 的注释记过：会把 e-ink worker 卡进死循环）。
3. **产品路径（A 路径）天然满足这一条**：`startqpe-wrapper.sh` 的 `exec 原厂` 在**最后一步**，
   所以 Qtopia 与 KOReader 永远不会同时存在（wrapper 源码 §5）。
   ⇒ **这条只在开发路径（B 路径：手动 `koreader-launch.sh`）会被踩到。**
4. **退到原厂必须是权威的**：一个**绕过 wrapper 手动起的** KOReader 会活过整场交接，
   因为它不在 wrapper 的进程树里。2026-10-23 的现场就是这样：手动起、没 `setsid`
   ⇒ telnet 会话一断就被 init 收养 ⇒ 原厂界面起来后它还在读触摸。

> 证据：`docs/handoff/2026-10-23-ko-reader-steals-taps-from-factory-ui.md`

### 7.5 ⭐ 加速度计 `bma250`：芯片在，但内核**不报** KOReader 要的那种事件（2026-11-09 实测）

**硬件（已确认）**

| 项 | 实测值 |
|---|---|
| 芯片 | `bma250`（Bosch 三轴加速度计）；内核模块 `bma250` 已加载（`lsmod`）；挂在 **i2c `0-0018`**（`/sys/bus/i2c/devices/0-0018/name` = `bma250`） |
| 节点 | `input5` ⇒ `/dev/input/event5`；`uevent` 里 `NAME="bma250"`、`PRODUCT=18/0/0/0`；⚠️ 是**虚拟设备**：`Sysfs=/devices/virtual/input/input5`、`Bus=0019`（BUS_VIRTUAL）、`Vendor=0002 Product=0002` ⇒ 驱动自己合成 evdev 事件，不是一个物理 input 设备 |
| 事件类型 | `uevent` 的 `EV=9` = `EV_SYN\|EV_ABS` ⇒ **只报 ABS 轴，不报 `EV_MSC`**；`capabilities/abs` = `100 7` |
| 事件实测 | 2026-11-09 抓到 32 个事件：**全是 `type=3`(EV_ABS) / `code=0,1,2`(=X,Y,Z) + `code=0`(SYN)**，无 EV_MSC ⇒ 上游 `MSC_GYRO` 通路确实不通 |
| 刷新率 | 每 **≈209 ms** 一组 X/Y/Z（事件时间戳差 `0x32cdb` µs；sysfs `delay` = 200） |
| 数值 | `value` = `"x y z"`；静置时模长 ≈ **250**（⇒ 1 g ≈ 250~256，疑为 10-bit @±4g 量程；**未再校**）⇒ 判姿态必须用**比值**（归一化），不能写死 mg 阈值 |
| sysfs 属性 | `orientation`、`value`(x y z)、`enable`、`range`、`mode`、`bandwidth`、`delay`、`power`、`properties`；其中 `enable`/`range`/`mode`/`bandwidth`/`delay` 可写（rw），`orientation`/`value`/`properties` 只读（r） |
| 当前状态 | `/home/gsensorEnabled` = **0**、`input5/enable` = **0**、**传感器关着** ⇒ `orientation`/`value` **冻结在最后一次读数**（2026-11-09 实测关掉后是 `orientation=4` / `value=237 -2 -83`；**不是**归零） |

> 传感器关着，是因为**我们的 wrapper 换掉了原厂 `startqpe`**：原厂那份在 `disable_gsensor()` 里读
> `/home/gsensorEnabled`，为 1 就调 `/opt/script/gsensor_enable.sh 1`（该脚本按 `name` 含 `bma250` 找节点并写 `enable`）。

**KOReader 侧：有框架，但本机用不上（源码实测，v2026.07.1 kindle）**

- 通用层确有 GSensor 骨架：`hasGSensor` / `isGSensorLocked`（`frontend/device/generic/device.lua:126-127`）、
  `Device:toggleGSensor()` / `Device:lockGSensor()`（同文件 `:601-631`）、设置项 `input_ignore_gsensor` /
  `input_lock_gsensor`（`:319-328`）。
- 事件入口 `Input:handleMiscGyroEv()`（`frontend/device/input.lua:1321`）：把 `EV_MSC:MSC_GYRO` 的值翻译成
  `DEVICE_ROTATED_UPRIGHT / CLOCKWISE / UPSIDE_DOWN / COUNTER_CLOCKWISE` ⇒ `screen:setRotationMode()` +
  `UIManager:onRotation()`。⇒ **重力转屏这件事 KOReader 是真会做的**（会重排 UI、真转屏），不是只用来忽略触摸。
- **但事件来源永远是设备自己写的**：上游只有 Kindle Oasis 的 HAL 把 `EV_ABS:ABS_PRESSURE` 转成 MSC_GYRO
  （`frontend/device/kindle/device.lua:1421`）；**通用层里没有任何读加速度计（sysfs / IIO）的代码**。
- ⇒ **把 `hasGSensor` 改成 `yes` 也没用**：① 内核不产生 MSC_GYRO（`EV=9`）；② 通用层不会自己去读传感器；
  ③ Kindle 那套 `fbink_input_scan(INPUT_ROTATION_EVENT, …)` 扫的是「会报 `ABS_PRESSURE` 的设备」，
  bma250 报的是 X/Y/Z 轴，扫不到。

**⚠️ 但「转屏」这一步是事件驱动的，而且接收者极少**（2026-11-13 真机 grep 上游源码，v2026.07.1）：

`SetRotationMode` 事件**只有实现了 `onSetRotationMode` 的控件**才会真的转屏 ——
`FileManager`（`frontend/apps/filemanager/filemanager.lua:71`）、`ReaderView`（`frontend/apps/reader/modules/readerview.lua:892`）、
菜单（`frontend/ui/widget/menu.lua:1302`）、文本编辑器输入框（`frontend/ui/widget/inputdialog.lua:759`，仅 `rotation_enabled` 时）。

⇒ **开机早期（FileManager 还没建）这个事件没有接收者**：广播出去也无人转，屏幕一动不动。
⇒ 端口模块必须知道这件事，不能把「没人接」当成「转屏失败」⇒ 见
`docs/plans/2026-11-09-gravity-rotation-plan.md` §T5-3。

**原厂 Qtopia 怎么用它的（⚠️ 这张表**不能照抄**，见 §7.5.1）**

`/opt/script/settransformation.sh` 读 `/sys/class/input/input5/orientation`（或 `/tmp/gsensor.inf` 指向的节点），
映射成 4 个方向后发给 Qtopia：

| `orientation` | → `rotateScreen1(int)` |
|---|---|
| 6 或 2 | 0 |
| 1 或 5 | 1 |
| 3 或 7 | 2 |
| 4 | 3 |

⚠️ 原厂表覆盖 **1..7**，**值 0 没有分支**（而**平放**时正好读出 `0` ⇒ 原厂靠「最后一次已知值」兜底）。
⚠️⚠️ **别照抄这张表**：厂商的「方向编号」与 KOReader 的 `mode` **不是同一套**（§7.5.1 第 3 条有实测反例）。

### 7.5.1 `orientation` **会更新**，但**不能照抄厂商那张表**（2026-11-09 三轮实测 + 订正）

> ⚠️ **本节在 2026-11-09 下午被订正过一次**：早上写的「`orientation` 是死属性、永远是 0」**是错的**。
> 错因：**当时传感器是关着的**（或设备平放、姿态本身没有方向）⇒ 读到的 0 是「无方向」而不是「不更新」。

**三轮实测记录**：

| 条件 | `orientation` | `value` | 说明 |
|---|---|---|---|
| `enable=0`（默认，全程） | 0 | `0 0 0`（冻结） | 传感器没跑 ⇒ 属性不更新 |
| `enable=1`，**平放** | 0 | `0 -9 -250` 之类，每 200 ms 变 | **平放没有方向 ⇒ 0 是合法值**，不是「不更新」 |
| `enable=1`，**倒竖**（竖屏倒置） | **4** | `237 0 -85` | ✅ **属性在更新** |
| `enable=1` + `mode=1` / `mode=2` / `range=1` | 0 | 照常更新 | 那几次传感器是**关**的（写在关闭状态下 ⇒ 无效读数） |

⇒ 结论三条（订正后）：

1. **`write enable=1` 后数据确实会更新**（原 SPEC 的「未验证」项，已销号）⇒ 传感器、驱动、i2c 链路**全部是好的**。
2. **`orientation` 是活的**（驱动自己算的 8 值方向，姿态变化时更新）⇒ 厂商 `settransformation.sh` 那条路**并非死路**，
   它只是**处于休眠**：传感器默认关着（`/home/gsensorEnabled=0`，因为**我们的 wrapper 换掉了原厂 `startqpe`**，
   原厂那份才会调 `gsensor_enable.sh 1`）。厂商的旋转机制本身是齐的
   （`/opt/script/topappchanged.sh`、`screenlock*`、`startqpe_*` 都提到 orientation/gsensor）。
3. ⇒ **但厂商那张表不能照抄**：厂商把 `orientation=4` 映射到 `rotateScreen1(3)`，而我们实测该姿态是**竖屏倒置**
   （KOReader `mode 2`）⇒ **厂商的「方向编号」与 KOReader 的 `mode` 编号不是同一套** ⇒ 照抄会转错方向。
   ⇒ **KOReader 侧仍必须自己算**：读 `value` 的 X/Y/Z → 归一化 → 判主导轴 → 映射到 `mode`。
   （实测常数与算法见 `docs/plans/2026-11-09-gravity-rotation-plan.md` §3.4 / T2。）

**设备状态已复原**：本轮把 `enable`、`mode`、`range` 写回原值（`enable=0` / `mode=0` / `range=0`），
`/home/gsensorEnabled` 保持 0（**全程没碰**）。

⚠️ **`value` 关闭后不会归零**：它会**冻结在最后一个读数**（实测关掉后是 `237 -2 -83`）⇒
**不能**用「value 是 0」判断传感器是否在工作 ⇒ 实现必须看 `enable` 自己的状态。

**顺带钉死的一条（对方案有直接影响）**：端口只打开 `event0`(电源键)/`event2`(侧键)/`event3`(触摸)
（`build/r7s/koreader-port/device-r7s.lua:867-869`）⇒ **打开 bma250 不会把 ABS X/Y/Z 灌进 KOReader 的输入管线**
（不会变成幽灵触摸），因为没人打开 `event5`。⇒ 传感器数据走 **sysfs 轮询**即可，不必碰 evdev。

**我们要自己做的话，成本在哪儿**

- 旋转侧：`screen:setRotationMode(0..3)` 我们已经自研落地（横屏画布 + `bb:setRotation`），四个 mode 真机验过
  （`docs/reviews/2026-10-19-screen-rotation-180-decision.md`）⇒ 只需**读 `value` → 自己判姿态 → 映射到 mode →
  调 `setRotationMode()` + `UIManager:onRotation()`**（⚠️ **不要**照抄厂商那张 orientation 表，见上面第 3 条）。
- 触摸侧：已就绪 —— `r7sTouchAdjust` 覆盖四个方向的坐标映射，`getTouchRotation` 恒返回
  `DEVICE_ROTATED_UPRIGHT`（`build/r7s/koreader-port/device-r7s.lua:808`）⇒ 不用改。
- 代价：每次转屏 = 一次全屏刷新 + UI 重排（e-ink 不便宜）⇒ 必须加去抖/迟滞，不能一抖就转。
- 端口现状：`hasGSensor = no`（`build/r7s/koreader-port/device-r7s.lua:729`），与上面第 ① 条一致。
- 方案全文：`docs/plans/2026-11-09-gravity-rotation-plan.md`。

**仍待实测（唯一未决量）**：**传感器轴 ↔ 面板方向**的映射（哪根轴是「竖屏时的竖直方向」、符号如何）。
协议见 `docs/plans/2026-11-09-gravity-rotation-plan.md` §3（**要人在旁**，约 3 分钟）。

## 8. 前光 + 电池

> 完整设计与验收口径见 `docs/07-hardware/SPEC-frontlight-and-battery.md`。这里是速查。

一句话：**前光只有一条路 —— `/dev/disp` 的 ioctl；电池只有三个文本文件 —— `battery/capacity`、`battery/status`、`ac/online`。** 标准 Linux 的那两条常规路（`/sys/class/backlight`、`battery/online`）在这台设备上**都不成立**。

### 8.1 前光

| 通道 | 实测 | 结论 |
|---|---|---|
| `/sys/class/backlight/`、`/sys/class/leds/` | 目录**存在且为空**；`pwm-backlight`/`gpio-backlight` 两个驱动已注册但**无设备绑定**；`/sys/kernel/zlsobject/backlight` **不存在** | Kobo 那条 `sysfs_light.lua` 走不通，别去写 `brightness` |
| `/dev/fb0` ioctl `0x4688/0x4689/0x468a`（原厂 `setbrightless.c` 用的） | 设 128、设 255，**驱动亮度一位不变** | 死路，不要用 |
| `/dev/disp` `DISP_CMD_LCD_SET_BRIGHTNESS` = **`0x102`** | args 是 `unsigned long[8]`，`args[0]=screen(0)`、`args[1]=level(0..255)` | **唯一有效通道** |
| `/dev/disp` `DISP_CMD_LCD_GET_BRIGHTNESS` = **`0x103`** | 亮度是 **ioctl 的返回值**，args 全 0 | 读 `args[1]` 恒得 0，会以为「设不进去」 |
| `/dev/disp` `DISP_CMD_LCD_BACKLIGHT_ENABLE` / `DISP_CMD_LCD_BACKLIGHT_DISABLE` | 原厂 `libeinkcommon.so` 用的开关对，配合 `0x102` 设亮度 | 开关用这对 ioctl |

- 底层是一路 PWM：`/sys/kernel/debug/pwm` 的 `pwm-0 (lcd)`，period `20000 ns`（50 kHz）。level 0→255 对应 duty `0`→`19922 ns`（线性，容差 3% 内）。**关灯 = duty 0**，不是「设成最小值」。
- **没有暖光/色温**：只有这一路 lcd PWM。别去实现 `hasNaturalLight`。
- 量程是 **0..255**，但 UI 用 **0..100**（也是原厂 `qpe.conf` 的 `Brightness = 80` 的口径）。⚠️ 原厂把 0..100 的数**直接**写进 0..255 的驱动 ⇒ 它的「80」其实只有 31% 占空比；我们的映射是 `level = round(i*255/100)`，`i=80` ⇒ 204。
- 出处：原厂 `libeinkcommon.so` 的 `eink::FrontLightManager::setFrontLight/getFrontLight/forceEnableFrontLight`；`libbacklight.so` 只是 `BackLight : QWidget` 的 UI 层。

### 8.2 KOReader 侧

- v2026.07.1 **不存在** `Device:setFrontlightLevel`（全树零命中）。滑条读 `powerd.fl_max` 当上限（`frontend/ui/widget/frontlightwidget.lua:54`），实现在 `BasePowerD` 的 `setIntensityHW` / `frontlightIntensityHW` / `isFrontlightOnHW`。
- `Device:init()` 只在 `self.powerd` **仍为 nil** 时才建 generic powerd（`frontend/device/generic/device.lua:288`）⇒ 自建 PowerD 必须在 `Generic.init(self)` **之前**注入。
- `hasFrontlight` 在设备表里写成布尔字段（`hasFrontlight = yes`），但**调用侧是方法** `Device:hasFrontlight()`。二者靠生成的访问器打通 ⇒ 写单测时 stub 必须是**方法**（`hasFrontlight = function() ... end`），写成布尔会得到 `attempt to call a boolean`。
- ⚠️ 探针陷阱：`yes` / `no` 是 KOReader 启动时从 defaults 灌进 `_G` 的。**裸 luajit 里它们是 nil** ⇒ 设备表里所有 `xxx = yes` 静默变成 `nil`（`hasFrontlight` 会退回函数、`hasBattery` 也一样），看起来像「字段没生效」。探针里必须先 `yes, no = true, false`（或照 `reader.lua` 那样先 `require("setupkoenv")` + 读 defaults）。

### 8.3 电池

- `battery/capacity`：0..100 的整数，直接当百分比用。实测 `capacity` 与 `PowerD:getCapacityHW()` 同值（79）。**已统一为 0..100，别再自己算。**
- `battery/status`：`Charging` / `Discharging` / `Full` / `Not charging`，**充电状态以它为准**。
- `ac/online`（`/sys/class/power_supply/ac/online`）：**不可靠**（见 §5.1）。判断「是否接着外部电源」要用 `usb/online` + `battery/status`。
- ⚠️ **`battery/online` 不是充电指示**：实测 `ac/online=1`、`status=Charging` 的同时，`battery/uevent` 仍是 `POWER_SUPPLY_ONLINE=0`。用它判断充电会永远得到「没在充电」。
- `CHARGE_COUNTER=2352000` 与 `ENERGY_FULL_DESIGN=3000` 来自不同 gauge、单位不同，**不要**拿它们算百分比（需要没人做过的标定）。
- 之前 `hasBattery = yes` 但 UI 恒 0%，原因是 generic PowerD 的 `getCapacityHW()` 硬编码返回 0 ⇒ 必须自建 PowerD。
- guard 的 `ext_power()` 把 `ac/online` / `usb/online` / `battery/status ∈ {Charging,Full}` **三者取或** ⇒ 闸门判定以此为准，别只看 `ac/online`。

## 9. 侧键：`event2`，上面 = 104，下面 = 109

- 节点：`mygpio-keys`，`EV=3`（只有 `EV_SYN|EV_KEY`，**没有 `EV_REP`** → 内核不会自动重复，收到几次按下就是几次），`KEY=2100`（bit8/bit13 ⇒ 104 `KEY_PAGEUP`、109 `KEY_PAGEDOWN`）。
- 实测（人按 + `evdump.lua /dev/input/event2`）：先按**上面** → `code=104`（按住 0.27 s）；再按**下面** → `code=109`。**只有这两个码**，没有第三个键。
- 映射：`104 → LPgBack`（上一页）、`109 → RPgFwd`（下一页），与 KOReader 自己的约定一致 —— `input.lua:274` 的注释写明「Portrait 下假定 PgBack 在**顶部**、PgFwd 在**底部**」⇒ **不要再对调**。曾经「按起来上下反了」是**面板 180° 倒置**造成的观感，不是映射错。
- ⚠️ **`hasKeys = no` 会让侧键完全无效**：事件确实照常送进来（`Input:handleKeyBoardEv` 不看这个标志），**但阅读器压根没注册接收它的键位**：`readerpaging.lua:69` 的 `elseif Device:hasKeys()` 整个分支不执行 ⇒ `GotoNextPage`/`GotoPrevPage` **从未被创建**；`readerrolling.lua:139` 同理。⇒ 事件到了，没有接收者，表现就是「按了毫无反应」。已改为 `hasKeys = yes`。（`generic/device.lua:204` 的三个 `invertButtons*` 也套在 `hasKeys()` 里，但那只是「反转翻页键」这个附带功能 —— 真正的代价是**翻页本身失效**。）
- ⚠️ **`rotation_map` 会自动再翻一次**：`input.lua:276` 的映射表里，mode 1（顺时针）和 mode 2（倒置）都把 `LPgFwd↔LPgBack`、`RPgFwd↔RPgBack` 对调。默认启动路径不调 `setRotationMode`（`cur_rotation_mode` 保持 0）所以今天不触发；但一旦用 `R7S_BOOTMODE=1/2` 起，按键方向会被 KOReader 自己翻一次 —— 那时「变成反的」不是驱动问题。
- ✅ 已人验：改 `hasKeys = yes` 后上下键都能翻页，且**旋转后方向仍然正确**。
- ✅ **侧键的接收面比想象的广得多（2026-10-29 订正）**：KOReader 的按键是**按组匹配**的 —— `frontend/device/input.lua:117-118` 定义 `PgFwd = { "RPgFwd", "LPgFwd" }`、`PgBack = { "RPgBack", "LPgBack" }` ⇒ 我们的映射（104→`LPgBack`、109→`RPgFwd`）**正好落在这两组里** ⇒ **凡是绑 `Device.input.group.PgFwd/PgBack` 的界面都吃侧键**（`ScrollableContainer` 的 `ScrollPageUp/ScrollPageDown` 同理）。
  - **微信读书插件的全部界面**：统一走 `weread/ui/focus_nav.lua:38-46`（`view.key_events.NextPage = { { Device.input.group.PgFwd } }`、`onNextPage = M.pageFocus(self, 1)`）⇒ **书架上是「移动焦点 + 滚动一屏」，不是 KOReader 那种翻页**。调用方：`library_view.lua:1084`（书架）、`book_detail_view.lua`、`book_reviews_view.lua`、`chapter_list_view.lua`、`read_stats_view.lua`、`annotation_chapter_picker.lua:110-111`、想法弹窗 `thought_popup/center_widget.lua:107-110` 与 `scroll_container.lua:109-112`。
  - **KOReader 自己的一批 widget**：`menu.lua:972`、`touchmenu.lua:523`、`textviewer.lua:131`、`scrollhtmlwidget.lua:88`、`scrolltextwidget.lua:127`、`keyvaluepage.lua:320`、`pagebrowserwidget.lua:216`、`bookmapwidget.lua:903`、`dictquicklookup.lua:674`、`imageviewer.lua:90`、`sortwidget.lua:354`、`datetimewidget.lua:152`、`spinwidget.lua:69`、`doublespinwidget.lua:72`。
  - **KOReader 原生阅读器**：`readerpaging.lua:61-71`、`readerrolling.lua:125-141`（这里绑的是**字面名** `RPgFwd`/`LPgFwd`/`LPgBack`）。
- ✅ **订正（2026-11-12）：文件管理器其实**有**接收者** —— 上一版「唯一没有接收者的是文件管理器」是**错的**，
  而且**错法和 2026-10-28 那次一模一样**：只看了 `apps/filemanager/filemanager.lua:364-375` 与 `filemanagermenu.lua:62`
  这两个文件**自己**的绑定，**漏了基类**。`FileManager` 继承 `frontend/ui/widget/menu.lua` 的 `Menu`，
  而基类在 **`menu.lua:972-973`** 绑了
  `self.key_events.NextPage = { { Input.group.PgFwd } }` / `PrevPage = { { Input.group.PgBack } }`（**组名**匹配）
  ⇒ 文件管理器**继承**到这两个键 ⇒ 侧键在文件管理器里**能翻页**（不需要我们做任何事）。
  - 真机实测（2026-11-12 10:46，人按 109×2 + 104×2）：每次按下后面都有
    `Menu:mergeTitleBarIntoLayout` + `painting widget: table` ⇒ **列表确实动了**。
  - ⇒ **教训（第 2 次）**：查「谁接这个键」不能只看**那个文件**，要一路看**基类**；
    也要同时查**字面名**和**组名**（`Input.group.PgFwd` 这种）。
- ⚠️ **`hasKeys = yes` 的第二个作用（2026-10-29 补）**：它不只决定 KOReader 阅读器是否注册翻页键 —— **插件 `focus_nav.apply()` 整个分支也挂在 `if Device:hasKeys()` 上**（`focus_nav.lua:38`）⇒ `hasKeys = no` 会让**微信读书书架的翻页键一起死掉**，症状同样是"静默无反应"，很难联想到是 `hasKeys` 造成的。
- 📌 **订正说明**：2026-10-28 原文写「侧键只在阅读器里有接收者（插件页/微信读书书架一个都没绑）」—— **错**。错因是只 grep 了**字面键名**（`LPgBack`/`RPgFwd`），漏了 **`Device.input.group.PgFwd/PgBack` 这种按组名匹配**的写法。**查「谁接这个键」必须同时查字面名和 group 名。**
- ✅ **接触抖动已证实并已量化（2026-10-28）**：`/tmp/keytrace.txt` 全量 60 个 KEY 事件（原始件存 `artifacts/logs/r7s-keytrace-2026-10-28.txt`）里出现 **2 次假闭合**，形态固定为「**松手之后**又闭合一次」：

  | # | code | down→down | **up→down** | 脉宽 |
  |---|---|---|---|---|
  | 抖动 #1 | 109 | 153.0 ms | **23.3 ms** | 13.9 ms |
  | 抖动 #2 | 109 | 230.6 ms | **3.0 ms** | 14.8 ms |

  真实按键（同一把键相邻两次）最短的：down→down 775.0 ms(109) / 850.5 ms(104)、**up→down 524.3 ms(109) / 647.3 ms(104)**，按住时长 124.5–484.9 ms（抖动只有 14 ms，人手做不出来）。
  ⇒ 真机复现「按一下翻两页」：12:34:22 的一次 109 按压，日志里 `key 109 value=1 @…662.516321` / `value=0 @…662.743981` / **`value=1 @…662.746965`（抖动）** / `value=0 @…662.761738` ⇒ `goto relative screen: 1` 出现 **两次**，页面 9→10 多翻了一次。
- ⭐ **抖动的真实形态是「簇」，不是一个固定形状（2026-10-28 第二次抓包后修正）**：第二次抓包（你连按 13 次）显示**每个物理按压 = 一个簇，簇里恰好一个长脉冲（真按压）+ 0~2 个短脉冲（抖动）**，短脉冲可以在长脉冲**之前**也可以在**之后**：

  | 簇 | 脉冲序列 |
  |---|---|
  | 簇3 | 41.5 ms \| **255.0 ms（真）** \| 5.0 ms |
  | 簇9 | 18.2 ms \| **166.7 ms（真）** |
  | 簇13 | **267.9 ms（真）** \| 52.2 ms |

  ⇒ **脉宽**是唯一能分的判据：真按压 124.5–484.9 ms、抖动 5.0–52.2 ms，**中间 53–124 ms 是空的**（阈值放 80 ms，两侧各留 1.5 倍余量）。
  ⇒ **间隔（up→down / down→down）分不开**：抖动跟在长脉冲之后的间隔是 0.3–23.3 ms，而「抖动在长脉冲之前」时真按压的间隔是 1.1–75.1 ms —— **两段区间重叠**，任何间隔阈值都会误伤真按压。
- ⛔ **去抖判据只能放在「松手沿」，不能用定时器**（2026-10-28 连踩三版）：
  - **v1（down→down 窗口 100 ms）**：一次都没触发（真机 `r7sKeyDebounce` 命中数 = 0）⇒ 抖动照旧多翻一页。
  - **v2（up→down 窗口 100 ms）**：把 255 ms / 167 ms 两个**真实按压**判成抖动吞掉 ⇒ 用户侧表现为「按下没反应」。
  - **v3（按下沿扣住 + 80 ms 定时器合成 KeyPress）**：**批次竞态** —— e-ink 刷屏把主循环堵住 ~0.4 s，「按下」和「松手」落进**同一个输入批次**，松手沿在定时器回调**之前**就被处理 ⇒ 真按压被误判（真机实测：163.6 ms 的按压没翻页）；反方向也会错：定时器回调跑在 `UIManager:handleInput()` 的**第一步** `_checkTasks()`（uimanager.lua:1465），可能赶在那一批的松手沿被读之前 ⇒ 把抖动当真按压交出去。
  - **v4（现行）**：**按下沿扣住（记时刻）→ 松手沿按脉宽判定** ⇒ 抖动整条脉冲丢掉；真按压把那条 **release 改写成 press** 交出去（`ev.value = 1`）⇒ 翻页。**只有松手沿拿到的脉宽是确定的**（同一个脉冲的 down/up 必然按序处理）⇒ 无竞态。
  - **代价**：翻页发生在**松手时**（比按下晚 150–400 ms）。e-ink 一次刷屏 ~0.4 s ⇒ 观感差别不大；换来「一次按压 = 一次翻页」，且故意快速连按两次仍翻两页。
  - **离线验收**：`tools/archive/r7s_debounce_replay.lua`（用真机 trace 回放**文件里的真代码**，沙箱提供 UIManager 桩）。判据 = 每簇最多一次翻页 + 含长脉冲（≥100 ms）的簇必须恰好一次。三个真机 trace（79 簇）全 PASS。
  - ⚠️ **真机验日志时注意**：页面也可能被**触摸上边缘翻页区**推进（`Contact:handleDoubleTap` → `goto relative screen`）⇒ 看到"多了一页"先分清是键还是触摸。

## 9b. 移植件的部署与验收（改完这三处才叫「上线」）

- 移植件在 `build/r7s/koreader-port/`，用 `apply.sh [KO_DIR] [STAGE_DIR]` 安装；它**要求** stage 目录里同时有 `device-r7s.lua`、`r7s-powerd.lua`、`r7s-frontlight.lua`、`frontend-device.lua`，否则直接报错退出（故意的：少一个文件就等于半套移植）。
- 落地位置：`frontend/device/r7s/device.lua`、`frontend/device/r7s/powerd.lua`、`frontend/device/r7s/frontlight.lua`；新文件没有 `.r7sorig` 备份（原本不存在），被改的三个原文件有。
- 设备侧自测：`cd /user/koreader && ./luajit /tmp/ko-port/test-powerd.lua|test-battery.lua`，输出 `ALL_OK` 才算过；两个脚本都只读/只调亮度，且末尾把亮度恢复成 80。
- 数值可断言，**观感不可断言**：滑条手感、菜单是否出现、挂起后亮度是否保持，只能人看。
- ⚠️ **设备侧的 `koreader-launch.sh` 可能还是旧版**：实测设备上 md5 `8d66af63`（10-17 版，102 行，只有第 77 行 `export KO_DONT_GRAB_INPUT=true`），仓库版是 `8634af07`（128 行，含三档 grab 开关 + `/user/r7s_ko_input.log`）⇒ 「真机 A/B 没跑」经常不是方案没做，而是**开关的代码在仓库里、不在设备上**。部署后唯一的启动侧证据是 `/user/r7s_ko_input.log` 的一行 `input grab=on|off (原因) pid=`（C 层 grab 成功时不打日志）。
- 权威出处：`docs/07-hardware/SPEC-frontlight-and-battery.md`（事实与验收口径）、`docs/plans/PLAN-frontlight-and-battery.md`（任务序列）。

## 9c. 电源键在 KOReader 里的行为（2026-10-25 定案）

### 根因：通用路径上电源键**根本没人接**（三处证据）

1. `frontend/device/input.lua:832` 把 keycode `"Power"` 翻译成 **`"PowerPress"`**（KEY_PRESS）/ `"PowerRelease"`（KEY_RELEASE）。
2. `frontend/ui/uimanager.lua` 的 `event_handlers` **只有 `Power`、没有 `PowerPress`** ⇒ `PowerPress` 掉进 `__default__` 广播给 widget ⇒ **没有任何人处理** ⇒ 毫无反应。
3. 只有 Kindle / Kobo / Cervantes / Sony / Remarkable 自己注册了 `UIManager.event_handlers.PowerPress`（`kobo/device.lua:1664` 等）⇒ **我们端口漏了这一步**。

⇒ 「在 KOReader 界面按电源键没反应」**不是设备坏了，是移植件少注册了一个 handler**。

### 为什么不能走通用实现

`frontend/device/generic/device.lua:412` 的 `Device:onPowerEvent`：

- `Screensaver:setup()/show()`：screensaver 在 portrait 模式下会**切屏幕旋转**（`modeExpectsPortrait`）—— 我们是 1872×1404 横屏画布 + `bb:setRotation(1)` ⇒ 那套逻辑会翻车；
- **`network_manager:disableWifi()`** ⇒ **WiFi 断 ⇒ telnet 断** ⇒ 违反 §0.1 生命通道铁律；
- `rescheduleSuspend()` → 厂商挂起脚本 ⇒ 真挂起 ⇒ 同上。

### v1 行为（2026-10-25 与用户定）：电源键 = **息屏 / 唤醒**，WiFi 绝不碰

> **2026-10-26 补充**：现在是**三态**——
> **短按** = 锁屏/解锁（v2/v3 的 K 图案，见下）、**长按** = 关机（在断电前刷一屏「正在关机」，见本节末尾）、
> **松手取消长按** = 撤掉提示、恢复原画面。WiFi 在任何一态下都不碰。

- **息屏** = 前光 duty 0 + `Screen:clear()`（e-ink 上 `clear()` = 刷白，见 `screensaver.lua:490` 的注释）+ 全屏刷新。
- **唤醒** = 前光恢复 + **`setDirty("all", "full")` + `forceRePaint()`**。
- ⛔ **绝不 suspend、绝不碰 WiFi** ⇒ 设备保持在线、telnet 不受影响。
- 「WiFi 也跟着休眠」是 **v2**，用同一个开关切过去，不改代码。

### ✅ v1 验收（2026-10-25 23:44–23:45，真机 + 用户目视双向对上）

设备 `192.168.1.8`，KOReader pid 17636，端口 md5 `166277ae…`。

```
2026-10-25 23:44:37 电源键 => 息屏（WiFi 全程未动）
2026-10-25 23:44:47 电源键 => 唤醒（窗口栈 1 个，WiFi 全程未动）
2026-10-25 23:45:05 电源键 => 息屏（WiFi 全程未动）
2026-10-25 23:45:07 电源键 => 唤醒（窗口栈 2 个，WiFi 全程未动）
```

| 判据 | 结果 |
|---|---|
| 第一次按 ⇒ 屏幕变白 + 背光熄灭 | ✅ 用户目视确认 |
| 第二次按 ⇒ 背光恢复 + **界面重新画出来** | ✅ 用户目视确认（**这就是 `setDirty("all")` 修好的那一处**） |
| 唤醒后 UI **可交互**（不只是画出来） | ✅ `ko_ko.log` 23:44:51 `opening file /user/BaiduNetDisk/毕业前的杀人游戏 - 东野圭吾.epub` —— 用户在唤醒后直接开了书 |
| WiFi 全程未动 | ✅ `carrier=1` 不变；日志每次都写「WiFi 全程未动」 |
| 连续两轮 息屏/唤醒 都正常 | ✅ 23:44:37/47 与 23:45:05/07 两轮 |
| 面板真的刷了 | ✅ `ko_submit.log` 里唤醒后持续有 `S#`/`R#` 帧（读到书时是窄条区 `1836,0,36,1404` + 正文区 `668,32,535,1341` 的局部刷新） |

⇒ **v1 验收通过。** 「窗口栈 N 个」是我们自己加的诊断量（`setDirty("all")` 标脏了几个顶层 widget），
用来区分「没有 widget 可画」和「画了但没提交」——本次两次分别是 1 和 2，都 > 0 ⇒ `setDirty` 确实有东西可标。

### ⚠️ 唤醒必须先 `setDirty("all")`（2026-10-25 实测踩到）

`UIManager:_repaint()`（`uimanager.lua:1250`）**只画 `self._dirty[widget]` 为真的 widget**。我们绕过 KOReader 直接 `Screen:clear()` 抹白缓冲，KOReader 并不知道 ⇒ 一个 widget 都不脏 ⇒ 光调 `forceRePaint()` **什么都不会画** ⇒ 刷出来还是白屏。
（实测：背光回来了、画面仍是白，`ko_submit.log` 里唤醒那一帧 `S#4` 是全白。）

⇒ 唤醒前必须 `uimgr:setDirty("all", "full")`（`uimanager.lua:581`，`"all"` 特例在 585-592）把窗口栈标脏；这是上游自己的做法（`kindle/device.lua:822`、`sony-prstux/device.lua:106`）。

### 电源键模式开关（设备端文件，**每次按键现读**，不用重启 KOReader）

`/user/r7s_power_mode`：

| 值 | 行为 |
|---|---|
| `screen`（默认） | 息屏 / 唤醒，**WiFi 绝不动** |
| `off` | 不响应电源键 |
| `suspend` | **v2 预留，故意未实现** —— 真挂起会断 WiFi ⇒ 断 telnet |

端口自己的日志：**主写点 `/tmp/ko_r7s.log`**（append + 每次 close ⇒ 立即落盘），
**开机 20 s 后镜像到 `/user/ko_r7s.log`**（持久副本，跨重启的历史靠它）。
⚠️ **为什么主写点挪到 tmpfs**（2026-10-27）：写 `/user` 是一次卡写，
卡降级时实测 **≈1 s** 且**同步阻塞 UI 线程** ⇒ 会直接串进关机刷屏的关键路径
（06:28 那次实测：判定那行日志阻塞 **1.04 s**）⇒ 见 §13.C 的再订正。
KOReader 的 logger 走 stdout，入口脚本把它重定向到 `/tmp/ko_ko.log`（**写 tmpfs，不写 `/user`** —— `/user` 在 eMMC 上；§13 的 RTO 风暴来自 WiFi 的 SDIO 芯片，与它无关）。

### 锁屏（v2，2026-10-26）：K 图案 + 「请点击电源键解锁」（v3 同日改文案与字号）

v1 的「息屏」是**一片白**（`Screen:clear()`）—— 省电，但用户看不到任何提示，也不知道「再按一次电源键」能回来。v2 改成一张自己画的锁屏：

- 图案：**自绘的 K**（竖干 + 右上臂 + 右下臂；用四边形逐行填充做粗线，**不依赖任何字体或图片资源**）；
- 下面一行：**「请点击电源键解锁」**（`NotoSansCJKsc-Regular.otf` + `TextBoxWidget`，居中）；
- 交互：点屏幕解锁（`onTap`）**或**再按一次电源键；
- 背光：**灭**（2026-10-26 与用户定：省电。e-ink 在环境光下仍可见图案，但**黑暗中看不清那行提示字**）；
- widget：`frontend/device/r7s/lockscreen.lua`，`covers_fullscreen = true`（满屏 ⇒ 它下面的 widget 一律不画）。

**v3（2026-10-26 用户目视反馈）**：原文案「点击解锁」**字号太大**（`0.052 × 1404 = 73 px`，
四个字 ≈ 292 px 宽，在 1404 宽的画布上显得笨重）⇒ 改成
**「请点击电源键解锁」**（八个字）+ **字号 0.031 × 1404 = 43 px**（≈ 344 px 宽 ⇒ 比原来还窄一点，
但字小得多，视觉上轻）。离线渲染验证：`artifacts/screens/2026-10-26-r7s-lockscreen-render-v2.png`
（K 与八个字都成形）。

⚠️ **改锁屏代码后必须重启 KOReader 才生效**：`Device:lock_screen()` 里
`require("device/r7s/lockscreen")` 虽然是惰性加载，但 **Lua 的 `require` 会把模块缓存进
`package.loaded`**，而 widget 实例又被 `self.r7s_lock` 复用 ⇒ **跑着的进程永远用旧代码**。
⇒ 换文件 ≠ 生效；必须让 KOReader 重新起来（重启整机最干净；见 handoff §3.9）。

⚠️ **解锁后必须 `setDirty("all", "full")` 再 `forceRePaint()`** —— 同上，锁屏是满屏的，不强制标脏，屏上会残留锁屏的画。
⚠️ **不用 KOReader 自带的 screensaver**：`supportsScreensaver()` 我们返回 false（上游 screensaver 在 portrait 下会切屏幕旋转，我们是横屏面板 + `bb:setRotation(3)`）。

### 长按电源键（2026-10-26 修复）：**只认短按**，长按不刷锁屏

**用户现象**：在 KOReader 里**长按**电源键也会触发锁屏（刷一屏 K 图案）。
长按本应是**硬件断电手势**（PMIC 6 s 切电，见 §0.1 救援流程），不该先刷屏。

#### 驱动侧的事实（真机实测，不是推理）

| 事实 | 证据 |
|---|---|
| 驱动**自己**区分长短 | dmesg 打印 `pmu_report_key input0 POWERKEY=short` / `=long` |
| 长按阈值 **1500 ms** | 设备树 `pmu_powkey_long_time=0x5dc`；断电 `pmu_powkey_off_time=0x1770=6000 ms`，`pmu_powkey_off_func=0`（断电非复位） |
| **`EV_KEY` press 在「按下瞬间」就到 KOReader** | KOReader 锁屏日志 `up=370.70` 早于驱动打印 `short` 的 `up=371.278` |
| **press 与 release 都送** | 原始事件流（`tools/r7s_evcap.lua` 抓的）：<br>`up=294.87 EV_KEY code=116 value=1 (PRESS)`<br>`up=295.09 EV_KEY code=116 value=0 (RELEASE)` |
| ⚠️ **dmesg 那行不能当「松手时刻」** | 驱动打印 `short` 在 `up=295.505`，比 release 事件（`up=295.09`）**晚 0.4 s** ⇒ 那是驱动**自己延迟做的分类**，与事件流无关 |

⇒ 收到 press 事件时**还不知道是长按还是短按**；必须等 release，用 **press→release 的时间差**判定。

#### 实现

`build/r7s/koreader-port/device-r7s.lua`：

- `uimgr.event_handlers.PowerPress` → `r7s_on_power_press()`：**只记下时刻，不动作**；
- `uimgr.event_handlers.PowerRelease` → `r7s_on_power_release()`：算按住时长，
  **< 1500 ms ⇒ 短按 ⇒ 执行锁屏/解锁**；**≥ 1500 ms ⇒ 长按 ⇒ 什么都不做**。

阈值**沿用驱动自己的** `pmu_powkey_long_time`（1500 ms），不另发明数字。
两个 handler 都注册在 `event_handlers` 这张表里 ⇒ 派发路径
`input.lua:832`（`"Power"` → `"PowerPress"`/`"PowerRelease"`）
→ `uimanager.lua:1541 handleInputEvent` → `event_handlers[ev]`。

**短按零延迟**：release 一到就执行，手感与旧版（按下即动作）一致。

#### 验收（2026-10-26 重启后真机）

```
up=294.87 PRESS ──────────── up=295.09 RELEASE   按住  215 ms ⇒ 短按，执行动作 → 锁屏 ✓
up=296.60 PRESS ──────────── up=296.89 RELEASE   按住  284 ms ⇒ 短按，执行动作 → 解锁 ✓
up=297.84 PRESS ─────────────────────── up=300.94 RELEASE   按住 3102 ms ⇒ 长按，忽略 ✓
```

`ko_r7s.log` 里长按那次**只有判定行、没有「锁屏」行** ⇒ 屏幕确实没被刷。
dmesg 独立佐证驱动自己也判 `short / short / **long**`。

#### 附带产出：`EVIOCGKEY` 在本机可用（诊断工具）

- 本机内核用**老 ARM ioctl 编码** `(dir<<30)|(size<<16)|(type<<8)|nr`
  （证据：`EVIOCGVERSION` 在该编码下算出 `0x80044501`，**与实测成功号一致**；
  asm-generic 编码算出 `0x80010004`，内核不接受）；
- `EVIOCGKEY` = `_IOR('E',0x18,len)`，`len` = 32 位下 `sizeof(evdev->key)` = **96**
  ⇒ ioctl 号 **`0x80604518`**，实测 `rc=96, errno=0`；
- ⚠️ `len` 只能取 96：内核 `memcpy(arg, evdev->key, size)`，传 128 会越界读。

模块：`frontend/device/r7s/powerkey.lua`（源 `build/r7s/koreader-port/r7s-powerkey.lua`）。
探针：`tools/archive/r7s_keyprobe.lua`（一次性）、`tools/archive/r7s_keyprobe3.lua`（连续采样）。

⚠️ **它现在是「长按关机提示」的硬依赖**（见下节）：release 事件只在**松手**时到，
而关机提示必须在他**还按着**的时候刷 ⇒ 只能靠 `EVIOCGKEY` 回答「此刻按着没有」。
拿不到它 ⇒ 长按提示刷不出来（短按完全不受影响）。

⚠️ **本机 LuaJIT 是 5.1 语法**：没有 `<<` 位运算符（写 ioctl 号要手工算常量），
且 `ffi.C.open` / `ffi.C.ioctl` **必须先 `require("ffi/posix_h")`** 才有声明
（KOReader 的 `ffi/posix_h.lua` 已声明这三个符号）。

### 长按关机提示（2026-10-26）：断电前刷一屏「正在关机」

**用户诉求**：在 KOReader 锁屏界面长按电源键关机时**没有任何提示**，屏幕仍然是
K 锁屏画面 —— 看起来像「没关机」或「卡住了」。

#### 根因（三条独立事实）

| 事实 | 证据 |
|---|---|
| **长按 = PMIC 硬切电，软件全程零参与** | 断电现场（`/user/pwr_cap/kmsg.*.log`）末行是 `decode finished try power down` ⇒ **戛然而止**，没有 `Power down` / `System halted` ⇒ 电是被硬切的 |

> ⚠️⚠️ **2026-10-27 订正：「`decode finished try power down` 不是断电标志 —— 这条推理是错的。**
>
> 它的上下文（`/user/pwr_cap/kmsg.37c87445-20261026-222518.log`）：
>
> ```
> [3374.001359] frame(37) has decode, total=38, all_dec_frame=38, all decode done
> [3374.029380] fresh_frame_control
> [3374.032967] decode finished try power down        ← 这一行
> [3374.037793] try set_eink_power_state: 0
> [3374.037793]  set_eink_power_state: 0
> [3374.037793]  0 pmu_report_key input0 POWERKEY=short
> ```
>
> ⇒ 它是 **e-ink 驱动**在「一帧波形解码完成」时打的（`all decode done` 之后），
>   **每刷一帧就打一次**（qpe 每 60 s 刷一帧 ⇒ 这条消息每 60 s 出现一次；
>   实测 2026-10-26 的快照里 up=2481/2541/2601/2661 每 60 s 一条），
>   **跟断电没有因果关系** —— 「末行正好是它」纯属抓拍凑巧。
> ⇒ 上表那格结论（**电是被硬切的、没有有序关机**）**仍然成立**，但**证据要用别的**：
>   判据是「没有 `Power down` / `System halted`」这一段，而不是那行消息本身。
> ⇒ ⚠️ 附带一条副作用：**e-ink 每次波形解码完成都会上报一个 `POWERKEY=short`**（input0）——
>   ⇒ 任何全屏刷新都会伪造一次「电源键短按」⇒ KOReader 的电源键处理要能扛住它。
| **e-ink 是双稳态屏，断电保留最后一帧** | ⇒ 最后一帧就是按下电源键之前那一帧（K 锁屏）⇒ 看起来像没关机 |
| **厂商的关机画面是 qpe 画的，KOReader 模式下拿不到** | `udev`（`KERNEL=="zlspower"`）→ `power_button` → `power_button_eink_v2`（`POWERKEY=long`）→ `poweroffnotifier 1` → `poweroffnotifier_eink_v2` → **`msgnotifier "poweroff()"` → qpe 显示 `/home/close.bmp`**。KOReader 模式下 qpe **整场不启动** ⇒ `/tmp/serv_systemsock` 不存在 ⇒ 消息进黑洞（旁证：`/tmp/poweroffnotifier` 内容是 `1` ⇒ 厂商链确实被触发过） |

⇒ **画面只能自己画**（`frontend/device/r7s/shutdown.lua`），
**断电时机不动**（仍是 PMIC 硬切电）——
改断电 = 改唯一生命通道所依赖的链路，风险远大于收益，而收益只是「换个画面」。

#### 机制：提示必须在「还按着」的时候刷

⚠️ **松手 ⇒ PMIC 取消断电**（2026-10-26 实测：长按 3102 ms 松手后设备**没有**断电，
`ko_r7s.log` 里那次是「判为长按，忽略」）。
⇒ 「松手才知道按住多久」这个判据**对关机提示太晚**：
松手之后设备还活着，这时刷「正在关机」是**误导**。

⇒ 所以要一条**独立**判据：**`EVIOCGKEY` 问内核「此刻 KEY_POWER 按着没有」**。

```
t = 0       按下（EV_KEY press 到 KOReader）⇒ 记下时刻 + 起监视器
t = 100ms   监视器 tick：EVIOCGKEY ⇒ released=false
  …          （每 100 ms 一次，只活到判定出长短为止）
t = 1500ms  驱动的长按阈值（pmu_powkey_long_time）⇒ 此刻仍按着 ⇒ 判长按 ⇒ 刷提示
t = 6000ms  PMIC 硬切电（pmu_powkey_off_time）⇒ e-ink 保留这一帧
```

⇒ 有 **4.5 秒**够刷一屏 ⇒ 断电后屏上就是「正在关机」。

> ⚠️ **2026-10-27 订正：~~e-ink 全刷约 1 s~~ —— 这个数字是错的，别再用。**
> 它来自「`uimgr:show()` 返回的等待」，把上层等待当成了刷屏耗时。
> **实测（`/user/ko_submit.log` 的 `R#` 行 `dt=`）：一次全屏提交只要 28~29 ms**
> （`dt` 是 ioctl 往返，不含面板波形时间，但足以说明 KOReader 侧不是瓶颈）。
> ⇒ **要量刷屏就量 `ko_submit.log` 和 dmesg 的 `set_eink_power_state` 对，别从上层日志推算。**

> ⭐⭐ **2026-10-27 二次订正（源码级，设备上读的 KOReader 源码）**：
> 上一条订正**还是没说到根上** —— `show()` 返回的等待**根本不是刷屏**：
> `UIManager:show()`（`uimanager.lua:156~198`）**只压栈 + 标记 dirty，不画也不刷**；
> 真正上屏在**下一次 repaint**（`uimanager.lua:1220 _repaint`）。
> ⇒ 由此得到四条**设备上的硬事实**：
>
> 1. **面板波形时间 ≈ 0.46 s**：dmesg 里 `try set_eink_power_state: 1` → `: 0`
>    隔 0.46 s，而 `copy_8bpp_to_img` 只要 **2 ms**
>    ⇒ **慢的是面板本身，不是拷贝、也不是 KOReader**。
> 2. **从 `show()` 返回到面板收到帧**：卡健康时 **11 ms**
>    （2026-10-26 23:18 那次实测：show 返回 → `ko_submit.log` 的 `S#4`），
>    卡坏时 **1.70 s**（2026-10-27 06:28 那次：repaint 里两次 PNG 落盘
>    = 编码 0.350 s/张 + 一次卡写）。
> 3. **`handleInput()` 里输入事件先于 `_checkTasks()`**
>    （`uimanager.lua:1530~1543` 的 `handleInputEvent` 排在 `1003` 的 `_checkTasks` 之前）
>    ⇒ **任何「靠 `setDirty` 等下一拍」的收尾都会被松手事件抢跑**
>    （2026-10-27 实测：终态回调**一次都没执行**，日志段连续无空洞 ⇒ 不是日志丢了）。
> 4. ⇒ **收尾必须 `setDirty` + `forceRePaint()`** —— 照抄 KOReader 自己的
>    `UIManager:onRotation()`（`uimanager.lua:1560`），它就是这么干的。
>
> ⇒ **写 `/user`（eMMC）的延迟会直接串进刷屏关键路径**（同步阻塞 UI 线程）：
> 当时实测一次 `open/write/close` 追加日志 ≈ **1 s** ⇒
> **关机序列里任何写卡动作都要挪到 `/tmp`**（日志）或直接关掉（取证 PNG）。
> ⚠️ **2026-11-07 订正这个前提**：那次 ≈1 s 是**当时的暂态**，不是本机常态 ——
> 受控实验实测 **50 次 `open`+`append`+`close` < 1 s**（单行 < 20 ms）、`sync` < 1 s、
> eMMC **零错误零 RTO** ⇒ **介质健康**（§13.C 四次复核）。
> ⇒ ⇒ **「关机序列里写卡动作挪到 `/tmp`」这条措施仍然保留**（它防的是**偶发**的慢写，
> 而 6 s 预算经不起一次 1 s 的抖动）；但**别再把「卡慢」当成本机的常态**。
> ⇒ 详见 `docs/handoff/2026-10-27-shutdown-terminal-state-never-painted.md`。

> ⭐⭐⭐ **2026-10-27 三次订正：切电点是「按下后 7.5 s」不是 6.0 s；且断电前必须 `sync`。**
>
> **1. 切电时刻**：`pmu_powkey_off_time = 0x1770 = 6000 ms` 是从**长按判定**起算的，
> 而长按判定本身在**按下后 1.5 s**（`pmu_powkey_long_time`）
> ⇒ **实际切电点 ≈ 按下后 7.5 s**，不是 6.0 s。
> ⇒ **安全网（`SHUTDOWN_ALIVE_CHECK_S`）必须晚于它**：
> 旧值 5.0 s（绝对 6.54 s）**抢在切电之前**触发 ⇒ 把终态帧擦成原界面
> （实测：用户在 6.54 s 时看到屏上**回到了 KOReader 界面** ⇒ 那一刻 PMIC 还没切电）
> ⇒ 新值 **7.0 s**（绝对 8.54 s，余量 ~1.0 s）。
>
> **2. 完整时间预算**（按下为 0，实测口径）：
>
> | 时刻 | 事件 |
> |---|---|
> | +1.54 s | 判定长按（`EVIOCGKEY` 确认**此刻仍按着**）|
> | +2.04 s | 提示屏「正在关机…」上屏 |
> | +3.25 s | **终态「已关机」整屏闪刷**（`ko_submit.log` 里 `tag=shutdown_final`）|
> | **+7.5 s** | **PMIC 硬切电**（e-ink 保留最后一帧）|
> | +8.54 s | 安全网（只有**还活着**才触发 ⇒ 会把终态帧撤掉）|
>
> ⇒ **用户必须按住 ≥9~10 s 且中途不松手**；提前松手 ⇒ PMIC 取消断电 ⇒ 走「取消」路径。
> ⇒ ⚠️ 本机**没有外置 TF 卡**，`/user` 就是 eMMC 上的 ext4（见 §13.C 三次订正）。
>
> **3. 断电前必须 `sync`**：`/user` 是 ext4 + **延迟分配**（挂载参数无 `noauto_da_alloc`）
> ⇒ 终态那一行 trace 可能还**只躺在内存里**，掉电就变成 NUL 空洞 ⇒ **硬判据直接丢**。
> ⇒ 终态 `forceRePaint` 之后：`sync` → 把 `/tmp` 的电源日志镜像回 `/user` → 再 `sync`。
> 实测 `sync` **0.01 s**，而余量 ~4 s ⇒ 绰绰有余。
> ⇒ ⚠️ **`os.execute()` 走 `system()`，会等管道的 EOF** ⇒ 必须 `pcall` 包住，
> 且**绝不能**用它去跑关机脚本（那会把 UI 线程卡死 —— 本节开头记的那个坑）。
>
> ⭐⭐⭐ **2026-10-27 四次订正：「已关机」出现 ≠ 断电已提交；松手为什么会被撤回。**
>
> **用户看到的现象**（2026-10-27 22:47 亲测）：按住电源键，**约 4 秒后屏上出现「已关机」**，
> 但**一松手画面就跳回 KOReader 界面** ⇒ 「不是已经关机了吗？怎么又变回来了？」
>
> **答案是：这一帧是「预告 + 断电后要冻结的那一帧」，不是「已经断电了」。**
>
> | 时刻 | 屏上 | 设备状态 |
> |---|---|---|
> | +2.04 s | 「正在关机…」 | 活着 |
> | **+3.25 s** | **「已关机」** | **仍活着**（切电还没发生）|
> | +7.5 s | 「已关机」 | **PMIC 硬切电** ⇒ 屏上冻住这一帧 |
> | 松手（<7.5 s）| 「已关机」→「**跳回 KOReader**」 | 活着（PMIC 取消断电）|
>
> ⇒ **松手 ⇒ PMIC 取消断电 ⇒ 设备确实还开着** ⇒ 屏上留着「已关机」就是**骗人**
>   ⇒ 所以 `r7s_on_power_release` **必须**撤回那一帧（`r7s_cancel_shutdown_screen`）。
>   ⇒ **这是设计正确行为，不是 bug。**
> ⇒ ⇒ **操作口径：看到「已关机」后还要继续按住约 4 秒**（总时长 ≥9~10 s），
>   别在「已关机」出现时就松手。
>
> **为什么「已关机」不能更晚出现**（例如挪到切电前一秒）：
> 面板刷屏有 **0.46 s 的波形**（dmesg 里 `set_eink_power_state: 1` → `: 0` 的一对），
> **断电必须等波形跑完**，否则屏上留下半张图。
> 现在终态在 +3.25 s 上屏、波形在 +3.71 s 跑完、+7.5 s 切电 ⇒ **余量 3.8 s**；
> 挪到切电前一秒 ⇒ 余量只剩 0.04 s ⇒ **赌不得**。
> ⇒ 终态帧**必须早刷**，靠「早刷 + 冻住」拿到最终画面，而不是「晚刷」。

> ⭐⭐⭐ **2026-10-27 五次订正：「设备自己掉线」有一部分是「我们自己的关机序列」干的。**
>
> 2026-10-27 13:2x 设备从 LAN 上消失（ping 全丢、2323 不通、按 MAC 扫不到），
> 当时判成「原厂自动锁屏 → 整机挂起」。**事后用 `/user/ko_r7s.log` 坐实：不是挂起。**
>
> ```
> 13:20:47 up=5184.24  电源键：按下（起监视器）
> 13:20:49 up=5185.75  按住 1510 ms 且仍按着 ⇒ 判为长按 ⇒ 准备关机序列
> 13:20:50 up=5187.36  终态「已关机」
> 13:20:51 up=5187.40  终态已 forceRePaint 上屏
> ```
>
> ⇒ **那是一次真的电源键长按** ⇒ 我们的关机序列跑了 ⇒ 随后设备真的断电 ⇒ 生命通道断。
> ⇒ ⇒ **「设备会自己掉线」这个观察里，有一部分是关机路径干的** ——
>   排查掉线时**必须先查 `/user/ko_r7s.log` 有没有长按记录**，别默认是挂起。
> ⇒ ⇒ **顺带实测了 `sync` 修复**：这次硬切电之后，
>   终态那一行电源日志与镜像副本**都还在 `/user` 上**（`/user/ko_r7s.log` 末行 = 终态那一行）✓
> ⇒ ⇒ 设备时钟那次是**回拨**（日志显示 +8h ⇒ 又是 -8h），
>   ⇒ **一切跨日志的顺序判断只能用文件顺序，不能用时间戳**（见验收器文档）。
>
> ⭐⭐⭐ **2026-10-27 六次订正：原厂**也没有**「软件提交断电」这条路 —— 断电只能是 PMIC 硬件。**
>
> 用户问「能不能参考原厂的做法，让『已关机』出现后松手也不打断关机」⇒ 把原厂那条链**全部拆开**看了一遍：
>
> | 环节 | 原文 | 它到底干了什么 |
> |---|---|---|
> | udev | `KERNEL=="zlspower"` → `/opt/script/power_button` | 长按判定时触发（**不看松手**）|
> | power_button | `POWERKEY=long` → `/opt/script/poweroffnotifier 1` | 只发通知 |
> | poweroffnotifier | 写 `/tmp/poweroffnotifier` + `msgnotifier "poweroff()"` | 只发消息 |
> | msgnotifier | ELF，连 `/tmp/serv_systemsock` 发消息 | **没有 qpe 就 "Fail to create socket" ⇒ 消息进黑洞** |
> | qpe | 画 `/home/close.bmp` + 跑 `/opt/script/poweroff` | 画面 + 清理 |
> | /opt/script/poweroff | 杀进程、`hwclock -w`、`echo 1 > /dev/fb0`、**`poweroff`** | 末尾那行 `poweroff` **实测是空操作**（内核没有 poweroff handler）|
> | 厂商自动关机 | `alarm_suspend save_step poweroff` → `alarm_suspend.cpp` 的 `poweroff()` | `system("/opt/script/autopoweroffnotifier")` → **又回到 msgnotifier → qpe** |
>
> ⇒ **原厂自己的「关机」也只是「画画面 + 清理」，它没有在用户态切断过电。**
> ⇒ ⇒ **真正的断电只有 PMIC 硬件**（DT: `pmu_powkey_off_en=1` / `off_func=0` / `off_time=0x1770=6000 ms`），
>   而 **PMIC 的定时器会被松手取消**（2026-10-27 11:0x 实测：松手后设备活着、uptime 连续）。
> ⇒ ⇒ **⇒ 结论：「松手也能断电」做不到 —— 原厂也做不到。**（原厂那套在 qpe 在场时之所以像是「松手也关」，
>   是因为它的画面/清理链在断电前就铺好了，而**画面早出、且从不撤回**。）
> ⇒ ⇒ **能借鉴的是「画面」不是「断电」**：原厂的 `close.bmp` **从不撤回**；
>   而我们多了一个原厂没有的行为（撤回终态帧）⇒ 这正是让人以为「说好了又变回去」的根源。
> ⇒ ⇒ **可选改法（待定）**：把终态帧**从 +3.25 s 挪到 +5.5 s**（切电前 2 s），
>   并在**阶段1 提示屏**加一行「继续按住 · 屏幕熄灭即关机」⇒
>   ⇒ 「已关机」出现时基本就是断电前最后一刻 ⇒ 平常松手根本看不到「已关机」；
>   ⇒ 代价：面板波形余量从 3.8 s 压到 ~1.5 s（波形 0.46 s，切电点是硬件常量，可算准）。

**松手 = 取消**：用户在断电前松手 ⇒ PMIC 取消断电 ⇒ 提示必须撤掉、刷回原画面。
撤除时**先 `setDirty("all","full")` 再 `close(w,"full")`** ——
`UIManager:close` 内部**同步**刷新（`uimanager.lua:261`），
之后再 `forceRePaint()` 就是连续两次全刷（e-ink 上会闪，且中间态被拉长）。

#### 验收（2026-10-26 真机，三条独立证据）

```
23:41:47 电源键：按下（起监视器）
23:41:47 电源键监视器轨迹（松手）：held=101 held=201
23:41:48 电源键：按下（起监视器）
23:41:50 电源键监视器轨迹（长按确认）：held=101 held=201 … held=1411 held=1513 released=false
23:41:50 电源键：按住 1513 ms 且**仍按着** ⇒ 判为长按 ⇒ 刷关机提示（PMIC 将在 6000 ms 时硬切电）
23:41:50 已刷关机提示屏
23:41:52 电源键：长按后松手 ⇒ PMIC 取消断电 ⇒ 撤掉关机提示
23:41:53 关机提示已撤掉
```

| 判据 | 结果 |
|---|---|
| 监视器按 100 ms 采样，held 从 101 递增到 1513 | ✅ 日志逐条 |
| 到阈值时 `EVIOCGKEY` 报 `released=false`（还按着） | ✅ 同上 |
| 提示刷出 | ✅ `已刷关机提示屏` + 用户目视 |
| 松手 ⇒ 提示撤掉、恢复 K 锁屏 | ✅ 用户目视 |
| **长按到真关机 ⇒ 屏上停在「正在关机」** | ✅ 用户目视（断电后 e-ink 保留该帧） |
| 短按仍正常 | ✅ 208 ms ⇒ 锁屏；125/186/273 ms ⇒ 短按 |
| 面板实际收到的缓冲 = 竖排居中、**1:1 无损** | ✅ `self.screen.bb:writePNG` 导出的真值图 |

#### ✅ 终态帧验收 **PASS**（2026-10-27 22:48 真机，机器硬判据）

**场景**：纯 KOReader 开机（原厂进程一个都没有）→ 用户长按电源键**不放** → 设备硬切电。

**提交日志（`/user/ko_submit.log`，md5 `2f13556971293c083b507c48a01b162d`）**：

| 设备钟 | 笔 | 内容 |
|---|---|---|
| 22:47:51 | S#7 | `tag=shutdown_notice` 整屏闪刷 |
| 22:47:52 | S#8 | `tag=shutdown_final` 整屏闪刷 ← **第一次长按（松手了）** |
| 22:47:54 | S#9 | 撤除帧（用户松手 ⇒ PMIC 取消断电）|
| 22:48:11 | S#14 | `tag=shutdown_notice` ← **第二次长按（没松手）** |
| **22:48:12** | **S#15** | **`tag=shutdown_final` 整屏闪刷** |
| … | — | **此后无任何提交** ⇒ 设备断电 |
| 22:52:31 | S#1 | 编号重置 ⇒ 重启后的新会话 |

**验收器判定**（`tools/r7s_shutdown_accept.py`，退出码 **0 = PASS**）：
`tag=shutdown_final` 存在 ✓ / 整屏闪刷 ✓ / **它是断电前最后一笔** ✓ / 阶段1→终态间隔 1.066 s ✓
⇒ **PASS：终态「已关机」确实上过面板，且是断电前最后一帧。**

**同一次验收顺带量到的两个数**：

- **「重启 → 无人值守自动建链」= 21 s**（up=10 s 网卡+supplicant 起来，up=21 s 拿到 IP）
  ⇒ §0.0 的核心指标，在**纯 KOReader 产品路径**上的实测值。
  **2026-12-08 冷启动复现**（软重启 `sync; /sbin/reboot`，引导链 = 10-26 那版 wrapper）：
  wrapper 于 **up=6.34 s** 起来 → `up=16` 时 `ip=none` → **up=21 s 拿到 IP**
  ⇒ 与 2026-11-06 的基线**逐秒吻合**；同次 `qp=0 ko=1 own=koreader`、
  `boot_link_built=1`、`kills=0 heals=0`。
- **`sync` 修复在一次真的硬切电里生效**：13:20 那次意外的断电之后，
  终态那一行电源日志与镜像副本都还在 `/user` 上 ✓

#### ⭐ 2026-10-27 订正：**这台机器的内核没有软件关机能力**

「完整版（软件关机）」方案**不可实现**。三条互相独立的实测（2026-10-27 设备钟 05:00）：

| 机制 | 实测 | 结论 |
|---|---|---|
| busybox `poweroff` | **rc=0、无 stderr，但设备没关** | applet 只是调 `reboot(LINUX_REBOOT_CMD_POWER_OFF)`；**内核没有 poweroff handler** ⇒ applet 照样返回成功 |
| `echo off > /sys/power/state` | **rc=1**；该文件内容是 `freeze standby mem` | 内核支持的睡眠态**没有 `off`** ⇒ `pm_ops->poweroff` 不存在 |
| `echo 1 > /proc/sys/pm/poweroff` | 文件不存在 | 同上。**厂商自己的 `/opt/script/poweroff` 里这两行也是注释掉的**（它最后一行就是裸 `poweroff`） |

⇒ **唯一的关机途径 = PMIC 长按硬切电**（`pmu_powkey_off_time=0x1770` = 6000 ms）。
⇒ ⚠️⚠️ **这 6000 ms 从「按下」起算还是从「长按判定」起算，始终没有实测值** ——
   两种可能：按下起算 ⇒ 切电 ≈ **+6.0 s**；长按判定（+1.5 s）起算 ⇒ 切电 ≈ **+7.5 s**。
   ⇒ **时序设计必须按两种可能里最保守的那个来**（终态帧要在 +6.0 s 前跑完波形）。
⇒ ⇒ **不依赖任何时钟换算的硬事实**（2026-10-27 晚实测，两条互相独立）：
   · 终态帧上屏那一刻**设备还活着**（那一帧是它自己画上去的）⇒ **切电 > 按下 + 4.31 s**；
   · **按住 5.96 s（up=140.39 → 146.35）设备都没断电** ⇒ **切电 > 按下 + 5.96 s**；
   · ⇒ 终态帧（按下 +4.31 s）到切电的**余量 > 1.65 s** ✓
     （e-ink 波形 ~0.46 s，放得下）⇒ **两种可能都安全**
     ⇒ 精确值**不再卡设计**，只影响「终态帧还能不能再往后挪」。
⇒ ⇒ 想钉死它用 `tools/r7s_cut_watch.py`，但**必须贴着按下来取基准**
   （Mac 侧与设备 `up` 的锚点会被**挂起**与**设备墙钟跳变**污染，
   详见 handoff `2026-10-27-shutdown-copy-timing-v2-and-cut-delay-probe.md` §6）。
⇒ 自己发 poweroff 只会得到「**屏黑着、但设备还活着**」——比不做更糟
   （用户以为关机了，实际设备还开着、还占着电）。

⚠️ **附带踩到的坑：`os.execute` 会卡死 KOReader 主线程。**
`system()` 等的是管道 EOF，而命令里后台的 `sync`（`r7s_shutdown.sh` 的第一行）
持有那个管道 ⇒ KOReader 主线程一直等 ⇒ **release 事件没人处理、兜底定时器也不跑**
（2026-10-27 04:54 那次「长按 3 秒松手却没取消、屏黑着」就是这个原因；
当时 WiFi 的 SDIO 芯片还在刷 `sunxi-mmc sdc1: smc 2 p1 err, cmd 52, RTO`）。
⇒ **关机路径里不要用 `os.execute`。**

#### 现在的关机时序（唯一一条路，2026-10-27）

**装机版本 A —— 当前设备上跑的那版**（`SHUTDOWN_FINAL_STATE_DELAY_S = 1.0`）：

```
t = 0        按下（EV_KEY press）
t = 1500ms   EVIOCGKEY 判长按 ⇒ 判为「准备关机」
t = 2000ms   刷关机提示屏 + 点亮前光     （用户 2026-10-27 定的「按两秒就出画面」）
t = 2300ms   阶段1 上屏：「正在关机…」+「按住确认，松开取消」
t = 3200ms   **切到终态**：标题换成「已关机」、副标题撤掉      （实测 3.25 s）
t = 3700ms   终态波形跑完 ⇒ 屏上看得见「已关机」
t = 6000ms 或 7500ms   PMIC 硬切电（**两种可能，见上**）⇒ 前光随电消失 ⇒「熄灯 = 真关机」
松手（切电之前）⇒ PMIC 取消断电 ⇒ 撤掉提示、前光恢复、画面弹回 KOReader
```

**装机版本 B —— 2026-10-27 晚改完、待装机**（`SHUTDOWN_FINAL_STATE_DELAY_S = 2.0`）：
终态从 +3.2 s 挪到 **+4.1 s**（贴近切电时刻），文案同时改 ⇒ 见下面
「⭐ 2026-10-27 晚：关机文案与时序的第二版」。

- ⭐ **为什么要有「终态」这一步**（用户 2026-10-27 反馈）：e-ink **断电保留最后一帧**
  ⇒ 不换字的话，断电后屏上冻住的就是「正在关机…」—— 一件**已经结束**的事
  还在说「正在」，很奇怪。原厂那张 close.bmp 写的也是「已关机」。

- 原厂观感实测（用户）：「长按几秒之后直接就展示已关机（其实背光还亮着），
  等个大概两秒背光关闭了」⇒ 上面这个时序就是照它对齐的。
- ⚠️ **为什么没有「弹窗 + 点确定」**：这台机器唯一的断电途径是 PMIC 长按硬切电
  ⇒ 要弹窗就得松手去点 ⇒ **松手 = PMIC 取消切电** ⇒ 点了「确定」也没电可断。
  ⇒ **「继续按住 = 确认」本身就是唯一能真关机的确认方式**，
  提示屏副标题因此写「按住确认，松开取消」；标题选**状态**（「正在关机…」）
  而不是问句，因为断电后 e-ink 会保留这一帧，冻在屏上的字必须是状态。
- ⚠️ 菜单里的「Restart KOReader」**不会**重启 KOReader：`koreader-launch.sh` 是
  `exec` 进 reader.lua 且不循环，wrapper 外面也没有循环 ⇒ 点它会让 wrapper
  **把屏交还原厂**（混合态）。重载新代码只能用电源键重启整机。

#### ⭐ 2026-10-27 实测：**这个时序是画不出来的**（终态从未上过面板）

用户真机长按的取证（`/user/ko_submit.log` = 面板提交记录，**独立于 KOReader**）：

```
06:28:34.130 S#3  mode=0x420 wfm=32  xywh=106,1085,233,307  flash=false  ← 提示屏局部上屏
06:28:37.339 S#4  mode=0x80000004 wfm=4  xywh=0,0,1872,1404  flash=true  ← 全屏：「正在关机…」完整可见
06:28:38.107 S#5  mode=0x80000004 wfm=4  xywh=0,0,1872,1404  flash=true  ← 全屏：撤除
（没有第四条）                                                        ← 终态从未上屏
```

对照 KOReader 自己的日志：`06:28:38` 收到 **release**（用户按住 **5.58 s** 就松手了
⇒ PMIC 的 6.0 s 切电被取消 ⇒ **设备根本没断电**）。

⇒ **两个硬事实**：
1. **提示屏完整可见的时刻 = 按下后 2.89 s**（不是 2.0 s：`uimgr:show` 返回 ≠ 面板已刷完）；
2. **留给终态的窗口只有 0.71 s**（06:28:37.3 → 06:28:38.0），而终态排在「提示完成 + 2.0 s」
   ⇒ 回调到达时松手已把 `r7s_power_long` 置 false ⇒ **回调第一行就 return** ⇒ 一行日志都没写。

⇒ **结论**：上面的时序表（终态在 4000ms、5000ms 可见）在真机上**从来没成立过**。
⇒ 修法方向：终态必须**提前**到按下后 ~4 s 就开始画（留 2 s 余量），
且**不能等松手事件**。⇒ 详见 `docs/handoff/2026-10-27-shutdown-terminal-state-never-painted.md`。

#### ⚠️ 2026-10-27 通勤那次「人眼通过」**已作废**（同日晚复核）

修法（终态改 `setDirty` + `forceRePaint()`、日志改写 /tmp、延迟 2.0→1.0）装机后，
用户按满 **6 秒**长按：**屏上出现「已关机」** ⇒ **背光熄灭** ⇒ **设备从 LAN 上消失**。

⇒ 这三条**当时**被记成「终态帧确实上过面板」，但 **2026-10-27 晚复核证明不成立**：
**原厂 Qtopia 当时在前台**（两条独立铁证）：
1. `/user/Screenshot/20261027073301.png` = **原厂「设置」界面**，拍摄时刻落在那次
   KOReader 会话的中段（提交记录 07:33:00.951 之后 1 s 内）⇒ 那一刻屏上是原厂；
2. `/user/r7s_boot.log` 记着 `KOReader returned rc=137, handing over to factory`
   ⇒ **KOReader 在长按之前就已经被杀**，屏已交还原厂。

⇒ 所以用户看到的「已关机」是**原厂 `close.bmp` 那一张**（原厂同样是这三个字），
不是我们的终态帧 ⇒ **`forceRePaint` 修法至今没有拿到真机硬判据**。
⇒ 复核细节与重做方案：`docs/handoff/2026-10-27-commute-acceptance-invalidated-tag-redeploy.md`。
⚠️ 但**提交记录本身当时给不出硬判据**（设备上的 fb trace 还没加 `tag=` 字段）：
「阶段1 + 终态」（成功，相隔 ≈1.0 s）与「阶段1 + 松手撤除」（失败，相隔 0.77 s）
在 `ko_submit.log` 里**形状几乎一样** ⇒ **分不出成败**；
而且日志里的**空档 ≠ 掉电**（`S#` 编号每次 KOReader 启动都重置 ⇒ 掉电 / 只重启 KOReader / 空闲 三者分不出）。
⇒ 这正是后来给 trace 加 `tag=` 字段的理由（见下）。


⚠️ **配套取证纪律（2026-10-27 新增）**：
- **判「屏上到底显示了什么」只能看 `/user/ko_submit.log`**（面板实际收到的每次提交：
  区域 / 是否全刷 / `dt=` 耗时）—— KOReader 自己的日志可能骗人、可能丢。
- ⭐ **介质是健康的 ——「SD 卡在坏 / 会把文件挖空」已被推翻**（2026-10-27 三次订正，见 §13.C）：
  `/user` 在 **eMMC**（`mmcblk0p1`）上 ⇒ dmesg 里 `mmcblk0` 的 error/timeout/fail = **0 行**、追加写一行 **0.00 s**；
  `sunxi-mmc sdc1 ... RTO` 是 **WiFi 的 SDIO 芯片**在刷（`cmd 52` = SDIO 的 IO_RW；eMMC 走 CMD17/24/25，根本不发 52）
  ⇒ **与 `/user` 无关**。
  ⇒ 那些 NUL 空洞的成因 = **ext4 延迟分配 + 掉电**，**不是介质坏**
  ⇒ **对策是断电前 `sync`**（已实现，且在一次真断电里验证过）
  ⇒ ⛔ **本机没有外置 TF 卡**（`/proc/partitions` 只有 `mmcblk0*`）⇒
    「**备份也在坏卡上、优先级高于关机细节**」「**取证要抢存**」这两条推论**作废**
    （`overlay.bak.img` 512 MB 备份在 eMMC 上，没有介质风险）。
  ⚠️ 仍然成立的那半句：**dmesg 环形缓冲区确实会被 sdc1 的 RTO 行挤掉 ⇒ dmesg 的计数/时间戳会失真**
  （但那是**丢日志**，不是**文件内容被挖空**）。
- **松手 = 取消**：2026-10-27 真机三连测（按住 2.6 / 4.0 / 4.8 秒），
  `tools/r7s_evcap.lua` 抓到的原始事件流里 **release 事件都正常送达**
  （`EV_KEY code=116 value=0`），KOReader 侧都正确撤掉了提示。
- ⚠️ 若切电时刻我们**还活着** ⇒ 说明松手事件我们没收到 ⇒ 有安全网：
  判定长按后 5.0 s（绝对 6.5 s）撤掉提示、恢复前光，**不在屏上留「正在关机」**。

#### ⭐ 提交记录里的 `tag=` 字段（2026-10-27 追加）：让日志自己说清哪一笔是终态

关机序列里有**两次全屏闪刷** —— 阶段1「正在关机…」提示屏、终态「已关机」——
在 `ko_submit.log` 里**完全一样**（同样 `xywh=0,0,1872,1404 flash=true nomerge=true`）
⇒ **数次数判不了**（06:28 那次**失败**的运行里同样是两笔：阶段1 + 松手撤除），
⇒ **看时序也判不了**（那两笔相隔 0.77 s，与预期的 ≈1.0 s 区分不开）。

⇒ 显示层 trace 多写一个字段 `tag=`（**我们自己打的补丁**，`fb_sunxi.device.lua`）：
`shutdown_notice`（阶段1）/ `shutdown_final`（终态）。
上层在 `forceRePaint()` 前后调 `setTraceTag()` —— 而 `forceRePaint` 是**同步**的
（`UIManager:forceRePaint` → `_repaint()` → paint → `refresh_methods[...]` → 驱动提交）
⇒ 框住的正是那几笔提交，**零额外卡写**（trace 本来每次提交都写）。

⇒ 判定：`grep shutdown_final /user/ko_submit.log`；
或直接跑 `tools/r7s_shutdown_accept.py`（自动判 5 条：存在性 / 整屏闪刷 /
是不是断电前**本次会话的最后一笔** / 阶段1→终态间隔 ≈1 s / 掉电旁证）。

#### ⚠️ 设备墙钟**会跳** ⇒ 提交日志里的时间戳不能当绝对时间（2026-10-27 实测）

- 同一天内设备钟先比 Mac **快 8 小时**，之后又自己校正回来（设备 `17:04:41` ↔ Mac `09:04:41`；
  再后来设备 `09:22:33` ↔ Mac `09:22`）⇒ 时钟来源不可信、且**跳变方向不固定**。
- `ko_submit.log` 的 epoch 来自 `gettimeofday` ⇒ **同样会跟着跳**。
  实测提交日志里出现过**一次 +28800 s（8 小时）的跳变**，还有一次几十秒级的回拨。
- ⇒ **判因果只能用三种东西**：
  1. **文件顺序**（append-only ⇒ 顺序即因果，最可靠）；
  2. **同一段内的相对间隔**（跳变一般发生在段与段之间）；
  3. `/proc/uptime`（单调 ⇒ 唯一免疫时钟跳变的时基）。
- ⇒ **别拿「墙钟对不上」当「没发生」**（本项目已经吃过一次亏：§6.1 的验收就是这么错的）。

#### ⭐ 厂商的关机链在**内核/udev 层**，不看 release ⇒ 「松手=取消」会被它绕过

2026-10-27 10:41 真机实测（带 `tag=` 的 fb 首次拿到硬判据）时挖出来的：

```
udev: ACTION=="change", KERNEL=="zlspower"  →  /opt/script/power_button
    if [ "$POWERKEY" == "long" ]; then
            /opt/script/poweroffnotifier 1 ; exit 0        ← ★ 走这条就出去了
    fi
    ...
    [ -f /tmp/ignorepowerbutton ] && exit 0               ← 闸门在 long 分支「之后」
/opt/script/poweroffnotifier 1:
    echo "/opt/script/poweroffnotifier 1" > /tmp/poweroffnotifier
    /opt/script/msgnotifier "poweroff()"      ×2   →  qpe 收到 → 画 close.bmp → 关机
```

⇒ **四个必须记住的后果**：

1. **输入是 `zlspower` 这个内核节点，不是 `/dev/input/event0`**
   ⇒ 抓 `event0`（`R7S_GRAB_INPUT=1`）**挡不住厂商链**；
   ⇒ 我们 KOReader 侧看到的 press/release 与厂商链**互不相干**。
2. **`POWERKEY=long` 不看松手** ⇒ **用户松手了，机器照样被原厂关掉**
   （2026-10-27 10:41 实测：用户约 4.5 s 松手，我们撤了提示、刷回 KOReader 界面，
   设备仍被原厂切电）⇒ 我们写在 `r7s-shutdown.lua` 里的
   「松手 ⇒ PMIC 取消断电 ⇒ 设备还活着」**只在 qpe 不在跑时成立**。
3. **`/tmp/ignorepowerbutton` 是我们 guard 建的闸门**（用途：防原厂挂起、保证链路不断），
   但它在 `power_button` 里位于 `POWERKEY=long` 分支**之后**
   ⇒ **它拦得住「挂起」，拦不住「关机」** ⇒ 不要以为有这个文件就等于「原厂不会动」。
4. **真正的关机动作在 qpe 手里**（`msgnotifier "poweroff()"` → qpe 画 `close.bmp` 并关机）
   ⇒ 想让**屏上留的是我们自己的「已关机」**，必须让 qpe 画不出来
   （`stop-painters` 冻住绘制进程；**注意别用 `stop-qpe`/`stop-ui`，那会拆链**，
   见 `build/r7s/koreader-port/r7s_ko_switch.sh` 的注释）。

⇒ ★ **所以「两个系统抢 fb」这个说法要精确化**：
抢的**不是 fb0（fb0 是死路，见 §6）**，而是 **disp 图层** + **断电决定权**：
qpe 每 ~60 s 会把整个原厂界面重刷一帧提交给 disp ⇒ 会盖掉 KOReader 的画面。

#### ⭐ 「松手能不能取消」**取决于 qpe 在不在场**（2026-10-27 两组对照实测）

| 配置 | 现象 | 证据 |
|---|---|---|
| **qpe 活着**（10:41 那次） | 用户约 4.5 s **松手了，设备照样被关掉**；屏上留的是 KOReader 界面 | 厂商 udev 链切电（上一节） |
| **qpe 不在**（11:0x 那次，本次开机走 koreader 分支 ⇒ 原厂没起来） | 用户松手 ⇒ **设备没关**、`uptime` 连续、UI 恢复 ⇒ **「松手=取消」按设计生效** | 提交日志 `S#5 notice → S#6 final → S#7 撤除`，之后设备仍在画 |

⇒ ⇒ **「松手 ⇒ PMIC 取消断电 ⇒ 设备还活着」这条语义，只在 qpe 不在场时成立。**
⇒ ⇒ **任何会让 qpe 复活的动作都会破坏它** —— 最常见的就是
**「重启 KOReader」**：wrapper 的交接分支会 `exec` 原厂 startqpe（见 handoff §7.1）。
⇒ ⇒ 所以：**验收断电那一项之前，先确认 `ps` 里没有 qpe / qpeentry / qpeservice。**

#### ⭐ 2026-10-27 晚：**原厂也没有更好的断电机制可抄**（用户反问「原厂是怎么处理的？不能参考下吗？」）

按用户的反问，把原厂的关机链**又读了一遍设备上的原文**（只读，不改）：

| 机制 | 原厂自己的做法 | 实测 |
|---|---|---|
| `/opt/script/poweroff` | 杀 bookreader/webbrowser/mplayer → `killqpe` → `doclear` → `hwclock -w` → `autostart on` → `echo 1 > /dev/fb0` → **裸 `poweroff`** | 脚本里 `echo 1 > /proc/sys/pm/poweroff` 与 `echo "off" > /sys/power/state` **两行是厂商自己注释掉的** ⇒ 厂商早就知道这两条路不通；末尾裸 `poweroff` 是 **busybox applet** ⇒ 调 `reboot(RB_POWER_OFF)` ⇒ **内核无 handler ⇒ 空操作**（实测 rc=0、屏黑着、设备还活着） |
| `/sys/power/state` | —— | 内容只有 `freeze standby mem` ⇒ **没有 `off`** |
| PMU sysfs | —— | `/sys/devices/platform/pmu/` 下只有通用的 `power/`（runtime PM），**没有任何「触发断电」的节点** ⇒ 用户态**无法**命令 PMIC 断电 |

⇒ **断电只能由 PMIC 在长按到点后自己做；用户态没有任何办法把「已关机」变成「真的断电了」。**
⇒ 原厂的 `close.bmp`（写的是「已关机」）同样是在 **PMIC 切电之前 ~4 s** 画出来的
⇒ **原厂也有同一个毛病**：「已关机」早于真断电。
⇒ 而且原厂**更糟**：它的 `poweroff` 脚本**先把 qpe 杀了** ⇒ 万一用户早松手，
屏上留着一张「已关机」的死画面，而设备其实还活着（原厂**没有「撤回」这一步**）。
⇒ ⇒ 我们比原厂好的地方**正是「松手就撤回」**（诚实地回到 KOReader 界面）。
⇒ ⇒ **值得借鉴的只有「画面不撤回」—— 而那恰恰是要避免的失败模式 ⇒ 不抄。**

#### ⭐ 2026-10-27 晚：关机文案与时序的第二版（改完，**待装机 + 待真机复验**）

**用户问题**：「按下电源键大概 4 秒的时候会展示已关机，但是此时松手又会展示到 koreader 界面，
我再次长按等了会儿才关机，是不是展示『已关机』之后 能保证关机松手不打断？」

**答案：不能。** PMIC 的切电定时器**会被松手取消**（§9c 一直在说的「松手=取消」），
原厂也一样（上一节）。⇒ **「已关机」那三个字出现 ≠ 断电已提交。**

⇒ 这一版改的是**两件事**（`build/r7s/koreader-port/r7s-shutdown.lua` + `device-r7s.lua`）：

1. **文案**：把「断电的判据」和「松手的后果」直接写在屏上。
   - 阶段1（+2.3 s）：标题「正在关机…」+ 副标题**单行 10 字**
     「**按住至熄屏 · 松开取消**」
     ⇒ 原来那句「按住确认，松开取消」只说了「按住」，没说「**按住到什么时候**」；
     ⇒ ⚠️ 第一版写的是**两行 21 字**（「请继续按住 · 屏幕熄灭即关机」/「松开则取消关机」），
       用户看真机后判定「**太长了**」⇒ 压成一行 10 字（判据与后果都还在）。
   - 终态（+4.1 s）：标题「已关机」+ **副标题保留**「即将断电 · 请勿松手」
     ⇒ 终态帧恰恰是**最容易让人松手**的一帧（它写着「已关机」），
       而它出现时 PMIC **还没切电** ⇒ 这一帧必须**继续说「别松手」**。
2. **时序**：`SHUTDOWN_FINAL_STATE_DELAY_S` 1.0 → **2.0**
   ⇒ 终态从 +3.2 s 挪到 **+4.1 s**，把「已关机但设备还活着」的窗口从 ~4.2 s 缩到 ~3.2 s
   ⇒ 取 2.0 这个**保守值**：切电若真是 +6.0 s（按下起算）也还剩 **1.4 s** 余量跑完波形；
   实测「按下 → 切电」之后可以再收紧（`tools/r7s_cut_watch.py`）。

⚠️ **2026-10-27 晚：这两处已装机并复验通过**（设备端 `device.lua`=`ec861318…`、
`shutdown.lua`=`a51b8895…`；旧版存 `.r7sprev`）。
**验收器 `tools/r7s_shutdown_accept.py` 退出码 0（PASS）**：
`tag=shutdown_final`（S#12 @ 00:58:51.022）存在 ✓ / 整屏闪刷 ✓ /
**是断电前最后一笔** ✓ / 阶段1→终态间隔 **2.081 s**（预期 2.1）✓
⇒ **新时序确实生效**（旧版是 1.066 s）。
⚠️ 同一次复验**顺带发现一个真 bug**，见下一节。

#### ⚠️ 2026-10-27 晚实测：三个定时任务会「串轮」（**已修**）

上一轮长按排下的定时任务，到期时刻可能落在**下一轮**长按之后
（用户连按、或上一轮提前松手又按）⇒ 而三个回调原来只看 `r7s_power_long`
（一个**布尔**）⇒ **上一轮的任务会把下一轮的提示屏撤掉**。

**实测现场**（`/user/ko_r7s.log`，2026-10-28 00:58 那两分钟，用户连按了四轮）：

| 轮次 | 按下 up= | 判长按 up= | 提示屏 up= | 之后发生了什么 |
|---|---|---|---|---|
| A | 135.63 | 137.14 | 137.83 | 139.13 用户松手 ⇒ 撤除 ✓ |
| B | **140.39** | 141.90 | 142.48 | **144.14 —— A 轮排的「安全网」把 B 轮的提示屏撤了**（B 才按了 3.75 s）⇒ 146.35 用户松手 |
| C | 150.52 | 152.03 | 152.61 | 155.52 松手 ⇒ 撤除 |
| D | 159.41 | 160.92 | 161.50 | 终态 163.57 ⇒ **断电** ✓（验收 PASS 就是这一轮） |

⇒ B 轮的现象：**用户还按着，屏上的关机提示却自己消失了** ——
那不是「松手取消」，是**上一轮的安全网**误伤。
⇒ **修法**：加一个**按压序号** `self.r7s_power_seq`（每次按下 +1），
三个回调（提示屏 / 终态 / 安全网）第一件事就是核对序号，**不是这一轮的直接丢弃**。
⇒ 顺带得到一条**硬数据**：B 轮**按住 5.96 s（140.39 → 146.35）设备都没断电**
⇒ **切电时刻 > 按下 + 5.96 s**（这是切电时延实测的两个来源之一）。

#### ⭐⭐ 2026-10-27 晚：**切电时延定案**（v2 复验 PASS，设备钟 2026-10-28 04:38 真机）

前面说「切电时延始终没有实测值」—— **本节把它钉死了**。

**实测条件**：纯 KOReader 开机（`ps` 无 qpe）、`device.lua`=`10a41848…`（v2）、
`shutdown.lua`=`a29937e1…`、`framebuffer_sunxi.lua`=`1441eda2…`（带 `tag=`）。
Mac 侧先起 `tools/r7s_cut_watch.py`（**锚点取设备 `/proc/uptime`** = 单调时钟，免疫墙钟跳变），
用户长按电源键**不松手**直到熄屏 ⇒ PMIC 硬切电 ⇒ 探活记录设备消失的时刻。

**设备侧**（`/user/ko_r7s.log`，`up=` 是单调时钟）：

```
04:38:53 up=11878.00  电源键：按下（起监视器）
04:38:54 up=11879.51  按住 1508 ms 且仍按着 ⇒ 判为长按 ⇒ 准备关机序列
04:38:55 up=11880.09  关机提示屏「正在关机…」已 forceRePaint 上屏
04:38:57 up=11882.12  关机提示已切成终态「已关机」
04:38:57 up=11882.18  终态已 forceRePaint 上屏（断电后屏上保留这一帧）
（此后无任何记录 ⇒ 设备断电）
```

**探针侧**：`最后一次连得上 20:38:29 / 失败连段起点 20:38:30`，
`transient_failures=0`（**没有假失败**）⇒ 切电时刻 `up = 11883.40 … 11883.91`

⇒ ★ **「按下 → 切电」= 5.40 … 5.91 s**（从 KOReader 检测到「按下」起算）

⇒ ⇒ **定案：`pmu_powkey_off_time = 0x1770 = 6000 ms` 是从「物理按下」起算的**，
**不是**从「长按判定」（+1.5 s）起算 ⇒ **「+7.5 s」那个可能被推翻**。
⇒ ⇒ 差值 6000 − (5400…5900) = **0.1 … 0.6 s** = **KOReader 检测到「按下」比物理按下晚的时间**
（事件投递 + 处理延迟）⇒ 这也是「设备日志里的 `up=` 不是物理时基」的量化。

⇒ ⇒ **余量订正**（比之前推算的紧）：

| 量 | 值（相对 KOReader 检测到的按下） |
|---|---|
| 终态帧上屏 | **+4.18 s** |
| e-ink 波形跑完（+0.46 s） | **+4.64 s** |
| PMIC 硬切电 | **+5.40 … 5.91 s**（物理 +6.0 s） |
| **波形跑完 → 切电的余量** | **0.76 … 1.27 s** |

⚠️ handoff 里写的「余量 > 1.65 s」是**基于推算下界**（切电 > 按下+5.96 s），**实测比它紧**。
⇒ ⇒ **`SHUTDOWN_FINAL_STATE_DELAY_S = 2.0` 正好在甜点上，别动**：
   再加到 2.5 ⇒ 余量掉到 0.26…0.77 s ⇒ **赌不得**；
   降到 1.5 ⇒ 「已关机」早到 +3.7 s ⇒ 用户更容易误判「已经关了」而松手 ⇒ 反而更常被取消。

⇒ **验收器退出码 0（PASS）**：`tag=shutdown_final`（S#25 @ 04:38:57.619）存在 ✓ / 整屏闪刷 ✓ /
**是断电前最后一笔** ✓ / 阶段1→终态间隔 **2.084 s**（预期 2.1）✓ / 之后才是新会话 S#1 ✓
⇒ ⇒ **v2 的新文案与新时序，真机验收通过**（v1 那次是 01:20 跑的、**不是 v2**）。

#### ⭐ 2026-10-27 晚踩到：**「设备失联」的第一嫌疑应是「我这边链路断了」，不是「设备关机了」**

现场：Mac 侧 `nc` / `ping` / MAC 扫描全部找不到设备（ARP `(incomplete)`、`Errno 64 Host is down`），
初判「设备被长按关掉了」—— **错**。设备侧三条互相独立的反证：

| 证据 | 值 | 说明 |
|---|---|---|
| `/user/r7s_boot.log` | 01:21:01 之后**没有新的 `wrapper start`** | **没重启** |
| `/proc/uptime` | 连续 11444 s | **没挂起**（uptime 含挂起时间） |
| `/user/r7s_net.status` | `heals=0 kills=0 pfail=0s carrier=1` | **链路一次都没坏** |
| `/user/r7s_idle.log` | 每 ~304 s 一条 `alive`，04:03→04:28 一次没断 | 设备一直在跑 |

⇒ 失联只发生在 **Mac 侧**（Mac 侧原因**未定位**，但设备侧已被排除）；
同一时段设备也**换了 AP**（BSSID `38:d5:47:…` → `a8:5e:45:…`，SSID 不变），Mac 现在在 `<HOME_SSID>_5G`
（设备只能上 2.4 GHz 的 `<HOME_SSID>`，见 §2.6）。

⇒ ⇒ **判「设备真的关了」之前必须先查设备侧三样**：
   ① `r7s_boot.log` 有没有新的 `wrapper start`；② `uptime` 是否连续；③ `r7s_net.status` 的 `heals=` 是否为 0。
   ⇒ **三条都指向「还活着」⇒ 就是我这边链路断了。**
⇒ ⇒ 反向用法：**用户按键没被设备收到时，设备侧日志会一片空白**
   （这次 `/tmp/ko_r7s.log` 03:12 之后一条新记录都没有）⇒ **靠它排除了「长按其实发生过」**。

#### 取证：dump 开关（`/user/r7s_dump_shutdown`）

文件存在 ⇒ 每次刷新都把缓冲导成 PNG。
**同时写 `/tmp`（快）和 `/user`（持久）** —— 只有 `/user` 那份能活过断电。

⚠️ **`UIManager:close` 只是排队一次刷新**（真正画进 bb 是下一次 UI tick）
⇒ 紧跟着 close 就 dump，拿到的仍是**旧画面** ⇒ dump 必须**延后**（本次用 `scheduleIn(1.0, …)`）。

#### 布局教训：按固定比例摆三个元素会**整体偏上**

最初用 `icon_cy = 0.34h` / `title_y = 0.50h` / `hint_y = 0.58h` 三个固定比例 ⇒
内容块整体偏上、下面空出一大截 ⇒ **用户看着像「只画了上半部分」**。
⇒ 改成**先量出每一块的实际高度，再把整块（图标 + 标题 + 副标题）作为一组居中**。
（照片是斜拍且有透视，**几何不能靠照片反推** —— 这次是靠缓冲真值 + 用户目视定位的。）

### KOReader 设置里的「R7s 调试模式」开关（2026-10-26）

注入点 = **包住 `MenuSorter:mergeAndSort`**（这版 KOReader 没有 `menu_manager.lua`；「设置」组的 id 列表在 `frontend/ui/elements/filemanager_menu_order.lua` 的 `order.setting`，**不在列表里的条目是孤儿、不会显示** ⇒ 必须同时改 order 表；`setUpdateItemTable` 每次开菜单都调 mergeAndSort ⇒ 要去重）。
文件：`patches/2-r7s-settings.lua`（userpatch）+ `frontend/device/r7s/debug.lua`（实现）。

**开关管三件事**（2026-10-26 用户选定）：

| # | 做什么 | 落点 |
|---|---|---|
| 1 | **阻止原厂锁屏挂起** | 写 `/user/r7s_keepawake = debug` ⇒ guard 一直维护闸门 `/tmp/ignorepowerbutton` ⇒ 厂商 `/opt/script/gotosleep_suspend` 第 3 行 `[ -f /tmp/ignorepowerbutton ] && exit 0` ⇒ **原厂永不挂起 ⇒ 网络不会被挂起切断** |
| 2 | **后台网络守护不退出、不真锁网** | 删 `/user/r7s_net_coexist_off` ⇒ guard 留在 `coexist`（不强制 `solo` 独占锁死链路） |
| 3 | **KOReader 侧输出更详细的日志** | 写 `/user/r7s_debug_verbose` ⇒ 端口的 `r7s_log_verbose()` 开始输出屏幕几何 / 窗口栈 / 电源键事件 / wlan0 carrier+IP |

关闭时：keepawake 恢复成备份值（默认 `ac`），两个标记文件都删掉。

⚠️ **`debug` 档与 `always` 档只差一件事：不设 6h 自毁**（guard v6.14）。`always`（空/其它内容）是给临时手动用的，必须会自己消失；`debug` 由 KOReader 里的显式开关控制、由人自己关。
⚠️ **生效有 5~10 秒时延**（guard 主循环每轮读一次）；`ac` 档还有 20 秒的 `AC_OFF_HOLD` 去抖 ⇒ 最坏约 30 秒。

### 日志里的 `up=` 是**挂起时钟**（2026-10-26 加）

端口日志 `/tmp/ko_r7s.log`（持久副本 `/user/ko_r7s.log`）的**每一行**都带 `up=<秒>`（`/proc/uptime`）。
`os.date()` 是墙钟，`/proc/uptime` 是**挂起时钟**（含挂起期间流逝的时间）⇒
**设备被整机挂起时，日志会出现「墙钟没跳、`up` 跳了一大截」的时间空洞** ⇒
「这次是挂起还是重启」一眼可见，不必再翻 dmesg。

### 端口代码不许碰全局 `UIManager`

- `reader.lua:196` 是 `local UIManager = require("ui/uimanager")` ⇒ **全局根本没有 `UIManager`**；
- `generic/device.lua:1005` 的 `UIManager = uimgr` 赋的是**它自己模块的 local**，别的模块看不见。

⇒ 只能用 `setEventHandlers(uimgr)` 传进来的 `uimgr`（并存进 `self.r7s_uimgr`）；**也不能**在该处 `require("ui/uimanager")`（循环 require）。
⇒ 踩过：`attempt to index global 'UIManager' (a nil value)` ⇒ KOReader 直接起不来。

### ⛔ 原厂自动锁屏 = 整机挂起 = **生命通道断**（2026-10-25 / 2026-10-26 两次实测）

- 原厂 `/opt/image/opt/Qtopia/bin/autolockscreen`（`/opt/image/opt/Qtopia/home/Settings/autolockkey.conf` = **`used=1` / `[global] length=5`** ⇒ **5 分钟**，旧记录写 15 是错的）+ `screenlock`；`qpe.conf` `[Screensaver] Interval = 300`。
- `Security.conf` 的 `[Passcode]` 为空 ⇒ **原厂没有密码**。
- 原厂锁屏后按电源键能醒（用户 2026-10-25 确认）。
- ⛔ **但它会把整机挂起**（`/opt/script/alarm_suspend` → 写 `/sys/power/state`）⇒ **WiFi 断 ⇒ telnet 断**。见 §13.A 与 §13.E。

⇒ **「KOReader 期间看不见原厂锁屏、所以不是 bug」这个判断是错的** —— 危险不在显示，在**交还显示的那一刻**：
原厂界面一回来，空闲计时**早就越线**（屏在 KOReader 上停了几小时）⇒ 恢复瞬间立刻判超时 ⇒ **20 秒内**锁屏 + 挂起 ⇒ 设备失联。
⇒ 所以**「KOReader → 原厂」这个交接动作目前等于主动掐掉生命通道**。

## 10. KOReader 移植要点

**镜像与内核错位**：设备装的是 **KOReader `v2026.07.1` 的 kindle 官方包**（`/user/koreader/frontend/device/kindle/`：`powerd.lua` / `event_map_kindle4.lua` / `mockrtc.lua`；还有 `fbink`、`dropbear`、kindle 版 `sysfs_light.lua`）。
**ABI 层对得上**（设备是 armel **软浮点**，kindle 包同样软浮点 ⇒ LuaJIT FFI 能跑；kobo 的 armhf 包不行，浮点全错且不崩 —— **这是选 kindle 包而不是 kobo 包的唯一原因**）；
**但硬件/内核接口层对不上**（kindle 的按键映射、电源管理、背光、framebuffer 路径全是 kindle 假设，sun8iw15p1 上没有对应实现）⇒ 必须自建 `frontend/device/r7s/` 端口（`device.lua`）并改 `framebuffer_sunxi.lua`（它原本只放行 `isKobo()`）。
⇒ **每次涉及硬件能力都要重新确认，别默认 kindle 的东西能用**：背光 kindle 的 `sysfs_light` 无效；触屏 `BTN_TOUCH` 存在但 kindle 那套 `ABS_X`/`ABS_Y` 假设不成立；休眠/唤醒 kindle 的 `powerd` 走 `/sys/devices/system/power` 之类，本机是 sunxi 的 `xt_idletimer`/`auto_suspend`，**未验证**。

| 要点 | 说明 |
|---|---|
| **软浮点 ABI** | 必须用 **kindle 官方包**，kobo(armhf) 包的浮点全错且不崩溃。验证 `ffi.abi("hardfp") == false` |
| **probeDevice 认不出** | 靠特征文件匹配，R7s 都不匹配 → 自建端口 + 判据 `/dev/disp` + `sun8i` |
| **sunxi 后端有闸门** | `framebuffer_sunxi.lua:302` 只放行 `isKobo()`，必须补 `or isR7s()` |
| **fb0 是恒零诱饵** | **不写 fb0**，画面走 ION buffer + disp layer（`layer_id=1`, `y8_fd`）。抓 fb0 是死路 —— 见 §6 |
| **方向 = 横屏画布 + 预转内容，不是 `boot_rota`** | 驱动画布是 1872×1404；喂竖屏缓冲会被**转置**（`物理x = 缓冲y`、`物理y = 1872 − 缓冲x`，两点实测吻合）。解法：`_vinfo.rotate = FB_ROTATE_CW`（fixup 走奇数分支 → 1872×1404）+ `bb:setRotation(1)`（逻辑画布仍 1404×1872）。`g2d_rota` 实测**无效**：0 与 270 屏上完全一致 |
| **`468` 是裁切，不是残影** | `1872−1404=468`：竖屏缓冲比横屏画布长 468 行，**永远不上屏**。早期把它当「图层没铺满/残影」是误判；改横屏缓冲后消失 |
| **面板物理是 1872×1404（横）** | 三条独立证据：`fb0/virtual_size=1872,2808`（2808=2×1404，stride 7488=1872×4）；DT `eink_height=0x57C`=1404；触摸 `ABS_MT_POSITION_X` max=1872 / `Y` max=1404。内核日志自证：`[DISP] copy_8bpp_to_img ... h=1404,w=1872` |
| **用缓冲真值判定，不要看照片猜** | `bb:writePNG()` + gzip + telnet hex 回传，MD5 可验证（实测逐字节一致）。有真值就别用肉眼测量替代 |
| **`g2d_rota` 是顺时针角度** | `g2d_rota=270` 表示内容在面板上逆时针转 90°。别用「角落→rota」对照表推理 |
| **触摸映射后还有第二段旋转** | `r7sTouchAdjust` 已把坐标送到 UI 逻辑坐标（四方向都验证过是 `getPhysicalCoordinates` 的精确逆），但 `GestureDetector:adjustGesCoordinate` 会按 `getTouchRotation()` **再转一次**。默认实现返回 `cur_rotation_mode`，于是竖屏（mode=0）是空操作、横屏偏 90° ⇒ **端口必须覆盖 `getTouchRotation` 恒返回 `DEVICE_ROTATED_UPRIGHT`**。这是「竖屏好使、横屏全错」这类症状的通用成因 |
| **KOReader WiFi：别用 KOReader 开关管链路** | 链路归 `/user/r7s_net_guard.sh`（唯一 owner）；端口通过上游设计好的注入点 `Device:initNetworkManager()` 接上自己的后端（`frontend/device/r7s/network.lua`），**上游的 WiFi 连接页只被换成「看状态 + 切网」**，不提供「关网卡」（`hasWifiToggle = yes` 是**故意**留的：它保留设置里的入口，`hasSeamlessWifiToggle = no` 才是不许切换的那一位）。⚠️ 2026-10-29 订正：本行旧版写「端口暂不设 initNetworkManager / hasWifiToggle=yes 是误导」——**已过期**，端口早就实现了后端 |
| ⛔ **KOReader 判「有没有外网」= 阻塞式 DNS 探测（上游通用实现，Kindle 同样中招）** | 上游 `NetworkMgr:isOnline()` → `canResolveHostnames()` → `socket.dns.toip("dns.msftncsi.com")`。⚠️ **2026-10-29 晚间订正**：域名**拼写是对的**（设备与 Mac 均解析到 `131.107.255.255`；上游 master 第 354 行同款）——早前「拼错成 `dns.msckncsi.com` ⇒ 国内全 NXDOMAIN」的结论来自**一次陈旧 CDN 抓取**，**已作废**。真正的病在**形状**：它跑在 UI 线程上、**无超时、无缓存**，而本机 `/etc/resolv.conf` 只有**一个** nameserver（热点网关 `192.168.2.195`）⇒ glibc 2.13 默认 `timeout:5 attempts:2` ⇒ **一次失败探测就是 ~10 s 冻结**，随后判「离线」（2026-10-29 事故：21:27:49→21:28:10 的 21 s 空洞 + `WARN [WeRead] network unavailable`）。⇒ **端口后端自己实现 `isOnline`**（字面 IP 的 TCP 探测，**不做域名解析**；:53/:443 混合目标 + 每目标 1.5 s + 总预算 2 s + 10 s 缓存）—— 真机实测 `is_online=true in 0s`。⚠️ **2026-11-10 定案**：上游 issue #16328（`koreader/koreader#16328`）开到 **11 天零评论** ⇒ **我们不再顶**，按 `notes/2026-10-29-worklog-upstream-issue-drafts.md` §5.4 预案**结论落回本表**；本机已由端口后端完全绕开，不受上游实现影响 |
| ⛔ **KOReader 崩了 ≠ 卡死：会交还原厂** | `reader.lua` 的主 chunk 没有 xpcall ⇒ **任何未捕获的 Lua 错误都会杀掉 KOReader** ⇒ e-ink 保留最后一帧（看着像卡死）⇒ 引导 wrapper 交还原厂 ⇒ Qtopia 起来 ⇒ `wifidevicecontroller` 回台面（§0.1 的风险面）。**「屏上还有画面」不代表进程活着**（判据看 `/proc/<pid>/stat` 的 state） |
| ⛔ **「还没绘制过的按钮」被点 ⇒ KOReader 崩**（上游 11-09 已修） | `button.lua:_doFeedbackHighlight()` 直接读 `self[1].dimen.x`，而 `self[1].dimen`（框架的**位置**）**只有画过一次才有**；命中范围用的却是 `self.dimen`（init 时就有）⇒ **没画过的按钮也能被点中** ⇒ `attempt to index field 'dimen'` ⇒ 崩。上游自己的 `Button:refresh()` 有同一处的 nil 检查，`_doFeedbackHighlight()` 没有 ⇒ 内部不一致；2026-10-29 读 upstream master 仍未修 ⇒ **11-09 已合入 master**（PR #16327，hius07 合，CI 14 项全绿，merge commit `739291bf`；#16288 随之自动关闭）。触发路径：**插件在响应触摸时弹对话框，同一个手势继续派发落到那个按钮上**（2026-10-29 微信读书实测）。⇒ 端口用 `patches/2-r7s-ui-guard.lua` 兜底（跳过反馈高亮，按钮照常可用）。**证据**：出事时该文件 md5 `dc4916f2…` 与官方包逐字节一致 ⇒ **我们没改过它** ⇒ 这是上游 bug，不是适配 bug。⚠️ **升级 KOReader 时要重验这个补丁是否还需要**（上游已于 11-09 补上 nil 检查 ⇒ 换到含该修复的包后，本 userpatch 与源码补丁**都成冗余**；**但设备现在跑的是 v2026.07.1 官方包，不含该修复 ⇒ 两份都还得留**）。**2026-10-29 更新**：已给上游提修复 PR **#16327**（两处守卫 + 回归测试）并**在真机上单独验证通过** —— 设备现在直接跑**上游那份补丁**：`frontend/ui/widget/button.lua` = `4d2a1192…`（v2026.07.1 官方原版 + 上游那两处守卫；官方原版备份 `button.lua.bak-20261029-pristine` = `dc4916f2…`）。停用我们的 userpatch 后，受控离线 + 插件弹框场景**不再崩** ⇒ userpatch 已降级为**版本无关兜底**（KOReader 升级会覆盖源码补丁，userpatch 不会）。**2026-11-10 复核**：上游 PR #16327 已于 11-09 合入 master；设备仍是 v2026.07.1 官方包（`button.lua` md5 `4d2a1192…` = 官方原版 + 那两处守卫，`button.lua.bak-20261029-pristine` = `dc4916f2…`）⇒ **源码补丁与 userpatch 都还得留**，直到换到含该修复的包 |
| **「假装离线」的受控开关** | `/user/r7s_force_offline` 里写**秒数** ⇒ 端口从第一次看到它起按该时长回答「离线」（**完全不碰射频** ⇒ telnet 与 guard 全程正常），之后自动忽略（防「忘了删 ⇒ 设备永远离线」）。用途：**插件的离线分支只能靠「离线」到达**，而这台设备上「离线」= 断 `wlan0` = 断唯一命令通道（§0.1），范围内通常只有一个 AP ⇒ 真断网不能用来做测试。端口会记一行 `forced-offline lever engaged for 1800s` |
| **`bb:writePNG()` 前需 `require("ffi/loadlib")`** | 否则 `ffi/png.lua` 在刷屏**之前**抛错，白跑一趟。且 dump 要放在 `refreshFull` 之后并 `pcall` |
| **顶部状态栏默认是关的** | 「Alt status bar」是 CREngine 渲染的**页眉**状态行，**默认关闭**（`creoptions.lua:668` 的 `status_line`，`default_value = 1` 即 disabled；本机书籍设置实测 `["copt_status_line"] = 1`）。开关在**排版（Aa）菜单页**里，**不在**「设置→状态栏」子菜单里（那里只配「显示什么」）。语义反直觉：`status_line == 0` 才是**开**（`readercoptlistener.lua:57` 注释："0=header enabled, 1=header disabled"）。底部状态栏是 KOReader 自己的 footer（`settings.reader.lua` 的 `["footer"]["disabled"] = false`），只是 `container_height = 14` 很细、贴在屏幕最下沿，点一下切模式（全页脚→minibar→隐藏）⇒ 两个栏可同时存在，**用户「没看到状态栏」通常是没开，不是显示层坏** |
| ⛔ **单选组的 radio 标记，在「两段式切换」后会停在旧档** | 设置菜单的**单选组**（保活三档 / 空闲阈值 / 锁屏样式）用的是上游原生 `checked_func` + `radio = true`（与「屏幕 DPI」同一套）⇒ 标记画得出来。⚠️ **本机渲染它的是 `touchmenu.lua`（触屏路径），不是 `menu.lua`** —— `filemanagermenu.lua:1039`：`if Device:isTouchDevice() or Device:hasDPad() then TouchMenu:new{...}`，而 `device/r7s/device.lua:753` 是 `isTouchDevice = yes`；`touchmenu.lua:78-93` **原生支持**这两个字段（读 `item.checked_func()` / `item.radio` ⇒ 画 `RadioMark`）。上游在**条目自己的 callback 返回后**自动 `self:updateItems()`（`touchmenu.lua:893-899`）⇒ **一段式**切换当场生效。⚠️ **两段式**（要二次确认的「允许挂起」）是唯一例外：状态改在**确认框的 ok_callback** 里（比 callback 晚一拍）⇒ 上游那次刷新早跑完了 ⇒ **radio 标记停在旧的那一档**（2026-11-12 用户实测：切到「允许挂起」后界面还显示「仅插电」）。⇒ 解法：`callback(self)` 把**菜单实例**传进来了（上游注释原文：「Provide callback with us, so it can call our closemenu() or updateItems() when it sees fit」）⇒ **在 ok_callback 里改完状态后手动 `menu:updateItems()`**。⚠️ **别拿 `menu.lua` 推论** —— 那份（键盘/DPad 路径）确实没有 checked 支持（`MenuItem = InputContainer:extend{}`），但**本机不走它**（2026-11-12 我犯过这个错：查了 `menu.lua` 就断言「那两个字段是死字段」，差点把原生 radio 拆掉改成文本标记）。⚠️ 另外**父菜单那一行的标题不能用动态值**：`FileManagerMenu:onShowMenu` 里 `if self.tab_item_table == nil then self:setUpdateItemTable() end` ⇒ 条目表**整个会话只建一次** ⇒ 标题里的动态值**必然过期** ⇒ 一律写静态文本，当前值交给子菜单里的 radio 标记 |
| ⛔ **点菜单条目后「这一条变黑」要等 ~0.6 s —— 这是 e-ink 的代价，不是 bug** | 2026-11-12 用户问「点击菜单条目后这一条变黑的时间变长了，是错觉吗、和今天的修复有关系吗」。**查清：不是错觉，但与今天的修复无关**（原生 A/B 对照见下）。机制链：`touchmenu.lua:171-221` 的 `onTapSelect` 在 `flash_ui` 开启时把高亮拆成**两段**（① `invert=true` ⇒ `widgetInvert` ⇒ `setDirty(nil,"fast")` ⇒ `forceRePaint` ⇒ `yieldToEPDC`；② `invert=false` ⇒ 仅当 `item.keep_menu_open or item.check_callback_updates_menu` 才再刷一次）⇒ 而这一笔 `fast` 刷新**命中了端口层的灰块升级**（`fb_sunxi.device.lua:933-1017`）：菜单区里有 `touchmenu.lua:468` 的 **`split_color = Blitbuffer.COLOR_GRAY` 分隔线**（`touchmenu.lua:640-643` 画成 `background = self.split_color` 的 `VerticalSpan`）⇒ 像素级证据（`artifacts/ghost-20261030/buffer-open.png`）：y=184/342/500/658/816/974/1132/1290/1448/1606/1764 每处都是**整宽 run=1404、灰值恒 136** 的横条 ⇒ 命中 `_r7s_has_gray_block` 的 `GRAY_RUN=32` 阈值（`fb_sunxi.device.lua:161-163/438-464`）⇒ 局部刷新画不出中灰 ⇒ 升级成**整屏 16 阶 CLEAR 波形**（`waveform_clear`, `flash:true`）⇒ EPDC 要等 `epdcwait_local=700` 的让路窗口（实测 `epdc yield 610–650 ms`）⇒ **屏幕上「这一条变黑」要等这 0.6 s 才出来**。⚠️ **A/B 证明与今日修复无关**（同一台设备、同一天、同一 `ko_submit.log`）：11-12 13:29 装 **ORIG 版**（`b252c1fa`）时账本同样是「局部 `wfm=2` → 整屏 `wfm=136`」成对出现，`epdc yield 630 ms`；14:56 装 **V2 版**（`a5f2b605`）是 `640/610 ms` ⇒ **同一量级**。且今日四个 commit（`2403ce5`/`7629396`/`1d318e1`/`15d67d4`）**没有一个碰 `fb_sunxi.device.lua`**（`git diff --name-only` 不含它，最后一次改动是 11-09 的 `7db3b49`）⇒ **归因于 11-07/11-08 的灰块升级策略**（`5e05683`/`30b3b25`/`c3fbcbc`/`95788fa`）。今日补丁相对 ORIG 的**净增刷新只有一处**：`ok_callback` 里多一次 `menu:updateItems()`，且**仅「允许挂起」那条二段式**走得到；一段式条目只多了一行 `logger.info`（写 stdout `/tmp/ko.out`，**不落 SD 卡** —— `/user/koreader/koreader.log` 实测仍 2 字节）。⚠️ **别想靠软件只刷那一小块**：**反白 = 要把黑写成白 = 要「擦」像素 = 必须走完整波形（2 阶 DU / 16 阶 CLEAR）= 这块面板上 ~0.6 s**；1 阶局部刷新只加黑、擦不掉、画不出中灰 ⇒ **软件侧没有任何办法既保留「这一条变黑」又不花这 0.6 s**。⚠️ 而且**那条灰分隔线其实在帮我们**：菜单区一有灰块，任何菜单重画都会被强制升级成整屏 16 阶 ⇒ 菜单切换才不产生鬼影；把分隔线改成黑会变快，但会退化成 1 阶、擦不掉旧内容 ⇒ **换速度换正确性**。⚠️ 唯一零成本旋钮是上游 `flash_ui` 开关（设置 ▸ 墨水屏设置 ▸「刷新按钮和菜单项」）：关掉就没有高亮反白 ⇒ 不发 DU ⇒ 少一次整屏刷，但**全应用所有按钮/菜单项的按压反馈都没了**（上游 6 个文件读它：`touchmenu.lua`/`menu.lua`/`checkbutton.lua`/`button.lua`/`iconbutton.lua`/`keyvaluepage.lua`）。**2026-11-12 用户决定：保留按压反馈，不关 `flash_ui`，把这 0.6 s 当作 e-ink 的固有成本接受**（「按了没反应」比「慢半拍」更糟）。⚠️ **`gray=none` 是双输**：不升级 ⇒ 1 阶刷画不出灰（分隔线消失、字变浅）且反白只能加黑 ⇒ 高亮糊成黑带 |
| **文件管理器里没有「StatusBar」设置项** | 全树 grep：`status_bar` 只出现在 `frontend/apps/reader/modules/readerfooter.lua:1081`（**阅读器的页脚设置**）；文件管理器没有 status bar 实现，`generic/device.lua` 也没有 `hasStatusBar` 字段 ⇒ 那个开关管的是**阅读时页脚**的显示，不在设置首页显示 |
| **当当书城的 epub 是厂商自定义加密，KOReader 解不开** | 报错 `Failed handling EPUB spine item 'OEBPS/Text/Cover.xhtml'`；`unzip -p` 出的是二进制垃圾而非 XHTML；`META-INF/encryption.xml` **不存在**、`content.opf` 无 encryption 声明，但 `META-INF/container.xml` 带 `encrypt="true"` ⇒ **非标准 DRM**（原厂 UI 自带解法）。实测扫 81 本当当 epub **全部加密**；BaiduNetDisk 的书是干净的（已拷成 `/user/ko_good.epub` 作验收样本，KOReader 打开无报错）⇒ **KOReader 侧不支持当当 DRM**，读这类书需先解密或用原厂阅读器 |

### 10.1 ⛔ 微信读书插件：阅读时长 = **墙钟**（书开着就白送时长）

**结论（2026-11-02 实测定案）**：插件 `weread.koplugin/weread/lib/read_report.lua:1100` 每次 tick 上报
`rt = interval`（固定 30 s），**不看你有没有在读**；`_tick`/`_precheck` 也没有任何「最近有输入才报」的闸门。
⇒ **文档开着多久就报多久**；只有**关掉文档**（`on_close_document` → `stop`）才会停。

* 实证：2026-11-02 当天服务器记 **11667 s = 3 h 14 min 27 s** 全在《珍珠》名下，
  而设备端真实阅读只有 **180 s**（6 次 × 30 s）；差额 **11487 s = 3 h 11 min 27 s**
  与「书开着没人碰的墙钟窗口」（10:33:13 → 13:44:40）**一秒不差**。
* ⇒ **改 `interval_seconds` 没用**（总量仍 ≈ 墙钟）；**改插电/拔电策略也没用**（设备在 KOReader 模式下从不挂起）。
* 插件有 `on_suspend`（`reader_lifecycle.lua:333`）⇒ **设备真挂起时上报会停** ⇒ 「拔电+空闲自动挂起」顺带解决这条。
* 处置：**已于 2026-11-02 把 `read_report.enabled` 置 false**（备份 `weread.lua.bak-2026-11-02-no-readreport`），
  进度同步/划线/书架不受影响，代价是设备端不再贡献阅读时长。
* ⚠️ 改插件设置文件的顺序：**先杀 KOReader 再改文件**，否则退出时会把内存里的旧值写回去。

完整取证见 `docs/handoff/2026-11-02-weread-reading-time-wall-clock-inflation.md`。

### 10.2 ⛔ 上报载荷里有**两个**时间：`rt`（时长）是写死的，`ct`（时刻）取设备墙钟

微信读书插件的 `/web/book/read` 载荷（`weread/lib/protocol.lua:218-262`）：

| 字段 | 来源 | 语义 | 坑 |
|---|---|---|---|
| `rt` | **固定 = `interval`（30 s）**，`read_report.lua:1100` | 本次上报的阅读时长 | **不是测出来的** ⇒ 墙钟被计成阅读时长（§10.1） |
| `ct` | `os.time()` = **设备墙钟** | 上报时刻 | 设备时钟错 ⇒ **服务端把时长分桶到错误的日期** |
| `ts` | `ct*1000 + rand` | 签名用 | 跟随 `ct` |
| `pc` | `pclts`（书记录里的持久时间戳，首次为空则取 now） | 进度基线 | 跟随 `ct` |
| `ps` | 服务端给的 `psvts` | 服务端基线 | — |

**这台设备的墙钟在历史上真的错过三段（所以「取错时间」不是假设）**：

1. **2017-06-06 ~ 06-08**：无持久 RTC + 厂商校时只在 Qtopia 路径 ⇒ 时钟停在 **2017-06-08**。
   面板账本里那 **6964 条 "06-08" 记录**就是它（期间用户在用微信读书插件：12:51「阅读进度同步」、12:52「选择一本书用于上报阅读时间」）。
   那时发出的每条上报 `ct` 都是 2017 年 ⇒ 服务端把时长记到 2017/2018（`overall` 年份桶里那个孤零零的 **2018 → 107 s** 与此吻合；但服务端的日明细只保留最近几个月，2018/2021 查回来是 0，已无法再分辨）。
2. **每次 Qtopia 启动都会把时钟拨成 UTC（−8 h）**：`/opt/script/startqpe_guowen_v6` 里有 `hwclock -s`（init_time 路径，RTC 存 UTC）。
   2026-11-01 09:42 开机后 RTC 恢复让时钟正确（up=24 记 `clock ok`），Qtopia 起来后（up=1934 记 `mode: solo -> coexist (qtopia_run=2)`）时钟被拨成 UTC ⇒
   guard 在 up=1834 抓到 `clock drift 28797s` 并于 10:14:15 校回（residual 0，RTC 以 UTC 模式写回）。
   ⇒ **在 Qtopia 起来的那个窗口（最长 30 min，取决于 guard 的 30 min 校时周期）里发出的上报，`ct` 早 8 小时。**
   ⇒ KOReader 模式（B 路径，工厂不启动）**不会出现**这个坑。
3. **插件内部也用墙钟**：`read_session_entered_at`、`session_id`、`_renewal_allowed()` 全是 `os.time()` ⇒ 时钟一拨，会话记账跟着错位。

**当前的时钟状态是好的**：设备 `00:06:55 CST` vs Mac `00:07`（差 <5 s）；
`/user/r7s_time_sync.sh` 每 30 min 被 guard 调一次，**「时钟正常时故意不写日志」**（避免 flash 一天 48 行）
⇒ `r7s_time.log` 从 11-02 08:56 起的安静 **是健康，不是坏了**；设备与 Mac 现在都能拿到正确的 `systemDate`。
脚本自带防线：`srv` 必须是 13 位且落在 1e9~2e9，否则**拒改时钟**（10-31 那次源返回 0 时差点把时钟设成 0，靠这条挡住）。

### 10.3 ⚠️ 订正（2026-11-03）：插件的 `onSuspend` **不是死代码**，是**从未被触发**

> **旧结论（2026-11-02，已作废）**：「插件的 `onSuspend` 是死代码 —— 设备睡了插件就停报在当前代码上不成立」。
> **错在哪**：当时只 grep 了插件树内部（`Suspend|Resume` 只有 `weread/lib/reader_lifecycle.lua:329/336` 两处**定义**），
> 没意识到框架的派发机制会**把事件递到插件实例**。完整链路（2026-11-03 实机逐行核对）：

| 环节 | 证据 |
|---|---|
| 事件名 → 方法名 | `frontend/ui/event.lua`：`Event:new(name)` ⇒ `handler = "on"..name` |
| 方法派发 | `frontend/ui/widget/eventlistener.lua:34-38`：`if self[event.handler] then return self[event.handler](self, ...)` |
| 递到子 widget | `frontend/ui/widget/container/widgetcontainer.lua:80-88` `propagateEvent` 逐个 `widget:handleEvent(event)` |
| **插件实例在 reader 的 widget 树里** | `frontend/apps/reader/readerui.lua:94-104` `registerModule` ⇒ **`table.insert(self, ui_module)`**；插件类 `plugins/weread.koplugin/main.lua:27` 是 `WidgetContainer:extend{}` ⇒ 继承 `EventListener` ⇒ 有 `handleEvent` |

⇒ **广播一次 `UIManager:broadcastEvent(Event:new("Suspend"))` ⇒ `ReaderUI:handleEvent` → `propagateEvent` → `plugin.onSuspend()` 被调用。**
⇒ 插件的闸门**本来就是写好的**（`read_report.lua:377-384`：`on_suspend` → `suspended=true; stop("suspend")`；`on_resume` → `maybe_start("resume")`），
**只是从来没有被触发过** —— 因为我们从不真挂起，框架那条广播路径一次都没走过。
⇒ **推论：这一环不需要改插件一个字节，我们自己广播即可。**（设计见 `docs/06-koreader-port/2026-11-03-lockscreen-screensaver-and-user-away-signal-spec.md`）
⇒ 仍然成立的部分：`ui/reader_navigation.lua:127` 的 `ui:onClose()`（**关文档**）才是插件目前唯一真正生效的停报路径。

> **2026-11-03 已实现并真机验证**：端口广播 `"Suspend"` ⇒ 插件 `read_report.suspended` 真的翻成 `true`，
> 解锁广播 `"Resume"` ⇒ 翻回 `false`（5 轮锁/解锁全部成对，无重复广播）。
> 证据与实现细节见 `docs/plans/2026-11-03-lockscreen-screensaver-user-away-signal-plan.md`
> 与 `docs/handoff/2026-11-03-lockscreen-screensaver-user-away-signal.md`。
>
> ⚠️ **2026-11-04 订正：空闲判定这一路的时钟原来用错了**（已修）——
> 「用户离开」的**主路径**（按电源键锁屏 ⇒ 广播 `"Suspend"`）不受影响 ✔，
> 但**空闲判定**（N 分钟无输入 ⇒ 自动判离开）原来用
> `UIManager:getElapsedTimeSinceBoot()` 当秒级时钟用 ⇒ **量纲错 10⁶ 倍**：
> - `getElapsedTimeSinceBoot()` 返回 `self._now`，而 `self._now = time.now()` =
>   `time.monotonic_coarse()` = **微秒定点数**（`tv_sec * 1e6`，`frontend/ui/time.lua:96,252-259`），
>   **且是 UI 帧缓存值**（KOReader 自己的注释：「不保证新鲜、粒度=一帧」）；
> - 真机实录（2026-11-04 18:0x）：空闲判定报「**空闲 67876000 秒 ⇒ 判为用户离开**」——
>   那个数是**微秒** ⇒ 真实值 **67.9 秒**（67876000 ÷ 10⁶），**小于** 120 秒阈值
>   ⇒ 那次判定是**误触发**；
> - 旁证：同一时刻 `/proc/uptime` 口径下，最后一次**任何**输入（活动戳
>   `/tmp/r7s_last_activity`）在 **137.9 秒**前，最后一次**非电源键**输入
>   （= 空闲判据的时间基准）在 ≈**67.9 秒**前 ⇒ 两个口径互相印证。
> ⇒ **已改为统一用 `/proc/uptime` 的整秒**（CLOCK_BOOTTIME，真单调、墙钟被拨也不受影响）；
>   端口 md5 `3ed23a17…`（`build/r7s/koreader-port/device-r7s.lua`），已装机。
> ⇒ **教训**：`getElapsedTimeSinceBoot()` **不是**「秒」；KOReader 内部凡是拿它比
> **秒级**阈值的地方（AutoSuspend 等）都另有换算，别照抄。
>
> ⚠️ **2026-11-05 补记：屏幕还锁着时，落屏的触摸不算「用户回来」**（真机 bug，已修）——
> 锁屏时用户的手指可能还在屏上（**同一秒**的触摸）⇒ 若输入钩子把它当成「用户回来了」
> ⇒ 又广播 `"Resume"` ⇒ **插件在锁屏期间重新开始上报**。
> 真机实录：12:49:28 锁屏 → 12:49:29 `Suspend`（插件确实停报）→ **同秒一次触摸** →
> `Resume`（又开报）→ 直到 12:52:17 空闲判定才停 ⇒ **多计 2.5 分钟**
> （`success_count` 17 → 22）。
> ⇒ 判据 = **锁屏 widget 还在 `UIManager._window_stack` 上**（**不是**「按过电源键」）。⚠️ **框架的栈里放的是窗口记录 `{x,y,widget}`**（`uimanager.lua:167`）⇒ 要比 `win.widget`，别直接比记录。 ✅ **真机复验通过（2026-11-05 15:01:43）**：同一手势下锁屏后只有 `Suspend`、不再有 `Resume`。
> ⇒ 解锁那条路**不依赖输入钩子**：`R7sScreenSaver:onCloseWidget`（先清 `Device.r7s_lock`）
> → `Device:r7s_lock_screen_closed()` → 下一 tick 广播 `"Resume"` ⇒ 语义不变。
> ⇒ 详见 `docs/06-koreader-port/2026-11-03-lockscreen-screensaver-and-user-away-signal-spec.md` **I14**
> 与 `docs/handoff/2026-11-03-lockscreen-screensaver-user-away-signal.md` §6。
>
> ⚠️ **2026-11-05 补记（二）：空闲阈值必须落在 `/user` 的普通文件里**（已改）——
> 阈值原本放 `/tmp/r7s_idle_seconds`，而 **`/tmp` 是 tmpfs** ⇒ **整机重启即清** ⇒
> 阈值一丢，空闲判定**静默失效**（`threshold == 0` ⇒ 永不上报 `"Suspend"` ⇒
> 「书开着没人看也计时长」照旧发生）⇒ 用户要求这条防护**跨重启有效**。
> ⇒ 改落 **`/user/r7s_idle_seconds`**（普通文件；KOReader 不会重写它 ⇒ 跨重启保留）。
> **不用** KOReader settings：`flushSettings` 退出时会把那个文件**整个重写** ⇒ 手改被冲掉；
> 这版 KOReader 也**没有** `G_device_settings`（只有 `G_reader_settings`）。
> ⚠️ **代价**（当时的认知是「`/user` 是正在变坏的 SD 卡，一次 open 可能 ≈1 s」⇒ 端口**只读一次**进内存，
> 之后每分钟 tick 只用内存值 ⇒ **运行时对 `/user` 的 I/O = 零**（只有改阈值那一下）。
> ⚠️ **2026-11-07 订正那个前提**：`/user` **不是**变坏的 SD 卡（它在 **eMMC** 上，零错误零 RTO，
> 实测单行写 < 20 ms —— §13.C 四次复核）⇒ 但**「只读一次进内存」这个做法继续保留**
> （它本来就更省，且不依赖介质快慢）。
> ⇒ 菜单项「设置 ▸ **R7s 设置** ▸ **微信读书时长上报的空闲阈值**」（radio 0/60/120/300/600；
> 2026-11-06 合并菜单并改措辞，见补记（六））
> 改完 = 写 `.tmp` → `os.rename` 原子替换 + 更新内存 ⇒ **下一个 tick（≤60 s）生效**且**跨重启保留**。
> ✅ **真机验证（2026-11-05 16:14:47）**：重载 KOReader 后日志
> `r7s: 空闲停报阈值 = 300 秒（来源 /user/r7s_idle_seconds）`；同批 ko.out **零 error / 零 attempt to**。
> ✅ **人点一次也验过（16:52:45）**：日志 `r7s: 空闲停报阈值已设为 300 秒（立即生效，跨重启保留）`
> ⇒ setter 的落盘链路真机通了。
> ⚠️ **这个阈值跟「锁屏」毫无关系**（2026-11-05 用户误读成「多少秒自动锁定」）：
> 本机 `Device:supportsScreensaver()` **恒为 false** ⇒ KOReader **永远不会因为空闲自己上锁屏**；
> 锁屏只有一条路 —— **电源键**。⇒ 菜单标题/帮助文字必须写清「只管停报」并明说「不会锁屏」
> （设备端探针 `tools/r7s_settings_probe.lua` 已把「标题不含『锁』字」「帮助含『不会锁屏』」
> 写成断言，防止文案再被改回误导性写法）。
> ⚠️ **外部直接改文件 ⇒ 运行中不立刻生效**（要重启 KOReader）——这是「只读一次」的代价，不是 bug。
>
> ⭐ **2026-11-05 补记（三）：`supportsScreensaver()` 已改成 true；锁屏有两条路并存** ——
> 用户问「supportsScreensaver 不是要改成 true 吗？现在 K 锁屏没有接入 screensaver 吗？」⇒
> **层级澄清（这是误解的根源）**：
> | 层 | 是什么 | 我们（11-03 起） |
> |---|---|---|
> | **栈**（`ScreenSaverWidget`） | 容器语义：怎么关、怎么解锁、poweroff 时怎么保住画面 | ✅ **早就在栈上** —— `R7sScreenSaver = ScreenSaverWidget:extend{}`，K 图案只是塞进去的**内容** |
> | **策略层**（`Screensaver:show()`） | **画什么**（书封面/随机图/阅读进度/消息）+ 配置菜单 | 11-03 故意不接 ⇒ **11-05 改成可选** |
>
> ⇒ 「改成 true」出自 **2026-10-21 的旧方案**（走策略层），**不等于**「接入 screensaver」。
>
> **框架事实（都核过设备源码）**：
> - ⛔ **框架没有空闲定时器**：`Screensaver:show()` 的全部调用点只有电源键
>   （`generic/device.lua:462` / `kindle:755` / `sony:96`）+ poweroff/reboot（`uimanager.lua:78/96`）；
>   `ui/screensaver.lua` 里唯一的定时器是 `:720` 的**延迟关闭**（等手势）
>   ⇒ 「闲 N 分钟自动锁」**框架给不了**，只能我们自己接 tick。
> - **图片类模式会 `Screen:clear()` + `Screen:refreshFull()`** ⇒ **必然黑闪**
>   （e-ink 上显示灰度图必须整屏刷）；⚠ `modeExpectsPortrait()` 对图片类为真（可能切旋转）
>   —— 但我们的 `getRotationMode()` 返回 **UPRIGHT(0)** ⇒ 那个分支**不会进**（端口 `:630`）。
> - **框架不广播 `"Suspend"`**（只有 `OutOfScreenSaver`）⇒ 停报永远是我们自己广播的。
> - ⛔ **这版 KOReader 没有 Device 级事件监听器**（`generic/device.lua` 里没有 `addListener`）
>   ⇒ 框架屏保被点屏关掉时我们**听不见** ⇒ 只能自己复查窗口栈。
> - `Screensaver:setup()` 自己取 ui（`screensaver.lua:347`）⇒ 我们可以直接调它。
>
> ⇒ 实现：`/user/r7s_lock_style`（`"k"` / `"framework"`）选择，**K 的代码一行不删**；
> 菜单新增独立的「R7s 锁屏」组（**2026-11-06 起并入「R7s 设置」，见补记（六）**）；
> `supportsScreensaver()` 改 true ⇒ 框架的
> 「Sleep screen」菜单出现（封面/随机图/阅读进度/文字）。
> ⚠️ **副作用**：关机/重启画面会受 `screensaver_type` 影响
> （`uimanager.lua:77-79` 那条路**不看** `supportsScreensaver`）。
> ⚠️ **电源键不会两套锁屏打架**：我们的 `onPowerEvent` 把 `"Power"` 整个接管了。
> 详见 `docs/handoff/2026-11-03-lockscreen-screensaver-user-away-signal.md` §6.7。
>
> ⭐ **2026-11-05 补记（四）：「离开时自动上锁」开关（默认关）** ——
> 因为框架**没有空闲定时器**（见上），「闲 N 分钟自动锁」**只能我们自己接**：
> 空闲 tick 里判「用户离开」的同一刻调 `Device:lock_screen()`。
> 持久开关 `/user/r7s_auto_lock`（`"on"`/`"off"`，**缺 = off** ⇒ 默认行为一点不变）；
> 菜单并入锁屏那一组。⚠️ **用的阈值和「微信读书时长上报的空闲阈值」是同一个**
> ⇒ 一个阈值两件事；**先广播 Suspend（停报），再上锁** ⇒ 停报不依赖上锁成功。
> ✅ **真机验证（2026-11-06 10:15:11）**：用户把 `/user/r7s_auto_lock` 打开后，
> 空闲 **360 秒**（阈值 300 + tick 粒度 60）⇒ 日志
> `r7s: 空闲 360 秒 ⇒ 判为用户离开 ⇒ 并自动上锁` ⇒ 封面**自己**上屏
> （`show widget: ScreenSaver`）⇒ **自动上锁链路全程成立**。
> ⚠️ 端口 `lock_screen()` 原先那句「电源键 => 锁屏」在自动上锁那次也照样打印
> ⇒ **会把人误导**（以为有人按了电源键）⇒ 已改成「上锁（框架 screensaver 栈…）」。
>
> ⭐ **2026-11-06 补记（五）：锁屏画面上那个「提示框」= 框架睡眠屏幕的 message，不是我们画的** ——
> 用户反馈「锁屏时看到书封面 + 一个 dialog tip」⇒ 定性结论：**框架 `ui/screensaver` 的 `screensaver_show_message`**。
> 机制（`frontend/ui/screensaver.lua`，与设备上 `/user/koreader/frontend/ui/screensaver.lua` **行号一致**）：
> ① `show_message` 为真 ⇒ 提示被 `OverlapGroup` **叠**在屏保内容之上（`:627-642`）；
> ② 容器 `screensaver_message_container` 默认 `"box"`（`:42-44`）⇒ 提示**本身就是 `InfoMessage:new{…}`**（`:598-603`）
>    ⇒ 默认图标 `notice-info`（`frontend/ui/widget/infomessage.lua:65`）⇒ 渲染成 `resources/icons/mdlight/notice-info.svg`
>    ⇒ **就是那个 94×94 图标 + 对话框**；
> ③ 文案 = `screensaver_message`，缺省时用 `_("Sleeping")`（`:65`）⇒ **本机没有 locale 目录 ⇒ 英文 `Sleeping`**；
> ④ 垂直位置默认 50%（`:45-47`）⇒ 框在屏幕**垂直居中**。
>
> **为什么它默认是开的**：`screensaver.lua:29-35` —— 首次加载该模块时 `screensaver_type` 不存在
> ⇒ 框架把它设成 `"disable"`，**并顺手 `makeTrue("screensaver_show_message")`**
> （`frontend/luasettings.lua:186` 的 `makeTrue` 是**无条件覆盖**）；
> 本机 `settings.reader.lua` 里**没有任何 screensaver_* 项**（只有 `screensaver_extra_flash_count/delay`）
> ⇒ 走的就是这条默认路径。
> 我们的端口把 `screensaver_type` 从 `"disable"` 兜底改成 `"cover"`（否则框架什么都不画）
> ⇒ **提示框跟着封面一起被画出来**。
>
> ⚠️ **别再怀疑「等手势」那条提示**：`ko.out` 09:17:29 / 09:17:51 都是 `show widget: ScreenSaver` 紧跟
> `attempted to show a nil widget` ⇒ 手势锁 widget 为 nil（我们没开手势锁）⇒ `screensaverlockwidget` 那条路**没参与**。
> ⚠️ **全仓 + 设备源码检索没有任何中文「锁屏中」**；我们唯一的中文锁屏文字是 K 图案那条路的「点屏幕或按电源键解锁」。
>
> ⚠️ **端口改的 `screensaver_type` 只在内存里**（`saveSetting` 要 KOReader **正常退出**才 flush；
> 本机 KOReader 常年是被 kill 的）⇒ 每次 KOReader 重启后又回到 `"disable"`
> ⇒ 靠端口**每次上锁时**再兜一次（**自愈**，不依赖落盘）。
>
> ✅ **用户 2026-11-06 拍板：保留框架原样**（不改代码、不加开关）⇒ 那就是框架的标准行为。
>
> ⭐ **2026-11-06 补记（六）：设置菜单合并成一个「R7s 设置」；阈值项改叫「微信读书时长上报的空闲阈值」** ——
> 用户原话：「现在 有两个 R7s 设置了，合成一个」+「有一个设置选项，多久没操作 xxxx，太口语了，
> 其实就是微信读书上报时长的空闲阈值」⇒ 两件事一起改（补丁 `r7s-settings-patch.lua`）：
> - **合并**：设置页里原来并排两个条目（「R7s 电源与网络」+「R7s 锁屏」）⇒ 现在**只有一个**
>   「**R7s 设置**」，锁屏那部分降级成它下面的**嵌套子菜单**「锁屏」。
>   ⚠️ 条目 id 仍是旧的 `r7s_debug_mode`，**别改这个字符串** ——
>   `filemanager_menu_order.lua` 是**静态表**（`menusorter` 自己不落盘）⇒ 改名会让条目跳到设置页末尾。
> - **改名**：条目「多久没操作就停止上报时长」→「**微信读书时长上报的空闲阈值**」；
>   档位标签也从「5 分钟没操作 ⇒ 停止上报」改成「**空闲 5 分钟**」这类中性说法；
>   弹窗改「阈值已设为 N 秒」。
>   ⚠️ **「不会锁屏」那句必须留着**（用户 11-05 误读过一次）⇒ 设备端探针已把
>   「标题必须含『微信读书』」「标题**不含**『锁』字」「帮助必须含『不会锁屏』」
>   写成断言（`tools/r7s_settings_probe.lua`）。
> - 顺手删掉一段**死代码**：曾想把废弃的 `r7s_lock_screen` id 从 `order.setting` 里摘掉，
>   但那张表**从不落盘** ⇒ 那个 id 不可能被持久化 ⇒ 摘它是空转（减熵，不是修 bug）。
> - 菜单结构（`separator` 在 KOReader 里是「线画在该条目**上方**」）：
>   保活档位 ×3 → 网络独占 → 【阈值 ▸ 5 档】→ 【锁屏 ▸ 2 radio + 1 勾选】→ 详细日志。
> - ✅ **真机验证（2026-11-06 10:08）**：装机 md5 `b252c1fa…`（与 Mac 侧逐字节一致）、
>   设备端 `luajit -bl` 语法自检过；重载 KOReader 后设备端探针
>   `FOUND at /1/3 text=R7s 设置` / `found=1 orphan_looking=0` /
>   **IDLE_MENU_OK** + **LOCK_MENU_OK** / `ok=true`；ko.out 零 error、零 attempt to。
>
> ⭐ **2026-11-06 补记（七）：开机路径的 KOReader 日志现在落 `/tmp/ko.out`；`reload` 在开机路径下会毒化设备** ——
>
> **(A) stdout 落盘：改 `koreader-launch.sh`，不改引导链。**
> 2026-11-06 实测：开机后 KOReader 的 `fd1`/`fd2` 都指向 `/dev/console`
> ⇒ `logger.info`、插件日志、**崩溃栈**全都读不到，`/tmp/ko.out` 根本不存在
> （只有手动 `reload` 路径才有，因为那是**调用方**做的重定向 ⇒ 两条路径日志可见性不一致）。
>
> | 方案 | 效果 | 风险 |
> |---|---|---|
> | 改 `/opt/script/startqpe`（引导链）加 `> /tmp/ko.out 2>&1` | 一样 | ⛔ **R1 级**：引导链文件解析期失败 = 一个字节都不执行 = 整机变砖，只能人到设备跟前物理重启（AGENTS §0.1） |
> | ✅ **改 `/user/koreader/koreader-launch.sh`**（本机 `/opt` 之外的部署物） | 一样 | 改坏了最坏是「这次没起成 KOReader」（wrapper 会落回原厂 UI），**仍能 telnet 救** ⇒ 风险面小一个量级 |
>
> ⇒ 落地做法（`build/r7s/koreader-launch.sh` 顶部，`set -u` 之后）：先 `touch` 探可写性，
> 再 `exec >>"$R7S_KO_LOG" 2>&1`（默认 `/tmp/ko.out`，可用 `R7S_KO_LOG` 覆盖）。
> ⚠️ **为什么先 touch**：`exec` 是 POSIX **特殊内建**，重定向失败会**直接退出 shell**
> ⇒ 日志目标不可写时会把「启动」这件事一起干掉。探不到就退回 `/dev/null`：
> **宁可丢日志，不能丢启动**。
> ✅ 真机验过两条分支：正常路径（输出进 `/tmp/ko.out`）与兜底路径（目标不可写 ⇒
> 脚本继续、rc=0）；装机后 `/proc/<ko>/fd/1` = `/tmp/ko.out`（开机前是 `/dev/console`）。
>
> **(B) ⛔ `reload` 在开机路径下会毒化设备（2026-11-06 14:42 实测踩到）。**
> 开机路径里 KOReader 是 **wrapper 的子进程**（wrapper → `koreader-launch.sh` → `exec luajit`）
> ⇒ `kill` 它 ⇒ wrapper 记 `KOReader returned rc=137, handing over to factory`
> ⇒ wrapper 继续往下走 ⇒ `exec /opt/script/startqpe_guowen_v6` ⇒ **原厂 Qtopia 整个起来**
> （`qpe`/`qpeservice`/`wifidevicecontr`）⇒ 之后 `koreader-launch.sh` 的 qpe 闸
> （「原厂 UI 还活着」）**挡住 KOReader 起不来** ⇒ **只能重启设备**才能回到产品状态。
> 证据链：`/proc/<qpe>/stat` 的 `starttime` = 161630 ticks @HZ=100 = 开机后 **1616.3 s**
> = 14:42:46 = 杀掉 KOReader 后 2 秒；guard 日志 `mode: solo -> coexist (qtopia_run=2 qpe=1)`。
>
> ⇒ **`reload` 现在自带判据**（`build/r7s/koreader-port/r7s_ko_switch.sh`）：
> - **开机路径**（KOReader 的 `ppid ≠ 1` ⇒ 它是 wrapper 的子进程）⇒ **拒绝 reload**
>   （exit 3）并提示正解：**写文件 → 重启设备**（wrapper 会用新文件起 KOReader）。
>   判据用 `ppid` 不用脚本名猜：`setsid` 起的（手动 / B 路径）必被 init 收养 ⇒ `ppid` 恒为 1；
>   wrapper 已经交棒、自己也退了 ⇒ `ppid` 也变回 1 ⇒ 此时 reload 安全。
> - **qpe 活着但不是开机路径** ⇒ qpe 闸会挡住新实例 ⇒ `reload` **自动带
>   `R7S_ALLOW_WITH_QPE=1` 重试一次**（只放行启动，**不冻结/不杀 qpe** ⇒ 不碰网卡）。
>   ⚠️ 对比 `stop-qpe`：冻 qpe ⇒ QPE IPC 无人应答 ⇒ `wifidevicecontroller` 跑
>   `disablewifi` ⇒ `wlan0` 消失 ⇒ 链接永久断掉 ⇒ **绝对不能用**（见
>   `r7s_ko_switch.sh` 的 `stop-ui` 注释）。
> - ⚠️ **别用 `stop-qpe` 代替**：它正是断链的那条路。

> ⭐ **2026-11-06 补记（八）：长按关机时 KOReader 的锁屏 —— 不是一个现象，是三个，各有各的账** ——
>
> 用户 2026-11-06 15:30 报：「原厂系统在长按关机的时候，也会触发 KOreader 的锁屏」。
> 逐条查证（全部来自设备上的三份硬证据：`/user/ko_r7s.log` 端口日志、
> `/user/ko_submit.log` 面板帧账本、`/proc/<pid>/stat` 的 `starttime`）：
>
> **(A) 长按关机本身**没有**触发锁屏。**
> 15:27:30–15:27:34 的实录（`up=` 单调）：按下 → 判为长按（`held=1512 released=false`）
> → 刷「正在关机…」→ 切成终态「已关机」→ 面板收到两帧
> （`tag=shutdown_notice` / `tag=shutdown_final`）。
> **全程没有「电源键 => 锁屏分支」** ⇒ KOReader 侧没锁屏。
> 屏上那张锁屏封面是 **15:01:08 自动上锁**留下的（`up=2729.36`，`cls=ScreenSaver`），
> 到 15:27 一直挂着 —— 它是**早就锁着**，不是这次按键触发的。
>
> **(B) 但关机画面**没有**整屏擦除 ⇒ 上一帧的封面原样留着。**
> 面板账本把两笔画面对齐了：
>
> | 时刻 | 帧 | 波形 | 效果 |
> |---|---|---|---|
> | 15:01:08 锁屏 | `S#3` | `wfmname=CLEAR`（0x88） | 整屏擦干净，再 `S#4` GL16 画封面 |
> | 15:27:32 关机提示 | `S#5` | `wfmname=GL16`（0x420，partial） | **不擦** ⇒ 封面留在屏上 |
> | 15:27:34 关机终态 | `S#6` | `wfmname=GL16` | 同上 |
>
> ⇒ 根因：上游只把刷新**升格**成 `full` 时才会擦（`uimanager.lua:1163-1172`：
> partial 计数攒到 `FULL_REFRESH_COUNT-1` **且无 region**）⇒ 关机提示屏那一笔走的是
> 普通 partial ⇒ 端口的波形策略判「不用擦」⇒ 提交 GL16（**只写白、擦不掉黑**）。
> ⚠️ 另有一个坑：GL16 那笔提交时 `_r7s_base_merge` 已把**逻辑基线**更新成关机画面，
> 而面板上其实还留着封面 ⇒ `_r7s_needs_erase()` 之后会返回 false ⇒ 光靠「升格」也擦不掉。
> ⇒ **修法**：关机提示屏上屏后**显式补一笔整屏升格刷新**，并把基线打成「不可信」
> （`fb._r7s_base_ready = false`）⇒ 策略必然走 `erase=clear` 的 CLEAR（它自己就把
> 当前缓冲画上去 ⇒ 一步到位）。多花 ≈0.45 s，离 PMIC 切电仍余 ~2.4 s。
>
> **(C) 取消断电（长按后松手）会补发一对 `held=0 ms` 的 press/release ⇒ 被当短按 ⇒ 触发锁屏。**
> 2026-11-06 14:04 的实录（用户那次长按没按够 6 s）：
> ```
> 14:04:26.02 电源键：长按后松手 ⇒ PMIC 取消断电 ⇒ 撤掉关机提示
> 14:04:26.66 电源键：按下（起监视器）
> 14:04:26.66 电源键：松手（按住 0 ms）⇒ 短按，执行动作
> 14:04:26.66 电源键 => 锁屏分支
> 14:04:27.05 锁屏完成：窗口栈 2 个
> ```
> ⇒ **0.64 s 后紧跟着一对 press/release，且按住 0 ms** —— 人手按不出 0 ms
> ⇒ 是 PMIC 取消断电那条路径补发的一对（成因未逐帧确认，现象与「补发」一致）。
> 以前那一对被当成**真短按** ⇒ 触发锁屏 ⇒ 用户看到「长按关机反而把屏幕锁了」。
> ⇒ **修法**：取消断电时立一个 **1.2 s 时间窗**，窗内到来的按下直接忽略
> （连它随后的 release 一起吞）⇒ 这一轮**什么都不做**。
> ⚠️ 为什么是时间窗、不是永久标志：设备没断电 ⇒ 同一个 KOReader 实例还活着
> ⇒ 永久标志会把用户**之后**的正常按键也吞掉。
>
> **(D)「原厂系统」那一半**：原厂的关机画面 `close.bmp` **是 qpe 画的**
> （`msgnotifier "poweroff()"` → qpe → `close.bmp`，见本节 §6 那段）⇒
> **只要 Qtopia 栈还活着**，长按关机时原厂画面与我们的关机画面就会同时出现在屏上；
> 叠加上面 (B) 的「封面没擦掉」⇒ 用户看到的正是「原厂关机画面 + KOReader 锁屏」。
> ⇒ 2026-11-06 15:28 那次重启后 **qpe 栈彻底没了**（`qp=0`，产品状态）
> ⇒ 原厂那一半自然消失；(B)(C) 修完 ⇒ KOReader 这一半也干净。
>
> ⇒ 三条修完之后的预期：**长按关机 ⇒ 屏上只有干净的「正在关机…」/「已关机」，
> 取消断电 ⇒ 回到原界面（不锁屏）。**
>
> ⭐ **2026-11-06 补记（九）：补记（八）(B) 的第一版修法被真机证伪 —— 坐标用错了 ⇒ 整屏擦除退化成 A2** ——
>
> 补记（八）(B) 给的修法是「关机提示屏上屏后**显式补一笔整屏升格刷新**」。
> 2026-11-06 16:33 用户实测证伪：**「屏幕不是全闪，但也闪黑了下，展示的还是书籍封面图片」**。
> 面板账本 `/user/ko_submit.log` 把那一笔的**全过程**逐帧对上了
> （一次长按，up 单调；`tag=` 是显示层自己打的标记）：
>
> | up | 帧 | 波形 / 区域 | 判读 |
> |---|---|---|---|
> | 2786.81 | `P#10 flash_req` | `region=0,0,1404,1872 mode=full` | 上游的**整屏**请求（逻辑坐标） |
> | 2786.93 | `S#5` | `xywh=0,0,1872,1404` **`wfmname=GL16`** | 物理**整屏**，但**没擦** ⇒ 白底没落屏 ⇒ 封面留着 |
> | 2786.98 | `S#6` | `xywh=0,0,1404,1404` **`wfmname=A2`** | 手工补的那一笔 ⇒ 区域**不是整屏** ⇒ 退化成 A2 |
> | 2787.85 | `S#7` | `xywh=0,0,1404,1404` `wfmname=GL16` | A2 不画内容 ⇒ 补画的 GL16 |
> | 2789.91 | `S#8` | `xywh=0,0,1872,1404` **`wfmname=CLEAR`** | 终态是**整屏 CLEAR** ⇒ 干净 |
>
> **根因（两层，都能在源码里指到）**：
>
> 1. **`refreshFullImp(x,y,w,h)` 的入参是「逻辑坐标」，不是「物理/内存尺寸」。**
>    上游 `Screen:refreshFull()` 给的是 `Screen:getWidth()×getHeight()` = **1404×1872**（逻辑竖屏）；
>    而 `bb.stride/bb.h` = **1872×1404**（物理横屏）。
>    把后者当前者传进去 ⇒ `bb:getBoundedRect()` 按逻辑上限（宽 1404）**夹一次**
>    ⇒ 区域变成 **1404×1404** ⇒ 端口 `full_only` 护栏判「非整屏」
>    ⇒ 擦除配方从 `clear` 退回 **`a2`**（`fb_sunxi.device.lua` 的 `disp_update`）。
>    ⚠️ 而 **A2 在这块面板上擦不掉黑**（探针实测）⇒ 旧封面纹丝不动，用户只看到「闪黑了一下」。
> 2. **GL16 不写白。** `S#5` 那一笔是 GL16 + PARTIAL ⇒ 只写黑、不碰黑颗粒
>    ⇒ 关机提示屏的**白底根本没落屏** ⇒ 锁屏封面原样留在屏上。
>    ⇒ 「不擦」的判定本身没错，错在**上游那一笔根本没要求擦**：
>    端口判「要不要擦」看的是**基线 vs 缓冲**，而**基线在 GL16 之后会说谎**
>    （`_r7s_base_merge` 把**缓冲**并进基线 ⇒ 基线说「那儿是白的」，
>    面板上其实还是封面）⇒ `_r7s_needs_erase()` 返回 false。
>
> ⇒ **终态 `S#8` 为什么是干净的 CLEAR？—— 它是「蹭」来的**：
> 手工那笔 `S#6` 的区域**不是全屏** ⇒ `disp_submit` 里
> `if w >= bb.w and h >= bb.h` 不成立 ⇒ **`_r7s_base_ready` 没被复位**
> ⇒ 端口「基线不可信 ⇒ 无条件擦」那条分支被触发 ⇒ CLEAR。
> ⇒ 也就是说：**上一版的「干净终态」其实是手工调用留下的副作用**，手工调用一删就没了。
>
> **✅ 正确写法（2026-11-06 定，已装机待验）**：
>
> * **不碰 fb 的坐标**：整屏 region **让上游去构造**
>   （`setDirty(widget,"full")` / `show(widget,"full")` ⇒ `_refresh` 用
>   `Screen:getWidth()×getHeight()` ⇒ 变换后正好是物理全屏 1872×1404
>   ⇒ `full_only` 护栏放行 ⇒ 擦除配方保持 `clear`）。
> * **显式要求擦**：刷屏**之前**把 `fb._r7s_base_ready = false`
>   （端口 `disp_update` 里的 `not fb._r7s_base_ready and is_full` ⇒ 无条件擦）
>   —— 因为**基线会说谎**，自动判不可靠。
>   端口侧封装成 `Device:r7s_force_erase_next_refresh()`。
> * **阶段1 与终态都要做**：阶段1 擦掉旧封面；终态擦掉阶段1 的旧标题
>   （「正在关机…」的墨还在 ⇒ 不擦会与「已关机」叠字）。
> * **绝不再手工调 `refreshFullImp`**（坐标会被夹 ⇒ 退化成 A2）。
>
> **离线判据**：`tools/r7s_port_logic_test.lua` 新增场景 **[17]**（8 条）——
> 阶段1 的调用序列必须是「`show(full)` → 把基线打成不可信 → `forceRePaint`」、
> 全程**不出现** `refreshFullImp(`、终态那一笔的显式要求擦**排在** `setDirty` **之前**。
> ⇒ 16 + 8 项 ALL OK。
>
> ⚠️ **真机验收判据**（断电后 `/user/ko_submit.log` 是唯一硬证据）：
> 阶段1 与终态**两笔都应该是 `wfmname=CLEAR`、区域 `0,0,1872,1404`**，
> 且**中间不再出现 `wfmname=A2`** ⇒ 屏上只剩干净的「正在关机…」/「已关机」。
>
> ⭐ **2026-11-06 补记（十）：补记（九）的修法真机判据全过，但用户仍「一直是锁屏界面」—— 根因在窗口栈，不在波形** ——
>
> 2026-11-06 17:15 用户按新代码重启后长按验收。**波形判据全过**：
>
> | up | 帧 | 波形 / 区域 | 判读 |
> |---|---|---|---|
> | 438.76 | `S#5` | `0,0,1872,1404` **`wfmname=CLEAR`** `tag=shutdown_notice` | 阶段1 = **整屏 CLEAR** ✓ |
> | 440.89 | `S#6` | `0,0,1872,1404` **`wfmname=CLEAR`** `tag=shutdown_final` | 终态 = **整屏 CLEAR** ✓ |
> | | | **中间没有 A2** | ✓（旧代码那次有 `A2`+`GL16` 一对，见 17:04 的 `S#15`/`S#16`） |
>
> ⇒ **补记（九）的擦除修法确认生效**（旧代码 17:04 那次阶段1 后面跟着 `A2`+`GL16`；
> 新代码 17:15 这次没有 ⇒ 手工 `refreshFullImp` 确实删干净了）。
>
> **但用户报「长按关机过程中，一直是锁屏界面」** ⇒ 关机屏**根本没画出来**。
> ⇒ 根因是**第三个、也是最老的一个** bug：**窗口栈压栈位置**。
>
> **根因（上游源码可指）**：
>
> 1. `UIManager:show()`（`uimanager.lua:167~186`）靠 `modal` 决定**压栈位置**：
>    * `modal` 的新窗口 ⇒ 压到**栈顶**；
>    * **非 modal 的新窗口 ⇒ 被插到「已开着的 modal 窗口」下面**。
> 2. 锁屏 widget（`build/r7s/koreader-port/r7s-screensaver.lua`）**就是 `modal = true`**
>    （它必须 modal，否则会被插到已开着的对话框下面 ⇒ 锁屏画在菜单背后 —— 见 §10.5）。
>    关机提示屏 widget（`build/r7s/koreader-port/r7s-shutdown.lua`）**只有
>    `covers_fullscreen = true`，没有 `modal`** ⇒ **它不是 modal**。
> 3. `UIManager:_repaint()`（`uimanager.lua:1225` 附近）找「**最上面**的
>    `covers_fullscreen` widget」当 `start_idx` ⇒ **它下面的一律不画**。
>    ⇒ 锁屏状态下：栈 = [主界面, **屏保(modal, covers_fullscreen)**]
>    ⇒ 非 modal 的关机屏被插到**屏保下面** ⇒ `_repaint` 找到的是屏保
>    ⇒ **关机屏压根没被画** ⇒ 缓冲区里还是锁屏封面
>    ⇒ 那一笔整屏 CLEAR 只是**把锁屏封面又清了一遍画上去**（用户看到的还是锁屏）。
>
> **证据（17:15 那次）**：
> * 端口侧仪表 `P#10 up=438.76 ... stack=3` ⇒ **关机屏确实进了窗口栈**
>   （栈 2 → 3）⇒ 但它在**屏保下面** ⇒ 没被画。
> * 对照：**17:04 那次长按是在「未锁屏」状态下**（用户先短按解锁，17:04:04
>   `解锁完成：窗口栈 1 个`，然后才长按）⇒ 栈里没有 modal 的屏保
>   ⇒ 关机屏被压到**栈顶** ⇒ **画出来了** ⇒ 用户第一次看到「正在关机…」。
>   ⇒ **这个 bug 只在「已锁屏」时发作** —— 而「锁屏时想关机」恰恰是最常见的场景。
> * ⚠️ 顺带解释了这个 bug 的**历史**：今天 15:27 / 16:30 那几次「关机画面没整屏擦、
>   封面残留」的观感，很可能是**同一个病**（关机屏没画出来，屏上一直是锁屏封面）
>   与「GL16 不写白」**两件事叠在一起**。
>
> **✅ 修法（2026-11-06 定）**：`R7sShutdownScreen` 加 `modal = true`
> （与屏保 widget 完全一致）⇒ `show()` 把它压到**栈顶** ⇒ `_repaint` 找到的是它
> ⇒ 屏保被跳过 ⇒ **关机屏真的画出来**。
> ⇒ 离线判据：`tools/r7s_port_logic_test.lua` 新增场景 **[18]**（4 条）——
> ① 关机屏 widget 必须有 `covers_fullscreen = true`；② 必须有 `modal = true`；
> ③④ 用**上游压栈规则建模**：modal ⇒ 落栈顶 / 非 modal ⇒ 落栈底。
> ⇒ **16 + 8 + 4 项 ALL OK**。
>
> ⭐ **2026-11-06 补记（十一）：bug C 已下发 + 已在新代码下重启 + 机器与目视判据全过 ⇒ 三个 bug 全部关闭** ——
>
> **下发**（2026-11-06 20:2x，Mac 侧）：`shutdown.lua` md5 `8955354d…` 落到
> `/user/koreader/frontend/device/r7s/shutdown.lua`，回滚件 `.r7s-prev` = `a29937e1…`（旧版）。
> ⚠️ Lua 只在启动时读文件 ⇒ **断电重启后才生效**（`reload` 在开机路径被护栏拒绝，rc=3）。
>
> **验收（2026-11-06 22:23，锁屏态长按）**：
>
> | 判据 | 结果 |
> |---|---|
> | 锁屏态成立 | `22:23:30 上锁（框架 screensaver 栈）；窗口栈 2 个` ✅ |
> | 长按成立 | `22:23:33 按住 1516 ms ⇒ 判为长按` ✅（PMIC 6000 ms 处硬切电，Mac 侧看到 2323 断开） |
> | 阶段1 | `S#14` `0,0,1872,1404` **`wfmname=CLEAR`** `tag=shutdown_notice` ✅ |
> | 终态 | `S#15` `0,0,1872,1404` **`wfmname=CLEAR`** `tag=shutdown_final` ✅ |
> | 中间 | **无 `wfmname=A2`** ✅ |
> | 压栈 | `P#40 … stack=3`（关机屏进栈）✅ |
> | **目视** | **用户确认屏上出现「正在关机」** ⇒ 关机屏画在锁屏**之上** ✅ |
>
> ⇒ **`modal = true` 的修法生效**：缺它时屏上**一直是锁屏封面**（关机画面根本不存在），
> 现在白底「正在关机…」直接盖住锁屏。
>
> ⚠️ **两条复现要点（下次别再踩）**：
> 1. **端口的短按/长按分界 ≈ 1.5 s**（实测 1356 ms = 短按 ⇒ 走「唤醒/解锁」⇒ 锁屏没了；
>    1516 ms = 长按）。⇒ 要测「锁屏态长按」必须**先短按锁屏**（明显短于 1.5 s），
>    **长按前不要再碰电源键**，否则长按时栈里已没有屏保 ⇒ 测的就不是这条路。
> 2. **账本给不出压栈顺序**：补丁层的 `show=` 是**耗时**不是栈位，`stack=` 只有深度
>    ⇒ 「关机屏有没有画在屏保上面」**只能靠人眼**。
>    旁证：`P#… cls=ScreenSaver stack=N` 能告诉你「栈里此刻有没有屏保」。
>
> 📄 完整过程与原始账本切片：`docs/handoff/2026-11-06-shutdown-modal-deploy-and-net-selfcheck-skip.md`。
>
> ⚠️ **仍然未验的两条**（不是 bug C）：
> * **bug A**（取消断电后补发的 press/release）**至今没被真机触发过** ——
>   修法是取消分支立 1.2 s 窗口；原始记录（14:04）证明「0.64 s 后补发 `held=0 ms`」确实存在。
> * **开机时的网络自检假阴性**已于同日用**三态**修掉（见 §10.3 与
>   `docs/07-hardware/SPEC-network-single-owner.md` 的 P4 补记）。

> ⭐ **2026-11-07 补记（十二）：原厂关机链查证 + PMU 型号 + 关机时间线实测 + 「提交点」语义定案**
>
> **① 原厂的长按关机链，在本板上是「两头都断」的**（逐条查证，2026-11-07 01:0x）：
>
> | 环节 | 原文 | 本板实测 |
> |---|---|---|
> | udev 规则 | `/etc/udev/rules.d/50-udev-default.rules:200-201` → `ACTION=="change", KERNEL=="zlspower", RUN+="/opt/script/power_button"` | ❌ **设备不存在**：`/sys/class/input/` 只有 event0–6（`pmu1736-powerkey` / audiocodec / gpio-keys / goodix-ts / goodix-pen / bma250 / switch）；`find /sys -name '*zlspower*'` 空；`dmesg \| grep -ic zlspower` = **0** ⇒ **规则永不触发** |
> | 脚本 | `/opt/script/power_button*`（5 个变体）→ `POWERKEY==long` → `poweroffnotifier 1` | ✅ 脚本在，但入口进不来 |
> | 通知 | `/opt/script/poweroffnotifier 1` → `msgnotifier "poweroff()"` ×2 → `/tmp/serv_systemsock` → qpe 画 `/home/close.bmp` | ⚠️ 需要 qpe 在跑（KOReader 模式下 qpe 整场不启动） |
> | 末端 | `/opt/script/poweroff` 末行裸 `poweroff`（busybox） | ❌ **空操作**：2026-10-26 实测 rc=0、无 stderr，**设备没关** |
>
> ⇒ **原厂的「关机画面」只是画面**；原厂真正的断电**同样只能靠 PMU 的 6 s 硬切电**。
> ⇒ **原厂也没有「取消」这一步**（链上没有这个分支）⇒ 这就是 KOReader 侧新语义的参照。
>
> **② PMU 型号 = `pmu1736`，电源键是一个 input 设备**：
> `/proc/bus/input/devices` 里 `N: Name="pmu1736-powerkey"` / `Handlers=event0`；
> 平台设备 `/sys/devices/platform/soc/pmu0/`（子设备 `pmu1736-regulator` / `-gpio` / `-powerkey`）。
> ⇒ 之前文档里「`zlspower` 设备」的说法只对**别的板子**成立，对本板是错的。
>
> **③ 这台机器没有软件断电通路**（2026-11-07 穷举）：
>
> | 通路 | 实测 |
> |---|---|
> | busybox `poweroff`（`reboot(RB_POWER_OFF)` → `pm_power_off`） | ❌ rc=0 但设备没关（2026-10-26） |
> | `echo off > /sys/power/state` | ❌ rc=1（该内核只支持 `freeze standby mem`） |
> | `/proc/sys/pm/poweroff` | ❌ 文件不存在 |
> | `pmu1736_power_off`（内核里**确实有**这个函数，`T pmu1736_power_off`） | ❌ **没接上** `pm_power_off`（`B pm_power_off` 指针未被赋值）⇒ 没有用户态入口 |
> | PMU 平台设备的 sysfs 属性 | ❌ `/sys/devices/platform/soc/pmu0/` 只有 `driver/of_node/power/uevent/…`，**无可写属性** |
> | `/dev/misc` + 厂商 `misc_ctl` | ❌ `/dev/misc` 不存在（`misc_ctl` 是死工具） |
> | `/dev/sunxi-reg`（厂商 `ioctl` 工具唯一没动过的 misc 设备） | ⚠️ 厂商脚本里**从未**对它下过命令（`ioctl` 只用于 `/dev/fb0` 与 `/dev/disp`） |
> | 读内核变量 `pm_power_off` 的值 | ❌ `/proc/kcore` 不存在（CONFIG_PROC_KCORE 未开）、无 `/dev/mem` |
> | busybox `reboot`（`reboot(RB_AUTOBOOT)`） | ⚠️ **从未实测**（内核里 `pm_restart` 这个符号**不存在**，只有 `register_restart_handler` 机制 ⇒ sunxi 可能把 PMU 的断电/复位挂在 restart handler 上）⇒ **唯一还值得一探的候选**，但用户已明确「不测 reboot」 |
>
> ⇒ **唯一能让设备真的断电的，仍然是 PMU 硬件的 6 s 长按。**
>
> **④ 关机时间线（真机实测，2026-11-06 22:23 那次**真断电**，`/user/ko_r7s.log`）**：
>
> | 相对按下 | 事件 | 日志 |
> |---|---|---|
> | +1.52 s | 判为长按 | `up=886.83 电源键：按住 1516 ms 且**仍按着**` |
> | +2.20 s | 「正在关机…」上屏（整屏 CLEAR） | `up=887.51 关机提示屏「正在关机…」已 forceRePaint 上屏` |
> | +4.21 s | 终态「已关机」准备上屏 | `up=889.52 关机提示已切成终态「已关机」` |
> | +4.31 s | 终态已上屏 | `up=889.62 终态已 forceRePaint 上屏` |
> | **+6.00 s** | **PMU 硬切电** | Mac 侧看到 2323 断开 |
>
> ⇒ ⭐ **订正**：老文档（2026-10-27）写的「`pmu_powkey_off_time` 从**长按判定**起算 ⇒ 切电 ≈ 按下+7.5 s」
> **是错的** ⇒ 实际是**从按下起算 = 按下+6.00 s**（`pmu_powkey_off_time=0x1770`）。
> ⇒ 「已关机」上屏（+4.31 s）与真正断电（+6.00 s）之间有 **1.69 s**。
>
> **⑤ 「提交点」语义（2026-11-07 用户拍板）**：
> 用户原话：「出现『已关机』字样的那一刻就是提交点，此后松手不允许取消」
> /「我甚至觉得 koa 的长按到一定时间长度之后也不应该取消」。
>
> | 阶段 | 语义 |
> |---|---|
> | 判定长按（+1.52 s）→ 终态上屏（+4.31 s）之前松手 | **取消**（撤屏、刷回原画面）—— 旧行为不变 |
> | 终态「已关机」上屏（+4.31 s）= **提交点** | 提交**不可撤销** |
> | 提交点之后松手 | **忽略**（不撤屏、不回正文界面）—— 原厂同款 |
> | 提交后 PMU 到底也没切电（用户在 +4.31→+6.00 s 之间松了手） | 安全网**不撤屏**，把副标题改成「未断电 · 请再长按电源键」（标题保留「已关机」= 提交标记），前光恢复 |
> | 提交态下**再次按下** | 撤掉「已关机」屏 + 重来一轮（设备还活着时用户唯一的出路；PMU 的计时器随新的一次按下重新开始） |
>
> ⇒ 实现：`build/r7s/koreader-port/device-r7s.lua`（`r7s_power_committed` 状态 + 三处分支）
> + `build/r7s/koreader-port/r7s-shutdown.lua`（`setSurvivedState()`）。
> ⇒ 离线判据：`tools/r7s_port_logic_test.lua` 场景 **[19]**（11 条）⇒ **39 项 ALL OK**。
>
> ⭐ **2026-11-07 真机验收全过**（下发两个文件 + 重启，13:48 / 15:23 / 15:28 三轮）：
>
> | # | 场景 | 机器判据 | 结果 |
> |---|---|---|---|
> | V0 | 重启 + 新代码生效 | 端口 down→up；**telnet 在 up≈21 s 可达**；`device.lua` md5 `1ff0e3a2…`；KOReader 换新 pid；guard `healthy`；自检 `SKIP→PASS` | ✅ |
> | V1 | 短按 214 ms | `松手（按住 214 ms）⇒ 短按，执行动作` → 唤醒/解锁；**无关机屏** | ✅ |
> | V2 | 长按 ~3 s 后松手（**提交前**） | `长按后松手 ⇒ PMIC 取消断电 ⇒ 撤掉关机提示`；`S#15 CLEAR tag=shutdown_notice` | ✅ 旧行为不变 |
> | **bug A** | 取消后 PMIC 补发按下 | `忽略「PMIC 取消断电」后补发的那一次按下（不锁屏）` ⇒ **真机首次触发且被正确吞掉** | ✅ **关闭** |
> | V3 | 按住不放直到真断电 | `up=5887.84 按下` → `+1.51 长按判定` → `+2.16 提示屏` → `+4.30 终态` → **断电 +5.3 s**；`S#22/S#23` 两笔整屏 CLEAR、其间无 A2 | ✅ |
> | **V4** | **提交后松手**（★ 核心） | `电源键：**已提交**（终态「已关机」已上屏）⇒ 忽略这次松手，不再撤销关机` ⇒ **屏上保留「已关机」，不回正文界面** | ✅ |
> | V4b | 提交后 PMU 没切电 | `PMIC 到点没有切电（已提交、但设备还活着）⇒ 保留「已关机」屏，副标题改成「未断电 · 请再长按电源键」`（`S#19 CLEAR`，栈仍 3） | ✅ |
> | V5 | 提交态下再按一次 | `已提交态下再次按下 ⇒ 撤掉「已关机」屏、重新开始一轮` ⇒ 随后短按解锁 ⇒ 回主界面（栈 1 个） | ✅ |
>
> ⇒ **⭐ PMU 切电 = 物理按下 + 6000 ms**（DT 值）**三次实测全部吻合**：
> ① 2026-11-06 22:23：press+6.00 s；② 2026-11-07 13:48：press+≈6 s；
> ③ 2026-11-07 15:28：press+**5.3 s**（= 物理 +6.0 s，**输入事件上报滞后 ≈0.7 s**）。
> ⇒ 「已关机」上屏（press+4.30 s）⇒ 距断电还有 **~1.0 s** ⇒ CLEAR 波形（~0.46 s）来得及跑完 ⇒ 冻住的是**完整**的「已关机」。
>
> ⚠️⚠️ **本轮踩到的两个「工具坑」（都不是设备的问题，但都害我误判了）**：
>
> | 坑 | 现象 | 真因 | 判别方法 |
> |---|---|---|---|
> | **macOS ARP 缓存** | 设备**开机后 19 分钟**连不上（端口 up→down→up 之间空 18.5 min） | Mac 的 ARP 表里 `192.168.1.8` 指向了**错误的目标**（路由器会代答 ARP）⇒ SYN 送不到设备；macOS 的 ARP TTL ≈ 20 min ⇒ 到期重查才通 | **交叉核对设备侧**：`/proc/uptime`、冷启动探针 `/user/r7s_coldboot.log`（`ip=… sp=1 cr=1`）、`netstat -ltn`（`:::2323 LISTEN`）—— 本次探针显示 up=11 s 全起、up≈37 s 拿到 IP、telnetd 在 up=6 s 就在听 ⇒ **设备一直好的** |
> | **端口监视器滞后** | 粗粒度（2 s 轮询 + `nc -w 2`）把「按下→断电」量成 **33 s** | 那个脚本一轮要 ~4 s，且偶尔被拖到 26 s | **细粒度（0.5 s）监视器**量到 **5.3 s**（= 物理 +6.0 s − 0.7 s 事件滞后）⇒ 与 DT 完全一致 |
>
> ⇒ **教训：「Mac 连不上」≠「设备没起来」** ⇒ 每次判断设备状态，必须**先看设备侧 uptime / 探针记录**，再下结论。
>
> 📄 完整过程：`docs/handoff/2026-11-07-shutdown-commit-point-and-pmu-poweroff-audit.md`。
> 📄 本轮真机验收：`docs/handoff/2026-11-07-shutdown-commit-point-accepted-on-device.md`。
>
> ⭐ **2026-11-07 补记（十三）：账本时钟锚点 `A`（跨时钟比较的必备换算）**
>
> **问题**：`ko_submit.log` 里混着两套时钟 —— **行首 epoch 是墙钟**（`gettimeofday`，
> `build/r7s/koreader-port/fb_sunxi.device.lua:45-50` 的 `trace_ms()`），
> 而 **`P#` 行的 `up=` 与 dmesg 的 `[ up ]` 是 BOOTTIME** ⇒ **两者不能直接相减**。
>
> **解法**：差一个常数锚点 `A`（=「墙钟意义上的 up=0 时刻」= **开机瞬间**，因为开机 ~8 s 处 `hwclock -s` 会整体改时钟）。
> **零成本标定法**：**同一个账本文件里**的 `P#` 行同时带「行首 epoch（墙钟）」与「`up=`（BOOTTIME）」⇒ 同瞬间配对：
>
> ```
> 1794039242047.8 P#348 up=2721.23   ⇒  A = 1794039242047.8 − 2721230 = 1794036520817.8
> 1794039242551.2 P#349 up=2721.73   ⇒  A = 1794039242551.2 − 2721730 = 1794036520821.2
>                                     ⇒  A ≈ 1794036520.82 s（两次差 3.4 ms）
> ```
>
> **独立验证**：本次开机 = 2026-11-07 15:28:41 CST = epoch **1794036521** ⇒ 与 `A` 吻合到 **0.2 s** ✔
> ⇒ **换算公式（每次开机重算 `A`）**：`up = epoch_ms / 1000 − A`
>
> **用它得到的第一个新结论**（2026-11-07 16:2x，只读 + 一次受控写实验）：
>
> | 事件 | 原始值 | 换算后 up |
> |---|---|---|
> | 账本 `S#231`（整屏 CLEAR） | epoch `1794039410201.7` | 2889.382 s |
> | 账本 `R#231`（ioctl 返回，`dt=62 ms`） | epoch `1794039410264.7` | 2889.445 s |
> | dmesg `try set_eink_power_state: 1`（面板上电 = 刷新真正开始） | `[2889.981062]` | 2889.981 s |
>
> ⇒ **`S#` → 面板开始上电 = 0.60 s**（第二次样本 `S#253`：3555.763 → 3556.365 = **+0.601 s**，模式完全一致）
> ⇒ 而 **ioctl 本身只要 63 ms** ⇒ **这 0.60 s 在「ioctl 返回之后、面板动之前」= 提交是异步的**
> ⇒ ⭐ **写 `/user` 不背这个锅**：受控实验（只写 `/user/.wtest` 临时文件，跑完即删）
>   ⇒ **50 次 `open`+`append`+`close` < 1 s**、`sync` < 1 s、eMMC 错误 **0 行**
>   ⇒ 与 §13.C「2026-10-27 实测追加一行 = 0.00 s」一致 ⇒ **2026-10-27 那次 1.04 s 是暂态**
> ⇒ ⇒ **这段延迟不影响关机时序**（终态帧走 `forceRePaint()`，同步等到 `DISP_EINK_WAIT_FRAME_SYNC_COMPLETE`
>   ⇒ 延迟被吸收在「已上屏」时刻内；实测终态上屏 press+4.30 s vs 切电 press+5.3 s，
>   且**用户已目视确认断电瞬间屏上是完整的「已关机」帧**）
> ⇒ 📄 完整证据 + 复现命令：`docs/debug/2026-11-07-ledger-clock-anchor-and-user-write-latency.md`
> ⚠️ **别把 dmesg 的 `power_state` 与账本硬配对** —— 那里还有没有对应提交的独立上电（约 60 s 一次）。

### 10.4 我们适配侧的两处真缺口（放大器）

| # | 缺口 | 后果 | 解法（2026-11-03 设计已定） |
|---|---|---|---|
| ① | `Device:supportsScreensaver() return false`（`device-r7s.lua:500`）+ 厂商挂起入口被 `pidof qpe` 挡住 | KOReader 模式下**设备永不挂起** ⇒ 插件的空转永远停不下来 | 广播 `"Suspend"`（**不挂起**）—— 见 §10.3 |
| ② | 自绘「息屏」`Device:lock_screen()`（`device-r7s.lua:1111`）**只动面板，不通知 reader 生命周期** | 用户按电源键息屏后，插件仍认为"有人在读"，继续按墙钟记账 | 锁屏归位到框架 `ScreenSaverWidget` + 进入/退出时广播 `"Suspend"`/`"Resume"` —— **2026-11-03 已实现并真机验证**（见 §10.5） |

对照 KOReader 通用 `Device:onPowerEvent`（`generic/device.lua:414-497`）本来会做四件事：
`Screensaver:setup()/show()`（**画面层**，与睡眠层是分开的）、`network_manager:disableWifi()`
（⇒ 断 telnet ⇒ 禁用；且我们 `hasWifiToggle = yes`，`device-r7s.lua:317` ⇒ 走那条路必掉线）、
`powerd:beforeSuspend()` ⇒ `_beforeSuspend(false)` ⇒ **广播 `"Suspend"`**（这正是我们要的那一件）、
`rescheduleSuspend()`（⇒ 真挂起 ⇒ 禁用）。
⇒ **只要单独取「画面层 + 广播」这一层即可，不必碰整条通用路径**（我们继续重写 `onPowerEvent`）。
⚠️ 「上游 screensaver 在 portrait 下会切屏幕旋转」这个旧理由**已证伪**：`screensaver.lua:330` `modeExpectsPortrait()`
只对图片类模式为真，**message 模式不切旋转**；旋转只发生在 `:474` 的图片模式块内。

**KOReader 卡死自救链**（已部署）：卡死形态是 D 状态卡在 `DISP_EINK_UPDATE2`（`/proc/<pid>/syscall` 恒 `0 <fd> 0x406`，wchan 在 `disp_ioctl` 内）⇒ `SIGKILL` 排不进去 ⇒ **主恢复是重启，不是 kill**。接线：`koreader-launch.sh` 在 exec 前 `setsid` 起 `ko-watch.sh` 盯 `$$`（exec 只换映像不换 pid ⇒ `$$` 就是 `reader.lua`），动作 `reboot`。误判防线：连中次数 2→**3**（≥9 s 窗口，一次 e-ink 全刷本身就能占住该 ioctl），可用 `KO_WATCH_HITS` 覆盖。熔断：命中 `/user/r7s_ko_wedged` 即拒启（`exit 78`），且**拒绝检查必须排在武装 watcher 之前**（顺序反了会先打印 `ko-watch armed` 再打印拒绝）。计数清零走 `KO_WATCH_GRACE=180 s` 宽限期到点清零 —— wrapper 的清零走不到「进 KOReader」那条路径，因为 `koreader-launch.sh` 不返回。离线自检 `tools/r7s_kowatch_check.sh` 7 组 17 项 ALL OK。

完整踩坑记录见 `docs/debug/2026-10-17-koreader-porting-debug-handbook.md`。

### 10.5 锁屏归位框架 screensaver 栈（2026-11-03 已装机并真机验证）

实现：`build/r7s/koreader-port/r7s-screensaver.lua`（装机为 `/user/koreader/frontend/device/r7s/screensaver.lua`）
= `ScreenSaverWidget:extend{}`，内容 widget 仍是自绘的 `r7s-lockscreen.lua`。
端口侧：`build/r7s/koreader-port/device-r7s.lua` 的 `lock_screen` / `unlock_screen` + 模块级状态机 `r7s_set_user_present`。

**三件容易再踩的事**（每条都有真机/源码证据）：

1. **`Screensaver:show()` 的五项必须复刻**：`covers_fullscreen`（基类没这个默认值 ⇒ 不传就盖不满，
   正文会透出来）/ `modal`（`uimanager.lua:168-186` 用它决定压栈位置 ⇒ 非 modal 的新窗口会被插到
   已开着的 modal 对话框**下面** ⇒ 菜单没关时按电源键，锁屏画在菜单背后）/ `dithered` /
   `setIgnoreTouchInput(false)` / `show(...,"full")`。
   ⚠️ 第四项框架其实**白送**（`uimanager.lua:193-196` 的 show 尾部已经做了），
   但**必须在 show 之后**调（之前调会清掉 `_input_gestures_disabled` ⇒ show 的复原分支不跑
   ⇒ `_restored_input_gestures` 不置位 ⇒ close 不会把手势禁回去 ⇒ **悄悄改了框架语义**）。
2. **无参 `UIManager:close(self)` ⇒ `_refresh(nil)` 什么都不刷**（`uimanager.lua:1122-1127` 直接 `return`）
   ⇒ e-ink 保持最后一帧 ⇒ **必须传 `"full"`**。
   ⚠️ 而且基类把 `onTap` / `onAnyKeyPressed` / `onExitScreensaver` 用**赋值**绑到了自己的 `onClose`
   （`screensaverwidget.lua:58-60`）⇒ 子类只覆盖 `onClose` **不会**影响这三个 ⇒ 必须在子类里**重绑**。
3. **`onCloseWidget` 执行时 widget 还在窗口栈上**（`uimanager.lua:225` 早于 `:232-237` 的摘栈）
   ⇒ 重绘与 `Resume` 都要挪到下一 tick，且要与「再次上锁」互斥（epoch 守卫）。

**本机特有的两条（不是通用 KOReader 行为）**：

- **点屏幕也能解锁** —— 这是框架 `ScreenSaverWidget` 的既有行为（`onTap` → `onClose`），
  上游 KOReader 自带的息屏屏**也是**点一下就关 ⇒ 我们继承它。锁屏文案因此写成
  「点屏幕或按电源键解锁」。
- **白底擦不掉黑字 —— 「写白」≠「擦掉」** —— 本机 e-ink 的 `PARTIAL` 语义是「**只加黑不擦黑**」
  （`build/r7s/koreader-port/fb_sunxi.device.lua`：`disp_update` 只在 `is_flashing=false` 时加
  `EINK_PARTIAL_MODE`）⇒ 局部刷新后旧墨留在屏上（翻页留上一页的字）。
  ⇒ **清残影必须用能复位像素的整屏波形**。
  ⚠️ **2026-11-04 真机订正（两次）**：
  1. **端口的清墨策略曾默认 `erase=gl16`**，理由是「GL16 不带 PARTIAL 能写白、一笔到位、
     不黑白闪」—— **这个理由是错的**：「写白」在 e-ink 上是「别碰那些黑颗粒」⇒ 看着白了、**墨还在**。
     硬件账本实录（`/user/ko_submit.log`）：升格那一笔提交的是
     `mode=0x80000020 wfm=32(GL16) flash=true nomerge=true`（整屏、不带 PARTIAL），
     **用户既没看到闪、旧字也没被清掉** ⇒ 那一档是**空动作**。
  2. **改用 `gc16` 后用户仍嫌闪**：GC16 是三段（**黑 → 白 → 目标**）⇒ 用户看到
     「先黑一下、再迅速白两下」。⇒ 又试了驱动里的 **`EINK_CLEAR_MODE`（= 0x88）**：
     - **清得掉旧墨**（用户确认残影清了）✅
     - **自己就把目标图像画上屏**（用户观感：「像 PPT 换页的溶解特效」）✅
       ⇒ **不需要补画那一笔 GL16** ⇒ 少一次提交、少一次闪
     - 少了黑段 ⇒ 用户只看到「**白一下**」，几乎看不出来 ✅
     - 账本实录：`S#37 mode=0x80000088 wfm=136 info=0xffffffff80000000 flash=true nomerge=true wfmname=CLEAR`
       + `R#37 ret=0 dt=53 errno=0`（驱动接受，没卡管线）
  ⇒ **现在默认是 `erase=clear`**（`/user/r7s_wave_policy`，1 秒内生效、**不用重装**），
  端口的**兜底默认**也同步改成 `clear`（策略文件缺失时不会退回空动作）。
  ⇒ ⚠️ `clear` 是**整屏**波形（区域参数多半被忽略 ⇒ 整块清白）⇒ 端口对**非整屏**请求
  自动退回 `a2`（`ERASE_RECIPE.clear.full_only` 守卫）。
  ⇒ **要更少闪就调上游的 `full_refresh_count`**（本机 6 ⇒ 每 6 页清一次）；
  **不要退回 `gl16`**（空动作），**也不要退回 `gc16`**（多一个黑段 + 多一笔补画）。
  ⚠️ **2026-11-08 第三次订正（v13）：「清得掉旧墨」≠「能复位像素」。**
     真机实证（2026-11-08 21:18，设置面板切 tab）：
     * 切 tab 后的**缓冲真值干净**（`/tmp/ko_dump.png`：整屏只有 2 个实心灰块 = 两个药丸，
       **无任何重叠块**）；**整屏 CLEAR 也确实提交了**
       （`S#7 mode=0x80000088 wfmname=CLEAR`、`R#7 ret=0 dt=63`）；
       **面板上仍然叠字**（「96中」+ 四道白竖条）。
     * 那个「96」= **Zoom (dpi)** 的值（`frontend/ui/data/creoptions.lua:339`，
       `toggle = {off, 48, 96¹’¹, 167, 212, 300}`、`default_value = 96`）
       ⇒ 是**上一个 tab 的灰滑块**残留在新 tab 的灰药丸底下（两次照片鬼影逐像素一致）。
     ⇒ **CLEAR（0x88）本身也是一次 16 阶写入**（实测 63 ms —— 这台面板一轮黑白闪要 ~1 s，
       63 ms 根本不够做一轮复位）⇒ **它不复位**。
       它「清得掉旧墨」是因为**旧墨所在处被写成了白**（写白 = 完整复位脉冲），
       **不是**因为它能把像素复位。
     ⇒ **16 阶写入里：写白 = 复位脉冲；写灰 = 局部脉冲** ⇒ 灰底下那层旧结构还在
       ⇒ **画中灰之前必须先做一次真正的复位**（唯一被真机证实能复位像素的波形 = **GC16**）。
     ⇒ 端口 v13 新增策略档 **`gray=gc16`**：**GC16 整屏复位 → CLEAR 16 阶重画**
       （`/user/r7s_wave_policy`，1 秒生效、**不用重装、不用重启**；端口兜底默认同步）。
     ⇒ 代价：**切 tab 时多一次整屏黑白闪**（「画灰必须先复位」的物理代价，回不了头）。
     ⇒ 证据链与装机步骤：`docs/handoff/2026-11-08-settings-tab-gray-residue-v13-fix.md`。
  ⚠️ **2026-11-09 第四次订正（v14）：「GC16 复位 → 16 阶画」必须**隔开**提交。**
     v13 把 GC16 与 CLEAR **挨着**提交（间隔 25 ms）⇒ 用户 2026-11-08 23:08 反馈
     「有些应该显示灰色的地方，它现在显示得很浅」（v12 时灰是实心中灰 ⇒ **回归**）。
     真因（帧迹 + dmesg + 照片三方对账）：
     * **帧迹**：GC16 的 `R# dt=29`；紧接着 CLEAR 的 `R# dt=625/518/515/504`。
       **对照**：单独一笔 CLEAR 的 `dt` 只有 **55–63 ms**
       ⇒ **`dt` 就是「提交时 EPDC 忙不忙」的指纹**（忙 ⇒ 这笔**被丢**）。
     * **dmesg**：一次「GC16+CLEAR」只有 **1 个 `eink_new_process begin`**（GC16 的），
       **CLEAR 没有自己的 EPDC 过程** ⇒ **它从未落屏**。
       对照：单独一笔 CLEAR 会产生一段 2 段式 `power_state`、但**没有** `begin`。
     * **面板结果**：停在 **GC16 的二阶画面** ⇒ 灰药丸 = 白底白字 ⇒ 「很浅」。
     ⇒ **这块面板的驱动会把「EPDC 忙时提交」的更新丢掉/合并。**
     ⇒ 本机**没有可用的等待原语**：`marker_data[0]` **恒为 0**（驱动不回填帧标记）
       ⇒ `mech_wait_update_complete` / `refreshWaitForLastImp()` 都是**空操作**
       （帧迹里 0 条 `W ` 行）⇒ 只能**定长等待**。
     ⇒ 标定：EPDC 忙窗 = **begin 延迟 ~0.4 s** + **波形 ~1.05–1.2 s** ⇒ 取 **2000 ms**。
     ⇒ 端口 v14：新增 `r7s_wait_epdc()`，策略键 **`epdcwait=<毫秒>`**（默认 2000，0 = 不等）。
     ⇒ 证据链与装机步骤：`docs/handoff/2026-11-09-settings-tab-gray-v14-epdc-wait.md`。
     ⚠️ 由此推出一条通用结论：**任何「整屏波形之后紧跟一笔补画」的配方都要等** ——
       端口 v14 同时修了擦除分支的同一个坑（GC16 擦 → GL16 补画）。
  ⚠️ **2026-11-09 第五次订正（v14 真机验收）：「CLEAR 被丢」只解释 v13，不是灰浅的根因。**
     v14 把等待加上后，**CLEAR 确实落屏了**（dmesg 出现 `mode=0x88` 的波形执行；
     帧迹里那笔的 `R# dt` 从 500–625 ms 回到 **64–66 ms** = 提交时 EPDC 空闲），
     **但灰仍然很浅**（用户：「没灰很浅，而且顿两秒，屎一样」）。
     ⇒ **「灰浅」还有一个独立原因**，两个待验假设：
       * **H-A**：这块面板**16 阶写入的「灰」本来就只能画成浅灰**
         （写灰 = 局部脉冲，驱动不到中灰）⇒ v12 照片里那块「深灰药丸」
         其实是**旧 tab 的灰滑块透出来**（=「96中」鬼影本身）造成的错觉。
       * **H-B**：`CLEAR(0x88)` 的**灰质量差**，而 `GL16(0x20)` 不带 PARTIAL 能画正常中灰。
     ⇒ 下一步实验（热切策略、**不用重启**）：`gray=gl16`（单笔整屏 16 阶 ⇒ 顺便消掉 2 秒等待）。
     ⇒ **教训**：「21:18 照片里药丸是深灰」≠「CLEAR 能画出中灰」——
       那张照片是**没有 GC16 复位**的 v12 状态，深灰可能来自**鬼影**。
       ⇒ 判断「面板能不能画某个灰」**必须用「先复位、再画」的干净面板**，否则会被旧墨污染。
  ⚠️ **2026-11-09 第六次订正（v15）：灰浅的真正根因＝「整屏笔根本没落屏」。**
     —— **H-A 与 H-B 都被推翻**；「灰变浅」其实是「**灰时有时无**」。
     * **关键观察（用户，2026-11-09）**：六个 tab 里，灰药丸**有时候是实心中灰、
       有时候几乎看不见** ⇒ 不是「画不出中灰」，而是「**看的是残留**」。
     * **帧迹（决定性）**：切一次 tab 实际是**两笔**——
       `S# DU  局部  xywh=1762,<y>,94,188`（KOReader 画右侧 tab 栏高亮）
       → **50 ms 后** → `S# GC16/GL16 整屏  xywh=0,0,1872,1404`（端口的灰度升级）。
       ⇒ **整屏笔紧跟在局部笔后面**。
     * **dmesg（落屏指纹）**：**该笔有没有自己的 2 段式 `power_state 1 … 0`**。
       - DU：有自己的 power 段 ⇒ 真落屏，**并且占住 EPDC ~0.6 s**
         （copy → power_state 0 实测 610 ms）。
       - 紧随的整屏笔：只有 `mode=0x4/0x20` 打印在 DU 的 power 段**内部**、
         **没有自己的 power 段** ⇒ **被驱动吞掉，从未落屏**。
       - **单独一笔整屏笔**（前面隔得够久）：有**自己的** 2 段式 power 段
         ⇒ 落屏；且 FULL GC16 落屏后**驱动自动接一笔 `mode=0x84`（GU16）**
         ⇒ **16 阶灰是真的画出来了**。
       - ⚠️ **`eink_new_process begin` 每个 EPDC 事务只打印一次**（事务开头），
         **不能**拿它区分单笔 ⇒ 判据是「**自己的 power 段**」。
     * ⇒ **面板完全有能力画实心中灰**（H-A 推翻）；
       灰度质量也不是问题（H-B 推翻：能落屏的整屏笔画出来就是实的）。
     * ⇒ **v14 的 `epdcwait` 闸门放错了位置**：它等的是「**端口自己**两笔整屏之间」，
       **管不到「别人（上游局部笔）刚发过一笔」** ⇒ 这就是 v13/v14 都失败的原因。
     * ⇒ **v15 修法**：新增策略键 **`epdcwait_local`（默认 700 ms）**——
       **整屏笔提交之前**，若上一笔是**局部（PARTIAL）**笔 ⇒ 等它的事务结束再提交
       （阈值 = DU 事务实测 610 ms + 余量）。
       判定「本次是整屏笔」**只看 `skip_partial`**（端口自己标记「不带 PARTIAL、走整屏波形」）
       ⇒ 不调 `fb:_isFullScreen()`（它依赖 `fb:getRotationMode()`，**离线测试桩没有**）。
     * ✅ **2026-11-09 10:25 真机验收通过**：装机 v15（md5 `36a50788…`）+ 重启后，
       用户连切三次 tab —— 人眼「**可以了，很好**」；帧迹让路 **560/590/600 ms**
       （= 700 − gap）、整屏笔 `R# dt` **28–30 ms**（EPDC 空闲）；
       dmesg 里 GC16 有**自己的 2 段式 power 段** ⇒ 真落屏。
     * ⇒ **新的通用结论**：这块面板上「整屏笔没落屏」的判据是**帧迹 + dmesg 双证**
       （帧迹有 `S#` ≠ 落屏；**dmesg 里没有自己的 2 段式 power 段 = 没落屏**）。
       ⇒ 任何「改了刷新配方但面板没变」的怀疑，**先查那笔有没有自己的 power 段**。
     ⇒ 证据链：`docs/handoff/2026-11-09-gray-pill-intermittent-eepdc-swallow-rootcause.md`。
  ⚠️ **2026-11-26 第七次订正（v18）：「GC16 复位 → 等 2 秒 → CLEAR 补画」整段是冗余的。**
     —— 三段真机证据（账本 + dmesg + 人眼，2026-11-26 晚）：
     * **E2（那 2 秒是重复等待）**：v14 当年加 `epdcwait=2000` 的前提是
       「本机没有可用的等待原语」（`marker_data[0]` 恒 0 ⇒ 上游的
       `refreshWaitForLastImp()` 是空操作）。**但我们自己的 `disp_submit` 不是这么写的**：
       它对**每个 `is_flashing` 提交**都无条件调 `mech_wait_update_complete(marker)`
       （**没有** `marker ~= 0` 的判断）⇒ **那个 ioctl 是真在等**。
       账本证据：`R#`（ioctl 返回）→ 下一条 `W#` 之间**稳定 537–563 ms**；
       dmesg 同一笔面板做完只要 **476 ms** ⇒ 等的正是「面板做完这一笔」。
       ⇒ 把 `epdcwait` 设 0 实测：**灰底正常、无竖条纹、画面完整**（人眼），
         每次灰度更新**省 1.97 s**（间隔 2565 ms → 593 ms）。
     * **E1（GC16 自己就画 16 阶灰）**：切到诊断档 `gray=gc16only`
       （**只复位、不补画**）⇒ dmesg 里每次交互**只有一笔 `mode=0x4`（GC16）**、
       **没有第二笔 `mode=0x88`（CLEAR）** ⇒ 人眼「**灰还在、字清楚**」
       ⇒ **GC16 = 复位 + 16 阶画，一步到位** ⇒ 补画那笔是冗余。
     * ⇒ **v18：灰度路径改成「单笔 GC16」**（删掉等 2 秒 + 删掉 CLEAR 补画）
       ⇒ 一次灰度更新 **~2.5–3.2 s → ~0.55 s**（一次面板事务）。
     * ⇒ 旧的「等 + 补画」降级成**回退档 `gray=gc16_clear`**（改一行策略即可 A/B）。
     * ⚠️ **唤醒重画的 `wake:settle` 等待必须留着**（唤醒后第一笔可能落进 EPDC 的启动忙窗
       ⇒ 半张更新 = 竖条纹，2026-11-26 真机实证）⇒ `epdcwait` 现在只管擦除路径与唤醒路径。
     * ⚠️ **「写灰不复位」这条物理结论不变**：GC16 能画 16 阶灰，**但它仍然是「先复位」**；
       真正省掉的是**第二次 16 阶写入**，不是复位本身 ⇒ 灰底下不会透旧内容。
     * ⇒ 证据链：`docs/handoff/2026-11-26-v18-gray-one-pass-gc16.md`。
     * ✅ **2026-11-26 21:00 重启验收通过**：fb md5 `ced4f6e0…` 已生效；账本里灰度更新
       **只有一笔 `mode=0x4`（GC16）**、**没有 `W# epdc wait 2000`**；从 `flash_req`
       到提交完成 **299 ms**；人眼「**还可以，可以接受**」「灰底正常、文字清楚」「**没有竖条纹**」。
     * ⚠️ **竖条纹还有一条替代假说（用户 2026-11-26 提出）**：「**电量低 ⇒ 硬件觉得出问题了
       ⇒ 留下残影**」。它与「整屏 CLEAR 风暴 ⇒ 面板被更新了一半」**不互斥**（低电压也可能让
       驱动中途放弃一次刷新 ⇒ 同样半张）。⇒ **判别法（便宜）**：再出现竖条纹先看 `capacity` ——
       电压正常 ⇒ 风暴；电压低 ⇒ 供电。**注意**：11-26 那次出现竖条纹时电量是 **0%** ⇒ 这条不能排除。
  ⚠️ 另一条已知副作用：`_refresh` 在 `mode == "full"` 且无 region 时会把 `refresh_count` **清零**
  （`uimanager.lua:1135-1137`）⇒ **解锁**那次全刷会把「每 N 页清一次」的节奏往后推
  （锁屏那次已改成 `"partial"`，不再清零）。
  ⚠️ **2026-11-10 第七次订正：重力旋转把「含灰 ⇒ 整屏 GC16」的代价变成了日常体验。**
  * **触发链**：设备一转 ⇒ KOReader 整屏重排版 ⇒ 连着几次**整屏重绘**
    （`restore` / `snapshot` / `repaint` / `loop`，间隔约 1 s）⇒ 每次刷新区域都含阅读器的
    灰色元素（进度条、状态栏）⇒ 端口的灰度升级把它们**逐笔升级成整屏波形**。
    ⇒ **一次转屏 = 4 次整屏波形 = 4 次黑闪**（用户 2026-11-10：「闪了三次黑屏，然后全白了一次」）。
  * **不是「正常看书也会闪」**（我一度这样归因，被账本否掉）：
    17:05–17:35 正常阅读 30 分钟，账本里 **GC16 = 0 笔**（那段时间屏幕上基本是锁屏，刷新极少）；
    17:35–17:36 转屏那一分钟 **GC16 = 4 笔**，且时间戳挤在 6 秒内（`…316877 / …317882 / …318886 / …322889`）。
    ⇒ 精确表述：**「含实心灰块 ⇒ 整屏 GC16」是既有规则；翻页只刷正文区（没有灰块）所以从不触发；
    转屏是第一个「日常高频 + 必然整屏重绘」的动作** ⇒ 把这条规则的代价顶到了台面上。
  * **热切解法（2026-11-10 实测，`/user/r7s_wave_policy`，1 秒生效、不用重装不用重启）**：
    `gray=gc16only` ⇒ `gray=clear`
    （原值备份在设备 `/tmp/r7s_wave_policy.bak-20261110-gravrot`）。
    ⇒ CLEAR **自己把画面画上屏** ⇒ 没有 GC16 的黑段 ⇒ 用户只看到「白一下」；
    实测转屏窗口内 **GC16 = 0 笔**（原为 4 笔），CLEAR 29 / GL16 17 / DU 1。
    ⇒ **笔数不变、颜色变白**（两种档都是「一笔整屏波形/含灰刷新」）。
  * ⚠️ **代价**：`clear` **不复位像素** ⇒ 灰底下可能透出旧内容 ⇒ **v13 修掉的「96中」鬼影可能回归**
    （设置面板切 tab 的那条路）。**这条必须人眼复验**：2026-11-10 待验 ⇒
    打开设置面板切一次 tab，看灰药丸底下有没有旧 tab 的灰滑块。
    ⇒ 若回归 ⇒ 回退 `sed -i 's/^gray=.*/gray=gc16only/' /user/r7s_wave_policy`，
    再改端口（转屏后第一次整屏复位已完成 ⇒ 短窗口内不再重复升级）⇒ 代价是那些重绘里的灰变浅。

> ⭐ **2026-11-21 订正（第八次）：上面那条「11-10 待验」已闭环 —— 残影确实回归了，已当场修复。**
> * **症状（用户 2026-11-21 上午亲见 + 照片）**：设置面板与**底部菜单条**里透出
>   **旧插图 / 旧文字的灰色幽灵**；解锁后仍没擦干净，再次锁屏依旧；
>   早上还出现过「先黑后白、好像瞬间展示清楚」。
> * **根因（源码 + 帧迹双证）**：`gray=clear` 走的是「整屏 CLEAR 16 阶写入」——
>   **写灰 = 局部脉冲、不复位** ⇒ 面板里那层旧结构留在灰底下面 ⇒ 旧内容从灰底透出。
>   端口源码 `fb_sunxi.device.lua:281-297` 早已写死这条（「`clear` 不复位 ⇒ 灰底下会透出旧内容」）。
> * **帧迹（决定性）**：今早 10:01 设置面板打开那一轮（`ko_submit.log` S#328–S#336）
>   **只有 CLEAR、零 GC16** ⇒ 证实 `gray=clear` 确实在生效。
> * **顺带排掉一个伪机制**：`epdcwait_local` 的让路等待**是好的** ——
>   DU(10:01:53.247) → 整屏 CLEAR 之间实测等 **581 ms**（= 700 − gap 119），
>   CLEAR 的 `R# dt=67 ms` 正常落屏 ⇒「整屏笔被驱动吞掉」**没有发生**
>   （`W# epdc yield` 账本里 450/510/580/600 ms 可查）。
> * **修复（已装机，待人眼验收）**：`/user/r7s_wave_policy` 由 11-10 的热切档
>   改回**端口标定默认** ⇒ `gray=gc16` + `epdcwait=2000`
>   （**两个必须一起改**：`epdcwait=0` 会让复位笔与补画笔贴太近、后一笔被吞 ⇒ 比现在更糟）。
>   设备端 md5 `a616c7dd7075825bbe59934e0d24c7bd` = Mac 端期望值（**逐字节一致**）；
>   旧档备份在 `/user/r7s_wave_policy.bak`（md5 `6f2dab6c6a32f16974ff259cf6c4e852`）。
>   生效约 1 s TTL，**不用重启不用重装**；装机清单里它是 `marker` 类型 ⇒ **重装不会覆盖**。
> * **为什么没有第三档**：`gray=gl16` 不带 PARTIAL **也不复位**（v13 硬件账本：GL16 整屏笔
>   「用户既没看到闪、旧字也没被清掉」）⇒ 换 gl16 残影照旧 ⇒ **只有 GC16 能复位像素**。
> * **代价（必须说清）**：① 每次含灰刷新多一次**整屏黑白闪**（GC16）
>   ② 多 **2 s** 等待（`epdcwait=2000`）
>   ③ **重力旋转的 4 次黑闪会回来**（11-10 热切 `gray=clear` 就是为了消掉它，见上面第七次订正）。
>   ⇒ 「速度」与「残影正确性」在这块面板上**互斥**，没有既快又对的档。
>   ⇒ 若嫌黑闪烦：唯一的优化方向是**端口侧加「刚复位过的短窗口内不再升级」**
>   （要改 `fb_sunxi.device.lua` + **重启 KOReader**，不用重启设备）。
> * **机器判据（复验用）**：切一次设置面板的 tab ⇒ 帧迹应出现
>   `wfmname=GC16`（`mode=0x80000004 wfm=4`）→ **≥2000 ms 间隔** → `wfmname=CLEAR`，
>   且 CLEAR 的 `R# dt` 应回到 **60–80 ms**（= 真的落屏了）。
>   若 CLEAR 的 dt 很小（<40 ms）⇒ 又是忙窗吞帧。
> * **另一条独立机制（未坐实）**：底部菜单条每 60 s 只有一笔
>   `GL16+PARTIAL`（`xywh=1841,0,31,1404` ⇒ 逻辑坐标 y 1841..1872 的全宽底条）
>   ⇒ PARTIAL 在这块面板上是 **1 阶局部刷新、只加黑不擦黑** ⇒ 底条旧墨留得住。
>   ⇒ `gray=gc16` 的整屏复位**顺带**能清掉它 ⇒ 同样要人眼确认。
> * ✅ **2026-11-22 机器侧验收通过**（用户下午开过设置面板 ⇒ 灰度路径被**真实场景**触发；
>   全账本 GC16 从 219 涨到 222）——完整时序：
>   `S#374 DU(1762,0,94,170)` → `W# epdc yield 620 ms (gap=80)` →
>   `S#375 GC16 整屏` → `R#375 dt=29` → `W# epdc wait 2000 ms (gray:gc16->clear) actual=2000` →
>   `S#376 CLEAR 整屏` → **`R#376 dt=66`**
>   ⇒ GC16 复位 ✓ ／让路等待 ✓ ／**GC16→CLEAR 间隔恰好 2000 ms** ✓ ／
>   **CLEAR 的 dt=66 ms 落在 60–80 ms** ⇒ **真的落屏了**（没被忙窗吞）✓
>   ⇒ **机器侧全绿，只剩人眼**（灰药丸底下还有没有旧内容、底条干不干净）。
>   ⇒ 附注：**锁屏路径不受影响** —— 17:04:19 那次上锁仍是 `CLEAR + GL16` 两笔，
>     锁屏画面不含灰块 ⇒ 不触发灰度升级 ⇒ **不会多一次黑闪**。

> ⭐ **2026-11-24 晚补记（第九次）：v16「按需复位」—— 让「快」与「干净」不再互斥**
>
> * **用户投诉（2026-11-24）**：「点击屏幕反应很慢，要等一下、闪黑一下才刷新」。
> * **机器侧定位（面板账本 `/user/ko_submit.log`，11-24 晚）**：每次含灰的交互都是
>   `GC16(整屏, flash=true)` → `W# epdc wait 2000 ms actual=2000` → `CLEAR(整屏)`，
>   `R# dt` 分别是 **352 / 2000 / 66 ms** ⇒ **单次 ≈ 2.4~3 s**；
>   最近 60 条账本里 **6 次 GC16 + 6 次 wait + 6 次 CLEAR** ⇒ 6 次点击 ≈ 14 s 纯等待。
>   ⇒ `top` 显示 **CPU 95% idle、KOReader 0%** ⇒ **不是软件慢，是波形策略的代价**。
> * **为什么每次都要付这条代价**：旧档 `gray=gc16` 是**无条件**的
>   —— 只要这块里有实心灰块，就先 GC16 复位（唯一能复位像素的波形，代价 = 黑白闪
>   + EPDC 忙窗 ~1.5 s ⇒ 必须等 2000 ms），再用 16 阶 CLEAR 把灰画上去。
> * **物理事实（v13 已定案，本条沿用）**：16 阶写入 **写白 = 完整复位脉冲**、
>   **写灰 = 局部脉冲** ⇒ 底下那层旧结构还在 ⇒ **旧墨会从灰底里透出来**。
>   ⇒ 所以「画灰」要么**先复位**（贵），要么**赌底下是干净的**（便宜但可能透）。
> * **v16 的做法（`build/r7s/koreader-port/fb_sunxi.device.lua`）**：
>   新增一张**残影账**（`_r7s_stuck`，与 v12 的「基线」**并行**、语义不同）：
>     - 基线记的是「面板**看起来**是什么」⇒ 16 阶写完照抄缓冲 ⇒ **底下的黑墨就此丢失**
>       ⇒ 拿它判「底下有没有旧墨」永远是「一片灰」⇒ 残影会回来（v13 的坑）。
>     - 残影账记的是「面板**底下**还粘着多深的墨」⇒ 写灰**不覆盖**旧值。
>   物理规则：写白 ⇒ 255（复位脉冲）；写黑 ⇒ 0；写灰 ⇒ `min(旧, 灰)`；
>   1 阶局部刷新 ⇒ 只把「画成黑的像素」记 0；GC16 ⇒ 整块记 255（复位）。
>   **初值 = 0（= 底下有黑）** ⇒ 开机后第一次画灰一定走复位档 ⇒ **保守方向**。
> * **新策略档 `gray=auto`（`/user/r7s_wave_policy`，约 1 s 生效）**：
>   灰块底下**真有会透出来的旧墨** ⇒ 走老路（GC16 + 2000 ms + CLEAR）；
>   否则 ⇒ **只画 CLEAR 一笔**（16 阶、~63 ms、**不黑闪**）。
>   判据两重：① 只看**实心灰块**（水平游程 ≥ `GRAY_RUN=32`）的像素
>   ⇒ 抗锯齿灰边不参与（否则正文页每页都要复位）；
>   ② 残影账里那块比要画的灰**暗够多**（`STUCK_DELTA=32`）⇒ 会透。
> * **离线闸门（新增 `tools/r7s_wave_logic_test.lua`，16 条断言全绿）**：
>   物理规则逐条断言（初值保守 / GC16 后干净 / CLEAR 写灰仍脏 / 写白清账 /
>   灰边不触发 / 1 阶只记黑）+ 两个**端到端场景**：
>   * 文件管理器挪选中项 ⇒ 判**不脏** ⇒ **快档**（= 用户投诉的那个场景）；
>   * 设置面板切 tab、旧值「96中」正压在灰药丸底下 ⇒ 判**脏** ⇒ 复位档
>     （= v13「96中」叠字那个场景，**不许退**）。
> * **状态（2026-11-24 晚）**：**代码已写、离线闸门全绿、尚未装机**
>   ⇒ 装机要**重启 KOReader**（fb 补丁是启动时加载的）⇒ 需用户拍板重启。
>   装机后要人眼验两样：**速度**（账本里 `G# gray=auto dirty=false` ⇒ 没走复位档）
>   与**残影**（灰药丸底下透没透出旧墨）。
>   ⛔ 装机前**先确认** `/home/Settings/autolockkey.conf` 里没有 `length=1440` 残留
>   （深睡期断电重启会把 1440 分钟留到下次开机）。

> ⭐ **2026-11-25 凌晨补记（第十次）：屏保封面的深色区「发灰」= 静置/挂起后的图像衰减**
>
> - **现象（用户 11-25 00:31 + 照片）**：屏保（书封面灰度图）的深色区发灰；
>   且「**早上出门时灰、回来时又正常**」⇒ **发灰会自己变回正常**。
> - **面板写入史（账本 `S#` 时间戳）**：最后一笔写入是 **22:41:23**；
>   下一笔是 **00:32:21**（`S#112 CLEAR`，屏保自己重画）⇒
>   ⇒ **中间 6668 s（1 h 51 min）面板一笔没写**，其中 33 min 是**挂起**。
>   照片拍于 **00:31:19**（设备还睡着，画面是 22:41 那一帧）⇒
>   ⇒ **照片里的发灰 = 那一帧在静置/挂起之后褪色了**。
> - **主假说 (A)**：e-ink「**图像保持衰减**」—— 静置久了深色区自己变灰，**被重画一次就恢复**
>   ⇒ **能解释「有时变回正常」** ⇒ 对策 = **唤醒后强制整屏重画一次**（一笔 CLEAR ≈ 63 ms）。
> - **次假说 (B)**：16 阶 `CLEAR` 的「写黑」不纯 ⇒ 能解释发灰，但**解释不了「变回正常」**；
>   且 ⭐ **屏保走的是锁屏路径的 `CLEAR + GL16` 两笔**（11-22 记录）⇒
>   ⇒ **与 `gray=` 策略无关** ⇒ **切 `gray=gc16` 不会修屏保**（只会让点击回到 2.4 s）。
> - **判据（一步）**：屏保在 00:32:21 刚被整屏 CLEAR 重画过 ⇒ **看一眼现在屏幕**：
>   恢复正常 ⇒ (A) 坐实；仍灰 ⇒ (B)（下一步抓缓冲 PNG 对比）。
> - **顺带实测（比屏保更重要）**：**电源键在挂起窗口被吞 ⇒ 醒了但不解锁**
>   （23:56:34、00:31:28 两次按键端口都记「已在锁屏，忽略」；而 22:29:30 那次**触摸**唤醒
>   ⇒ 「唤醒分支 ⇒ 解锁」）。
>   ⚠️ **2026-11-25 凌晨订正：这条的证据链有缺口，结论待复核** ——
>   `lock_screen()` 有**三个**调用方（真电源键 / 恢复后强制上锁 / 空闲自动），
>   而 **11-22 21:57 之前**三者打的是**同一句**「电源键 => 已在锁屏，忽略」
>   ⇒ 那几条孤行**分不清**来源；且那几轮**没有**「电源键：按下/松手」轨迹
>   ⇒ **「按键事件进过用户态」这件事本身没被证明**。
>   ⇒ 判据（白天，设备醒来后）：`grep -n "锁屏分支\|唤醒分支\|已在锁屏" /tmp/ko_r7s.log`
>   （tmpfs 扛得住挂起 ⇒ 原文还在）；重启后新码的 `from=` 标记会直接写出来源。
>   ⇒ 完整记录：`docs/handoff/2026-11-25-wake-repaint-v17-and-gate-fixes.md` §6。
>   ⇒ 完整记录：`docs/handoff/2026-11-25-screensaver-darks-fade-after-idle.md`。
>
> ⭐ **2026-11-25 凌晨补记（第十一次）：v17「挂起恢复后强制整屏 16 阶重画」**
>
> - **为什么普通刷新治不了**：端口判「要不要擦」用的是**基线**（面板此刻长什么样）
>   ⇒ 恢复时**缓冲 == 基线** ⇒ `_r7s_needs_erase` 返回 false ⇒ **不擦**
>   ⇒ 褪色的像素**根本不会被重新驱动** ⇒ 光调 `refreshFull` 是**白刷一次**。
>   ⇒ 必须有**一条绕过基线比较的强制路径**（fb 层新增 `r7sForceFullRepaint()`）。
> - **这一笔是什么**：**整屏 CLEAR（0x88）**，16 阶、**不带 PARTIAL**
>   ⇒ 写白 = 完整复位脉冲（褪色的黑被洗掉）、写黑 = 全黑脉冲（重新压黑）
>   ⇒ **一次 ~63 ms、不黑闪**（比 GC16 的「黑一下 + 迅速白两下」便宜得多）。
> - **开关**（`/user/r7s_wave_policy`，**约 1 秒生效、不用重启**）：
>   `wake_repaint=on|off`（默认 on）、`wake_repaint_min=<秒>`（默认 600 ⇒ 短睡不画）。
> - **触发点**：端口的**挂起恢复路径**（`r7s_suspend_resumed_lock`）——
>   判据是 **uptime 跳变 > 8 秒**（`/proc/uptime` 是 BOOTTIME，含挂起），
>   并把**实测挂起时长**传给 fb 层（比阈值短 ⇒ 不画）。
> - ⚠️ **顺带修了一个「看不见恢复路径」的坑**：`logger.warn` 走 stdout（`/tmp/ko.out`），
>   **不进** `/tmp/ko_r7s.log` ⇒ 只看 ko_r7s.log 会误判「恢复路径从没触发过」
>   （11-25 深夜就是这样误判的）⇒ 现在恢复路径**也**往 ko_r7s.log 写一行。
> - **离线闸门**：`tools/r7s_port_logic_test.lua` 新增 **19 条**断言（提交账本里
>   「一笔整屏 CLEAR / 不带 PARTIAL / 阈值与开关生效 / 端口真的调它 / 日志有证据行」），
>   **RED→GREEN 已验证**（撤掉实现必红）。
> - **仍未验证**：**真机效果**（睡醒第一眼是否不再发灰）要等白天重启装上之后才测得出来；
>   且**假说 (A)/(B) 的判据（看一眼重画后是否恢复）仍未拿到用户那一一眼**。
>
> ⭐ **2026-11-26 晚补记（第十二次）：竖条纹 = 「整屏 CLEAR 风暴 ⇒ 面板被更新了一半」**
>
> - **现象**：用户 19:42 拍到屏上一条**竖条纹**（竖着的一列设置菜单字），并问「是不是没电引起的」。
> - **三条机器判据把它钉在「面板侧」**：
>   ① 补丁层 `dump` 命令导出的**缓冲 PNG 是干净的**（条纹所在 x=180..420 只有书页文字；
>   md5 `3a8b564a…` 与设备一致）；
>   ② 补丁层 `stack` 命令 ⇒ **窗口栈只有 `ReaderUI (1404x1872)`**，没有野 widget；
>   ③ ⇒ **条纹只存在于面板像素上**，不是画错了。
> - **面板账本给出成因**：`/user/ko_submit.log` 里唤醒后有 **11 笔整屏 CLEAR**，
>   其中 **3 笔只隔 0.3 s**（S#130/131/132）⇒ **e-ink 逐列更新** ⇒ 新帧在上一帧还在
>   EPDC 里飞时插进去 ⇒ **面板被更新了一半** ⇒ 半张更新 = **一条竖带**
>   （带子内容正是设置菜单刚打开那一瞬的**窄列布局** ⇒ 与现象吻合）。
>   ⇒ 用户观察「刚锁屏解锁就消失」⇒ 一次完整重画能清掉 ⇒ **不是面板坏行、不是没电**。
> - **风暴的来源 = 11-24 的止血档 `gray=clear`**：任何含实心灰块的重绘都升级成整屏 CLEAR
>   ⇒ 设置菜单（灰药丸）每次重绘都整屏刷 ⇒ 一串 CLEAR 挤在一起 ⇒ 撞出半更新。
>   ⇒ **对策不是「再刷一次」，是「别刷那么勤」** ⇒ 切回 **`gray=auto`**（v16 按需复位）。
> - ⭐ **本机根本没有面板唤醒步骤**：`mech_poweron` 在 sunxi 后端是 **nil**
>   （`disp_submit` 里那句「Wake the EPDC up manually」是 kobo 血统的遗留）⇒
>   整机挂起后 EPDC 要时间醒透 ⇒ **唤醒后第一笔可能落进启动忙窗，被丢掉或只更新一半**
>   ⇒ v17.1 的唤醒重画改成**提交两笔整屏 CLEAR、中间等 EPDC 空闲**（第二笔必定落屏）。
> - **电池不是元凶**：43 h 里睡了约 43 h ⇒ 按 6.4 mA ≈ 275 mAh ≈ **电量的 9%**（⚠ **2026-11-26 深夜订正**：「6.4 mA」是单位错 ⇒ 实际 ≈ **27 mA** ⇒ 这 43 h 耗 **≈1,160 mAh ≈ 39%**；**竖条纹仍然不是电量造成的**）
>   ⇒ **深睡没有异常耗电**（大头是用户自己用的那段时间）；
>   厂商 `alarm.conf` 的 `check_low_power=now+4h` ⇒ **低电时闹钟被钳到 4 h**
>   ⇒ 解释了后面越睡越短（最后一轮只剩 2 h）。
> - ⇒ 完整记录：`docs/handoff/2026-11-26-stripe-root-cause-and-reboot.md`。

## 11. 判断一个新结论是否成立时

1. **这条的证据是哪条命令的输出？** 答不上就别写进文档。
2. 涉及用户亲眼所见的设备行为（「我连的 wifi」「它会自己关」）⇒ **以用户为准**，不要拿日志顶。
3. 只查了**一个**同类目标就下「都如何」的结论 —— 不行。（教训：查了 `/sys/class/backlight/` 为空就说「没有背光」，实际有前光。）
4. `ls` 空 / grep 零命中 **不等于不存在**；排除一个假设至少要三条独立证据，其中至少一条是**正向证据**（实际存在/实际发生）。
5. 判某个组件的行为，去**读那个组件**（脚本全文 / 二进制 strings / 符号表 / `/proc/<pid>/cmdline`），不要从日志反推。

## 12. 救砖与固件：厂商服务器还活着，我们已握着 boot 镜像

> 详细盘点见 `docs/02-device/2026-10-21-vendor-firmware-recovery-assets.md`（2026-10-21 实测）。

### 12.1 关键事实：厂商服务器仍在运营

| 主机 | 用途 | 实测（2026-10-21） |
|---|---|---|
| `bbs.obook.com.cn:9090` | **完整系统镜像** + KOReader payload | HTTP 200，Apache/2.4.18 (Ubuntu) |
| `e.obook.com.cn` | 增量 OTA 包 | HTTP 200 |
| `bbs.obook.com.cn` / `www.obook.com.cn` | 论坛 / 官网 | HTTP 200 |

9090 用 HTTP Basic Auth，凭据是**厂商出厂硬编码**的（`terminal` + 出厂默认口令，
明文写在设备 rootfs 的升级脚本与 `libusekoreader.so` 里）。不是私密凭据。

`stat.html` 证实是活的生产环境：总用户 120,270、日活 2,287，**78A 型号 5,745 人**（仍有月活 598）。

### 12.2 设备固件命名规则

```sh
cpu=`cat /proc/cpuinfo | grep "system type" | cut -d' ' -f3`   # 本机 → epd78a
# 完整系统镜像
wget --http-user=terminal --password=… http://bbs.obook.com.cn:9090/upgrade/system_$cpu.img.tar.gz
# 原厂 boot 镜像（设备自带，在 rootfs 里）
bootimg=/opt/image/opt/Qtopia/share/upgrade/boot_"$system_type".img
```

⇒ 本机完整系统镜像应名为 `system_epd78a.img.tar.gz`。
**实测该文件不存在** —— 9090 的 `/upgrade/` 里只剩 `system_86k.img.tar.gz`（86K 是别的型号）。
**厂商把 78A 的完整镜像下架了，只留增量 OTA 包**（`e.obook.com.cn/download/upgrade.img`，V2.0/2016）。

### 12.3 我们已有的救砖资产（此前就入库了）

| 资产 | 位置 | 作用 |
|---|---|---|
| boot 分区镜像 | `artifacts/images/p4_boot6.bin` | 刷 p6 ⇒ 恢复可启动（Linux 4.9.56, 2019-12-19） |
| **eMMC boot0 / boot1** | `artifacts/images/mmcblk0boot0.bin` / `boot1.bin` | **全志 SPL —— 刷机第一步，缺了它 BROM 阶段就起不来** |
| recovery | `artifacts/images/p2_recovery64m.bin` | 备用启动目标 |
| u-boot env | `artifacts/images/p4_env.bin` | bootcmd / 按键区间 / bootdelay |
| rootfs 全量 dump | `artifacts/images/p5_rootfs.bin`（本地，未入库） | **可当 system.img 刷回恢复出厂系统** |

rootfs dump 里另有 **2 个原厂 boot 镜像**（`boot_epd78a.img` 位置），但 kernel 区不是裸 ELF、
ramdisk 头是 ASCII ⇒ **被厂商混淆/加密过，不能直接刷**。标准可刷的那份就是 p6 分区的。

### 12.4 结论与边界

**⇒ 救砖路径是完整的，不依赖厂商固件**：`p5_rootfs.bin` 本身就是这台机器的原厂 rootfs
（md5 `0eff7ce2c0485449e07170ac72fc53ad`），用它当 `system.img` 刷回即恢复出厂，
比官方的更准 —— 它是这台机器自己的镜像。

进 FEL 的通道见 `docs/02-device/2026-10-19-community-leads-twrp-notea-allwinner.md`：
`fastboot oem efex` 可用（u-boot 的 `oem` 在命令表里、`SUNXI_USB_EFEX` 协议栈完整），
SoC ID = `0x1755`（B300）。

**边界（别越界）**：① 刷 boot0/boot1/rootfs 是**破坏性操作**，必须人在设备旁；
② 本机是 macOS，缺 Windows 侧的 PhoenixSuit + 全志 USB 驱动；
③ **USB 在这台机器上给不了命令通道**（内核只编了 mass storage + MTP）⇒
刷机全程**没有任何可回退的救生索**，不能像改脚本那样有 guard 兜底。
## 13. ⛔ 设备会「从 LAN 看像是消失了」的两种故障（2026-10-25 实测，同一晚各一次）

**共同外观（从 Mac 看一模一样，所以第一次把它们混为一谈了）**

- `ping` 100% 丢；连 2323 是 **SYN 超时**（不是 refused）；全 /24 扫 2323 扫不到。
- **ARP 表里它还在**（`192.168.1.8` → 路由器的代理 MAC `<ROUTER_MAC>`），**路由器仍认为它在线** ⇒ 不是 DHCP 换 IP 了。
- 同网段其它主机、路由器本身都正常 ⇒ Mac 的网络没问题。

⇒ **`carrier=1` + 「ARP 还在」+ 「SYN 超时」不能推出「设备活着」** —— 这是本节最重要的一句话。

---

### 13.A 故障 A：整机 **suspend**（已用 `PM: suspend entry/exit` 坐实）

**时间线（dmesg 自带 UTC 时标，不受 §6.5 那个偏移影响）**

```
[18834.277118] PM: suspend entry 2026-10-25 14:47:10.148312588 UTC   <- 22:47:10 CST
[18834.498681] gpio_keys_resume @@@@@@@@@@@@@@@@@@@@@ PL11
[18834.498695] gpio_keys_resume @@@@@@@@@@@@@@@@@@@@@ PL8
[18834.811700] PM: resume of devices complete after 327.363 msecs
[18834.813815] PM: suspend exit  2026-10-25 15:21:40.983261229 UTC   <- 23:21:40 CST
```

⇒ **设备在 22:47:10 挂起，睡了 34 分 30 秒，被一个按键唤醒**（唤醒者 = 用户；`gpio_keys_resume` 是侧键/电源键的 GPIO 恢复）。

**挂起期间的现象（全部对上）**

| 观察 | 为什么 |
|---|---|
| dmesg 一行都不新增 | 内核停摆，没有定时器中断 |
| guard 没有 ping 日志 | **guard 自己也一起被挂起了** |
| 无线停发 ⇒ SYN 超时 | radio 关闭 |
| **`carrier` 仍是 1** | 陈旧值没被清 ⇒ **这是「假在线」的根源** |

**触发者 = 原厂锁屏**（证据链）

- `/opt/script/alarm_suspend` + `/opt/script/alarm_suspend.cpp`（厂商的挂起程序）。
- `/tmp/alarm_suspend_step`（**23:21 唤醒时写**）、`/tmp/before_suspend_usb_state`（**22:47 挂起前写**）—— 厂商自己的挂起状态文件。
- `/opt/image/opt/Qtopia/home/Settings/autolockkey.conf`：**`used=1` / `length=5`** ⇒ 自动锁屏是 **5 分钟**（⚠️ **不是 15 分钟**，旧记录有误）。
- `/opt/image/opt/Qtopia/home/Settings/qpe.conf`：`[Screensaver] Interval = 300`（5 分钟）。
- 用户目视：设备当时显示的是**「原厂系统并锁屏了」**。

**时间点对齐（最关键的一条）**

- 22:46:5x：我们 `kill` KOReader ⇒ 入口脚本回程 ⇒ `restore-painters` ⇒ **原厂界面回来**。
- 22:47:10：**挂起**（20 秒后）。
- 原因：原厂界面被我们冻了 53 分钟（21:53 进 KOReader），**它的空闲计时早就越线**，恢复的瞬间立刻判定「超时」⇒ 锁屏 ⇒ 挂起。

⇒ ⛔ **把显示交还原厂界面 ⇒ 原厂立刻锁屏 + 挂起 ⇒ telnet 断。**
⇒ ⛔ 这是**我们自己交接路径里的地雷**，不是设备坏了。
⇒ ⇒ 挂起期间 **guard 无能为力**（它也被挂起了）⇒ **恢复只能靠人按电源键**。

---

### 13.B 故障 B：mesh / AP 层**黑洞**（设备没挂起，链路通不了）

**证据（22:34:50 – 22:42:09）**

- `/user/r7s_net_guard.log`：`ping gw=192.168.1.1 FAILED for 0s / 30s / … / 439s (L1 still ok -> ignored)`
  ⇒ **guard 一直在跑、连续 7 分多钟 ping 不通网关，但因为 `carrier=1` 而全部忽略** —— v6.2「只看 L1」的盲区。
- 22:42:09 guard 才因为 **BSSID 变了**（`<ROUTER_BSSID> -> <ROUTER_MAC>`，同一 SSID `<HOME_SSID>` 的另一个 mesh 节点）重新拿租约，**ping 立刻恢复**。
- dmesg：`wl_is_linkdown : Link down Reason : WLC_E_DEAUTH_IND` / `WLC_E_DEAUTH`，`reason=7` / `reason=15` from `<ROUTER_BSSID>`（= 路由器）⇒ **AP 主动踢的**，随后重关联到另一个 mesh 节点。

⇒ 设备**是醒着的**（guard 在跑、有 ping 日志），但流量黑洞 ⇒ 外观与故障 A 一模一样。

---

### 13.C 订正：「sdc1 RTO 风暴」是**挂起的后果**，不是原因

- `sunxi-mmc sdc1: smc 2 p1 err, cmd 52, RTO !!` 的行**紧挨在 `PM: suspend entry` 之前**，并贯穿整个挂起期 ⇒ **挂起时 MMC 主机打不通卡**。
- ⇒ 正常运行时这张卡是好的，**不需要为了躲它而改日志落盘位置**。
- ⇒ 2026-10-25 23:3x 已把 `ko_submit.log` 从 `/tmp` **改回 `/user`**（而且 `/tmp` 会被原厂 `clearqpe` 的 `rm -rf /tmp/*` 清掉，取证日志必须放 `/user`）。

> ⚠️⚠️ **2026-10-27 再订正：「正常运行时这张卡是好的」这句话，在本次启动里不成立。**
>
> - 本次启动（`06:32:53` 起）的 dmesg 里 **275 次 `RTO`**，从 `up=3979` 一路到 `up=6869`
>   （≈48 分钟、约 5.7 次/分钟）**持续不断**，
>   而这份 dmesg 里**一条 `PM: suspend entry` 都没有**（缓冲最早只到 `up=3979`，
>   更早的行已被 RTO 行挤掉 ⇒ 不能据此说「当时没挂起」，但**风暴确实在正常运行中持续**）。
> - ⇒ **「RTO 只在挂起期出现」不成立** ⇒ 卡在**普通运行**下也可能进入降级写状态。
> - ⇒ **实测代价**：2026-10-27 06:28 那次长按，判定那行日志写 `/user` **阻塞了 UI 线程 ≈1.04 s**
>   ⇒ 直接把关机提示屏的上屏时刻从 press+2.1 s 拖到 **press+4.78 s**。
>   ⇒ 而「写卡 25 KB」在卡**健康**时只要 **0.01 s** ⇒ **延迟来自卡的状态，不是代码**。
> - ⇒ **「不需要为了躲它而改日志落盘位置」也要打折**：改落盘位置**不是**为了躲 RTO，
>   而是为了**别把卡的延迟串进关键路径**（关机序列只有 6 s 预算，1 s 的写延迟就是 17%）。
>   ⇒ **`ko_submit.log` 仍留在 `/user`**（断电后取证只剩它，且 `/tmp` 会被原厂 `clearqpe` 清掉）；
>   ⇒ **但 KOReader 自己的电源日志改写 `/tmp`**（开机时再镜像回 `/user`）——
>   见 `build/r7s/koreader-port/device-r7s.lua` 的 `POWER_LOG_FILE`。
> - ⇒ **做时序验收前先量卡的写延迟**（25 KB `cp` 到 `/user` 的耗时）：
>   **> 0.2 s 就说明卡在降级态 ⇒ 测出来的是卡不是代码 ⇒ 先修卡。**
>
> ⭐⭐⭐ **2026-10-27 三次订正：「卡在坏」是错的 —— 介质健康，空洞是 ext4 延迟分配。**
>
> （这一条**推翻上一段的推论**，也推翻本项目 PROGRESS 里挂着的「SD 卡在坏」待办。）
>
> | 实测项 | 值 | 出处 |
> |---|---|---|
> | `/user` 挂载 | `/dev/mmcblk0p1 ext4 rw,relatime,data=ordered` | `/proc/mounts` |
> | 延迟分配 | **开着**（挂载参数里**没有** `noauto_da_alloc`） | 同上 |
> | `/proc/partitions` | 只有 `mmcblk0*`（30 GB eMMC）⇒ **本机没有外置 TF 卡** | 同上 |
> | MMC 设备拓扑 | 只有 `mmc0:0001`（eMMC）+ `mmc2:0001`（WiFi SDIO） | `/sys/bus/mmc/devices` |
> | dmesg 里的 MMC host | **只有 `sunxi-mmc sdc1` 一个**（231 行 RTO），**零行**别的 host | `dmesg` |
> | RTO 的指令 | `cmd 52` = **SDIO 的 IO_RW**；eMMC 走 CMD17/24/25，**根本不发 52** | dmesg |
> | `/user` 介质报错 | dmesg 里 `mmcblk0` 的 error/timeout/fail = **0 行** | dmesg |
> | 写延迟 | 追加一行 = **0.00 s**；25 KB `dd` 也无停顿 | `time` |
> | `sync` | **0.01 s** | `time sync` |
>
> ⇒ **`sdc1` = `mmc2` = WiFi 的 SDIO 芯片**（SDIO 不产生 block 设备 ⇒ 与 `/user` 无关）
> ⇒ **`/user` 的 eMMC 零错误、写入 0.00 s ⇒ 介质健康，不是坏卡**。
> ⇒ ⇒ **「本机没有外置 TF 卡」≠「SoC 上没有 SD 控制器」**：DT 里 `mmc1 → sdc0` 带卡槽标志
>   （`cd-gpios` / `cap-sd-highspeed` / `sd-uhs-sdr104`）⇒ **控制器在、当前空置**
>   （见 `docs/02-device/2026-10-17-kernel-rebuild-feasibility.md` §1）。
>   ⚠️ **但以用户的实物观察为准**：用户 2026-10-27、2026-10-29 两次口头确认
>   **「这台设备没有外置 tf 卡 / 不支持 SD 卡」** ⇒ **没有任何在用的外置 SD 卡**。
>   ⇒ 对 `/user` 的影响：**零**（它在 eMMC 上）；**不要**据此安排「插卡」「换卡」类动作。
> ⇒ ⇒ 2026-10-27 06:28 那次「写卡阻塞 UI 线程 1.04 s」是**当时的暂态**，不是介质坏；
>   「写 25 KB > 0.2 s ⇒ 卡在降级态 ⇒ 先修卡」这条判据**作废**
>   （它把 WiFi 芯片的 SDIO 噪声当成了 eMMC 的病）。
> ⇒ ⇒ **那 10 个 NUL 空洞的真正成因 = ext4 延迟分配 + 掉电**：
>   掉电前写入、还没落盘的块读出来是 NUL；下次开机继续往文件尾追加 ⇒ 空洞夹在中间。
>   实测 10 个空洞**全部**落在「某会话末笔」与「下次开机 S#1」之间 = 每次掉电的边界 ✓
> ⇒ **对策不是换卡，是「断电前 `sync`」** —— 已实现，见 §9c 关机小节。
> ⇒ ⚠️ **仍欠一条介质级复核**：`dmesg` 零错误只说明「**没报过错**」，
>   不等于 ECC/介质体检通过（`/user` 的 ext4 没跑过 `e2fsck`）⇒ 记在待办里。
>
> 另：**RTO 风暴仍在继续**（本次启动 up=2579→3406 的 827 s 内 231 行 ≈ **17 次/分**，
> 成簇出现、每簇 3 条间隔 ~1 ms），**而链路是健康的**（guard 在跑、网关 ping 通）
> ⇒ 它**不是**掉线的直接原因；但「WiFi 芯片 SDIO 侧为什么持续超时」**根因未定位**。
> ⇒ 另一条影响：**dmesg 环形缓冲被它刷得只剩 13.8 分钟 / 432 行**
>   ⇒ **「dmesg 里没有 suspend 记录」不能当「没挂起」的证据**（缓冲会滚掉）。
>
> ⭐ **2026-10-27 晚复核（又一次硬切电之后的日志）**：把新拉回的
> `/user/ko_r7s.log`（24841 B，md5 `ffcbfc01758cab05420b3d2d686a7e9c`）逐段解析：
> **8 段 NUL、共 5285 B**，每一段的前后两行都能对上「设备掉电/挂起」的边界：
>
> | NUL 段位置 | 段前最后一行 up= | 段后第一行 up= | 边界性质 |
> |---|---|---|---|
> | @1260 | 2852.49 | **370.70** | up 归零 ⇒ 重启 |
> | @1643 | 6583.23 | **295.09** | 重启 |
> | @2479 | （长按忽略） | **636.85** | 重启 |
> | @5932 | 672.90 | **68.68** | 重启 |
> | @7557 | 782.95 | **1763.67** | up 归零后重新累加 ⇒ 掉电（墙钟走了 1 h 56 m）|
> | @9147 | 7705.14 | **141.83** | 重启 |
> | @14337 | 307.19 | **3635.45** | 重启 |
> | @15730 | （撤除） | **5184.24** | 重启 |
>
> ⇒ ⇒ **空洞不是随机损坏，而是「掉电前写进去、还没落盘的那几行」**
>   （ext4 延迟分配：文件长度已经扩了，数据块还没写 ⇒ 读出来是 NUL）。
> ⇒ ⇒ **取证日志的可信边界因此明确**：缺的只有**每次掉电前的最后几行**；
>   而**关键行（按下 / 判长按 / 终态上屏）不会丢** ——
>   因为终态帧那一笔会 `sync` + 把 `/tmp` 的电源日志镜像进 `/user`（§9c）。
>
> ⭐⭐ **2026-11-07 四次复核（提交点验收收口时顺手做的只读核查）**：
>
> | 项 | 实测 | 出处 |
> |---|---|---|
> | `/user` 挂载 | `/dev/mmcblk0p1 ext4 rw,relatime,data=ordered` | `/proc/mounts` |
> | dmesg 里 RTO 总行数 | **47** | `dmesg \| grep -c RTO` |
> | RTO 落在哪个 host | **47 行全是 `sunxi-mmc sdc1`**；`mmcblk0`（eMMC）**零行** | `dmesg \| grep -o "sunxi-mmc sdc[0-9]" \| sort \| uniq -c` |
>
> ⇒ ⇒ **「`/user` 在 eMMC 上、RTO 风暴全在 WiFi 的 SDIO 芯片、eMMC 零报错」第四次被证实**
>   ⇒ **「坏卡 / 换卡」这条路彻底封死**（本项目 PROGRESS 里那条「SD 卡在坏」的待办早已被清掉）。
> ⇒ ⇒ ⭐ **2026-11-07 受控实验把「写 `/user` 慢」也证伪了**（授权只写 `/user/.wtest` 临时文件）：
>   **50 次 `open`+`append`+`close` < 1 s**、`sync` < 1 s、读回 < 1 s、**eMMC 错误 0 行**
>   ⇒ 与本节「2026-10-27 实测：追加一行 = 0.00 s」**一致**
>   ⇒ ⇒ **2026-10-27 那次「写卡阻塞 UI 线程 1.04 s」确实是当时的暂态，不是本机常态。**
> ⇒ ⇒ ⭐ **那个「0.6–0.8 s」的真实归属 = 显示管线，不是写盘**：
>   账本 `S#`（ioctl 前）→ dmesg `set_eink_power_state: 1`（面板上电）稳定差 **+0.60 s**
>   （两次独立样本：+0.599 / +0.601 s，且 dmesg 的「两段上电」模式完全一致）
>   ⇒ **提交是异步的**（ioctl 在 +0.06 s 就返回，驱动/硬件在后面才让面板动）。
>   ⚠️ **别把 dmesg 的 `power_state` 与账本硬配对** —— 那里还有没有对应提交的独立上电（约 60 s 一次）。
> ⇒ ⇒ **它不影响关机时序**：终态帧走 `forceRePaint()`（同步等到 `DISP_EINK_WAIT_FRAME_SYNC_COMPLETE`）
>   ⇒ 这段延迟**被吸收在「已上屏」时刻之内**（实测终态上屏 press+4.30 s、PMU 切电 press+5.3 s，余量 ~1.0 s，
>   **用户已目视确认断电瞬间屏上是完整的「已关机」帧**）。
> 📄 完整证据（含**账本时钟锚点 `A` 的标定法** + 实验设计 + 复现命令）：
> `docs/debug/2026-11-07-ledger-clock-anchor-and-user-write-latency.md`。
> ⇒ ⇒ 另：这次拉回里 **「中文被替换成空格」一条都没有**（0 行）
>   ⇒ 上一轮观察到的空格现象**不可复现**，不再作为已知缺陷挂着。

---

### 13.D 结论与待办

**已确认**

- ⇒ **「重启后多久 telnet 可达」不能只看 `carrier`**：`carrier=1` 既可能是链路黑洞，也可能是整机挂起后的陈旧值。
- ⇒ guard v6.2/v6.3 的「L1 齐备就什么都不做」在故障 B 下**失效**：它明明看到网关 ping 失败 439 秒，却全程不动作。
- ⇒ 故障 A 下 guard **在原理上就不可能自愈**（它自己被挂起了）。

**待办（按对「无人值守」的价值排序）**

1. **交接显示给原厂前先解决「原厂一恢复就锁屏+挂起」** —— 否则每次 KOReader → 原厂都是在**主动把生命通道掐掉**。
   候选：`autolockkey.conf` 的 `used=0`、拦 `/opt/script/alarm_suspend`、或让原厂态也保持可达。**改 `/opt` 属于引导链改动，要先确认。**
2. **给 guard 加一条真故障判据**：`carrier=1` 但网关 ping 连续失败 > N s ⇒ 强制重新关联（覆盖故障 B）。
3. **挂起的外部唤醒手段**（物理电源键之外）—— 目前挂起后**只能人到设备跟前**。

---

### 13.E 🔴 2026-10-26 00:15：**第二次掉线 —— 不是挂起，是「Qtopia 抢链路」＋ guard 的 L1 盲区**

这一节记录今天实际发生的第二次失联。**它推翻了本节自己先前写下的一个结论**
（当时以为是「交还原厂 → 锁屏 → 整机挂起」，**错的**），并把真正的病灶钉死了。

**⛔ 先把「不是挂起」钉死**（`/user/r7s_idle.log` 的 `SUSPEND DETECTED` 是挂起检测器，
它按 5 秒采样 uptime，uptime 跳变就记一行）：

```
[2026-10-25 23:21:40] up=22565s SUSPEND DETECTED: uptime jumped +2076s   ← 最后一次挂起
（之后到失联结束 up=27400，**一条 SUSPEND 都没有**）
```

配合 `r7s_idle.log` 的心跳（间隔精确 302 秒、`up` 连续无跳变）与 guard 日志里
连续不断的 `ping gw=192.168.1.1 ok` ⇒ **设备全程活着、链路「看起来」也正常**。

**真实时间线（全部按 `up=` 对齐；设备 dmesg 时间戳与 uptime 不同源）**

| `up` | 时刻 | 事件 | 出处 |
|---|---|---|---|
| 25801 | 00:15:37 | **guard 重启**（我自己的部署在推完 44 KB 后 TERM 了它）⇒ 监督循环拉起新实例 | `r7s_boot.log`：`net guard died rc=143 (restart #1)` |
| 25859 | 00:16:35 | **KOReader 被 kill**（rc=137）⇒ 入口脚本的 trap → `restore-painters` ⇒ **原厂界面短暂接管** | `/user/r7s_ko_entry.log` |
| 25880 | 00:16:56 | **Qtopia 杀了我们的 supplicant** ⇒ 射频通路真死 | `r7s_net.log`：`supplicant gone but link intact` |
| 25880→26480 | 00:17–00:27 | **ping 网关连续失败 603 秒**，而 guard 什么都不做 | `r7s_net.log`：v6.2 只看 L1，全是**陈旧值** |
| 26480 | 00:26:55 | v6.3 窄规则终于触发（`supplicant dead AND ping failing 603s`）⇒ 重起 supplicant ⇒ **链路自愈** | `r7s_net.log`：`stale association: ... -> start supplicant only` |
| ~27400 | 00:42 | Mac 侧终于又能连上（ARP 从 `(incomplete)` 恢复） | 实测 |

**⇒ 根因链条（三段，每一段都有日志）**

1. **「KOReader → 原厂」这个交接让 Qtopia 短暂接管了显示面**。
   原厂的 `libwifi.so` 的 `WifiAdapter::disable()` 里有一条**裸命令**
   `killall -9 wpa_supplicant`（见 v6.2 的头部说明）⇒ **我们的 shell 补丁原理上拦不到**
   ⇒ Qtopia 一接管就杀 supplicant。
2. **supplicant 死了 ⇒ 射频通路断了，但 L1 三件套全是陈旧值**：
   `carrier=1`（驱动还留着）、IPv4 还在接口上（没重新 DHCP）、默认路由还在
   ⇒ `healthy()` 判「健康」⇒ **v6.2 的「L1 齐备就什么都不做」在这里完全失效**。
3. **唯一的活信号是 ping**，而 v6.3 的窄规则要求 ping 连续失败满 `PFAIL_HEAL_S`
   （当时 600 秒）才动手 ⇒ **10 分钟的盲区** ⇒ 加上「Mac 侧 ARP 一直是 incomplete」，
   这次失联**实际持续了 27 分钟**。

**⇒ 与 22:47 那次的区别（两次是两种病，别混）**

| | 22:47 那次 | 00:15 这次 |
|---|---|---|
| 现象 | 整机挂起 34 分钟 | 链路被 Qtopia 抢走，设备**没挂起** |
| 铁证 | `PM: suspend entry/exit`（dmesg 自带 UTC 绝对时标） | `idle.log` **没有** SUSPEND 记录，`up` 连续 |
| 触发者 | 原厂锁屏 → `alarm_suspend` | 原厂界面短暂接管 → 杀 supplicant |
| 闸门有没有用 | **没用**（当时 keepawake=ac 且闸门缺位） | **有用**（`gate=1` 全程在 ⇒ 没有挂起） |
| 能不能远程自愈 | **不能**（guard 自己被挂起） | **能**，但要等 v6.3 的 600 秒 |

**⇒ 三条修正**

1. **闸门是有效的**：`/user/r7s_keepawake=debug` + `gate=1` 全程在 ⇒ **原厂没有挂起**。
   （先前怀疑的「闸门要等主循环才建、存在窗口」在这次**不是原因** —— 闸门在 00:17 之后一直）
2. **guard 的 L1 判据是真正的病灶** ⇒ `PFAIL_HEAL_S` 由 **600 → 120 秒**（v6.15）。
   误判代价 = 几秒重新关联；漏判代价 = **唯一生命通道断 27 分钟**（已实测）⇒ 差三个数量级。
3. **`telnet` 灌命令时「Mac 侧没回显」不等于「命令没执行」** —— 连接可能被打断，
   判断要看设备侧日志。

**⇒ 流程教训（仍然成立，但理由变了）**

**开发期 `kill` KOReader 是高危动作**，但危险的不是挂起，而是
**「原厂界面短暂接管 → Qtopia 杀 supplicant」**。
⇒ 动 KOReader 之前先想清楚：交接窗口里 Qtopia 会来抢链路。
⇒ 有了 v6.15 的 120 秒阈值，这种交接的代价从「27 分钟失联」降到「约 2 分钟自愈」。

**⇒ 「无人值守」这条路的下一个硬指标**：guard 必须能在 **L1 绿灯** 的情况下
判定「链路其实死了」——光靠 ping 是不够的（ping 也会有 60 秒噪声），
更稳的信号是**接口的收发计数是否还在增长**。这是 §13.D 待办第 2 条的正解方向
⇒ **v6.16 已经把它做出来了，见 §13.F。**

---

### 13.F v6.16：第三层判据（接口收发计数）—— **只减动作、不加动作**；🔴 第三次失联根因未明

#### 13.F.1 v6.16 做了什么

§13.E 末尾那条「硬指标」的实现：判据不再只靠 ping。新增**第三层**——
**网卡自己有没有在收发帧**，数据源 `/sys/class/net/wlan0/statistics/{rx_bytes,tx_bytes}`
（内核累计字节数；2026-10-26 07:26 实测健康态下每 5 秒 rx +52 B / tx +98 B，
**在没有 telnet 会话时也一样在长** ⇒ 不是会话造成的）。

**三层判据各自的盲区**

| 层 | 判据 | 盲区 | 证据 |
|---|---|---|---|
| L1 结构层 | `carrier` + IPv4 + 默认路由 | 三条**全是陈旧值** ⇒ 链路真死也判「健康」 | §13.E（00:15 那次） |
| L2 可达层 | ping 网关 | 只测 **ICMP 层**、有 60 秒噪声、被过滤/限速时**会说谎** | AGENTS §0.2 第 6 条 |
| **L3 收发层（v6.16 新增）** | **`rx_bytes` 是否还在增长** | **不测「到网关的 ICMP 通不通」**（那正是 ping 在问的）⇒ 两者**互补**，不是替代 | — |

**v6.16 只做两件事**：

1. **否决器（veto）—— 唯一的动作性改动**
   `ping 失败` **且** `rx_bytes 仍在长` ⇒ 射频通路是通的 ⇒ 失败只发生在 ICMP 层 ⇒ **不动手**。
   为什么必须有：v6.3 窄规则一旦满足就重起 supplicant ⇒ 跑 DHCP ⇒ 路由抖一下
   ⇒ Qtopia 的 `WifiDog::checkApAvailable()` 判据恰好是「默认路由在不在」
   ⇒ **我们自己的重建动作可能正是下一次拆链的触发源**（§3.2.3）。
   ⇒ 「ICMP 不通但链路是活的」时，**动手的代价比不动的代价大**。
2. **诊断：tx 冻结**
   `tx_bytes` 连续 `CNT_IDLE_S`(=120s) 不增长 ⇒ 记日志 + 写进 status。
   guard 每 20 秒必发一次 ping ⇒ 正常网络里 tx 必然增长
   ⇒ **tx 冻结 = 网卡层面根本没在发包**（与「网关不回 ICMP」是两回事）。

**⛔ 为什么没有新增「计数冻结 ⇒ 动手」**：那个动作**没有真机证据支撑** ——
要验证它就得制造「网卡死了但 carrier 还是 1」，而那必然切断唯一生命通道（AGENTS §0.1）
⇒ **v6.16 只减动作、不加动作** ⇒ 风险面只会变小（AGENTS §2.2：验证先于断言）。

**采样位置**：完整检查轮（20 秒一次）、**`healthy` 分支之外**、且在 `snapshot_ping` **之前**
—— 链路一坏就进不到 healthy 分支，而「还有没有流量」恰恰在坏的时候最要紧；
且本轮判定要用「这一轮里 rx 有没有长」，那必须在 ping 之前采样。

**顺手修掉的一个真缺陷**：`read -r _cr <"$1"` 的**重定向失败发生在命令执行之前**
⇒ shell 直接把 `No such file or directory` 打到 stderr，`2>/dev/null` **拦不住**
⇒ 改为先 `[ -r "$1" ]` 再读。接口重建的窗口里那个文件本来就会短暂消失 ⇒ 那时必须安静。

**离线验证**：`tools/r7s_guard_check.sh` 第 19 节 —— **source 真 guard + 假 sysfs 树 ⇒ 跑真 `ctr_*` 函数**
（不是另写一份模型）：19a 基线 / 19b 健康态 / 19c 冻结 / 19d 计数器归零 ⇒ 差值为 0 /
19e 读不到 ⇒ 状态原封不动 + **stderr 干净** / 19f 阈值**从源码派生** / 19g 接线层 /
19h **否决器在动手之前** + **无破坏性动作** / 19i 五条**负向变异**。
✅ **已部署到设备**（2026-10-26 18:11 设备钟）：md5 `164b509c`，带监督在跑，
status 里 `ctr=` 字段**真机在动**（`ctr=rx:168/tx:196` → `ctr=rx:944/tx:1378`），
旧版 v6.15 已备份成 `/user/r7s_net_guard.sh.bak`。

⚠️ **装机踩的坑（2026-10-26，值得单独记住）**：`wget -O` 造出的是 **0644** 的文件，
`mv` 原子替换覆盖旧文件后**执行位就丢了** ⇒ 开机 wrapper 的判据
`if [ -x /user/r7s_net_guard.sh ]` 判「不可执行」⇒ 走 **DEGRADED** 分支
⇒ **开机根本没有 guard、没有监督**（只有一次性厂商 wifi fallback 建了链）
⇒ 设备从此**不自愈**。
⇒ 已修两处：设备上 `chmod +x`；仓库 `build/r7s/startqpe-wrapper.sh` 改成
**「文件在就补 `+x` 再按正常路径起，真缺失才退化」**（上机要动 `/opt` + 重启）。
⇒ 这条也写进了 `.agents/skills/r7s-device-debug/SKILL.md`。

#### 13.F.2 ✅ 第三次失联（2026-10-26 07:34）：**根因 = 「换网了，但租约没换」**（第四种病）

> ⚠️ 本节原先写的是「根因未明」，并把 `/user/cnt_probe.log` 当成「唯一没查完的线索」。
> **那个探针文件根本不存在**（`ls: No such file or directory`）⇒ 那是**一根空线头**。
> 真正的根因是设备自己日志里的两行，**不需要探针**。

| 时刻 | 观测 |
|---|---|
| 07:26:26 | guard status：`healthy carrier=1 ip=192.168.1.8 supp=0 aw=on mode=coexist` |
| 07:31–07:32 | 连续 4 次采样：rx 稳定 +52 B/5s、tx +98 B/5s ⇒ **链路当时是活的** |
| **07:33:30** | 最后一次成功 status：`healthy carrier=1 ip=192.168.1.8 supp=0 gw=192.168.1.1 aw=on kills=0 pfail=0s heals=0 mode=coexist boot_link_built=1` |
| ~07:34 | telnet 开始**不回显**（探测脚本两次空输出） |
| 07:38 | `nc -z 192.168.1.8 2323` → **TELNET_DOWN** |
| 07:38+ | ARP 里 `192.168.1.8` = **(incomplete)**；ping **100% 丢**；全 /24 扫 2323 **无应答** |

**定案（全部来自 `/user/r7s_net.log`，设备侧）**：

```
[07:38:27] stale association: supplicant dead and ping failing for 145s -> start supplicant only
[07:38:27] start supplicant via vendor script
  ping gw=192.168.1.1 FAILED for 6094s (L1 still ok -> ignored)      ← 连续 6094 s ≈ 101 分钟
[09:21:02] network changed: <ROUTER_BSSID> -> <PEER_BSSID> (ssid=<OFFICE_SSID>, ip was 192.168.1.8) -> re-acquire lease
[09:21:06] lease re-acquired: ip 192.168.1.8 -> 192.168.2.214 gw 192.168.2.195
```

⇒ **设备在 07:39 前后重新关联到了另一个 AP（<OFFICE_SSID> 热点），
但接口上仍留着旧网段的 IPv4 `192.168.1.8` 和旧默认路由 `192.168.1.1`**
⇒ **跨网段 ⇒ 从 Mac 看就是「消失」**（ARP `(incomplete)`、ping 100% 丢、telnet 不回）。

⇒ **它自愈花了 101 分钟**：guard 靠 `wpa_cli` 读 BSSID，
**而 `wpa_cli` 恰好在 supplicant 死的时候读不到**（Qtopia 的 `wifidevicecontroller`
每隔几十秒杀一次 ⇒ `supp=0` 是常态）⇒ **「换网了」这件事它整整瞎了 101 分钟**。
⇒ 这就是 §2.5「**9 个 `network=` 没有 priority**」的直接后果，
也是**一整族失联的根因**（设备会自己漫游到别的网段，旧租约不会立刻换掉）。

**⛔ 四个陷阱**（别重蹈 00:15 那次的覆辙）：

1. **别默认「又是挂起」** —— 00:15 那次先写了「挂起」，后来被 `idle.log` 推翻。
   **判据必须落在设备自己的日志上。**
2. **别默认「又是 Qtopia 抢链路」** —— 那是 00:15 那次的病。**三次失联是三种病，
   到 2026-10-26 10:00 已经是四种**（加「执行位丢失 ⇒ 开机没有守护」）。
3. **`ping` 不能当「设备在不在」**（实测连续 60 秒不可达而 telnet 正常）⇒ 用 `nc -z $IP 2323`。
4. **「我在设备上留了探针 X」这句话必须当场 `ls` 确认过** ——
   本节曾把一个**不存在的文件**写成「唯一没查完的线索」，害得下一个自己拿着一根空线头。

**⇒ 下次接手第一件要做的事：先取证再下结论**（全部只读）：

```bash
export R7S_HOST=<IP>            # 按 MAC <DEVICE_MAC> 现查，别写死 IP
grep -E 'SUSPEND DETECTED' /user/r7s_idle.log | tail -5   # ① 挂起没有？
tail -60 /user/r7s_net.log                                # ② guard 看到了什么？
grep 'network changed' /user/r7s_net.log | tail -5       # ③ ⭐ 换网了没有？
grep 'FAILED for' /user/r7s_net.log | tail -3            # ④ ping 连续失败多久？
grep -c 'supplicant gone' /user/r7s_net.log               # ⑤ 又是 Qtopia 杀的？
ps -ef | grep -E 'qpe|wifidevicecontr' | grep -v grep    # ⑥ Qtopia 在不在？
```

③ 与 ④ 是 2026-10-26 新增的两条 —— **它们把 07:34 那次直接定成了「换网但租约没换」**。
