# SPEC：开机引导链（`startqpe` wrapper）速查

> **常青文档**：改开机引导之前先读这一份，再读 `docs/plans/2026-10-18-boot-sequence-wifi-takeover-spec.md`（设计缘起与证据链；**该计划只在开发仓里**，公开仓不发布）。
>
> 仓库源：`build/r7s/startqpe-wrapper.sh`（**逻辑**）＋ `build/r7s/startqpe-shim.sh`（**引导壳**，2026-12-08 起）
> ｜ 设备落点：`/opt/script/startqpe` = shim、`/user/r7s_startqpe.sh` = wrapper
> ｜ 原厂脚本：`/opt/script/startqpe_guowen_v6`

## 0. 一句话

> **开机第一件事是起一条独立于原厂的后门（telnet 2323），然后在合适的时候决定「进 KOReader 还是进原厂」，最后把设备原样交还给原厂脚本。**

我们**没有替换**原厂系统，只是在它前面插了一段。`exec` 原厂在最后一步 ⇒ 原厂行为完全不变。

## 1. 装在哪、怎么回退

| 项 | 值 |
|---|---|
| 设备落点（**2026-12-08 起，两段式**） | `/opt/script/startqpe` = **引导壳 shim**（当前 `24427acc…`，5524 B）；`/user/r7s_startqpe.sh` = **wrapper 本体**（`65cc24ff…`，15998 B） |
| 原厂脚本 | `/opt/script/startqpe` 在只读层（`/opt_orig/script/`）里是一个**软链** → `startqpe_guowen_v6`（`77a8bc13…`，6193 B，**我们不动它**）。我们的安装只在可写层 `/overlay/system/script/startqpe` 盖一个同名普通文件把它遮住 |
| `/opt` 挂载 | `overlay ro,lowerdir=/opt_orig,upperdir=/overlay/system,workdir=/overlay/system_work` ⇒ 写入必须 `mount -o remount,rw /opt` → 写 → `mount -o remount,ro /opt`（`/overlay` 本身是 rw，所以「删可写层那份」不需要 remount） |
| 回退（两种，别混） | ① **改回上一版**：用备份字节**覆盖** + md5 校验（不涉及删）。② **恢复原厂**：删**可写层**那一份 `rm /overlay/system/script/startqpe` + 重启 ⇒ 只读层的软链重新露出。<br>⛔ **绝不要 `rm /opt/script/startqpe`**（走 merge 视图）：那是在可写层造 whiteout，把原厂文件**继续遮住**，设备照样起不来（T-59；本项目已踩过） |
| 回退位 | `/opt/script/startqpe.bak` = **上一版引导文件**（实测 `781682c4…` = 上一版 shim，2026-12-08 21:35 换 shim 时写入）。⚠️ **不是原厂件**：原厂件是 `/opt/script/startqpe_guowen_v6`，**原地未动**；更早的完整 wrapper（`1287940f…`）在 git `dff5695` 里 |
| 备份放哪 | `/user`（**不要往 `/opt` 里堆**）。⚠️ `.bak` **只留一代**（每次 takeover 覆盖它）⇒ 再往前一代由 `takeover()` 自动挪到 **`/user/r7s_startqpe.bak`**（见 `tools/r7s_install.py` 的 `takeover()`） |
| 日志 | `/user/r7s_boot.log`（wrapper 的 `MARK`；shim 也往这里写引导壳那一行） |

## 2. 执行顺序（**顺序本身就是不变量**）

| 步 | 做什么 | 失败会怎样 | 行号 |
|---|---|---|---|
| 0 | 往 `r7s_boot.log` 写 `wrapper start uptime=…` | 无 | `:11` |
| **1** | **起 telnetd 2323 后门**（`setsid` + 自带守护循环） | **生命通道没了 ⇒ 只能人到设备前物理重启** | `:29` |
| 1b | 起冷启动探针（每 5 s 记 up/wlan0/ip/supp/qpe/guard） | 只是少了观测，不致命 | `:37` |
| 1c | **起 USB 文件通道**（MTP responder，根 = `/user`；开关 `/user/r7s_mtp_off`） | 只是少一条人工救援通道，别的都不受影响 | `:41` |
| 1d | **跨重启熔断：判定**（**只读**；开关 `r7s_link_fuse_on` ＋ 武装 `r7s_link_armed` 两个文件都存在才生效） | 读不出 ⇒ 当作没有历史 ⇒ **不进保命模式** | `:82` |
| **2** | **起 WiFi 守护** `r7s_net_guard.sh`（外套退避重启循环 1→2→4…→300 s 封顶） | 退化成兜底分支（一次性建链，**之后无人修**） | `:184` |
| 2c | **跨重启熔断：写账 + 保命模式**（**guard 已起 ⇒ 写卡再慢也不推迟建链**） | 写不进 ⇒ 计数不前进（功能退化，**通道不受影响**） | `:200` |
| 2b | 掐掉开机进度条（**只掐进 KOReader 的两条路**） | KOReader 首帧后留一条黑杠 | `:296` |
| **3** | **开机选择器**（五道闸 / 三条分支） | 五道闸任何一道都能独立回原厂 | `:337` |
| 4 | 清 KOReader 卡死重启计数 `/user/r7s_ko_reboot_count` | 熔断计数只增不减 ⇒ 3 次后永久熔断 | `:419` |
| **4b** | **扫掉还活着的孤儿 KOReader**（`exec` 原厂之前） | 孤儿会一直读触摸节点 ⇒ 原厂和 KOReader 同时响应 | `:436` |
| **5** | **`exec /opt/script/startqpe_guowen_v6`** | —— | `:448` |

