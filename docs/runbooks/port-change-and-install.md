# Runbook：改端口层 / 开机脚本 → 装机 → 验收

> 触发：改了 `build/r7s/` 下的任何东西（端口模块、userpatch、启动器、
> 网络守护、引导 wrapper）。
>
> ⚠️ **本流程里有一步必须人做**：改开机引导链要重启，重启前必须有人在设备旁边。

## 0. 铁律（先读，每次都成立）

| # | 规则 | 原因 |
|---|---|---|
| 1 | **唯一生命通道 = `wlan0` 上的 telnet 2323** | 失联＝只能人到设备跟前物理断电（AGENTS.md §0.1）。USB 只编了 mass storage + MTP，**给不了命令通道** |
| 2 | 改 `/opt` 前 `mount -o remount,rw /opt`，改完 `remount,ro` | `/opt` 是 overlay，开机时是 `ro` |
| 3 | 备份放 `/user`，**不放 `/opt`** | `/opt` 是 overlay，备份放进去会在 remount 后丢 |
| 4 | **回退不删，用字节覆盖** | `rm` 会在 overlay upper 造 whiteout，把原厂文件从 merge 视图里抹掉 |
| 5 | 替换脚本 = 写 `.new` → `sh -n` → `mv` → `chmod +x` | POSIX `sh` 按字节偏移读脚本 ⇒ 原地替换会让正在跑的 shell 读到「新旧拼接」；`wget -O` 还会把可执行位变成 0644 |
| 6 | **`sh -n` 必须过** | busybox ash 解析期失败 ⇒ 一个字节都不执行 ⇒ 开机就没有 telnet |
| 7 | 推完**核对 md5** | telnet hex 回传是**静默截断**，退出码还是 0 |
| 8 | 设备侧脚本打印**纯 ASCII** | 一字节一字符 ⇒ 每条回读路径（telnet / `od -c` / hexdump）都无歧义。注释可以是中文 |

## 1. 离线闸门（提交前）

```bash
python3 tools/r7s_update.py gates
```

`shell-syntax` / `port-dryrun` / `boot-sim` 三道与本流程直接相关：

- `port-dryrun` 跑的是**真的 `apply.sh`**（在一个假的 KOReader 树上），
  断言端口模块落位、9 个 userpatch 优先级正确（`8-r7s-exit-hint.lua` 是 **8** 不是 2）、
  `isR7s = no,` 已写进 `frontend/device/generic/device.lua`、**幂等**。
- `boot-sim` 把**真的 wrapper 原文**放进沙箱跑，断言顺序不变量
  （I1–I5 安全类 / D1–D3 分派类）。**它不碰设备、从不跑真实网络命令。**

## 2. 装机顺序（依赖是有序的，别换）

```
① KOReader 树          /user/koreader/        ← 官方 kindle 包（armel 软浮点）
② 端口 + userpatch     /user/koreader/…       ← koreader-port/apply.sh（自带语法自检 + .r7sorig 备份）
③ 网络守护 + 两个看门狗 /user/r7s_net_guard.sh / r7s_net_rollback.sh / r7s_guard_watchdog.sh   ← **必须成对下发**
④ 引导 wrapper         /opt/script/startqpe    ← 需 remount,rw /opt；**改完要重启才生效**
⑤ 原厂入口（可选）    /opt/image/opt/Qtopia/bin/r7skoreader + zlsapplnk*.conf
```

理由：③ 必须在 ④ 之前（wrapper 起来第一件事就是找 guard，guard 不在就进
DEGRADED 分支 ⇒ 无守护）；② 必须在 ① 之后（`apply.sh` 要往已存在的 KOReader 树里
铺文件）；④ 必须在 ③ 之后（否则重启后又是没网的机器）。

### ③ 里那两个看门狗别混

| 脚本 | 生命周期 | 判据 | 动作 |
|---|---|---|---|
| `r7s_net_rollback.sh` | **装机时一次性**（观察 300 s 就退） | 新 guard 没刷出新鲜 status | 把 guard 还原成 `.bak` |
| `r7s_guard_watchdog.sh` | **常驻**（每次开机都在） | status 的 mtime 超 180 s 没刷新 **且链路已断** | 杀掉卡死的 guard ⇒ wrapper 监督循环重拉 |

⚠️ **`r7s_net_rollback.sh` 必须在「换文件 + kill 旧实例」之后才起**：它的首轮判定
是**立即的** ⇒ 旧 guard 还活着时就起它，它当场判「OK，不用回滚」⇒ 保护形同虚设。

正确顺序：**备份 `.bak` → 原子换文件 → `kill` 旧实例 → 再起回滚看门狗**。

## 3. 一条命令装机

