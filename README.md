# KOReader on 国文 R7s

把 **KOReader**（含微信读书插件）装到国文 R7s 电子书阅读器上：
开机自动联网、开机自动进阅读器、屏幕方向/触摸/前光/电源全部适配。

> 目标机型：国文（GuoWen）**R7s**，USB 型号 `epd78a`，全志 sun8i 方案。
> 本仓库是**移植层**：KOReader 本体用官方包，本仓库提供设备适配、开机链与装机脚本。

```
┌─ 设备 ──────────────┐   ┌─ 本仓库 ────────────────┐   ┌─ 上游 ──────────┐
│ 全志 sun8iw15p1     │◄──┤ build/r7s/koreader-port  ├──►│ KOReader 官方包 │
│ Linux 4.9.56        │   │ build/r7s/koreader-launch │   │ v2026.07.1      │
│ 1872×1404 E-Ink    │   │ build/r7s/r7s_net_guard  │   │ 微信读书插件     │
└─────────────────────┘   │ tools/…                  │   └─────────────────┘
                          └──────────────────────────┘
```

## ⚠️ 动手之前，先看这一段

**这个项目会替换设备的开机引导文件（`/opt/script/startqpe`）。这个文件一旦没换好，
设备开机会既没有网络、也没有界面 —— 而 USB 口在这台机器上只能当 U 盘和 MTP 用，
给不了命令行，所以只能有人到设备跟前处理。**

不是理论风险：本项目的开发机上就发生过一次 —— 先杀掉了唯一的网络守护，再关网卡，
设备当场失联，只能到跟前物理断电。所以下面的步骤里，**备份排在装机前面**。

### 出问题了，能怎么救

| 情况 | 办法 | 代价 |
|---|---|---|
| 只是 KOReader 或界面卡住，网络还在 | 长按电源键 **≥6 秒**硬断电，再短按 1 秒开机 | 半分钟，人在设备旁边 |
| **本体**（`/user/r7s_startqpe.sh`）坏了 | 引导壳会自己起 telnetd ＋ WiFi 守护 ⇒ telnet 2323 进去修 | 几分钟，不用到设备跟前 |
| **引导壳自己**坏了（开机无网络、无界面） | 没有命令通道 ⇒ 只剩串口，或 USB 刷机（要有你自己备份的镜像） | 拆机 |

**厂商已经把这台机器的完整系统镜像从官网撤了**（`bbs.obook.com.cn:9090` 上只剩别的型号
和增量 OTA 包），本项目也不分发固件镜像（版权属厂商）。也就是说：想要一套「能刷回去」
的镜像，只能**在你动手之前自己从设备上备份** —— 这正是安装指南让你先跑
`tools/r7s_backup.py` 的原因。它 10 秒跑完，只读，顺手给你一份「怎么放回去」的命令清单。

### 适合谁

- 看得懂 shell 脚本、用得了命令行，**设备出问题时愿意自己动手救**的人；
- 或者有 AI 编程工具帮忙，能照着报错一步步排查的人；
- 手上有第二台设备，或者能接受这台设备一段时间不能用的人。

反过来，如果你只想安静看书、不想碰命令行（原厂系统本来就能读），或者只有这一台设备
又完全不能接受它出问题，或者打算拿它做商业分发、预装、转售 —— 那这个项目不适合你。

### 现状（说实话）

- 开发和验证都在**一台已经改过的设备**上做的，不是厂商产线环境。
- **`--stock`（从原厂状态一条命令装完）还没有在一台真正的原厂设备上跑通过**，
  只在离线的「假原厂设备」上验过。从原厂开始装，风险比「已经装过本项目的设备」高。
- 装完怎么判断成没成 → `INSTALL.md` §6.2 四条判据；其余限制 → 下面「已知限制」。

### 用途与边界

- 定位是**个人业余时间的移植研究**：让手里这台机器跑上 KOReader，不是做一个替代原厂
  系统的发行版，也不面向商业使用。**不承诺能用，也不承诺不弄坏你的设备**；真出了问题，
  后果由你承担。
- 只改**你自己的**设备。不要拿去改别人的机器，也不要用来绕过付费内容或 DRM。
- 仓里**没有**厂商固件、Qtopia 源码、厂商私有库或厂商文档（版权都属厂商）。需要救砖
  素材，请从**你自己的设备**上提取。