### 2.1 为什么 telnetd 必须是第一件事

- 生命通道 = `wlan0` 上的 telnet 2323。**WiFi 断了 = 设备失联 = 只能人到跟前物理断电重启**（AGENTS.md §0.1）；
- 它**不依赖任何原厂组件**，且 `setsid` 脱离会话 ⇒ 前台后面发生什么都不影响它；
- 自带 `while true` 守护循环 ⇒ 被 kill 会自动重起。

### 2.2 WiFi 守护的两种模式（`:47`）

| 条件 | 模式 | 含义 |
|---|---|---|
| 记住的选择 = `koreader` | `--no-qpe` | **Qtopia 整场都不启动** ⇒ guard 立刻接管，不空等 |
| 其余两种（记住 `factory` / 没记住要弹框） | `--expect-qpe` | Qtopia 会起来 ⇒ guard 等它并让位 |

⛔ **别在「要弹框」那条路上用 `--no-qpe`**：弹框期间 KOReader 在跑，若 guard 此时抢着建链，Qtopia 之后起来会认为「这条链不是它建的」而拆掉它 —— **2026-10-18 掉线的总根源**。

**兜底**（`:71`，仅当 guard 缺失或不可执行）：用厂商脚本一次性拉起（`ins_wifi_mod` → `run_wpa_supplicant` → `dhcp.sh`）。**只保证开机那一刻有网，之后无人修** ⇒ 装机必须 `chmod +x`。

### 2.3 掐进度条（`:112`）—— 踩过的坑

真正画屏的不是 `progress.sh`（它 `exec` 完就退），而是 `eink_test_b300`；而且 **SIGTERM 不向子进程传播** ⇒ 只杀壳没用，动画照画，日志还写着「extra wait 0s」—— 假的。
⇒ 现在两个都杀，并以 **`eink_test_b300` 消失**为完成条件，最多等 3 s。

### 2.4 选择器：五道闸 / 三条分支（`:129`）

**五道闸，任何一道都能独立回到原厂：**

| 闸 | 机制 |
|---|---|
| 1 | telnetd 与 guard 都已 `setsid` 起 ⇒ 选择器卡死/黑屏都不影响 2323 与 WiFi |
| 2 | marker `/user/r7s_chooser_on` 开关。**删文件即回原厂**，telnet 或 MTP 都能删 ⇒ 设备上永远有一条撤销路径 |
| 3 | 20 s 超时默认原厂（实现在 `build/r7s/koreader-port/r7s-chooser.lua`） |
| 4 | 连续失败计数 `/user/chooser_attempt`；连续 3 次没进书架 ⇒ 自动删 marker |
| 5 | 卡死熔断标记 `/user/r7s_ko_wedged` 存在 ⇒ 跳过选择器，直接进原厂 |

**三条分支**（判据是 `/user/r7s_last_reader`，只认 `koreader` / `factory` 两个值，其余一律当「没记住」）：

- `koreader` ⇒ 直接起 KOReader（**不带 `--r7s-chooser`，没有框要弹**）⇒ **Qtopia 不会起来**
- `factory` ⇒ 跳过选择器，直接进原厂
- 都没记住 ⇒ 弹框问一次（`koreader-launch.sh --r7s-chooser`）

**为什么不区分退出码**：选 KOReader 时 KOReader **不退出**（弹完框继续 init 进书架）⇒ 它一旦返回到 wrapper，只有三种可能 —— **选了原厂 / 超时 / 崩了**，三种都该回原厂。**零重启、零分支。**

> 想恢复「每次开机都问」：`rm /user/r7s_last_reader`（一条 telnet 命令）。

### 2.5 4b：交接前扫孤儿（`:226`，2026-10-23 新增）

wrapper 只管得住**自己拉起**的那一个 KOReader。手动起的（telnet 里直接跑 `koreader-launch.sh`）不在链上：
它会一直开着 `/dev/input/event3` 又因为 `KO_DONT_GRAB_INPUT` **根本不抓** ⇒ 同一个点击原厂和 KOReader 都响应。

