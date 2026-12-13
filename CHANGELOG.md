# CHANGELOG

本文件记录**公开仓**（`koreader-r7s-port`）里发布出去的内容。
移植的内部研究过程不在此列。

## 未发布（v1.1.0）— 2026-12-13

### 文档：写清 Windows 上的实际门槛

- 只说「Windows 没验证过」不够，读者不知道卡在哪。`INSTALL.md` 现在列出四处依赖：
  打包与取插件要走 `sh`；`curl`/`unzip`/`shasum`/`tar` 的到位情况；主动模式 FTP 需要
  设备能连回电脑；`r7s_find.py` 用的 `route`/`ifconfig`/`arp` 在 Windows 上不存在。
- 点出一个会静默半失败的组合：WSL2 默认 NAT 时，`ftplib` 会把 `172.x` 写进 `PORT` 命令，
  设备连不回来 ⇒ 表现成「能注入、能拿 root、文件拉不回」。给了两条出路（Win11 的
  `networkingMode=mirrored`，或 Git Bash 补齐工具），并注明都未在真机验过。
- 补齐 WSL 的几个事实：`networkingMode=bridged` 自 WSL 2.4.5 起已弃用；`mirrored` 需要
  Windows 11 22H2（22621+）与 WSL 2.0.0+，且**仍受 Windows 防火墙约束**；桥接虚拟机反而
  是入站不过 Windows 防火墙的那条路。附上 `wsl --version` / `winver` / `ip addr` 的判定法。
- 细节搬到新 runbook [`docs/runbooks/host-environment.md`](docs/runbooks/host-environment.md)：
  逐个依赖的代码位置与各平台情况、主动模式 FTP 的判定方法、**Linux 虚拟机必须桥接**
  （NAT 与 host-only 都不行）以及双向连通性自测。`INSTALL.md` 只留摘要和指针。

### 字体许可补全，`NOTICE` 的授权归属订正

- **两个随仓分发的字体以前没有许可文本。** 霞鹜文楷是 SIL OFL 1.1，要求随字体附带
  版权声明与许可全文；HarmonyOS Sans 的协议要求保留版权声明与协议全文，并声明「使用了
  该字体」。现在两份全文都放在字体旁边：
  `LICENSE-LXGWWenKaiScreen-OFL-1.1.txt`、`LICENSE-HarmonyOS-Sans.txt`。
- **`NOTICE` 曾把 HarmonyOS Sans 标成 Apache License 2.0**，实际是华为自己的
  HarmonyOS Sans Fonts License Agreement（免费商用、可原样再分发、不得修改、不得单独
  售卖字体文件）。已按真实条款改写，并补上履约所需的声明。
- 方正两款商业字体本来就没有随仓发布（再分发需单独授权），`fonts/README.md` 里那句
  「本目录没有任何授权文件、开源前方正必须先授权」已经过期，改成当前的实际情况。
- 发布审计里的字体白名单原来只认两个 `.ttf` 和一份 README，会把许可文件判成违规；
  已改成一份显式清单。

### 把「root 是怎么来的」说到读者会看到的地方

- README 与 `INSTALL.md` 早就限定「只对自己的设备用」，但网页向导（README 里鼓励转发
  的那份）、`tools/r7s_shell.py` 的说明、`INSTALL` 的「其它拿 shell 的方式」表格里都没有。
  现在向导第 3 步有提示框：它靠厂商上传漏洞拿 root，这个漏洞对该型号每一台都成立。
- 工具源码的 docstring 增加 `Scope` 一节：只对自己的设备用，用完关掉厂商的「WiFi 传输」。

### 网页向导修好：Pages 构建失败根因 + 风险披露补全

- **Pages 构建连续失败两次（2026-12-08、2026-12-10），站点从未部署成功。**
  根因不是 Jekyll 写法错，而是 `github-pages` gem 自带的 `jekyll-github-metadata`
  插件在构建时要认出「这是哪个仓」⇒ `_config.yml` 里缺 `repository:` ⇒
  构建报 `No repo name found` 直接退出。修法：写上
  `repository: wuruofan/koreader-r7s-port`。
