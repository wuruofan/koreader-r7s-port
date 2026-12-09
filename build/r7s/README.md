# build/r7s/ — R7s 部署物

> **这个目录只放会传到设备上的东西。** 文档去 `docs/`，原始证据去 `artifacts/`，
> 可复现的探测脚本去 `tools/`。
>
> 设备侧改动的完整清单（机器可读）见同目录 [`manifest.tsv`](manifest.tsv) ——
> 一键装机器就是照它跑的。
>
> 外部代码线（KOReader 官方包、微读插件）的**版本基线**见同目录
> [`baselines.tsv`](baselines.tsv) —— 那是「钉哪个版本」的登记表，
> 与 `manifest.tsv`（「装什么」）分工不同。查漂移用
> `python3 tools/r7s_baseline_check.py`。

## 三类文件，别混

| 类别 | 判据 | 例子 |
|---|---|---|
| **部署物** | 会被装到设备上、且设备开机后依赖它 | `startqpe-shim.sh` / `startqpe-wrapper.sh` / `r7s_net_guard.sh` / `koreader-launch.sh` / `koreader-port/*` |
| **探针** | 只写日志/取证，**不参与开机链**，可以不装 | `r7s_coldboot_probe.sh` / `r7s_idle_watch.sh` / `koreader-port/*probe*` / `koreader-port/test-*` |
| **遗留** | 已作废，留着当证据 | 全在 `archive/`（**只存在于开发仓**，发布流水线会剔除它），**勿用** |

⚠️ `koreader-port/` 里 60+ 文件中只有一部分是端口本体 —— 端口模块、userpatch、
安装器、字体是部署物；`ev*`/`rot-probe`/`panel-test`/`test-*` 那些是调试探针。
**装机时按 `manifest.tsv` 挑，不要整目录推。**

## 装机顺序（依赖是有序的）

```
① KOReader 树          /user/koreader/         ← 官方 kindle 包（armel 软浮点）
② 端口 + userpatch     /user/koreader/…        ← koreader-port/apply.sh（自带语法自检 + .r7sorig 备份）
③ 网络守护 + 两个看门狗 /user/r7s_net_guard.sh / r7s_net_rollback.sh / r7s_guard_watchdog.sh   ← **必须成对下发**
④ 引导链（两个文件）    /opt/script/startqpe = 引导壳 shim
                        /user/r7s_startqpe.sh = wrapper 本体
                        ← 需 remount,rw /opt；**改完要重启才生效**
⑤ 原厂入口（可选）    /opt/image/opt/Qtopia/bin/r7skoreader + zlsapplnk*.conf
```

③ 里有**两个不同用途的看门狗**，别混：

| 脚本 | 生命周期 | 判据 | 动作 |
|---|---|---|---|
| `r7s_net_rollback.sh` | **装机时一次性**（观察 300 s 就退） | 新 guard 没刷出新鲜 status | 把 guard 还原成 `.bak` |
| `r7s_guard_watchdog.sh` | **常驻**（每次开机都在） | 运行中 status 的 mtime 超 180 s 没刷新 **且链路已断** | 杀掉卡死的 guard ⇒ wrapper 的监督循环重拉 |
| `r7s_wake_forensics.sh` | **常驻**（每次开机都在） | uptime 跳变 > 300 s（= 设备睡过） | 唤醒后 ≤5 s 落盘 dmesg 全文 / 唤醒源 / RTC / 厂商配置 |

`r7s_guard_watchdog.sh` 由 **guard 自己在启动时拉起**（`setsid` + 单实例锁）⇒
不占 `/opt/script/startqpe` 的改动（那是开机链，改了要重启才生效）。

⚠ **`r7s_net_rollback.sh` 必须在「换文件 + kill 旧实例」之后才起**（2026-11-19 装机时确认）：
它的**首轮判定是立即的** ⇒ 旧 guard 还活着时就起它，它会当场判「OK，不用回滚」⇒ 保护形同虚设。
正确顺序 = 备份 `.bak` → 原子换文件 → `kill` 旧实例（wrapper 的监督循环带**新文件**重拉）→ **再**起回滚看门狗。

⚠ **两个看门狗之间的竞态**（2026-11-18 真机踩到，guard 起来了却没有看门狗）：
上一个看门狗被 TERM 后，它的 trap 要等当前那条 `sleep 30` 返回才执行（POSIX：信号在等
子进程时延迟处理）⇒ **锁最长被占 30 s** ⇒ 这期间 guard 拉起的新实例看到锁还在就
**静默退出**（不报错）。⇒ 看门狗现在的做法是**等它真的消失再接管**（最多 40 s），
且**释放锁时只删自己持有的那一份**（否则上一实例的延迟 trap 会把新主人的锁删掉）。