2026-10-23 真机就是这样：手动起、没 `setsid` ⇒ telnet 会话一断就被 init 收养 ⇒ **活过了整场交接**。

正常路径是**空操作**（刚退出的那个 reader.lua 已经没了，单实例闸本来也不允许第二个起来）。位置**必须在 `exec` 之前** —— `exec` 会换掉进程映像，之后的代码永远不会执行。

### 2.6 `exec` 必须在最后（`:238`）

`exec` 换掉进程映像，原厂脚本完全接管（UI / 网络 / 挂载等一切不变）。我们只是「插队」在前面做了 1/1b/2/2b/3/4/4b 这几件事。

## 3. 不变量（改之前必须知道）

1. **telnetd 早于任何可能动网络的副作用。** 顺序错了 = 生命通道可能自己把自己掐掉。
2. **`exec` 是最后一条语句。** 它后面还有代码 ⇒ 那段代码永远不会执行。
3. **选择器路径与「记住 koreader」路径的 guard 模式不同**（§2.2），改一处要同时看另一处。
4. **KOReader 与 Qtopia 不能同时活着。** 两边同时在 = 两个 `event3` 读者 + 两个画屏者（`SPEC-device-facts.md` §7.4）。
5. **`/opt` 里不要 `rm`，只覆盖。** whiteout 是不可逆的。
6. **熔断判定与 guard 模式必须原子。** 保命模式 = `--no-qpe` ＋ **绝不** `exec` 原厂；
   两者由同一个变量决定 ⇒ 不会出现「guard 抢着建链、原厂之后起来拆链」的组合
   （2026-10-18 掉线的形状）。
7. **熔断默认开，但只在「武装」的设备上计数。** 装机脚本建 `/user/r7s_link_fuse_on`（开关）
   ＋ `/user/r7s_link_armed`（武装）⇒ 新装设备默认带熔断；删掉开关文件即可回到
   「不读不写任何状态文件」的逐字节一致行为。
   **武装**的意思是「这台机器证明过自己能把链路建起来」：装机时写（整个装机流程靠原厂的
   「WiFi 传输」⇒ 那一刻 WiFi 是好的 ⇒ 之后的失败都是真回归），或守护第一次攒满 120 s 时补写。
   ⇒ **没武装 ⇒ 计数恒 0 ⇒ 熔断永不触发** ⇒ 新装用户不会因为「还没配好 WiFi」撞上一次黑屏
   （保命模式**没有屏**）。没武装时也会把**陈旧计数清零**，否则解除武装前攒下的计数会在
   「第一次武装」那次开机立刻引爆。
8. **熔断的写账在 guard 起来之后。** `/user` 是在变坏的卡（写一次 ≈1 s）⇒ 写卡不许挡住建链
   （对 `up=21 s` 基线的影响必须是 **0**）。
9. **USB 文件通道（MTP responder）必须在每次开机都起来。** 这台机器的 USB 内核只编了
   mass storage + MTP（**没有** RNDIS/NCM/ACM/HID）⇒ USB 给不了命令通道 ⇒ USB 的唯一
   价值是「人能改 `/user` 里的文件」，而 `/user` 里装着全部开机逻辑。
   厂商只在 **Qtopia 里**起它（udev → 通知 → 人在原厂界面点确认）⇒ KOReader 路径下
   它压根不在（实测 `pidof mtp-server` = none）⇒ **必须我们自己起**（只起 responder，
   不起会重挂 gadget 的 `start_mtp.sh`）。
10. **装机脚本必须写选择器 marker。** `/user/r7s_chooser_on` 不在 ⇒ wrapper 的闸 2 直接
    `exec` 原厂 ⇒ **KOReader 不自动起、选择器不弹**（离线模拟器场景 A 的 trace 就是
    `5. exec_factory`，`ko_count=0`）。2026-12-11 之前装机**根本不写它**
    ⇒ 公开用户装完第一次开机进的是原厂，而同份文档的验收判据 3（`own=koreader`）必然不通过。
    ⇒ 装机（`takeover()`）现在会写三个 marker：`r7s_chooser_on` / `r7s_link_fuse_on` /
    `r7s_link_armed`。

## 4. 改它的流程（**别凭推理**）

