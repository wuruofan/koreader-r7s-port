# 安装指南（国文 R7s + KOReader）

本文只讲**你自己的那台 R7s**。厂商早已停更，本机型不会再有官方更新。

> **一句话流程**：设备上连 WiFi + 开「WiFi 传输」→ 电脑上跑**一条命令**装机
> → 重启 → 按四条判据验收。

---

## 0. 你需要什么

| 准备 | 说明 |
|---|---|
| 一台国文 R7s（`epd78a`） | 4 GB 空间放 KOReader |
| 一台能跑 **Python 3.8+** 的电脑 | 装机脚本跑在电脑上。**装机与验收不需要任何第三方库**；只有 §7 的方向校准 / 几何断言要 `pip install pillow numpy` |
| 设备的 WiFi 与电脑**在同一网段** | 装机全程走 WiFi（**不依赖 USB**：这台机器的 USB 只编了 mass storage + MTP，给不了任何命令通道） |
| 大约 30–45 分钟 | 大部分是等下载 |
| **两次要人在设备旁边** | ① 开机后连 WiFi + 开「WiFi 传输」；② 装机完重启那一下 |

---

## 1. 设备上：连 WiFi，打开「WiFi 传输」

**这是唯一一件必须人在设备上做、且装机前必须做的事。**

1. 长按电源键开机，等原厂界面（Qtopia）起来。
2. 在原厂界面里**连上你的 WiFi**。
3. 打开**「WiFi 传输」**（有的固件叫「WiFi 传书」「网络传输」）。
4. **屏幕上会直接显示这台设备的 IP 地址**（形如 `192.168.x.x`）—— 记下来，
   下面每一步都要用它。

> ⚠️ **「原厂开机不联网」不是坏了，是原厂的设计。**
> 厂商的引导脚本只有在 `mac.txt` 不存在时才会碰 WiFi，而这台机器上它存在
> ⇒ 那个分支永远不跑 ⇒ 每次重启都得手动连一次 WiFi。
>
> 装完之后这件事**不再需要人做**：网络守护会在每次开机时自己把链路拉起来，
> 断了也会自愈。

---

## 2. 电脑上：确认三个端口在听

```bash
for p in 21 23 80; do
  nc -z -G 2 <设备IP> $p && echo "$p open" || echo "$p closed"
done
```

三个端口是原厂固件自带的：

| 端口 | 服务 | 用途 |
|---|---|---|
| 21 | `pure-ftpd` | 匿名 FTP（读回文件） |
| 23 | telnet | 原厂 telnetd（**要口令，本仓库不用它**） |
| 80 | nginx | 「WiFi 传输」的网页后端 |

80 不通 ⇒ 多半是「WiFi 传输」没开，或设备已经睡了（见 §9）。

---

## 3. 拿 root（装机命令自动做这一步）

原厂固件的这个 HTTP 上传后端（`onupload.lua`）把**上传的文件名直接拼进一条
双引号 shell 命令**，而 nginx 是**以 root 运行的** ⇒ 文件名里的 `$(...)` 会被执行
⇒ **一次上传就能拿到 root**。

本仓已经把这件事做成了工具（注入规则、结果回读都处理好了）：

```bash
python3 tools/r7s_shell.py --backend http --host <设备IP> --exec 'id'
```

期望输出：

```
uid=0(root) gid=0(root) groups=0(wheel)
```

拿到 root 之后，telnet 23 那条路**不需要**再走 —— 后面的装机脚本可以全程用
这条 HTTP 通道操作设备（`tools/r7s_install.py --stock` 就是这么干的）。

> 💡 **不用单独跑这一步**：`r7s_install.py --stock` 自己就会先走这条 HTTP 通道
> 拿 root，然后一路装完。上面这条命令只是让你**先看一眼**「确实拿到 root 了」。

### 其它拿 shell 的方式

| 方式 | 说明 |
|---|---|
| **HTTP 注入**（本文） | 零认证、零前置，只需要「WiFi 传输」开着 |
| 已有 root shell | 本仓的装机脚本假定你有 telnet 通道：直接 `python3 tools/r7s_install.py --host <IP>` |
| 串口 / 本机终端 | 有 UART 或已经 root 的环境，直接用 |

> ⚠️ **这是厂商固件里的一个未修复漏洞。** 本仓只让你在**自己的设备**上用它。
> 装完之后请**在设备上关掉「WiFi 传输」**（见 §8）。

### 想看原理（一行 curl 的等价写法）

```bash
curl -F 'files[]=@/tmp/x;filename=x$(id).txt' http://<设备IP>/uploadfile
```

