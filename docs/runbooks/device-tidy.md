# Runbook：整理设备上的 `/user`

> 触发：`/user` 顶层堆了太多开发期产物（备份变体、探针脚本、调试抓取），
> 想收拾一下又**不敢乱删**。

## 0. 为什么会有这些

`/user` 是这台机器上唯一可写的大分区（`/dev/mmcblk0p1`，19 GB），
几个月下来攒了两类东西：

| 来源 | 例子 | 会不会自己长 |
|---|---|---|
| **装机** | `<file>.bak-pre<stamp>`、`<file>.bak-<md5[:4]>` | 会（剪枝后每个文件只留 2 份） |
| **开发期手工** | `.bak.v617`、`.pre-v2fix`、`startqpe.old.*`、`qpe5.strace` | 不会（但一次堆积几百 MB） |

2026-12-07 实测：`/user` 顶层 **279 项 / 4.2 GB**，其中 **650 MB 是开发期垃圾**。

## 1. ⛔ 绝对不能动

| 东西 | 为什么 |
|---|---|
| `/user/koreader/` | KOReader 树 **＋ 用户数据**（`data/dict` 词典、`data/tessdata`、`data/patches` 用户 patch、`cr3.ini`） |
| `/user/书城下载/`、`/user/WiFi传书/`、`/user/BaiduNetDisk/`、`/user/Download/`、`/user/Screenshot/` | 用户的书和文件 |
| `/user/overlay.bak.img`（**精确名**） | 重启前的回滚件（`.md5` 边车要对得上） |
| `/user/r7s_net_guard.sh` + **`/user/r7s_net_guard.sh.bak`**（精确名） | 守护本体 + 回滚看门狗的还原点 |
| `/user/r7s_net_rollback.sh`、`r7s_guard_watchdog.sh`、`r7s_wake_forensics.sh`、`r7s_sleep_watch.sh`、`r7s_idle_watch.sh`、`r7s_coldboot_probe.sh`、`r7s_login.sh`、`r7s_time_sync.sh`、`r7s_wave_policy` | 运行链 |
| 标记文件 | `chooser_attempt`、`r7s_chooser_ok/on`、`r7s_ko_wedged`、`r7s_keepawake`、`r7s_suspend_confirm`、`r7s_wifi_hold`、`r7s_net.status`、`r7s_last_reader` …（守护/选择器按**文件在不在**判断状态） |
| `/user/disablewifi.orig.20261018`、`/user/r7s_wifi_probe_orig/` | 补丁脚本的还原点 |
| `/user/ko_book_path.txt`、`ko_good.epub`、`ko_store_sample.epub` | 端口脚本要用 |
| `*.log`（运行日志） | **日志就是判据**（AGENTS.md §0） |

⚠️ 判定「谁在用」的方法：**在仓库里 grep 这个文件名**。
`build/r7s/` 下的脚本 = 会在设备上跑 ⇒ 不能删；
只在 `docs/`、`notes/` 里出现 = 只是文档 ⇒ 可删。

## 2. 可以清的

- **重复的大备份**：`overlay.bak.img.old`（512 MB）—— 先验 `overlay.bak.img`
  的 md5 等于 `overlay.bak.img.md5` 里的值，**对得上**才敢动 `.old`；
  `koreader.kobo.bak`（84 MB，kobo 包时代的树）。
- **一次性抓取**：`qpe5.strace`（40 MB）、`keyprobe3.log`、`r7s_capture.log`、
  `r7s_rtc_watch.log`、`ev0_*`、`br.trace`。
- **历史备份变体**：`.bak-*`、`.bak.*`、`.pre-*`、`.old.*`、`.orig.*`、
  `.v1state-*`（`.bak-pre*` 留 2 份，精确名 `.bak` 不动）。
- **早期脚本**：`r7sprobe*.sh`、`recon.sh`、`stage1.sh`、`r7sdeploy.sh`、
  `startqpe.new`、`startqpe_w51.sh`、`startqpe_wrap`。

## 3. 怎么做（**隔离，不是删除**）

`/user` 在同一个文件系统上 ⇒ `mv` 只是改名，**不释放空间**；
但它是**可回退**的：先隔离，确认设备没事再真正删。