| 步 | 做什么 | 命令 |
|---|---|---|
| 1 | 确认设备真身（**别用历史 IP**，DHCP 每次变） | `eval "$(python3 tools/r7s_find.py --export)"` |
| 2 | 双侧 md5 + diff（设备上的 ≠ 仓库里的已经吃过一次亏） | `md5sum /opt/script/startqpe`（设备） vs `md5 -q build/r7s/startqpe-wrapper.sh`（Mac） |
| 3 | **沙箱跑真脚本**，别推理 | `python3 tools/r7s_boot_sim.py`（10 场景 + I1–I7 + D1–D3） |
| 4 | 静态结构断言 | `sh tools/r7s_chooser_check.sh` |
| 5 | **`sh -n` 必须在设备的 busybox 上跑**（macOS 能过而 busybox 不过的写法存在） | 把文件推到 `/tmp`，`busybox sh -n /tmp/x.sh`，并 **md5 核对传输** |
| 6 | 备份 → remount rw → 写 → remount ro → **再 md5 核对** | 备份放 `/user` |
| 7 | 重启 + 验收 | 见 §5 |

### 4.1 两段式装（把「不可恢复」降成「可恢复」）

`/opt/script/startqpe` **本身就是启动 telnetd 的那个文件** —— 解析期失败 ⇒ 一个字节都不执行 ⇒ telnetd、guard、WiFi 全没有，重启仍跑同一个坏文件，**唯一出路是人到设备前物理重启**。

⚠️ **为什么没有第二条通道**（2026-12-08 实测）：`/etc/init.d/rcS` 的**最后一行**（`:134`）就是 `/opt/script/startqpe` ⇒ 它死了，rcS 直接结束，**后面没有任何东西会再起来**（原厂界面不会起、WiFi 不会起、telnet 不会起）。而 USB 在这台机器上只编了 mass storage + MTP（**给不了任何命令**）⇒ 坏了就是「人到跟前重刷」。

两道保险，缺一不可：

1. `sh -n` 在**设备 busybox** 上过（§4 第 5 步）；
2. **两段式**：`/opt/script/startqpe` 只放一个**极小的引导壳**，wrapper 本体放 `/user` ⇒ 壳可以自己判断 wrapper 好不好，坏了就自己接管。

**2026-12-08 落地的形态**（`build/r7s/startqpe-shim.sh` → `/opt/script/startqpe`）：

| 情况 | 壳做什么 |
|---|---|
| 正常 | `sh -n /user/r7s_startqpe.sh` 通过 ⇒ `exec /bin/sh /user/r7s_startqpe.sh`（**行为与「直接把 wrapper 放 /opt」完全一样**） |
| wrapper 缺失 / 空 / 解析不过 | **兜底**：壳自己起 telnetd **＋ guard（--no-qpe）**，然后 `while true; do sleep 3600; done` 撑着不退出 ⇒ **设备仍然可达**，可以从 telnet 进去把 wrapper 修好 |

> ⚠️ **兜底必须同时起 guard，只起 telnetd 没用**：telnet 是**网络服务**，没有 `wlan0` 就连不上 —— 只起 telnetd 看着像「有通道」，实际**仍然失联**。
> 这是「两段式」说明里最容易漏的一环（`r7s-boot-safety` skill 的 5 行 shim 描述只提 telnetd）。

**回退**（不用重刷）：`cp /opt/script/startqpe.bak /opt/script/startqpe`（字节覆盖，`.bak` = 上一版引导文件），需要先 `remount,rw /opt`。

#### 怎么在**不重启、不动真文件**的前提下验兜底分支（2026-12-08 实跑）

兜底分支天生「平时不跑」⇒ 光靠读代码不算验过。用影子测试：

1. 把 shim 复制一份到 `/user`，只改**三处字面量**：MARK（写到临时日志）、端口（2323→**2324**）、
   wrapper 路径与守护路径（→测试文件）。**真文件一个字节都不动。**
2. 让它必然进兜底：测试副本指向一个**语法错**的 wrapper（`if [` ⇒ `sh -n` 返回 2）。
3. 跑起来，**先确认判据真的翻转了**（日志里出现 `RESCUE mode`），再读后面的结论。
4. 收尾：**按 cmdline 精确匹配**杀测试进程 —— ⛔ **别按名字杀 telnetd**：真通道也叫 telnetd，
   按名字杀会把**唯一生命通道**一起杀掉（真通道的 cmdline 里是 `-p 2323`，测试的是 `-p 2324`）。

⚠️ 这个测法**测不了**的一格：厂商脚本的一次性建链兜底（`ins_wifi_mod` / `run_wpa_supplicant` /
`dhcp.sh`）—— 它会真的动网卡 ⇒ 在唯一设备上不跑 ⇒ 只做**静态比对**（与 wrapper `:100-110` 逐行相同）。

> 补充说明：本 wrapper 自己**第一件事就是起 telnetd**（§2.1）⇒ 只要解析成功，生命通道就先于一切逻辑就位；
> 真正的风险只剩「整文件解析失败」。但**新加的代码要放在 `exec` 之前、又不能太靠前** —— 放在第 4b 步（紧贴 `exec`）时，运行时失败最多丢一行日志，**不会挡住 `exec`**。

#### 装机器（`takeover()`）对引导位的五条承诺

