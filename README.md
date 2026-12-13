# KOReader on 国文 R7s

把 KOReader 装到国文 R7s 电子书阅读器上。装完之后设备会自动联网、开机直接进阅读器，
屏幕方向、触摸、前光和电源键都按这台机器适配过。

目标机型是国文（GuoWen）R7s，USB 型号 `epd78a`，全志 sun8i 方案。
KOReader 本体用官方包，本仓库是它的**移植层**：设备适配、开机链和装机脚本都在这里。

```
国文 R7s（sun8i / Linux 4.9.56 / KOReader v2026.07.1）
        │
        ├── build/r7s/koreader-port    设备适配：显示、触摸、前光、电源、旋转
        ├── build/r7s/koreader-launch  开机启动 KOReader
        ├── build/r7s/startqpe-*       开机引导：先起网络，再决定进哪套界面
        └── build/r7s/r7s_net_guard    网络守护：开机建链，断了自己修
```

## 动手之前

这个项目会替换设备的开机引导文件 `/opt/script/startqpe`。这个文件没换好，设备开机就会
既没有网络也没有界面，而 USB 口在这台机器上只能当 U 盘和 MTP 用，给不了命令行，只能有人
到设备跟前处理。

这不是假设出来的风险。开发过程中发生过一次：先停掉了唯一在维持网络的守护进程，又关掉网卡，
设备当场失联，最后靠物理断电才救回来。所以下面的安装步骤里，备份排在装机前面。

### 出问题了怎么办

| 情况 | 办法 | 代价 |
|---|---|---|
| KOReader 或界面卡住，网络还在 | 长按电源键 6 秒以上硬断电，再短按 1 秒开机 | 半分钟，人在设备旁边 |
| `/user/r7s_startqpe.sh` 坏了 | 引导壳会自己拉起 telnetd 和网络守护，telnet 2323 进去修 | 几分钟，不用到设备跟前 |
| 引导壳本身坏了（开机没网络也没界面） | 没有命令通道了，只剩串口或 USB 刷机（需要你事先备份的镜像） | 拆机 |

厂商已经从官网撤掉了这台机器的完整系统镜像，`bbs.obook.com.cn:9090` 上现在只剩别的型号和
增量 OTA 包。本仓库也不分发固件镜像，版权属于厂商。所以想留一套「能刷回去」的镜像，只能
在动手之前自己从设备上备份。安装指南让你先跑 `tools/r7s_backup.py` 就是这个原因：只读、
十秒跑完，会给你一份原厂引导位的快照和「怎么放回去」的命令清单。

### 适合谁

适合看得懂 shell 脚本、用得了命令行，设备出问题时愿意自己动手救的人；也适合有 AI 编程工具
帮忙、能照着报错一步步排查的人。手上有第二台设备，或者能接受这台设备一段时间不能用，
再动手会从容一些。

如果你只想安静看书，不想碰命令行（原厂系统本来就能读），或者只有这一台设备、完全不能
接受它出问题，或者打算拿它做商业分发、预装、转售，那这个项目不适合你。

### 目前的验证程度

开发和验证都在一台已经改过的设备上完成，不是厂商产线环境。

`--stock`（从原厂状态一条命令装完）还没有在真正的原厂设备上跑通过，只在离线的
「假原厂设备」上验过传输层。从原厂开始装，风险比在已经装过本项目的设备上装要高。

装完怎么判断成没成，见 `INSTALL.md` 的 §6.2 四条判据；其他限制见下文「已知限制」。

### 用途与边界

这是一个业余时间的移植研究，目标是让手里这台机器跑上 KOReader，不是替代原厂系统的发行版，
也不面向商业使用。不承诺能用，也不承诺不弄坏你的设备；出了问题，后果由你承担。

只改你自己的设备。不要拿去改别人的机器，不要用来绕过付费内容或 DRM。

仓库里没有厂商固件、Qtopia 源码、厂商私有库或厂商文档，这些版权都属于厂商。需要救砖素材，
请从你自己的设备上提取。