注入点是文件名里的 `$( )`；**执行时 nginx worker 的 cwd 是 `/`**（不是上传目录），
所以命令里写绝对路径要用 `${S}` 拼（`S=$(pwd)` ⇒ `S=/`），因为文件名里不能出现 `/`。
回读用 FTP（匿名）：结果先落到 `/user/` 下的临时文件，再用 `RETR` 取回。

**注入约束**（2026-12-06 在真机上逐字符实测；工具已处理，手写时要注意）：

| 约束 | 原因 |
|---|---|
| 文件名不能含 `/` | nginx upload 模块只保留 **basename** ⇒ 路径部分整段消失 |
| 空白会被 `trim()` 删掉（**所有**空白，不只首尾） | 厂商的 Lua `trim()` 是 `gsub("%s+","")` ⇒ 用 `${IFS}` 代表空格 |
| 不能含 `&` 和反引号 | 厂商那套手写表单解析器被它们打乱 ⇒ 上传直接返回 **HTTP 500** |
| 不能含 `\` `%` `"` `+` | 会被 multipart 解析器改写或截断（`"` 还会被 Lua 换成 `'`） |
| `}` **不是** shell 的词边界 | `sh${f}2>err` 是**一个词** ⇒ 重定向目标变成 `/dev/null2` ⇒ 改用**暂存脚本**做重定向 |
| FTP 必须用**主动模式** | 厂商 `pure-ftpd` 禁用了被动模式（`PASV` ⇒ 425）⇒ 客户端要 `set_pasv(False)` / `curl -P -` |

完整推导与逐条证据见 [`docs/traps-and-pitfalls.md`](docs/traps-and-pitfalls.md) 第 3 节。

---

## 3.5 装机前：给原厂引导位拍一张快照（10 秒，只读）

`--takeover` 要替换的是 `/opt/script/startqpe` —— 它是 `/etc/init.d/rcS` 的**最后一行**，
也是这台机器上**唯一会启动 `telnetd` 的文件**。这个文件一旦没写好，开机既没有网络、
也没有界面；而 USB 口只编了 mass storage + MTP（给不了命令通道）⇒ 只能人到设备跟前。

所以在写它之前，先把「它原来长什么样、怎么放回去」记录下来：

```bash
python3 tools/r7s_backup.py --host <设备IP> --backend http
# 已经装过（2323 通了）的设备去掉 --backend http
```

它**不碰引导位**，只做三件事：

1. 读状态（overlay 挂载、原厂引导文件、当前引导位、回退位、守护壳的 md5、分区表）；
2. 把原厂那个 6 KB 的引导文件拷一份到 `/user/r7s_backup/`，再拉回电脑；
3. 写 `manifest.txt` —— 含实测 md5 和**一段可以直接粘的恢复命令**。

产物在当前目录的 `r7s-backup-<日期>/`。**请把它留在电脑上**：设备起不来的时候，
恰好就是你读不到设备里任何东西的时候。

`state:` 会是三种之一：

| state | 含义 | 该怎么办 |
|---|---|---|
| `factory` | 引导位还是原厂文件 | 正常的新装机起点，放心往下走 |
| `modified` | 已经被改过（装过本项目，或二手机） | 也能装，但先看清 `manifest.txt` 里的回退位是谁 |
| `unknown` | 读不到 `/opt_orig/script/startqpe` | 这台机器的固件和本项目测量的不一样 —— **别把这份快照当回滚计划** |

### 为什么「删一个文件」就等于恢复原厂

这是实测出来的机制（2026-12-09，本机 `/proc/mounts` 与 `/proc/partitions`）：

- `/opt` 是**只读 overlay**：`lowerdir=/opt_orig`（在 p5 上，工厂镜像）、
  `upperdir=/overlay/system`（在 p10 上，可写）；
- 原厂 `/opt/script/startqpe` 是一个**软链** → `startqpe_guowen_v6`，躺在只读层里 ⇒
  我们的安装**改不到它**，只会在可写层盖一个同名文件把它遮住；
- ⇒ 想回到原厂，删掉**可写层那一份**再重启：

  ```sh
  rm /overlay/system/script/startqpe    # /overlay 本来就是 rw，不用 remount
  sync; reboot
  ```

- ⛔ **不要** `rm /opt/script/startqpe`：那是**通过 overlay 删**，会在可写层留下一个
  whiteout，继续遮住只读层的原厂文件 —— 设备照样起不来，而且看起来像「文件没了」。

> 想要「连分区本身坏了也兜住」，那得整分区镜像：
> `dd if=/dev/mmcblk0p10 of=/user/overlay.bak.img bs=1M`（512 MB），
> 而且只有在你能走 USB 刷机（FEL / B300）把它写回去时才有意义 —— 属于进阶操作，
> 本工具不代劳。普通装机不需要它：**引导位本身就在只读层，删掉可写层那份就回来了。**