装机器是唯一会写 `/opt/script/startqpe` 的代码 ⇒ 它的失败模式就是「把设备装到不可恢复」。五条承诺（`tools/r7s_install.py` 的 `takeover()`，**离线单测覆盖**：`tools/r7s_install_test.py` 的 `TestTakeover`）：

1. **备份在 remount 之后做**，而且**核对 md5** —— 备份的 md5 必须等于被备份文件的 md5，否则算备份失败。
2. **设备有 `startqpe` 而备份失败 ⇒ 致命**（直接拒绝装机，`/opt` 此时还是 rw，停得下来）：引导位一旦没有回退位，新 shim 就是**不可恢复**的 —— 这正是 T-55 那类「静默空回退位」的真后果。
   设备**没有** `startqpe`（全新机）⇒ 只是提示，回退位为空（此时 `.bak` 也不动，它可能是机器上唯一的那份引导文件）。
   ⚠️ 「良性/致命」的判据是**设备状态**（`src_after=present/absent`），**不是错误文本** —— `cp` 失败后同一段脚本里的 `md5sum .bak` 必然打出 `No such file or directory`，按文本判会把 ENOSPC / EIO 读成「源文件消失了」（T-58）。
3. **旧 `.bak` 只留一代** ⇒ 覆盖前把它挪到 **`/user/r7s_startqpe.bak`**（`/opt` 是 overlay，不能堆备份）。
4. **还原要验**：md5 不符时把 `.bak` 盖回去，**查 rc 并比对还原后的 md5**；还原失败要**大声报「设备可能跑着未验过的 shim」**并给出手工恢复命令。
5. **`/opt` 一定回到 ro**：收尾的 `remount,ro` 在 `finally` 里（失败要查 rc 并报错）⇒ 备份致命、md5 不符、意外异常都不会把 overlay 留成 rw。

### 4.2 风险分级

| 级别 | 含义 | 处理 |
|---|---|---|
| **R1** | 语法错 ⇒ 不可恢复（设备失联） | 必须 §4 第 5 步 + 两段式 |
| **R2** | 模式争抢（`--no-qpe` / `--expect-qpe`）⇒ 历史上断过 telnet 3 次 | **必须人在场**并明确同意 |
| **R3** | 潜伏 bug（如卡死计数只增不减） | 单独修，不阻塞部署 |

## 5. 重启后验收（「能连上」不算验收）

1. **建链时间不比基线差** —— 基线（2026-10-19 / 复现于 2026-12-08）：`up=21s` 拿到 IP（`up=25s` 有 wlan0+supplicant）；
2. **md5 复验**：两个文件都要对 —— `/opt/script/startqpe` == **仓库里的 shim**（当前 `24427acc…`）、`/user/r7s_startqpe.sh` == **仓库里的 wrapper**（当前 `068f5fd…`）。
   ⚠️ **文档里的 md5 是「上次装机时的快照」，会漂**（见 `docs/traps-and-pitfalls.md` T-63）⇒ 每次装机后**现查**：
   `md5sum /opt/script/startqpe /user/r7s_startqpe.sh` 对 `md5 -q build/r7s/startqpe-shim.sh build/r7s/startqpe-wrapper.sh`；
3. **本次启动真写了日志** —— `/user/r7s_boot.log` 的时间戳必须覆盖本次 uptime，且**开头两行**是 `startqpe shim: exec /user/r7s_startqpe.sh` ＋ `wrapper start uptime=…`。⚠️ **uptime 很小而日志没更新 = 跑的还是旧文件**，这是最容易被漏掉的失败形态；
4. **没有 RESCUE 行** —— 日志里出现 `startqpe shim: … RESCUE mode` ⇒ wrapper 没跑起来（虽然设备仍可达），必须查；
5. **立刻重做 p10 备份** —— `/overlay` 是 rw，改动之后旧备份不再代表现状。
   ⚠️ **p10 镜像不含 `/user`** ⇒ wrapper / guard / 熔断状态文件都**不在备份范围内**
   ⇒ 回退靠 git + 设备上的旧副本，别以为刷了 p10 就等于存了档；
6. **熔断关着时行为不变** —— 把 `/user/r7s_link_fuse_on` 删掉后，日志里**没有** `fuse:` 行，
   `/user` 里**没有** `r7s_link_fail.n` / `r7s_link_ok` / `r7s_life_mode`。
   ⚠️ **新装设备默认带熔断**（装机脚本会建开关 ＋ 武装）⇒ 这条要在**删掉开关**之后才验；
7. **熔断开着时的行序** —— 日志里 `net guard started` 必须**在** `fuse: streak=` **之前**
   ⇒ 写账在 guard 之后 ⇒ 写卡拖不动建链（沙箱断言 I8 就是盯这条）。