- 与国文（GuoWen）**没有关联**，也没有获得授权或背书；文中出现的机型名只为说明兼容性，
  商标归各自所有者。若有权利人认为某处内容侵权，开 issue 说明，会移除相应部分。

## 快速开始（新用户看这里）

**全程约 30–45 分钟，其中两次要人在设备旁边。**

| # | 在哪 | 做什么 | 结果 |
|---|---|---|---|
| 1 | **设备上** | 连 WiFi → 打开**「WiFi 传输」** | 屏幕上显示出设备的 **IP**（记下来） |
| 2 | **电脑上** | `python3 tools/r7s_backup.py --host <IP> --backend http` | 原厂引导位快照 + 一份恢复命令（10 秒，只读） |
| 3 | **电脑上** | `python3 tools/r7s_install.py --stock --host <IP> --takeover` | 拿 root + 打包 + 装 KOReader + 装适配 + 装守护 + 接管开机引导 |

**第 3 步是本仓的全部装机动作，一条命令。** 它会自己下载官方 KOReader 包（核对
sha256）、打成一个包推给设备、解开、应用本仓的设备适配、装上 WiFi 守护和
开机引导 wrapper，最后逐项核对 md5。

> ⚠️ **第 1 步必须人做。** 原厂固件开机本来就不联网（厂商引导脚本的 WiFi 分支
> 在这台机器上永远不跑）⇒ 不手动连一次，设备就没有 IP、没有网络。
> 装完之后这件事就不需要人做了：网络守护每次开机都会自己把链路拉起来。

> 🧯 **第 2 步别跳。** 它只读、10 秒，产出 `manifest.txt`（含原厂引导位的 md5 和
> 「怎么放回去」的命令）。**那份文件请存到电脑上，不要只留在设备里** —— 设备起不来
> 的时候，正好是读不到设备里的东西的时候。已经装过（2323 通了）的设备去掉
> `--backend http` 即可，随时可以再跑一次做对比。

> 🔐 **建议同时给维护通道设口令**（2323 默认**没有口令** = 一个 root shell）：
> ```bash
> printf '%s' '你的口令' > /tmp/r7s.pass && chmod 600 /tmp/r7s.pass
> python3 tools/r7s_install.py --stock --host <IP> --takeover \
>     --backdoor-pass-file /tmp/r7s.pass
> ```
> 口令**在装机时写入** ⇒ 设备**从第一次开机**起 2323 就要口令，中间不会出现
> 「无口令 root shell」的窗口（口令只在开机时被读一次 ⇒ 装完再补设得重启才生效）。

<details>
<summary>不想一步到位？展开分步版</summary>

```bash
# ① 拿 root（原厂固件的未修复漏洞，只对**你自己的设备**用）
python3 tools/r7s_shell.py --backend http --host <IP> --exec 'id'

# ② 拍快照（只读；原厂引导位 + 恢复命令）
python3 tools/r7s_backup.py --host <IP> --backend http

# ③ 打包（核对官方包 sha256）—— ① 的命令会自动做这一步
./build/r7s/make-dist.sh

# ④ 装机
python3 tools/r7s_install.py --stock --host <IP> --takeover
```

</details>

装完后按**四条判据**验收（telnet 2323 约 20–30 s 可达 / 守护健康 /
KOReader 起来了 / 启动日志第一行正确），最后**关掉「WiFi 传输」**。

每一步的细节、回滚、常见问题 ⇒ **[INSTALL.md](INSTALL.md)**。

> 🌐 **想要一个网页版的分步向导**（适合手机上看、适合发给朋友）：
> <https://wuruofan.github.io/koreader-r7s-port/> —— 同一份内容的网页形态，
> 仓库一改就自动更新。

> 💡 **不知道设备 IP？** 屏幕上的「WiFi 传输」会直接显示它。
> 忘了也可以让工具自己找：`python3 tools/r7s_find.py --export`
> —— 它在网段里找 2323 端口，并用设备自报的**型号**（`epd78a`）确认身份
> （不用任何私有标识）。


## 装完能干什么