---

## 4. 装机（一条命令）

```bash
# ① 建议先写好维护通道的口令（文件内容就是口令本身，结尾换行会被去掉）
printf '%s' '你的口令' > /tmp/r7s.pass && chmod 600 /tmp/r7s.pass

# ② 原厂设备：先走 HTTP 注入拿 root，然后装 KOReader + 适配 + 守护 + 开机引导
python3 tools/r7s_install.py --stock --host <设备IP> --takeover \
    --backdoor-pass-file /tmp/r7s.pass

# 已经改造过的设备（telnet 2323 已经通）则去掉 --stock
python3 tools/r7s_install.py --host <设备IP> --takeover \
    --backdoor-pass-file /tmp/r7s.pass
```

> `--takeover` 会改开机引导（`/opt/script/startqpe` 与 `/user/r7s_startqpe.sh`）⇒ **改完要重启才生效**。
> `--backdoor-pass-file` **可选但强烈建议**：它让 2323 维护通道**从第一次开机起**
> 就要口令（否则会有一段「无口令 root shell」的窗口）⇒ 见 §4.3。
> 也可以写成 `--backdoor-pass '你的口令'`，但命令行会出现在 `ps` 里 ⇒ **用文件**。

这条命令**自己会做完所有事**，不需要你手动跑 `make-dist.sh`：

| 阶段 | 做什么 |
|---|---|
| 0 | 备份要动的文件 → 官方 KOReader 包不在仓库里（见 `build/r7s/README.md`），所以**先自动打包**（下载 + 核对 sha256 + 裁剪），再打成**一个 tar 包**推给设备解开 |
| 1 | 下载微信读书插件（版本与摘要钉在 `build/r7s/baselines.tsv`），随暂存目录一起推过去 |
| 2 | 跑 `apply.sh` 应用设备适配（幂等，可重复跑） |
| 3 | 装开机链文件（WiFi 守护 + 两个看门狗） |
| 4 | 逐项核对 md5 → 打印验收结果 |

脚本做的事（细节见 `build/r7s/README.md`）：

1. 把 KOReader 包装到 `/user/koreader`（⚠️ 必须是 **kindle** 包：设备是 armel
   **软浮点**，kobo 的 armhf 包「浮点全错且不崩」）；
2. 用 `build/r7s/koreader-port/apply.sh` 应用设备适配（幂等，可重复跑）；
3. 安装开机引导：wrapper 本体落 `/user/r7s_startqpe.sh`，`/opt/script/startqpe` 放一个**引导壳 shim**（**原厂脚本先备份成 `.bak`**）；
   —— 为什么要两层：`/opt/script/startqpe` 就是启动 telnetd 的那个文件，它若解析失败，
   后面的东西一个都不起来，设备就失联（USB 在这台机器上只能拷文件、给不了命令）；
   有了 shim，wrapper 万一坏了，shim 会自己起 telnetd ＋ WiFi 守护 ⇒ 设备仍可远程修；
4. 安装 WiFi 守护 `r7s_net_guard.sh` 与两个看门狗；
5. 逐项核对 md5（任何一项失败会**自动回滚到该项之前的状态**并退出非零）；
6. 打印验收命令。

### 4.1 不知道设备 IP？

屏幕上的「WiFi 传输」会直接显示 IP。也可以让工具自己在网段里找：

```bash
python3 tools/r7s_find.py --export     # 找到就打印 export R7S_HOST=<IP>
```

它靠**设备自报的型号**（`epd78a`，厂商固件自己就是用它命名升级包的）
确认身份 —— 不用任何私有标识，所以在这个公开仓里也能用。

### 4.2 想分步做？（都可选）

```bash
python3 tools/r7s_shell.py --backend http --host <设备IP> --exec 'id'  # 拿 root
./build/r7s/make-dist.sh                                              # 打包
python3 tools/r7s_install.py --stock --host <设备IP> --takeover       # 装机
```

### 4.3 维护通道的口令（可选，建议做）

装机时会在设备上开一个 **2323** 端口的 telnet 维护通道。
默认它用 `/bin/sh` 当 login 程序 ⇒ **没有口令**。

**推荐在装机时就把口令一起写进去**（同一条命令里带上即可）：

```bash
printf '%s' '你的口令' > /tmp/r7s.pass && chmod 600 /tmp/r7s.pass
python3 tools/r7s_install.py --stock --host <设备IP> --takeover \
    --backdoor-pass-file /tmp/r7s.pass
```