8. **USB 文件通道在** —— `/user/r7s_boot.log` 里有 `mtp responder started`
   （或 `r7s_mtp_off` 已把它关掉 ⇒ 那时应有 `mtp responder DISABLED` 一行）。
   ⚠ 这一条**每次开机都要查**：它平时不显眼，坏掉时才发现 = 救援通道没了。
9. **武装标记** —— `/user/r7s_link_armed` 存在（装机时写；连过一次 WiFi 后守护也会补写）。
   **不存在 ⇒ 计数恒 0 ⇒ 熔断永不触发**（这是「不误伤新装用户」的那道闸，务必确认它在）。
10. **选择器 marker** —— `/user/r7s_chooser_on` 存在 ⇒ 第一次开机弹框、选完记住。
    **不存在 ⇒ 开机直接进原厂、KOReader 不自动起**（闸 2；2026-12-11 之前装机不写它，
    见 T-64）。

### 5.1 2026-12-08 的实跑记录（两段式第一次上真机）

| 判据 | 实测 |
|---|---|
| 新启动 | `/proc/uptime` = 86.9 s（重启前是 1197 s）⇒ 真的重启了，不是旧系统没退干净（T-53） |
| 引导日志 | `20:10:17 startqpe shim: exec /user/r7s_startqpe.sh uptime=6.05` → `wrapper start uptime=6.06` → `telnetd backdoor started (login=/bin/sh)` → `coldboot probe v3 started` → `net guard started (supervised, --no-qpe)` → `remembered choice = koreader` → `boot progress stopped` |
| 无兜底 | `grep -c 'RESCUE mode' /user/r7s_boot.log` = **0** ⇒ wrapper 正常跑，兜底没触发 |
| 建链时间 | 探针 `up=6/11/16 ip=none` → **`up=21 ip=192.168.1.8`** ⇒ 与基线（2026-11-06、2026-12-08 早）逐秒一致，shim 只多花 **0.01 s** |
| md5（**那次开机时**） | `/opt/script/startqpe` = `781682c4…`（旧 shim）、`/user/r7s_startqpe.sh` = `65cc24ff…`、`.bak` = `1287940f…`（旧 wrapper） |
| md5（**当前实测 2026-12-08 21:35**） | `/opt/script/startqpe` = `24427acc…`（review 修完后的 shim）、`/user/r7s_startqpe.sh` = `65cc24ff…`（未变）、`.bak` = `781682c4…`（= 旧 shim）⇒ **`.bak` 每装一次被覆盖一代**，所以它现在装的是旧 shim、不是旧 wrapper |
| 进程 | guard 2 个、telnetd 2 个、reader.lua 1 个 ⇒ KOReader 在跑 |
| guard | `healthy carrier=1 ip=192.168.1.8 supp=1 gw=192.168.1.1 kills=0 heals=0 boot_link_built=1` |

### 5.1b 2026-12-09 00:26 的实跑记录（**新 shim `24427acc` 的第一次真开机**）

review 修完的 shim（`24427acc…`）装好后**必须**跑一次真开机才算数 —— 之前只做过影子测试。

| 判据 | 实测 |
|---|---|
| 新启动 | `/proc/uptime` = **167.6 s**（重启前是 9188 s）⇒ 真重启（T-53） |
| 引导日志 | `00:26:42 startqpe shim: exec /user/r7s_startqpe.sh uptime=6.31` → `wrapper start uptime=6.32` → `telnetd backdoor started (login=/bin/sh)` → `coldboot probe v3 started` → `net guard started (supervised, --no-qpe)` → `remembered choice = koreader -> starting KOReader directly` → `boot progress stopped` ⇒ **第一行就是新 shim 写的**（旧 shim 没这行） |
| 无兜底 | `grep -c 'RESCUE mode' /user/r7s_boot.log` = **0** ⇒ 走的是正常路径 |
| 建链时间 | 探针 `up=6/11/16 ip=none` → **`up=21 ip=192.168.1.8`** ⇒ 与基线**逐秒一致**，新 shim 不拖慢建链 |
| md5 | `/opt/script/startqpe` = `24427acc…`（新 shim）、`/user/r7s_startqpe.sh` = `65cc24ff…`、`.bak` = `781682c4…`（旧 shim）—— 三件全对上 |
| 进程 | reader.lua 1 个（pid 1488）、telnetd 2 个、守护监督链 1 个 + 本体 1 个 ⇒ KOReader 在跑 |
| guard | `up=521s healthy carrier=1 ip=192.168.1.8 supp=1 gw=192.168.1.1 aw=on kills=0 pfail=0s heals=0 mode=solo boot_link_built=1` |

> ⚠️ 「守护 2 个」这个数**用 `ps | grep -c` 数不准**：fork 出来的子进程在 exec 之前沿用父进程 cmdline
> ⇒ 同一时刻能读出 2 或 4（见 T-57）。判据是**监督链只有一个**（pid 1417）＋ 本体一个（pid 1421）。