## 深睡的三个「外部契约」（2026-11-18）

| 谁 | 契约 | 为什么 |
|---|---|---|
| 端口 `device-r7s.lua` | 写 `/tmp/alarm_suspend_step` = `0`（**在调 gotosleep 之前**） | 厂商 `alarm_suspend` 是**两级阶梯**：一次「闹钟准点叫醒」会把阶梯推到第 1 档（`autopoweroff.conf` 的 2880 min = 48 h，且醒来是**自动关机**）⇒ 必须每次复位 |
| 端口 `device-r7s.lua` | 写/删 `/tmp/r7s_deepsleep_hold`（内容 = 到期 uptime） | 让 guard 在睡眠期**故意不重建链路** ⇒ 网络全程断着（用户 11-15 的形态要求） |
| guard `r7s_net_guard.sh` | `deepsleep_hold_active()`：**只在链路要重建时**让位 | 闸门**带有效期** ⇒ 端口崩了也不会把设备变成砖（到期即恢复自愈） |

⚠ **闸门读法（2026-11-19 踩过的坑，别改回去）**：
端口写闸门**不带换行** ⇒ busybox `read` 读到 EOF **返回 1**（但内容其实读到了）
⇒ **绝不能**用 `read ... || return 1` 判「读失败」⇒ 那样闸门**永远**判成无效。
且「刚睡醒」要用**时间窗口**（默认 180 s）而不是一次性标志：
睡前的闸门早过期了，而端口要等 `gotosleep` 返回才重写 ⇒ 那段竞态窗口内网络不能回来。

判据与回归：`tools/r7s_deepsleep_check.sh`（离线跑**真函数**，**39 项**；含闸门读法、宽限窗口、取证助手的不变量）。
源码级依据：`docs/07-hardware/SPEC-device-facts.md` 第 65/68/69/70 条；
厂商源码原件：`artifacts/vendor-src/alarm_suspend.cpp`。

顺序理由：③ 必须在 ④ 之前 —— wrapper 起来第一件事就是找 guard，guard 不在就进
DEGRADED 分支（无守护，只剩一次性厂商脚本）；② 必须在 ① 之后 —— `apply.sh` 要往
已存在的 KOReader 树里铺文件；④ 必须在 ③ 之后 —— 否则重启后又是没网的机器。

## 两条命令通道

| 通道 | 用在哪 | 前提 |
|---|---|---|
| **telnet 2323**（root shell） | 日常命令、小文件、取证 | 已改造的设备；wrapper 起 `telnetd -F -l /bin/sh -p 2323` |
| **HTTP + `wget`** | 推大文件（KOReader 树 42MB、字体 31MB） | Mac 与设备同网段；设备有 `wget` |
| **HTTP RCE**（`onupload.lua` 注入） | **原厂设备**取 root | 同网段 + 原厂「WiFi 传输」开着（**要人在 Qtopia 点一次**） |

## 铁律（每条都踩过）

1. **回退不删。** `rm` 会在 overlay upper 造 whiteout，把原厂文件从 merge 视图里
   抹掉。回退 = 用备份**字节覆盖** + 校验 md5。
2. **备份放 `/user`，不放 `/opt`。**
3. **改 `/opt` 前 `mount -o remount,rw /opt`**，改完 `remount,ro`。`/opt` 是 overlay，
   开机时 **ro**。
4. **`wget -O` 会把文件变成 0644** ⇒ 替换可执行脚本后**必须 `chmod +x`**。
   2026-10-26 漏了这一步，guard 不可执行 → wrapper 直接进 DEGRADED → 整机不可自愈。
5. **先 `sh -n` 再替换。** 设备 `/bin/sh` 是 busybox ash（无 `?:` 三元、无 `+` 算术）。
   解析期失败 ⇒ 一个字节都不执行 ⇒ **开机就没有 telnet，人到设备跟前才救得回来**。
6. **不覆盖正在运行的脚本。** POSIX `sh` 按字节偏移读脚本 ⇒ 原地替换会让正在跑的
   shell 读到「新旧拼接」的文件。写 `<name>.new` → `sh -n` → `mv`（同分区原子改名）。
7. **推完校验 md5。** telnet hex 回传是**静默截断**，退出码还是 0。

## 相关

- 装机/引导链的完整规范：`docs/07-hardware/SPEC-boot-sequence.md`
- 设备事实总表：`docs/07-hardware/SPEC-device-facts.md`
- 改引导前的 go/no-go：`/r7s-boot-safety` skill