| 功能 | 状态 |
|---|---|
| KOReader 官方包 + 本仓移植，开机自动进入 | ✅ |
| **开机自动联网**（不用手动连 WiFi 就能远程维护） | ✅ |
| E-Ink 刷新走 `/dev/disp` 图层（不写 fb0） | ✅ |
| 屏幕方向：横屏 1872×1404 画布 + 转置适配 | ✅ |
| 触摸（MT-A 多点）坐标与手势 | ✅ |
| 前光、电源键、锁屏、息屏唤醒 | ✅ |
| 自动旋转（跟随重力，含 180°） | ✅ |
| 中文界面与中文字体 | ✅ |
| 微信读书插件（书架、阅读、进度同步） | ✅（独立仓库） |
| 原厂 Qtopia 界面共存（切换器） | ✅ |

## 自己动手改（贡献者 / 想自己折腾）

```bash
# 跑整套离线闸门：脚本语法、移植干跑、基线漂移、引导链模拟、发布审计、台账格式
# （公开仓里「发布审计」与「台账格式」两道会自动跳过 —— 它们要看维护者的私有文件）
python3 tools/r7s_update.py gates

# 只跑原厂机路径的离线检查（不需要设备：厂商 web server + FTP 的本地替身）
python3 tools/r7s_http_backend_test.py

# 看三条外部代码线现在钉在哪
python3 tools/r7s_update.py status

# 审计本仓的公开内容（没有设备标识 / 禁区路径 / 字体白名单）
python3 tools/r7s_publish.py --check-repo
```

流程文档：
[`docs/runbooks/README.md`](docs/runbooks/README.md)
（升级 / 插件发版 / 端口改动 / 发布 —— 每篇 runbook 顶部都有对应命令），
版本钉的唯一真源是 [`build/r7s/baselines.tsv`](build/r7s/baselines.tsv)。
改端口层 / 开机脚本前，**先读** `build/r7s/README.md` 的「铁律」那一节：
这台设备只有一条生命通道（`wlan0` 上的 telnet 2323），
任何让它掉线的动作都不可逆。

## 目录结构

```
build/r7s/
├── koreader-port/       设备适配层：显示、触摸、前光、电源、旋转、微信读书安装
├── koreader-launch.sh   开机启动器（KOReader 进程 + 日志 + 看门狗）
├── startqpe-wrapper.sh  开机引导 wrapper（先起网络守护，再决定进 KOReader 还是原厂）
├── r7s_net_guard.sh     WiFi 守护：开机自己把网络拉起来，断了会自愈
├── make-dist.sh         打包 KOReader 官方包 + 应用本仓移植
├── manifest.tsv         机器可读装机清单
└── baselines.tsv        版本钉（唯一真源：KOReader 与插件各钉在哪一版）
tools/                   安装器、干跑检查、漂移检查、设备通道、发布流水线、自检脚本
docs/                    结论与方案（07-hardware 是设备事实，06-koreader-port 是移植文档）
```

> ℹ️ **本仓是维护者私有仓的「公开子集」**：文档里出现的 `docs/plans/`、`docs/reviews/`、
> `docs/handoff/`、`notes/`、`.agents/skills/` 等路径是**方案、评审与取证过程记录**，
> 按发布口径不进公开仓（那是私人的台账与草稿）。
> **结论本身都在本仓的 `docs/` 里** —— 设备事实的完整版是
> [`docs/07-hardware/SPEC-device-facts.md`](docs/07-hardware/SPEC-device-facts.md)，
> 踩坑总账是 [`docs/traps-and-pitfalls.md`](docs/traps-and-pitfalls.md)，
> 干活的流程是 [`docs/runbooks/README.md`](docs/runbooks/README.md)。

## 已知限制

- **`--stock` 未在原厂设备上端到端验证**：整条路径只在离线的「假原厂设备」上跑过
  （厂商 web server + FTP 的本地替身 + 传输层单测）。在真正的原厂机上装过一次之前，
  请把它当作**高风险路径**；装之前先读 [`INSTALL.md`](INSTALL.md) 的回滚一节。
- **KOReader 版本**：移植针对 **v2026.07.1**。换新版要重新合并两处整文件覆盖
  （`fb_sunxi.device.lua`、`frontend-device.lua`），步骤见
  [`docs/runbooks/upgrade-koreader.md`](docs/runbooks/upgrade-koreader.md)。