> ⚠ **为什么必须在装机时写，而不是装完再补？**
>
> **口令只在开机时被读一次**：开机引导脚本在启动 telnetd *之前* 决定用哪个
> login 程序 ⇒ 口令文件建好之后**必须重启**才生效。
> 装完再补 ⇒ 到下次重启之前，2323 上一直是一个**无口令的 root shell**。
> 装机器写口令 ⇒ **从第一次开机起**就要口令，中间没有那个窗口。

已经装好的设备也可以手动建（**记得重启才生效**）：

```sh
printf '%s' '你的口令' > /user/r7s_backdoor.pass
chmod 600 /user/r7s_backdoor.pass
```

口径与限制：

- 口令文件的内容**就是口令本身**，逐字节比较 ⇒ **不能含换行**；
- 装机器会核对落盘字节数，写歪了直接报错（不会留半个文件）；
- 口令文件**不会**进备份清单（备份里出现明文口令是要避免的）；
- `--backdoor-pass` 直接写在命令行上 ⇒ 会出现在 `ps` 里 ⇒ **优先用 `--backdoor-pass-file`**。

> 校验逻辑本身已经在 R7s 真机上实测过（2026-12-06，备用端口 2324）：
> busybox 的 telnetd 用 `-l` 时**直接执行 login 程序，不问用户名** ⇒ 连接后
> 看到的第一行就是 `Password: `；口令对 → 给 shell，错 → 打印 `Login incorrect`
> 并断开连接。

没建这个文件 = 保持无口令（**共享网络下务必不要**）。
想彻底关掉这个通道：在设备上创建 `/user/r7s_boot_telnet_off`（见
`build/r7s/startqpe-wrapper.sh` 顶部说明）。同样**要重启才生效**；
关掉之后 2323 端口**根本不存在** ⇒ 这台设备就只剩原厂界面能操作了，
远程维护通道彻底消失（开机日志里会留一行 `telnetd backdoor DISABLED`）。

### 4.4 想先在电脑上试一遍？⇒ 假设备

不想拿真机试（或者你在写补丁、想知道命令到底干了什么），仓库里带了一个
**假原厂设备**：它在本机模拟厂商的两样东西 ——

- **上传处理器**（`POST /uploadfile`，文件名就是命令通道）；
- **匿名 FTP**（厂商的 pure-ftpd，根目录 `/user`）。

```bash
# 1) 起假设备
python3 tools/r7s_fake_vendor.py --serve

# 2) 把装机命令指向它（不需要真设备，也不需要联网）
python3 tools/r7s_install.py --backend http --host 127.0.0.1 \
    --http-port 8080 --ftp-port 2121
```

它**不是**设备：文件系统是映射到临时目录的，shell 是 macOS 的 `sh` 而不是
busybox。它能验的是**命令与文件的往返**（推上去的字节是不是原样、md5 对不对、
大文件批量下载有没有丢），不能验面板、按键和真机上的网络行为。

只想跑一遍离线检查：

```bash
python3 tools/r7s_http_backend_test.py
```

> ⚠️ **这个假设备不能替代真机验收。** 原厂机路径的**整机**端到端
> （含厂商 web server 的真实行为）仍然需要一台原厂设备。

---

## 6. 重启与验收

### 6.1 重启（两种都行）

| 方式 | 怎么做 | 需要网络吗 |
|---|---|---|
| 软重启 | 设备 shell 里 `sync; /sbin/reboot` | 需要通道还活着 |
| 硬断电 | **长按电源键 ≥6 秒**（PMIC 的判据是 6000 ms，从按下算起，**松手即取消**）⇒ 再短按约 1 秒上电 | **不需要** |

### 6.2 四条验收判据

重启后按顺序核对：

| # | 判据 | 怎么看 |
|---|---|---|
| 1 | telnet 2323 约 **20–30 秒**内可达 | `nc -z <设备IP> 2323` |
| 2 | WiFi 守护健康 | `cat /user/r7s_net.status` ⇒ `healthy carrier=1 ip=... supp=1 kills=0` |
| 3 | KOReader 起来了、原厂 UI 没抢屏 | `tail -3 /user/r7s_coldboot.log` ⇒ `qp=0 ko=1 own=koreader` |
| 4 | 启动日志第一行是日志自己的位置 | `head -1 /tmp/ko.out` ⇒ `KOReader: log -> /tmp/ko.out ...` |
| 5 | **第一次开机弹了选择框**（20 秒） | 屏上出现选择框 ⇒ 选「KOReader」⇒ 写进 `/user/r7s_last_reader` ⇒ **以后开机直接进 KOReader**。没选就回原厂（下次开机还会问；连问 3 次没选就固定进原厂了） |
| 6 | 熔断已武装（默认带） | `ls /user/r7s_link_armed` ⇒ 存在（装机会写；连上一次 WiFi 后守护也会补写）⇒ 之后连续 2 次建不起链才会进保命模式 |