- **产物只留一页**：`exclude` 现在把 `docs/`、`tools/`、`build/` 也排除了 ⇒
  站点不再把整个仓库原样拷进 `_site`。（此前那几行配置注释是错的：
  `include` 管的是「强制包含」，不是「排除」。）
- **风险提示框终于有样式**：minima 主题没有 `.notice` 这套类 ⇒ 页面上最重要的
  那几段提示原本和正文长得一模一样 ⇒ 页内补了一段 `<style>`（含深色模式）。
- **网页向导补上最关键的一条风险**：第 3 步用的那条 `--stock` 一键装机命令
  **从未在真正的原厂设备上整机跑通过**（只在离线的「假原厂设备」上验过传输层）。
  README 与 `INSTALL.md` §12 早就写了这件事，网页版漏了 ⇒ 现在补在第 3 步之前
  和开头的提示框里。
- 顺手改掉一个错别字（`site/index.md` 的「建机」→「装机」）。

### README 补上微信读书插件的风险，以及我们在「时长计算」上的处置

- **平台侧**：2026-12-03 起，一批使用第三方阅读插件的微信读书账号被封
  （12-04 凌晨官方发布《关于第三方阅读插件及账号封禁的声明》，明确「私自安装使用
  第三方插件，属违规行为」，被点名的形态包括 **KOReader 里的 weread 插件**）⇒
  README 新增独立一节：风险自负、别拿主账号冒险、官方安卓 App 与 Kindle 网页版
  不受影响、**不想要就装机时加 `--no-plugin`**。网页向导的第 3 步也加了同样的提示。
- **上游侧**：原作者 `finlater/weread.koplugin` 的源码已于 **2026-12-04 被清空**
  （首页只剩一句「请遵守微信读书的用户协议和相关法律法规。」）；仍在更新的是
  `lonelygo` 的 v1.8.x（2026-12-10 发布 v1.8.15），我们的 fork 基于 v1.8.13。
- **我们侧（时长计算）**：插件默认每 30 s 报一次时长、**不看你有没有在读**
  （实测空转 3 h 14 min 里真读只有 3 min 19 s）。我们的处置**没有改插件算法**，
  而是在设备侧加闸：用户离开时端口广播 `Suspend` 让插件停表（设备上跑的 v1.6.0
  停表即丢弃在途时长），且设备上默认关掉了「阅读时长上报」⇒ 设备端目前
  **不贡献任何阅读时长** ⇒ **理论上时长增长会比插件原样跑慢得多**。
  ⚠ 插件侧更彻底的保护（空闲即停报 / 补报默认关 / 挂起时可选丢弃）**还没开工**，
  换到 v1.8.x 之前必须先过 A3' 合规闸门。

### 熔断的 trip 路径第一次在真机上跑通（2026-12-12）

- 真机验证记录进 `docs/07-hardware/SPEC-boot-sequence.md` §5.1c：造出
  「上一次开机没建起链」的状态（**只写状态文件，不碰 WiFi 配置、不 down 网卡**）⇒
  重启 ⇒ 设备进「保命模式」（屏上只有开机进度条、telnet 2323 照常可达、
  USB 文件通道常驻）⇒ 链路一健康就恢复 ⇒ 下一次开机自动回正常路径。
- `INSTALL.md` 同步补上这条的验收结论，以及「900 s 后交还仍只有离线证据」的说明。
- 开机引导件的 md5 基线也刷新了（wrapper `068f5fd…`）。

### 装机流程的第一步改成「先拍引导位快照」

- **新** `tools/r7s_backup.py`：装机**之前**跑一次（10 秒，只读，不碰引导位）。
  它读 overlay 挂载、原厂引导文件、当前引导位、回退位、守护壳与分区表，把原厂那个
  6 KB 的引导文件拷回电脑，并写一份 `manifest.txt` —— 里面是实测 md5 和
  **万一设备起不来时可以直接粘的恢复命令**。判据是 `state: factory / modified / unknown`：
  `factory` 才是干净的新装机起点；`unknown` 说明这台机器的固件和本项目测量的不一样。