```bash
# 只看计划，不碰设备
python3 tools/r7s_install.py --dry-run

# 真装（已改造的设备：telnet 2323）
python3 tools/r7s_install.py --host <IP>

# 原厂设备（先走 HTTP 注入拿 root）
python3 tools/r7s_install.py --stock --host <IP>

# 连带接管开机引导（**改完要重启才生效**）
python3 tools/r7s_install.py --host <IP> --takeover
```

装机器按 `build/r7s/manifest.tsv` 逐项推 ⇒ 设备侧 md5 == 仓库源 md5；
任何一项失败**自动回滚到该项之前的状态**并退出非零。

⚠️ `--takeover` 写的是 `/opt/script/startqpe` ⇒ **要重启才生效** ⇒ 必须人在场。

## 4. 重启（**必须人在场**）

前置条件（缺一不可）：

- [ ] 人在设备旁边
- [ ] 白天
- [ ] 备份可查：`/user/overlay.bak.img` 在
- [ ] 用户口头同意
- [ ] guard 在跑（`kill -0 $(cat /var/run/r7s_net_guard.pid)` 成功）

两种重启：

| 方式 | 命令 | 备注 |
|---|---|---|
| 软重启 | `sync; /sbin/reboot` | 需要 telnet 通道（重启后通道会断，等它回来） |
| 硬断电 | 长按电源键 ≥6 s ⇒ 短按 ~1 s | **不需要网络**，但要在设备跟前；PMIC 的判据是 6000 ms，**松手即取消** |

⚠️ **开机路径（A）下不许 `sh /user/r7s_ko_switch.sh reload`** ——
开机时 KOReader 是 wrapper 的子进程，杀它 = 主动交棒给原厂 ⇒
之后 KOReader 被 qpe 闸挡住起不来 ⇒ 只能重启设备。
判据：`ppid ≠ 1` ⇒ 开机路径；`ppid = 1` ⇒ B 路径（`setsid` 起的）才安全。

⚠️ **别用 `stop-qpe` 顶替**：冻 qpe ⇒ QPE IPC 无人应答 ⇒ `wifidevicecontroller`
跑 `disablewifi` ⇒ `wlan0` 消失 ⇒ 链接永久断掉。

## 5. 验收（重启后）

| # | 判据 | 怎么看 | 谁能判 |
|---|---|---|---|
| 1 | telnet 2323 约 **20–30 s** 内可达 | `nc -z <IP> 2323` | 机器 |
| 2 | 网络守护健康 | `cat /user/r7s_net.status` ⇒ `healthy carrier=1 ip=... supp=1 kills=0` | 机器 |
| 3 | KOReader 起来了、原厂 UI 没抢屏 | `tail -3 /user/r7s_coldboot.log` ⇒ `qp=0 ko=1 own=koreader` | 机器 |
| 4 | 启动日志第一行是日志自己的位置 | `head -1 /tmp/ko.out` ⇒ `KOReader: log -> /tmp/ko.out ...` | 机器 |
| 5 | **方向对**（黑块左上、箭头朝上、边框完整） | `python3 tools/r7s_verify.py calib` + **人眼** | **人眼** |
| 6 | **墨水屏波形可接受**（残影/拖影/闪刷耗时） | 人眼 | **人眼** |

### 5.1 维护通道的两个开关（都**只在开机时被读一次**）

| 开关 | 效果 | 生效时机 |
|---|---|---|
| `/user/r7s_backdoor.pass`（内容=口令，600） | telnetd 的 login 程序从 `/bin/sh` 换成 `/user/r7s_login.sh` ⇒ 要口令 | **下次重启** |
| `/user/r7s_boot_telnet_off` | **完全不启** 2323（开机日志留一行 `telnetd backdoor DISABLED`） | **下次重启** |

⚠️ 事后改这两个文件**不会**影响已经在跑的 telnetd —— 引导脚本在启动 telnetd
之前就把 login 程序定死了。

校验逻辑的真机实测结论（2026-12-06，备用端口 2324）：

| 问题 | 实测答案 |
|---|---|
| telnetd 怎么喂输入？ | `-l` 时**直接 exec login 程序**，**不问用户名** ⇒ 连接后第一行就是 `Password: ` |
| 口令对 | 给 shell |
| 口令错 | 打印 `Login incorrect` 并断开连接 |
| 没有口令文件 | 直接 `exec /bin/sh` ⇒ **不把人锁死在门外** |
| 口令会不会被回显？ | **会**（telnetd 给 session 分配了 pty）⇒ login 脚本必须 `stty -echo` |