如果 1 不通、但你知道设备是开着的：**不要**乱动网卡。守护脚本是自愈的，
先在设备侧看 `/user/r7s_net.status` 与 `/user/r7s_boot.log`。

> 判据 2/3/4 都要**在设备上**执行。装完之后 2323 是无口令 root，所以随便挑一种：
> ```bash
> telnet <设备IP> 2323            # 然后直接敲 cat /user/r7s_net.status
> # 或者让工具代劳：
> python3 tools/r7s_shell.py --exec 'cat /user/r7s_net.status'
> ```

---

## 7. 显示方向校准（首次必做）

驱动画布是**横屏 1872×1404**，端口用横屏缓冲 + `bb:setRotation(1)`。
装完第一次开机，屏幕上会有一张标定图（黑块 + 箭头）：

```bash
# 公开仓里按 MAC 找设备是做不到的（那是维护者这台机器的 MAC，仓里是脱敏占位符）
# ⇒ 显式给 IP
R7S_HOST=<设备IP> python3 tools/r7s_verify.py calib   # 四向各刷一次并自动校验缓冲几何
```

> 这一步要 `pip install pillow numpy`（**只有这一步要**）；它还会往设备上推一张标定图，
> 所以设备得醒着、在同一网段。

**人眼确认**：黑块在设备**左上角**、箭头**朝上**、四周边框完整。
不对的话看 `build/r7s/koreader-port/device-r7s.lua` 里 `Device:init()` 的两行
（`_vinfo.rotate` 与 `bb:setRotation(1)`）。

墨水屏的波形**只能人眼看**：残影、拖影、闪刷耗时，缓冲真值看不出来。
（清墨波形只有 `EINK_CLEAR_MODE` 能真正清墨，别改成 GC16/GL16。）

---

## 8. 装完之后：安全收尾（**别跳过**）

| 事项 | 怎么做 |
|---|---|
| **关掉「WiFi 传输」** | 在原厂界面里关掉它 —— 原厂的 FTP / HTTP **无认证**，同网段任何设备都能读写你的阅读器（这条只在**设备进原厂界面**时才有：进了 KOReader 就不 exec 原厂脚本，厂商的 FTP / HTTP 不会启动） |
| **给 2323 加口令** | 最好在**装机时**就带上 `--backdoor-pass-file`（§4.3）⇒ 从第一次开机就生效；已经装好了再补 ⇒ `printf '%s' '你的口令' > /user/r7s_backdoor.pass; chmod 600 …` ⇒ **下次重启生效** |
| **或者干脆关掉 2323** | 在设备上创建 `/user/r7s_boot_telnet_off` ⇒ **下次重启生效**，之后 2323 端口根本不存在 |
| 共享网络注意 | 咖啡厅 / 公司 / 酒店 / 共享热点 = **不要**开着这个通道用这台设备 |

---

## 8.1 万一你忘了口令（**先看这节，别急着重刷机**）

2323 的口令**只锁住 2323 这一个端口**，不会锁住设备本身。恢复路径有四条，
从最省事到最硬：

| # | 路径 | 怎么做 | 需要什么 |
|---|---|---|---|
| 1 | **KOReader 里直接开终端** | KOReader 菜单 →「终端」（官方包自带 `terminal.koplugin`）⇒ 屏幕上就是一个 root shell | 设备能进 KOReader。**不要口令、不要网络** |
| 2 | **开机选择器里选「原厂」** | 重启后在选择框里选「原厂」⇒ 原厂界面起来 ⇒ 打开「WiFi 传输」⇒ 用 HTTP 上传拿 root | 记得住原厂界面在哪；没记住上次选择时它会弹出来 |
| 3 | **删掉口令文件** | 口令模式的**唯一开关**就是 `/user/r7s_backdoor.pass` 这个文件在不在 ⇒ 删掉它，下次开机就回到无口令 | 能改 `/user` 的文件通道（USB / MTP，见 §8.2） |
| 4 | **物理断电重开** | 长按电源键 ≥6 秒断电 ⇒ 再短按 ~1 秒上电 | 人在设备跟前 |

### 8.2 USB 文件通道（MTP）：插线就能改 `/user` 里的文件

这台机器的 USB 内核只编了 **mass storage + MTP**（没有 RNDIS/NCM/ACM/HID）
⇒ **USB 给不了任何命令通道**，它唯一的价值是「**你能改 `/user` 里的文件**」——
而 `/user` 里装着整套开机逻辑（`r7s_startqpe.sh`、`r7s_net_guard.sh`、状态文件…）。