本项目与国文没有任何关联，也没有获得授权或背书；文中出现的机型名只为说明兼容性，商标归
各自所有者。若有权利人认为某处内容侵权，开 issue 说明，会移除相应部分。

微信读书插件另有平台合规风险，见下面单独一节。

## 快速开始

全程大约 30 到 45 分钟，其中两次需要人在设备旁边。

电脑用 macOS 或 Linux 都行。Windows 要看环境怎么配：装机要调 `sh` 脚本，还得用主动模式的
FTP（数据连接由设备连回电脑），配不对会表现成「能拿到 root、文件拉不回来」。逐项要求见
[`docs/runbooks/host-environment.md`](docs/runbooks/host-environment.md)。

| # | 在哪 | 做什么 | 结果 |
|---|---|---|---|
| 1 | 设备上 | 连 WiFi，打开「WiFi 传输」 | 屏幕上显示设备的 IP，记下来 |
| 2 | 电脑上 | `python3 tools/r7s_backup.py --host <IP> --backend http` | 原厂引导位快照和恢复命令，十秒，只读 |
| 3 | 电脑上 | `python3 tools/r7s_install.py --stock --host <IP> --takeover` | 拿 root、打包、装 KOReader 与适配、装守护、接管开机引导 |
| 4 | 设备上 | 重启 | 20 到 30 秒后 telnet 2323 可达，开机直接进 KOReader |

第 3 步是本仓库的全部装机动作，一条命令。它会自己下载官方 KOReader 包并核对 sha256，
打成一个大包推给设备，解开后应用本仓库的设备适配，装上网络守护和开机引导 wrapper，
最后逐项核对 md5。

第一步必须人来操作。原厂固件开机本来就不联网：厂商引导脚本里的 WiFi 分支在这台机器上
永远不跑，不手动连一次，设备就没有 IP。装完之后这件事就不用管了，网络守护每次开机都会
自己把链路拉起来。

第二步别跳过。它只读、十秒，产出 `manifest.txt`，里面是原厂引导位的 md5 和「怎么放回去」
的命令。那份文件请存到电脑上，不要只留在设备里——设备起不来的时候，正好是读不到设备里
任何东西的时候。已经装过本项目（2323 通）的设备去掉 `--backend http` 就行，随时可以再跑
一次做对比。

维护通道 2323 默认没有口令，等于局域网内一个免口令的 root shell。共享网络、宿舍、公司这类
环境建议设上，自家网络可以先跳过。设的话把上面那条命令换成：

```bash
python3 tools/r7s_install.py --stock --host <IP> --takeover \
    --backdoor-pass '你的口令'
```

口令在这几十秒里会出现在本机的 `ps` 里；介意的话改用 `--backdoor-pass-file`，先把口令写进
一个只有你能读的文件（做法见 [`INSTALL.md`](INSTALL.md) §4.3）。口令只在开机时读一次，
所以装完之后再补设，得重启才生效。

<details>
<summary>不想一步到位？展开分步版</summary>

```bash
# ① 拿 root（原厂固件里未修复的漏洞，只对自己的设备用）
python3 tools/r7s_shell.py --backend http --host <IP> --exec 'id'

# ② 拍快照（只读；原厂引导位 + 恢复命令）
python3 tools/r7s_backup.py --host <IP> --backend http

# ③ 打包（核对官方包 sha256）—— ① 的命令会自动做这一步
./build/r7s/make-dist.sh

# ④ 装机
python3 tools/r7s_install.py --stock --host <IP> --takeover
```

</details>

装完后按四条判据验收：telnet 2323 在 20 到 30 秒内可达、网络守护状态健康、KOReader 起来了、
启动日志第一行正确。最后记得关掉「WiFi 传输」。

每一步的细节、回滚做法和常见问题在 [`INSTALL.md`](INSTALL.md)。

不知道设备 IP 的话，屏幕上的「WiFi 传输」会直接显示它。忘了也可以让工具自己找：
`python3 tools/r7s_find.py --export`，它在网段里找 2323 端口，用设备自报的型号 `epd78a`
确认身份，不依赖任何私有标识。