开关的**生效逻辑**（不是口令校验本身）由 `tools/r7s_boot_sim.py` 的 K/L/M
三个场景覆盖：K = 无口令文件 ⇒ 用 `/bin/sh`；L = 有口令文件 ⇒ 用
`r7s_login.sh`；M = 有 `telnet_off` ⇒ 完全不启 telnetd 且开机日志有说明。
改 `startqpe-wrapper.sh` 里那两行必须跑它（变异测试确认这三个断言会红）。

### 5.2 忘了口令怎么办（**这是设计的一部分，不是意外**）

2323 的口令**只锁住 2323 这一个端口**。恢复路径有四条：

| # | 路径 | 前提 | 需要口令吗 |
|---|---|---|---|
| 1 | **KOReader 菜单 →「终端」** ⇒ 屏上直接是 root shell（官方包自带 `terminal.koplugin`，在 pty 里 `fork()` + `execlp(shell)`） | 设备能进 KOReader | **不需要** |
| 2 | 开机选择器选「原厂」⇒ 原厂界面 ⇒「WiFi 传输」⇒ HTTP 注入拿 root | 没记住 koreader（否则不弹框） | **不需要** |
| 3 | 删掉 `/user/r7s_backdoor.pass` ⇒ 下次开机回到无口令 | 能改 `/user` 的文件通道（USB） | **不需要** |
| 4 | 长按电源键 ≥6 s 断电 + 短按 ~1 s 上电 | 人在设备跟前 | **不需要** |

⚠️ **真正会卡住的组合**：开机直接进 KOReader（记住了 koreader）**且**终端插件
用不了**且**忘了口令 **且**没有 USB 手段 ⇒ 只剩刷机。

⇒ 本仓为此做了一件事：

- 引导链内置「连续失败自动回原厂」熔断（`/user/r7s_ko_wedged`）。

✅ **路径 1 在 R7s 上真机可用**（2026-12-06 实测）：官方包自带 `terminal.koplugin`，
加载日志是 `Plugin loaded terminal`、**没有**「插件不满足条件」的告警 ——
**厂商 init 已经把 `/dev/pts` 挂好了**（`/proc/mounts` 里有
`none /dev/pts devpts rw,relatime,mode=600,ptmxmode=000`，`/dev/ptmx` 可打开）。
官方插件自己只在 Kobo 分支里挂（`Device:isKobo()`），R7s 走不到那个分支，
**但这块板子不需要它挂** ⇒ 启动器**不要**再补那次 mount（多余 = 多一份可能出错的代码）。

⚠️ **mass_storage 救援分支（把 `/user` 当 U 盘抛出去）目前只是方案、没接线**
（`docs/02-device/2026-10-19-offline-rescue-channels.md` §5.2 有草稿）。
内核的 `mass_storage` gadget 函数在、configfs 允许创建函数（当时实测过
`mkdir` OK），但**从未做过完整接线，也没验证过主机能看到那个盘**
（同文档 §七 第 5 步「先手动跑一次验证」还没做）。
⇒ **别把它当已验证的救援通道。**

第 1 条不通、但你知道设备是开着的 ⇒ **先在设备侧确认**（`cat /proc/uptime` /
`netstat -ltn | grep 2323` / `tail /user/r7s_coldboot.log`），
**不要**先动网卡：guard 是自愈的。

### 计时用 `/proc/uptime`

`UIManager:getElapsedTimeSinceBoot()` **不是秒** —— 它是
`time.monotonic_coarse()`（微秒定点数）⇒ 拿它比秒级阈值 = 量纲错 10⁶ 倍。
墙钟 `os.time()` 被拨过，更不能用。

## 6. 回滚

| 出问题 | 怎么回 |
|---|---|
| 开机引导起不来 | `/opt/script/startqpe.bak`（原厂脚本）**字节覆盖** + 重启 |
| 网络守护坏了 | `/user/r7s_net_guard.sh.bak` + `r7s_net_rollback.sh`（成对） |
| KOReader 起不来 | 删掉 `/user/koreader`；原厂界面不受影响。清 `/user/r7s_last_reader` 让选择器再问一次 |
| 端口装歪了 | `apply.sh` 自带 `.r7sorig` ⇒ 逐个覆盖回去；`apply.sh` 幂等，可重复跑 |

## 7. 收尾

```bash
python3 tools/r7s_update.py gates
git commit -m "fix(port): <english summary>"
python3 tools/r7s_update.py publish --build --push --repo <公开仓>
```

## 相关

- 装机顺序与铁律（本文的浓缩版）：[`build/r7s/README.md`](../../build/r7s/README.md)
- 引导链规范：[`docs/07-hardware/SPEC-boot-sequence.md`](../07-hardware/SPEC-boot-sequence.md)
- 改引导前的 go/no-go：`.agents/skills/r7s-boot-safety/SKILL.md`
- 设备调试通道：`.agents/skills/r7s-device-debug/SKILL.md`