```bash
# ① 隔离：mv 到一个带日期的目录
Q=/user/.trash-20261207
mkdir -p "$Q"
# 一行一个路径（设备按 80 列折行，长命令会被拆成两条 —— 见 T-48）
while read p; do [ -e "$p" ] && mv "$p" "$Q/"; done <<'EOF'
/user/overlay.bak.img.old
/user/koreader.kobo.bak
EOF

# ② 验设备没坏（只读）
python3 tools/r7s_install.py --host <IP> --check
#   ⇒ 期望 6 项全 ok：uid=0 / guard 在跑 / wlan0 有 IPv4 / 2323 在听 /
#      有默认路由 / 生效补丁集 == 期望

# ③ 确认无误后才真正删
rm -rf "$Q"
```

⚠️ **回退**：隔离错了就把文件 `mv` 回 `/user/`。

## 3.1 2026-12-07 实跑记录（148 项 / 650.3 MB 已删）

隔离区 `/user/.trash-20261207/` 已按上面的三步走完，**内容已真正删除**
（`rm -rf "$Q"/*` ＋ `rmdir "$Q"`；`rmdir` 成功本身就是「内容已清空」的证据）。

**删除前逐项核实过的东西**（这些**不在**隔离区里，所以删不掉任何回退路径）：

| 资产 | 实测 |
|---|---|
| `/opt/script/startqpe` | `781682c4…` = **引导壳 shim**（2026-12-08 两段式） |
| `/user/r7s_startqpe.sh` | `65cc24ff…` = **wrapper 本体**（开机逻辑都在这里） |
| `/opt/script/startqpe.bak` | `1287940f…` = **上一版 wrapper**（⚠️ **不是原厂件**：原厂脚本是 `/opt/script/startqpe_guowen_v6`，原地未动） |
| `/user/r7s_net_guard.sh` | 151821 B，可执行 |
| `/user/r7s_net_guard.sh.bak`（**精确名**） | 150667 B ⇒ 回滚看门狗的还原点 |
| `/user/r7s_net_rollback.sh` | 6007 B |
| `/user/overlay.bak.img` | 536870912 B，md5 与 `.md5` 边车一致（2026-12-08 已刷新为新布局的快照） |
| `/user/koreader/` | `git-rev` = v2026.07.1（隔离区那棵是**错架构 kobo 包**） |

**两个容易误判的名字**（都在隔离区里，但**都不是**回退点）：

- `startqpe.orig.20261018` ⇒ md5 `14f022a0…`，既不是现役 shim（`781682c4`）、
  也不是 wrapper（`65cc24ff`）、也不是原厂件（`d2d7e750`）⇒ 是更早的中间版本。
- `overlay.bak.img.old` ⇒ 2026-10-23 的旧快照；现役那份 md5 与边车一致。

**判定「删了会不会被谁用到」的两条机械判据**（比逐个人肉看可靠）：

```sh
# ① 有没有运行脚本引用隔离区？（扫全部 /user/*.sh + 引导脚本）
grep -l trash /user/*.sh /opt/script/startqpe 2>/dev/null     # 期望：空
# ② 隔离区里的每个名字，在 /user 顶层还有没有对应的活文件？
cd /user/.trash-20261207
for f in *; do [ -e "/user/$f" ] || echo "ONLY=$f"; done
#   ⇒ ONLY= 清单 = 「只在隔离区」的项，逐类看：日志/抓屏/strace/旧备份/废弃脚本
```

⚠️ **`rm -rf "$Q"/*` 不会删隐藏文件** ⇒ 若隔离区里有 `.xxx`，`rmdir` 会失败
（这是好事：它替你挡住了「以为删干净了其实没有」）。

**删除后的复核**（2026-12-08 实测）：

- `df -h /user`：已用 4.3 G → **3.7 G**，空闲 20.3 G → **20.9 G**
- `r7s_net.status`：`healthy carrier=1 kills=0 heals=0 mode=solo`
- guard 进程 3 个、KOReader 在跑、三个回退资产执行位完好
- `/user` 顶层 115 项（隔离目录已不存在）

清单与核实证据存档：`artifacts/device-tidy/2026-12-07-trash-contents.txt`。

## 4. 怎么不再堆积

装机器的剪枝现在管三种写法（`<file>.bak-pre*` / `.bak-*` / `.bak.*`），
每个文件只留最新 2 份；精确名 `<file>.bak` 不动（回滚看门狗要用）。
⇒ **以后跑一次装机就会顺手清一次**，不需要定期手工收拾。

## 相关

- 踩坑台账（剪枝写反、80 列折行、备份堆积）：[`docs/traps-and-pitfalls.md`](../traps-and-pitfalls.md)
- 设备事实与通道：[`docs/07-hardware/SPEC-device-facts.md`](../07-hardware/SPEC-device-facts.md)
- 装机器源码：`tools/r7s_install.py`（`prune_old_backups()` 与装机第 0 步）