> 同一份内容还有一个网页版向导，手机上看着方便，也可以直接发给朋友：
> <https://wuruofan.github.io/koreader-r7s-port/>

## 装完能干什么

| 功能 | 状态 |
|---|---|
| KOReader 官方包 + 本仓库移植，开机自动进入 | 可用 |
| 开机自动联网，不用手动连 WiFi 就能远程维护 | 可用 |
| E-Ink 刷新走 `/dev/disp` 图层（不写 fb0） | 可用 |
| 屏幕方向：横屏 1872×1404 画布 + 转置适配 | 可用 |
| 触摸（MT-A 多点）坐标与手势 | 可用 |
| 前光、电源键、锁屏、息屏唤醒 | 可用 |
| 自动旋转，跟随重力，含 180° | 可用 |
| 中文界面与中文字体 | 可用 |
| 微信读书插件（书架、阅读、进度同步） | 独立仓库，有平台合规风险，见下 |
| 原厂 Qtopia 界面共存（切换器） | 可用 |

<a id="weread-plugin"></a>

## 微信读书插件

本仓库默认会把[微信读书 KOReader 插件](https://github.com/wuruofan/weread.koplugin)一起装上，
它负责书架、整本下载、进度与划线同步。插件能用，但要先说清楚它现在的处境。

2026 年 12 月 3 日起，一批使用第三方阅读插件的微信读书账号被封，登录提示「通过非官方软件
登录」，封禁时长多为 3 天，部分账号后来解封。12 月 4 日凌晨，微信读书发布《关于第三方阅读插件
及账号封禁的声明》，明确「私自安装使用第三方插件，属违规行为」，被点名的形态里就包括
KOReader 里的 weread 插件（整本下载、绕过会员体系缓存内容）。

官方同时说明了什么不受影响：通过官方应用商店安装的安卓版微信读书 App，以及 Kindle 等设备
用浏览器访问微信读书网页版（weread.qq.com）。被封的账号可以在 App 里「我的 → 帮助与反馈」
申诉，官方称 3 个工作日内核实处理。

原作者也已经不再公开维护。`finlater/weread.koplugin` 的源码在 12 月 4 日被清空，首页只剩
一句「请遵守微信读书的用户协议和相关法律法规」。本仓库的 fork 保留了完整代码与历史。
目前还在更新的是 lonelygo 的 v1.8.x（12 月 10 日发布了 v1.8.15），我们的 fork 基于 v1.8.13。

用不用、用哪个账号、承担什么后果，由你自己判断。我们的建议是：别拿主账号冒险，只读你自己
买的书，不要拿它爬取、倒卖或牟利。如果需要官方认可的导出能力，用微信读书官方的 Skill
或开放能力，官方页面扫码就能拿到 API Key。

不想要这个插件，装机命令加 `--no-plugin` 即可，KOReader 本体照常安装。

### 我们在阅读时长上做了什么

插件默认每 30 秒上报一次阅读时长，不管你有没有在读，书一直开着没人看也照计。我们实测过
一天：3 小时 14 分钟里，真正在读的只有 3 分 19 秒。

我们的处理没有改插件的算法，而是在设备侧加了一道闸。

一是用户离开就停表。息屏、锁屏或挂起时，端口会广播 KOReader 的 `Suspend` 事件，插件的时长
上报当场停下。设备上跑的 v1.6.0 在停表时直接丢弃在途时长，所以「书开着没人看」不再计入时长。

二是默认关掉时长上报。2026 年 11 月 2 日起，我们在设备上把「阅读时长上报」关了，设备端
目前不贡献任何阅读时长。进度同步、划线、书架和登录都不受影响；想恢复，在插件界面里重新
打开那个开关就行。

所以理论上，即使你把上报打开，时长的增长也会比插件原样跑慢得多。

需要说明的是，插件侧那几条更彻底的保护还没开工：空闲即停报、补报默认关、挂起时可选丢弃。
我们的 fork 目前只改了插件的自更新通道。设备上跑的仍然是 v1.6.0，换到 v1.8.x 之前必须先过
合规闸门——v1.8.x 会把停表期间的时长攒进本地队列、联网后切片补报，反而更容易被识别成
机器行为。

## 已知限制

- `--stock` 未在原厂设备上端到端验证。整条路径只在离线的「假原厂设备」（厂商 web server
  和 FTP 的本地替身）上跑过，另有传输层单测。在真正的原厂机上装过一次之前，请把它当作
  高风险路径，装之前先读 [`INSTALL.md`](INSTALL.md) 的回滚一节。
- KOReader 版本固定在 v2026.07.1。换新版要重新合并两处整文件覆盖
  （`fb_sunxi.device.lua`、`frontend-device.lua`），步骤见
  [`docs/runbooks/upgrade-koreader.md`](docs/runbooks/upgrade-koreader.md)。
- 显示路径：驱动画布是横屏 1872×1404，喂竖屏缓冲会被转置并裁掉 468 行，所以端口统一用
  横屏缓冲加 `bb:setRotation(1)`。
- 前光只有 `/dev/disp` 一条路，驱动 0 到 255 对应 UI 的 0 到 100。
- 墨水屏波形只有 `EINK_CLEAR_MODE` 能真正清墨，别改成 GC16 或 GL16。
- 输入独占（grab）默认关闭。默认 KOReader 不抓 `/dev/input/event3`，原厂 Qtopia 和
  KOReader 会同时收到点击。
- 阅读时长上报默认关闭。插件每 30 秒报一次、不看有没有在读，我们实测过空转 3 小时 14 分；
  端口在用户离开时广播 `Suspend` 让它停表，时长增长理论上是减缓的，但插件侧的合规改造
  还没开工。详见上文。
- 原厂固件不再更新，设备上的 `onupload.lua` 等安全问题不会被厂商修复。

## 安全须知

本项目会在设备上装一个远程维护通道：2323 端口的 busybox telnet，用 `/bin/sh` 作为登录程序，
默认没有口令，等于一个 root shell。

它只在你的 WiFi 网段内可达，但同网段的任何人都能直接拿到 root。咖啡厅、公司、酒店、共享
热点这类环境，不要开着这个通道用这台设备。

想要更安全，装机时带上 `--backdoor-pass '你的口令'`（或 `--backdoor-pass-file`，见
`INSTALL.md` §4.3），从第一次开机起就要口令；或者直接关掉这个端口，在设备上
`touch /user/r7s_boot_telnet_off`。两个开关都在下次重启时生效，所以口令要在装机时写，
别等装完再补。

忘了口令也不是死局：KOReader 自带终端插件，屏上就是一个不用口令的 root shell；另外还有
三条恢复路径，见 `INSTALL.md` 的「万一你忘了口令」。

其他安全相关的取舍写在 [`docs/07-hardware/SPEC-device-facts.md`](docs/07-hardware/SPEC-device-facts.md)。

## 设备参数

| 项目 | 值 |
|---|---|
| SoC | 全志 sun8iw15p1（4×Cortex-A7，sun8iw15） |
| 内核 | Linux 4.9.56 |
| libc | EGLIBC 2.13（不是 uClibc） |
| BusyBox | v1.18.3（2016-11-22） |
| 屏幕 | 1872×1404，电子墨水，GOODIX 触摸 + 手写笔 |
| 加速度计 | Bosch BMI160（bma250） |
| 原厂 UI | Qtopia（Qt 4.7.4），根路径 `/opt/image/opt/Qtopia/` |
| 数据分区 | uid/gid 1001，ext4 |
| 厂商状态 | 已不再维护本机型，所有适配靠本仓库 |

更完整的事实见 [`docs/07-hardware/SPEC-device-facts.md`](docs/07-hardware/SPEC-device-facts.md)。

## 文档范围

本仓库是维护者私有仓的公开子集，只发布「让机主把机器用起来」需要的那部分。方案
（`docs/plans/`）、评审（`docs/reviews/`）、会话交接（`docs/handoff/`）、工作日志
（`notes/`）和 agent 约定（`.agents/skills/`）留在私有仓里，不随发布出去。

所以正文里偶尔会出现这些路径，在本仓库里点不开。那不是链接坏了，是那部分没公开。
公开出来的结论都在这几篇：设备事实的完整版是
[`SPEC-device-facts.md`](docs/07-hardware/SPEC-device-facts.md)，开机链规范是
[`SPEC-boot-sequence.md`](docs/07-hardware/SPEC-boot-sequence.md)，踩坑总账是
[`traps-and-pitfalls.md`](docs/traps-and-pitfalls.md)，干活流程在
[`runbooks/`](docs/runbooks/README.md)，移植细节在
[`06-koreader-port/`](docs/06-koreader-port/)。另有两份专题规范（网络单主原则、前光与电池）
暂时没有公开。

## 自己动手改

```bash
# 跑整套离线闸门：脚本语法、移植干跑、基线漂移、引导链模拟、发布审计、台账格式
# （公开仓里「发布审计」和「台账格式」两道会自动跳过，它们要看维护者的私有文件）
python3 tools/r7s_update.py gates

# 只跑原厂机路径的离线检查（不需要设备：厂商 web server + FTP 的本地替身）
python3 tools/r7s_http_backend_test.py

# 看三条外部代码线现在钉在哪
python3 tools/r7s_update.py status

# 审计本仓库的公开内容（设备标识、禁区路径、字体白名单）
python3 tools/r7s_publish.py --check-repo
```

流程文档在 [`docs/runbooks/README.md`](docs/runbooks/README.md)，升级、插件发版、端口改动、
发布各一篇，每篇顶部都有对应的命令。版本钉的唯一真源是
[`build/r7s/baselines.tsv`](build/r7s/baselines.tsv)。

改端口层或开机脚本之前，请先读 `build/r7s/README.md` 里「铁律」那一节。这台设备只有一条
生命通道：`wlan0` 上的 telnet 2323。任何让它掉线的动作都不可逆。

### 目录结构

```
build/r7s/
├── koreader-port/       设备适配层：显示、触摸、前光、电源、旋转、微信读书安装
├── koreader-launch.sh   开机启动器（KOReader 进程、日志、看门狗）
├── startqpe-wrapper.sh  开机引导 wrapper（先起网络守护，再决定进 KOReader 还是原厂）
├── r7s_net_guard.sh     网络守护：开机自己把网络拉起来，断了会自愈
├── make-dist.sh         打包 KOReader 官方包并应用本仓库移植
├── manifest.tsv         机器可读的装机清单
└── baselines.tsv        版本钉（唯一真源：KOReader 与插件各钉在哪一版）
tools/                   安装器、干跑检查、漂移检查、设备通道、发布流水线、自检脚本
docs/                    结论与方案：07-hardware 是设备事实，06-koreader-port 是移植文档
```

看不到的目录见上文「文档范围」。

## 隐私

本仓库不含任何真实设备身份信息（MAC、序列号、内网地址），也不含厂商固件镜像和厂商私有代码。

发布流水线（白名单、脱敏、三道审计、推送）在维护者的私有仓里。本仓库自带一道自检：
`python3 tools/r7s_publish.py --check-repo`，检查有没有长得像设备标识的串、有没有混进
厂商材料或个人日志、字体白名单对不对。CI 每次 push 都会跑它。

## 许可

AGPL-3.0，见 `LICENSE`。本仓库是 [KOReader](https://github.com/koreader/koreader) 的修改版，
属于衍生作品，因此跟随上游以 AGPL-3.0 发布，而不是 GPL-3.0，详见 `NOTICE`。

AGPL 第 13 条：如果把本仓库或它的修改版作为网络服务提供给他人，必须同时向使用者提供对应
源码。个人装在自己的阅读器上用，不受影响。

## 致谢

- [KOReader](https://github.com/koreader/koreader)：官方包与全部移植基础
- [weRead KOReader 插件](https://github.com/wuruofan/weread.koplugin)，fork 自
  [lonelygo](https://github.com/lonelygo/weread.koplugin)，原作者
  [finlater](https://github.com/finlater/weread.koplugin)，已停止公开维护
- 国文 R7s 的机主们：设备事实全部来自实测，没有厂商公开资料可用