**p10 备份随这次开机一起刷新**（顺序：**先验完开机、再刷备份** —— 反过来会把没验过的 shim 存进镜像）：

| 项 | 值 |
|---|---|
| 镜像 | `/user/overlay.bak.img`，`dd if=/dev/mmcblk0p10`（**524288 KB = 512 MiB**），`dd_rc=0`，536870912 B |
| md5 | `bc3178d6ad95d155f348e2b1656bda97`（边车 `/user/overlay.bak.img.md5`，33 B，一致） |
| 内容自检 | 镜像里 grep 到**新** shim 的特征串（`vendor one-shot link fallback`）**1 处**、**旧** shim 独有的特征串（`net guard missing -> no wifi, telnet only`）**0 处** ⇒ 镜像是当前这版，不是旧版 |

⚠️ `/user` 在 **mmcblk0p1**，**不在** p10 镜像里 ⇒ wrapper（`/user/r7s_startqpe.sh`）**不在备份范围内**，
靠 git + 设备本身；`/opt` 在 overlay ⇒ **在**备份范围内。

⚠️ 日志里的 `telnetd backdoor started (login=/bin/sh)` **带 login 字段** ⇒ 这是新 wrapper 的日志格式（旧版没有这段）⇒ 新 wrapper 确实在跑。
（`aw=off` 不是回归：那是 keepawake 闸门跟随**外接电源**的状态，设备此刻在放电 ⇒ 闸门按设计关闭。）

### 5.1c 2026-12-12 的实跑记录（**熔断 trip 路径第一次在真机上跑通**）

⚠ **造状态，不造故障**：只写了 `/user/r7s_link_fail.n` = `1 old-boot-id 0`，
**没碰 WiFi 配置、没 down 网卡、没删 `wpa_supplicant.conf`** ⇒ telnet 2323 全程可达。

| 判据 | 实测 |
|---|---|
| 装入的版本 | wrapper `068f5fd…`（含武装闸门）、guard `5b88cbf…`；md5 双侧核对过，设备端 busybox `sh -n` 两个都 rc=0 |
| 回退件 | `.bak` 与 `.bak-pre20261212` 都刷成 **12-10 那版**（`8d653afe…` / `dd023401…`）；更老的 12-07 那版留在 `.bak-pre20261210-205416` |
| 引导位 | `/opt/script/startqpe` = `24427acc…`、`.bak` = `781682c4…` ⇒ **全程没动** |
| **trip 那一开机（10:47:18）** | `fuse: streak=2 recorded (boot_id=18539e90-…)` → `life mode: link fuse tripped (streak=2), telnetd+guard only` → `mtp responder already started this boot -> left alone` → `life mode: USB file channel available (MTP root = /user …)` |
| 屏上 | **只有开机进度条**（保命模式不 exec 原厂、不进选择器 ⇒ 没有 KOReader 也没有原厂界面）⇒ 与设计一致 |
| 链路 | guard 仍 `--no-qpe`；约 120 s 后 `life mode: link recovered -> the normal path returns on the NEXT boot` ⇒ guard 删掉 `/user/r7s_life_mode` |
| 账 | `/user/r7s_link_fail.n` = `2 18539e90-…`、`/user/r7s_link_ok` = `18539e90-… 1 1 26` ⇒ **下次开机 streak 归零** |
| **回来那一开机（10:58:03）** | `fuse: streak=0 recorded (boot_id=38ad7067-…)` → `remembered choice = koreader -> starting KOReader directly` ⇒ **回正常路径**，`reader.lua` pid 1495 在跑 |
| 收尾 | 熔断开关按 12-10 的决定**恢复关**（删 `/user/r7s_link_fuse_on`）＋ 清掉陈旧计数；`/user/r7s_link_armed` 留着（开关关时是惰性的） |
| 稳定 | 2026-12-13 08:46 复查：`up=78534s healthy carrier=1 ip=192.168.1.8 kills=0 pfail=0s heals=0 mode=solo` ⇒ 回来后 **21.8 h 零自愈零误杀** |
| 遗留 | **「900 s 交还」那条仍无真机证据**（要它发生必须真的断链 ⇒ AGENTS §0.1 不许人不在场时做）；离线由模拟器场景 T 覆盖。**MTP 主机端仍没验成**（12-12 那次卡在物理层：`usb/online=0`、UDC `not attached` ⇒ VBUS 没到设备，见 **T-69**） |

> ⚠ **保命模式里电源键短按没用**（接电源键的是 Qtopia 用户态，它没起）⇒ 只能**长按 ≥6 s 硬件断电**
> （PMIC 路径，不依赖用户态）⇒ 等 ~20 s ⇒ 短按 ~1 s 上电。
> ⚠ 保命模式里**看不到「正在关机」提示**（那屏是 KOReader 画的，KOReader 没起）⇒ **别拿「没提示」当没断电**。