本仓在**每次开机**都会起 MTP responder（`mtp-server /user`）⇒ 主机端 MTP 设备的根
就是 `/user` 的内容。**不要**用原厂界面里的「USB 传输」按钮：那条路会先
`clear_koreader`（**杀掉 KOReader**），而我们默认进 KOReader。

| 项 | 值 |
|---|---|
| MTP 根 | `/user`（`/user/koreader`、`/user/Wallpapers`、… 直接出现在电脑端顶层） |
| 电脑端客户端 | macOS 的 **Finder 不认 MTP** ⇒ 用 [OpenMTP](https://openmtp.ganeshrvel.com/) 之类；Windows 用「便携设备」 |
| 删/改文件 | 可以（这就是它存在的意义） |
| 跑命令 | **不行**（USB 没有命令通道）⇒ 改完 `r7s_startqpe.sh` **必须重启才生效** |
| 不想要它 | 建一个空文件 `/user/r7s_mtp_off` ⇒ 下次开机不再起 responder |

> ⚠ 别动 `/user/koreader/settings/weread.lua`（插件的凭据在里面）。

**什么情况下会真的卡住**：开机直接进 KOReader（记住了 koreader）**且**终端插件用不了
**且**忘了口令 **且**没有 USB 手段 —— 那就只剩刷机了。本仓做了一件事来堵这个洞：

- 引导链里内置了「连续失败自动回原厂」的熔断（`/user/r7s_ko_wedged`）。
- 跨重启链路熔断（见 §8.3）：连续开机建不起网 ⇒ 第 3 次开机进「只有 telnet ＋ USB」的最小模式，
  且**有界交还**（≤900 s 自动交还原厂）⇒ 不会把你锁死在最小模式里。

> ✅ **终端插件在 R7s 上真机可用**（2026-12-06 实测）：官方包自带 `terminal.koplugin`，
> 加载日志里是 `Plugin loaded terminal`，没有「插件不满足条件」的告警 ——
> 厂商 init 已经把 `/dev/pts` 挂好了（`/proc/mounts` 里有 devpts，`/dev/ptmx` 可打开），
> **不需要**额外的挂载动作。

> 💡 **建议**：设口令时把口令写在纸上/存进密码管理器。路径 1–3 都要求你还留着设备；
> 而「忘了口令 + 没有屏幕」是唯一真正难受的组合。

### 8.3 跨重启链路熔断（**装机默认开**，可一键关掉）

§8.1 / §8.2 讲的是「人怎么进去救」。这一节讲机器自己的最后一道防线：
**连续多次开机都建不起 WiFi 时，别再每次都一模一样地失败下去。**

| 项 | 值 |
|---|---|
| 默认 | **开**（装机脚本会建 `/user/r7s_link_fuse_on` ⇒ 装完就带着熔断） |
| 怎么关 | 删掉 `/user/r7s_link_fuse_on` ⇒ 下次开机回到「没装这个功能」的行为（不读写任何状态文件） |
| 触发条件 | **连续 2 次**开机没建起链 ⇒ **第 3 次**开机进「保命模式」 |
| 「建起链」的判据 | WiFi 守护连续健康 **120 s**（ping 通一次不算数） |
| 保命模式里有什么 | **telnet 2323** ＋ **USB 文件通道（MTP）** ＋ WiFi 守护 |
| 保命模式里没有什么 | 原厂界面、KOReader、**任何图形界面**（屏幕会是空白或上一帧） |

**「武装」：熔断只在这台机器证明过自己之后才开始计数。**

| 文件 | 含义 |
|---|---|
| `/user/r7s_link_armed` | **武装标记**，存在＝允许计数。装机脚本会建（**整个装机流程就是靠原厂的「WiFi 传输」做的 ⇒ 那一刻 WiFi 是好的** ⇒ 之后的失败都是**真回归**，不是「还没配好」）；WiFi 守护第一次攒满 120 s 也会补写 |

⇒ 没武装 ⇒ 计数恒 0 ⇒ **熔断永远不会触发** ⇒ 你不会因为「还没配好 WiFi」而撞上一次黑屏。
（存量设备：把开关建好、下次开机连上 WiFi 并进一次 KOReader，就自动武装了。）

**保命模式不是单向门**（这一条是被评审反复改过的地方）：

| 退路 | 触发条件 | 结果 |
|---|---|---|
| 自动交还 | 这次开机**一次都没**建起链 ⇒ **900 s** 后 | 停守护 → 清零计数 → 交还原厂界面 ⇒ 你可以手动连 WiFi、改文件 |
| 强制交还 | 链建起来了但一直没攒满 120 s ⇒ **3600 s** 硬上限 | 同上 |
| 链路恢复 | 守护攒满 120 s | 守护删掉标记 ⇒ **本次**开机仍是最小模式，**下次**开机回正常路径 |
| 人工 | 删掉 `/user/r7s_life_mode`（telnet 或 USB 都能删） | 本次开机退出最小模式等待（**仍然没有屏**），下次开机回正常 |

想彻底不再触发：删 `/user/r7s_link_fuse_on` ＋ 删 `/user/r7s_life_mode`。

状态文件（都在 `/user`，随时可以用 USB 或 telnet 删）：

| 文件 | 含义 |
|---|---|
| `/user/r7s_link_fuse_on` | 熔断开关，存在＝开 |
| `/user/r7s_link_armed` | 武装标记，存在＝允许计数 |
| `/user/r7s_link_fail.n` | 连续失败计数（`<次数> <上次 boot_id>`） |
| `/user/r7s_link_ok` | 本次开机的链路真值（`<boot_id> <建起过?> <攒满120s?> <健康起点>`） |
| `/user/r7s_life_mode` | 保命模式标记，存在＝当前正在最小模式 |

> 💡 **要不要留着**：熔断对「家里路由器明明开着、设备却连续开不起来」这类故障有用；
> 但它**不会修好任何故障**，只是把「反复失败」换成「换一种失败方式」。
> 嫌它在故障时给你黑屏 ⇒ 删掉 `/user/r7s_link_fuse_on` 一个文件即可。

**✅ 这条链路在真机上验过了（2026-12-12）**：造出「上一次开机没建起链」的状态（只写状态文件，
**不动你的 WiFi 配置**）⇒ 重启 ⇒ 设备进「保命模式」（屏上只有开机进度条、telnet 2323 照常可达、
USB 文件通道常驻）⇒ 链路一健康就恢复 ⇒ **下一次开机自动回正常路径**。
⚠ 「900 s 后交还给人」那一条仍只有离线证据：要它在真机上发生必须**真的断掉 WiFi**，
不建议拿自己的设备试。

---

## 9. 常见问题

| 症状 | 多半是 |
|---|---|
| 设备连不上（`nc -z` 全不通） | 没连 WiFi / 没开「WiFi 传输」/ 设备睡了（**原厂就是会睡**，按电源键唤醒）/ 不在同一网段 |
| HTTP 注入没反应 | 「WiFi 传输」没开；或注入串里带了空格、`&`、`"`（见 §3 的约束表） |
| telnet 2323 连不上 | WiFi 守护没起来或正在自愈 ⇒ 看 `/user/r7s_net.status`；**别**手动 down 网卡 |
| 屏幕全黑/全白、方向反了 | 显示路径没合上 ⇒ 跑 `tools/r7s_verify.py geom` 看缓冲真值 |
| 墨水残影严重 | 波形被改成了 GC16/GL16 ⇒ 改回 `EINK_CLEAR_MODE`（`/user/r7s_wave_policy`） |
| 点击没反应但屏变了 | 输入独占（grab）开着 ⇒ `KO_DONT_GRAB_INPUT=true` 关闭 |
| 装完还是原厂界面 | 第一次开机那个 **20 秒的选择框**你选晚了 ⇒ 重启一次，在框里选 KOReader；选完会记住（`/user/r7s_last_reader` = `koreader`）。想让它**每次都问**：删 `/user/r7s_last_reader`（保留 `r7s_chooser_on`） |
| 装完重启后没网 | 看 `/user/r7s_boot.log`：守护在不在、supplicant 起没起 |
| 设备睡得比预期快 | 原厂行为；装完 KOReader 后由端口接管挂起策略 |

---

## 10. 回滚

- 开机引导：`/opt/script/startqpe.bak`（首次装机＝原厂脚本，之后＝上一版引导文件；**字节覆盖**，不要 `rm`）
- WiFi 守护：`/user/r7s_net_guard.sh.bak` + 回滚看门狗 `r7s_net_rollback.sh`
- KOReader：删掉 `/user/koreader` 即可，原厂界面不受影响

任何会改动设备的步骤，**先备份**。详细清单见 `build/r7s/README.md`。

### 如果重启后设备起不来

- **先等 20 秒**：开机选择器默认 20 秒后回原厂界面，那不是坏了。
- 引导链是**两层**：`/opt/script/startqpe` 是引导壳，`/user/r7s_startqpe.sh` 是本体。
  **本体坏了，引导壳会自己起 telnetd ＋ WiFi 守护** ⇒ 设备仍然可达，
  用 telnet 2323 进去把本体修好（详见 `docs/runbooks/port-change-and-install.md`）。
- 只有**引导壳自己**解析失败才会彻底失联。装机脚本在替换前会用**设备自己的
  busybox** 跑一遍 `sh -n`，所以这一格概率极低；但真遇上时要说清楚：
  **原厂机上那时没有第二条命令通道**（telnet 由引导链起，厂商网页要原厂界面
  才起来）⇒ 只能人工处理。这一条不粉饰。
- 真到这一步，**如果你还有别的通道**（串口，或者能走 USB 刷机），按装机前那张
  快照（§3.5）里的命令把原厂引导位放回去：

  ```sh
  rm /overlay/system/script/startqpe   # 删可写层那份，露出只读层的原厂软链
  sync; reboot
  ```

  ⛔ 别写成 `rm /opt/script/startqpe` —— 那是通过 overlay 删，会留下 whiteout
  继续遮住原厂文件。**如果当初没跑 §3.5、现在又没有第二条通道，那就真的只剩
  拆机了。**

---

## 11. 版本与升级

- 移植针对 **KOReader v2026.07.1**；换新版要重新合并两处整文件覆盖，
  流程见 [`docs/runbooks/upgrade-koreader.md`](docs/runbooks/upgrade-koreader.md)。
- 微信读书插件是**独立仓库**（AGPL-3.0）：
  <https://github.com/wuruofan/weread.koplugin>
  ⚠️ **但装机脚本现在装的是上游那一份**（`finlater/weread.koplugin` v1.6.0，
  见 `build/r7s/baselines.tsv` 的 `weread-upstream` 行）⇒ **设备上那个插件的
  「检查更新」仍然指向上游**，不是上面这个仓库。
  我们的 fork 已经把自更新改指自己的仓库，但**还没装到设备上**，而且
  **fork 上还没有 release** ⇒ 那之前点「检查更新」只会「查不到版本」。
  ⇒ **装完先别点插件的「检查更新」**：上游的 `releases/latest` 已经漂到 v1.7.1，
  一键自更新会把**含闲鱼入口**的版本装进来（钉版本只挡「按版本号下载」，
  挡不住插件自更新）。
- `python3 tools/r7s_baseline_check.py` 会告诉你：上游有没有新版、
  设备上跑的是不是钉的那一版、脚本里的常量有没有和登记表跑偏。
- `python3 tools/r7s_update.py gates` 跑整套离线闸门（脚本语法、移植干跑、
  基线漂移、引导链模拟、发布审计、台账格式）。

---

## 12. 这份文档的事实边界

诚实说明，免得你按着一份「看起来很确定」的文档踩坑：

| 断言 | 依据 |
|---|---|
| 设备参数（SoC / 内核 / busybox / 屏幕量程） | 本仓在真机上实测，见 `docs/07-hardware/SPEC-device-facts.md` |
| 显示方向（横屏画布 + 转置） | 三条独立证据 + 屏上实验，见 SPEC §10 |
| HTTP 注入拿 root | 2026-10-16 在真机上三级取证（`id` 输出 / `ps` 现场 / 配置改写） |
| **`--stock` 路径的传输层**（执行命令 / 推文件 / 批量 / 大文件下载 / 取回 / 写口令） | 在**假原厂设备**上离线端到端跑通（`tools/r7s_http_backend_test.py`）；传输原语另在真机上分别验过 |
| **`--stock` 的整机端到端** | ❌ **还没有在原厂设备上整条跑过** —— 需要一台原厂设备 |
| 开机 ~20–30 s telnet 可达 | 2026-11-06 冷启动实测（up=21 s 拿到 IP） |
| **熔断的 trip 路径（保命模式）** | ✅ 2026-12-12 **真机验过**：造状态 ⇒ streak=2 ⇒ 进保命模式（屏黑、telnet 通、USB 通道在）⇒ 链路恢复 ⇒ 下次开机 `streak=0` 回正常路径。⚠「900 s 交还」仍只有离线证据（真机要它发生必须真的断链） |
| 墨水屏波形与触控手感 | **只能人眼判断**，任何自动化都验不了 |
| 「WiFi 传输」入口在原厂界面里的位置 | **各家固件菜单文字略有差异**，找不到就找「网络传输 / 传书 / 无线」 |
| **MTP 主机端能不能列出 `/user`** | ❌ **未验**（2026-12-10 判定：不另验 —— 原厂 MTP 你自己用过 ⇒ 主机侧协议栈已知可用）。**responder 侧已验**：真机活跑过一次 + 每次开机常驻（`mtp-server /user`，无报错）。⚠ 2026-12-12 顺手试了一次：主机**看不到**设备 ⇒ 查下来是 **VBUS 根本没到设备**（设备侧 `usb/online=0`、UDC `not attached`）⇒ **物理层问题，不是 MTP 的问题** ⇒ 换一根确实能充电的线直插电脑即可 |

厂商固件里的安全问题**不会**被修复（厂商已停更）。这个仓库只提供「在**你自己的
设备**上使用」的路径。