- **显示路径**：驱动画布是**横屏 1872×1404**，喂竖屏缓冲会被转置并裁掉 468 行；
  端口因此统一用横屏缓冲 + `bb:setRotation(1)`。
- **前光只有 `/dev/disp` 一条路**，驱动 0..255 ↔ UI 0..100。
- **墨水屏波形**：只有 `EINK_CLEAR_MODE` 能真正清墨，别改成 GC16/GL16。
- **输入独占（grab）默认关**：默认 KOReader 不抓 `/dev/input/event3`，
  原厂 Qtopia 与 KOReader 会同时收到点击。
- 原厂固件不再更新 ⇒ 设备上的 `onupload.lua` 等安全问题**不会**被厂商修复。

## 设备参数（实测）

| 项目 | 值 |
|---|---|
| SoC | 全志 sun8iw15p1（4×Cortex-A7，sun8iw15） |
| 内核 | Linux 4.9.56 |
| libc | EGLIBC 2.13（**不是** uClibc） |
| BusyBox | v1.18.3（2016-11-22） |
| 屏幕 | 1872×1404，电子墨水，GOODIX 触摸 + 手写笔 |
| 加速度计 | Bosch BMI160（bma250） |
| 原厂 UI | Qtopia（Qt 4.7.4），根路径 `/opt/image/opt/Qtopia/` |
| 数据分区 | uid/gid 1001，ext4 |
| 厂商停更 | ⚠️ 原厂已不再维护本机型，所有适配靠本仓 |

更完整的事实见 [`docs/07-hardware/SPEC-device-facts.md`](docs/07-hardware/SPEC-device-facts.md)。

## 🔐 安全须知（装之前请读）

本项目会安装一个**远程维护通道**：设备上 `2323` 端口的 busybox telnet，
它用 `/bin/sh` 作为 login 程序 ⇒ **默认没有口令，等于一个 root shell**。

- 它**只在你的 WiFi 网段内可达**，但**任何同网段的人都能直接拿到 root**。
- 咖啡厅 / 公司 / 酒店 / 共享热点 = **不要**开着这个通道用这台设备。
- 想要更安全：**装机时**就带上 `--backdoor-pass-file`（见 `INSTALL.md` §4.3）
  ⇒ 从第一次开机起就要口令；或直接关掉这个端口（`/user/r7s_boot_telnet_off`）。
  **两个开关都在下次重启时生效** —— 所以口令要在装机时写，别等装完再补。
- **忘了口令怎么办**：KOReader 自带终端插件 ⇒ 屏上直接是 root shell，不用口令；
  另有三条恢复路径，见 `INSTALL.md` 的「万一你忘了口令」。
- 其余安全相关的取舍写在 `docs/07-hardware/SPEC-device-facts.md`。

## 隐私

本仓库**不含**任何真实设备身份信息（MAC、序列号、内网地址）、
厂商固件镜像与厂商私有代码。

发布流水线（白名单 → 脱敏 → 三道审计 → 推送）在维护者的私有仓里；
本仓自带一道自检：`python3 tools/r7s_publish.py --check-repo`
—— 它检查本仓里**有没有长得像设备标识的串**（六段十六进制形态）、
有没有混进厂商材料或个人日志、字体白名单对不对。CI 每次 push 都会跑它。

## 许可

**AGPL-3.0**（见 `LICENSE`）。本仓是 [KOReader](https://github.com/koreader/koreader)
的修改版，属衍生作品，因此跟随上游以 **AGPL-3.0** 发布（不是 GPL-3.0）—— 详见 `NOTICE`。

> AGPL 第 13 条：如果你把本仓（或它的修改版）作为**网络服务**提供给他人，
> 必须同时向使用者提供对应源码。个人装在自己阅读器上用，不受影响。

## 致谢

- [KOReader](https://github.com/koreader/koreader) —— 官方包与全部移植基础
- [weRead KOReader 插件](https://github.com/wuruofan/weread.koplugin)
  （fork 自 [lonelygo](https://github.com/lonelygo/weread.koplugin)，
  原作者 [finlater](https://github.com/finlater/weread.koplugin)）
- 国文 R7s 的机主们 —— 设备事实全部来自实测，没有厂商公开资料可用