### 5.2 兜底分支的影子测试（2026-12-08 21:35–21:36，22:29–22:38 重跑并入库）

方法见 §4.1。**真文件全程没动**（`/opt/script/startqpe`、`/user/r7s_startqpe.sh` 零改动）。

| 轮次 | 造出来的条件 | 观察到的结果 |
|---|---|---|
| 1 | 副本指向**语法错**的 wrapper（`if [` ⇒ `sh -n`=2） | 日志逐行：`RESCUE mode` → `rescue: telnetd started (login=/bin/sh)` → `rescue: net guard started (supervised, --no-qpe)`；telnetd **在 2324 上真的 LISTEN**；壳进程**不退出**（末尾 `while true; do sleep 3600; done` 生效）；真守护仍是 2 个 ⇒ **没有双守护** |
| 2 | 再加一条：假守护**没有执行位**（模拟 2026-10-26 的 `wget -O` 造 0644） | 日志出现 `rescue: net guard was not executable -> chmod +x`，假守护权限 **644 → 755** ⇒ 修复分支真的生效 |
| 收尾 | —— | 只杀 4 个测试进程（cmdline 匹配 `2324` / `shim_test`）；**真通道 2323 一个没碰**；设备 healthy |
| **3（22:29–22:38 重跑，原始记录入库）** | 同 2（语法错 wrapper + 假守护 0644） | 原始 MARK 日志**四行齐全**：`RESCUE mode` → `telnetd started` → `net guard was not executable -> chmod +x` → `net guard started (supervised, --no-qpe)`；假守护 **644 → 755**；**Mac 侧 `nc -z` 证 2324 真在听**（同一时刻 2323 也在听）；**副本与「源文件 + 4 处字面量替换」逐字节一致**（5537 B，md5 `e9031b88…`）；真守护仍是 2 个（1418 监督链 / 1422 本体） |

> **原始记录入库**：**源仓**的 `artifacts/logs/r7s-shim-shadow-test-20261208.log` —— 含原始 MARK 日志
> （逐字节，md5 `819cc4ba…`）、字面量自检、进程清单、清理证明。
> （⚠️ 公开树按白名单**不含 `artifacts/**`** ⇒ 公开仓读者看不到这份文件，这里只留指针。）
> 以前这里是「只有结论、没有原始输出」⇒ 外部 review 抓的就是这一点（判定「跑过没有」必须看原始记录）。

⚠️ **我自己在这个测试上连踩两个坑**（下一个来的人也会踩，所以写在这儿）：
① `sed` 不加 `g` ⇒ 一行里的两个路径只替换了第一个 ⇒ 条件仍在检查**真文件** ⇒ **测成了正常分支**，白跑一轮；
② 「坏的 wrapper」我填成了合法脚本（`exit 0`）⇒ `sh -n` 通过 ⇒ **又测成了正常分支**。
⇒ 教训：**影子测试先确认「判据真的翻转了」**（日志里必须有 `RESCUE mode`），再读后面的结论。

⚠️ 这几轮测试**测不到**的一格：厂商脚本的一次性建链兜底（`ins_wifi_mod` / `run_wpa_supplicant` /
`dhcp.sh`）—— 它会真的动网卡 ⇒ 在唯一设备上不跑 ⇒ 只做**静态比对**（与 wrapper `:100-110` 逐行相同）。
⇒ 这是当前**唯一没有在真机执行过**的退化路径（写在这里，别让它被当成「已验」）。


## 6. 相关文件

| 文件 | 作用 |
|---|---|
| `build/r7s/startqpe-wrapper.sh` | **wrapper 本体的源**（会传到设备，落点 `/user/r7s_startqpe.sh`） |
| `build/r7s/startqpe-shim.sh` | **引导壳的源**（落点 `/opt/script/startqpe`，2026-12-08 起） |
| `build/r7s/r7s_net_guard.sh` | WiFi 守护（guard v6.9） |
| `build/r7s/koreader-port/r7s-chooser.lua` | 选择器本体（五道闸的闸 3 在这里） |
| `build/r7s/koreader-port/r7s-chooser-patch.lua` | 把选择器接进 KOReader 的 userpatch |
| `tools/r7s_boot_sim.py` | 开机路径离线模拟（真跑脚本原文） |
| `tools/r7s_chooser_check.sh` | 开机路径的静态结构断言 |
| `.agents/skills/r7s-boot-safety/SKILL.md` | 动开机路径前的 go/no-go 纪律 |
| `docs/plans/2026-10-18-boot-sequence-wifi-takeover-spec.md` | 设计缘起、证据链、A/B 两条运行路径 |