- **为什么排在装机前面**：`--takeover` 要替换 `/opt/script/startqpe`（开机脚本的最后一行、
  唯一启动 telnetd 的文件）。设备真起不来时，正好是读不到设备里任何东西的时候 ——
  所以快照必须留在电脑上。README / INSTALL / 网页向导都已把它排成第 2 步。
- **顺带把一个机制写清楚**（`docs/traps-and-pitfalls.md` T-59）：原厂
  `/opt/script/startqpe` 是**只读层里的软链**（→ `startqpe_guowen_v6`），我们的安装只在
  可写层盖一个同名文件把它遮住 ⇒ **恢复原厂 = 删可写层那一份**
  （`rm /overlay/system/script/startqpe` + 重启）；⛔ 而 `rm /opt/script/startqpe`
  会留下 whiteout，把原厂文件继续遮住。

### 发布前订正：许可证与风险告知

- **许可证改为 AGPL-3.0**（此前误标为 GPL-3.0）。本仓是
  [KOReader](https://github.com/koreader/koreader)（**AGPL-3.0**）的修改版，
  衍生作品不能降级成 GPL-3.0。详见 `NOTICE`。
  对个人自用没有实际差别；若把修改版作为**网络服务**提供，AGPL §13 要求一并提供源码。
- **README 增加「动手之前，先看这一段」**（措辞是给人看的，不是法律文书）：改的是开机
  引导、改坏会起不来；出问题的两种救法各自要什么代价；**厂商已把这台机器的完整系统镜像
  从官网撤掉**，本项目也不分发固件镜像 ⇒ 想有「能刷回去」的镜像只能自己先备份；
  `--stock`（原厂一键装）**尚未在真正的原厂设备上端到端验证**；本项目是个人业余的移植
  研究，面向自用、不面向商业分发或转售。
- **脱敏补两个网段**：早期发布历史里残留过维护者的公司热点 / 手机热点网段，
  现已替换为示例网段，并重建了发布历史（**文件内容不变**，只是历史更干净）。

### 开机引导改成两段式（wrapper 外面加一层 shim）

- **新** `build/r7s/startqpe-shim.sh`：`/opt/script/startqpe` 现在放这个**引导壳**，
  wrapper 本体落 `/user/r7s_startqpe.sh`。
  为什么要两层：`/opt/script/startqpe` **就是启动 telnetd 的那个文件**，它若解析失败，
  一个字节都不执行 ⇒ telnetd、WiFi 守护、原厂界面全没有 ⇒ 设备失联；
  而这台机器的 USB 只编了 mass storage + MTP（**给不了任何命令**）⇒ 坏了只能人到跟前。
  有了 shim：wrapper 万一缺失/为空/解析不过，**shim 自己起 telnetd ＋ WiFi 守护**
  ⇒ 设备仍然可达，可以从 telnet 进去把 wrapper 修好。
  ⚠️ 兜底必须同时起守护：telnet 是网络服务，没有 `wlan0` 就连不上。
- 装机命令不变（`--takeover`），只是它现在写两个文件。`/opt/script/startqpe.bak`
  是**主体回退位**（首次装机＝原厂脚本，之后＝上一版引导文件）；回退位**只留一代**，
  被覆盖前上一代挪到 `/user/r7s_startqpe.bak`。原厂自带的变体
  （`/opt/script/startqpe_guowen_v6` 等）装机**不动**它们。

### 外部 review 之后的三个真 bug 修复（2026-12-08 / 12-09）

- **修**：引导壳的**兜底分支**缺了守护的两条退化路径 ——
  ①守护文件在但**没有执行位**（`wget -O` 下发会造出 0644 的文件 ⇒ 开机判成不可执行
  ⇒ 走退化分支 ⇒ 开机根本没有守护）；②守护**缺失**时退到厂商脚本的一次性建链。
  兜底只起 telnetd 等于**没兜底** —— telnet 是网络服务，没有 `wlan0` 就连不上。
- **修**：装机器的备份步骤跑在 `remount,rw` **之前** ⇒ 在只读 overlay 上复制失败、
  stderr 被丢、rc 没查 ⇒ **回退位静默为空**（文档承诺「首次装机＝原厂脚本」是假的）。
  现在备份在 remount 之后做、**查 rc**，并**核对 md5**（备份的 md5 必须等于被备份文件的）。
- **修**：写入后 md5 不符时，异常在 `mv` **之后**才抛 ⇒ 不还原、`/opt` 留着 rw。
  现在会**还原并校验**（rc ＋ 还原后的 md5）；还原失败会**大声报「设备可能跑着未验过的
  引导壳」**并给出手工恢复命令；收尾的 `remount,ro` 也查 rc。
- **新**：装机器在覆盖回退位之前，把旧回退位挪到 `/user/r7s_startqpe.bak`
  （回退位只留一代）；**设备有引导文件而备份失败 ⇒ 拒绝装机** ——
  没有回退位就把新文件装进引导位 ＝ 不可恢复。
- **新**：7 项离线单测锁住上面这些决策（`tools/r7s_install_test.py`）。
- 引导壳（`24427acc…`）已于 **2026-12-09 00:26 在真机上跑过一次真开机**：
  up=21 s 拿到 IP、无兜底触发、md5 三件一致、守护 healthy、KOReader 在跑。

### 再补两个洞（2026-12-09，第二轮 review）

- **修**：备份失败的「良性 / 致命」判定原先**匹配错误文本**（`no such file`）——
  而设备**必然**打出这句话：`cp` 失败 ⇒ `.bak` 没生成 ⇒ 同一段脚本的下一行
  `md5sum /opt/script/startqpe.bak` 报 `No such file or directory`
  ⇒ **ENOSPC / EIO 也被读成「源文件消失了」**，装机器继续把新引导文件装进引导位、
  回退位空着。现在判定只看**设备状态**（`src_after`），并补了一条带 `md5sum`
  报错行的单测（旧桩把这行省掉了，所以那两条测试一直是绿的）。
- **修**：`/opt` 的 `remount,ro` 原先只在正常收尾和一个手写分支里 ⇒ 中间任何一个
  `raise`（备份致命、md5 不符、意外异常）都会把 overlay 留成 **rw**。
  现在它在 `finally` 里，异常路径也一定执行并检查 rc。

### 原厂机路径（`--stock`）的两处真 bug

- **修**：`HttpBackend` **缺 `push_many`** ⇒ 公开文档教的 `--stock` 命令在
  原厂机上推暂存文件那一步必然 `AttributeError` ⇒ **新用户那条命令是坏的**。
  公开 CI 抓不到（它没有设备，也没有厂商 web server）。现已补齐 + 兜底。
- **修**：装机器的 `push_batch` 假定后端一定有 `push_many` ⇒ 现在会退化成
  逐文件推送，不再因为后端少一个方法就整条链崩掉。
- **新**：安装器支持 `--backdoor-pass` / `--backdoor-pass-file` ⇒ **维护通道的
  口令在装机时写入**，设备**从第一次开机**起就要口令。此前文档教的是
  「装完再补设口令」，而口令**只在开机时被读一次** ⇒ 中间会有一段
  「无口令 root shell」的窗口。
- **新**：`--http-port` / `--ftp-port`（给离线假设备用）。

### 离线可验证性

- **新** `tools/r7s_fake_vendor.py`：**假原厂设备** —— 在本机模拟厂商的
  上传处理器（文件名即命令通道）与匿名 FTP ⇒ `--stock` 路径的传输层
  （执行命令 / 推文件 / 批量 / 大文件下载 / 取回 / 写口令）**可以在笔记本上
  端到端跑通**，不碰真机。
- **新** `tools/r7s_http_backend_test.py`：17 项离线单测（原厂机路径）。
- 闸门从 11 道增加到 **12 道**（新增 `stock-test`）。

### 文档

- `README.md` / `INSTALL.md` / Pages 同步 `--backdoor-pass` 流程。
- 修正「厂商 FTP / HTTP 无认证」的口径：**只在设备进原厂界面时**才有那个面
  （进 KOReader 就不 exec 原厂脚本，厂商的 FTP / HTTP 不会启动）。
- Pages 的 `_config.yml` 补 `baseurl` ⇒ 项目页挂在
  `https://wuruofan.github.io/koreader-r7s-port/` 时页面才有样式。

### 已知限制（未变，但更明确了）

- `--stock` 的**传输层**已离线验证；**整机**端到端仍需一台原厂设备。

## v1.0.0 — 2026-12-06

首个公开版本。

### 移植层

- KOReader **v2026.07.1**（官方 kindle/armel 软浮点包）+ 本仓设备适配
- 显示路径：ION buffer + `/dev/disp` 图层（不写 fb0）；横屏 1872×1404 画布
- 触摸：MT-A 多点，经 `/proc/bus/input/devices` 反查节点（不写死 eventN）
- 前光、电源键、锁屏、息屏唤醒、关机提示屏
- 重力自动旋转（BMI160，含 180°）
- 中文界面与中文字体（霞鹜文楷屏幕版 + HarmonyOS Sans）
- 开机链：`koreader-launch.sh` + `startqpe-wrapper.sh`
  （开机先起网络守护与冷启动探针，再进 KOReader）
- WiFi 守护 `r7s_net_guard.sh`：开机自己建链、断了自愈；配回滚看门狗
- 微信读书插件安装器（独立仓库，AGPL-3.0）
- 装机清单 `manifest.tsv` + 版本钉 `baselines.tsv`（唯一真源）
- 工具：安装器、干跑检查、基线漂移检查、引导链离线模拟、设备通道、自检脚本

### 维护通道的安全选项

- 2323 端口的维护通道新增两个开关：
  - `/user/r7s_backdoor.pass` ⇒ 切到「校验口令」模式；
  - `/user/r7s_boot_telnet_off` ⇒ 完全不启这个通道。
- ⚠️ **两个开关都在下次重启时生效**（开机引导脚本在启动 telnetd 之前
  决定用哪个 login 程序，事后改文件不会影响已在跑的 telnetd）。
- 口令校验已在 R7s 真机上实测（2026-12-06，备用端口 2324）：
  telnetd 直接执行 login 程序、**不问用户名**；口令对 → 给 shell，
  错 → `Login incorrect` 并断开；口令**不回显**（`stty -echo`）。
- 启动器会确保 `/dev/pts`（伪终端）已挂载 ⇒ **KOReader 自带的「终端」插件
  可用** ⇒ 屏上直接是一个 root shell ⇒ **忘了 2323 的口令也能救**
  （不需要网络、不需要口令）。另在 `INSTALL.md` 写清四条恢复路径。
- 默认仍是**无口令**（保持与内部使用一致）—— 共享网络下请自行处理，
  详见 `README.md` 的「安全须知」。

### 文档与流程

- `INSTALL.md` 改写成可执行的分步：设备上开「WiFi 传输」→ 确认端口 →
  拿 root → 打包 → 装机 → 重启 → 四条验收判据 → 安全收尾 → 回滚
- `README.md` 加了 5 步快速开始与贡献者入口
- 新增 `docs/runbooks/`：升基线 / 插件发版 / 装机验收 / 发布公开仓 /
  新设备从零开始（常青流程文档）
- 新增 `docs/07-hardware/SPEC-boot-sequence.md`（开机链规范）与
  `docs/debug/2026-10-17-koreader-porting-debug-handbook.md`（移植调试手册）
- 新增 `tools/r7s_update.py`：七道离线闸门（脚本语法 / 移植干跑 / 基线漂移 / 基线单测 /
  引导链模拟 / 发布审计 / 台账格式）+ 三条维护流程的机械步骤

### 已知限制

- 移植针对 KOReader v2026.07.1；换新版需重新合并两处整文件覆盖
- 墨水屏清墨波形只能用 `EINK_CLEAR_MODE`
- 原厂固件不再更新 ⇒ 设备上的安全问题不会被厂商修复
