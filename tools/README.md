# tools/ — 脚本

> 可执行的辅助脚本。**不放文档**（文档去 `docs/`），**不放设备部署物**（那在 `build/r7s/`）。
>
> **一次性脚本在 `tools/archive/`**（勿用）—— 每个「为什么归档、谁取代了它」都写在
> `tools/archive/README.md` 里。本文件索引的是**活着的**工具。

## 设备通道

| 脚本 | 用途 |
|---|---|
| `r7s_cmd.py` | 在设备上跑 shell 脚本。**脚本走文件/ stdin，不经本地 shell 解释 quoting** —— 这是本项目反复踩坑后定下的规矩 |
| `r7s_find.py` | 按 MAC 找设备（`--no-sweep` 只查 ARP 缓存）。判断设备是否在线用它，**不要用 `nc -z`**（子网外会伪造握手） |
| `r7s_verify.py` | telnet 底层与文件推送（`push_file` 带 md5 校验）。地址解析：`R7S_HOST` → 否则按 MAC 查 ARP → 都失败就报错。**不再有"默认 50.8"这种静默回退** |
| `r7s_pull.py` | 精确拉回设备文件（带 md5 校验）—— **改 `/opt` 前先拉一份** |
| `r7s_extract.py` / `r7s_extract_kernel.py` | 从设备/镜像抽取文件 |
| `r7s_boot_sim.py` | 启动路径沙箱模拟：**9 场景**，安全断言 I1–I5 + 分发断言 D1–D3（弹框 / guard 模式 / 停在 KOReader）。**改了 wrapper 必须跑它**，且要用旧版对照确认断言真的会红 |

## 取证

| 脚本 | 用途 |
|---|---|
| `r7s_lwifi_cmds.py` | 从 `libwifi.so` 的 `.rodata` 打印命令表（拆链根因复核） |
| `r7s_disasm.py` | 反汇编辅助 |
| `r7s_ledger_analyze.py` | **账本分析器**：把 `/user/ko_submit.log` 拆成「谁发的闪、什么时候发的」。⚠️ **切「哪次开机」必须用 `--uptime <当前 /proc/uptime 秒数>`** —— 设备墙钟会跳，`epoch − up×1000` 聚类会切到**几天前**的那次开机（实测切错过一次，把旧版本行为当成了回归）；`up=` 是设备自己写的，可信。`--polish` 核对 polish 请求区域与实际帧是否吻合 |
| `r7s_watch_replay.py` | **ko-watch 判据离线重放**：用真机账本重建「进程停在 ioctl 里」的时间窗，在 3 秒采样网格上重放「旧判据 vs 联合判据（ioctl + 主循环心跳）」，并扫阈值。⚠️ 时间轴必须用 `up`（epoch 会跳，用 epoch 会把窗口拉长几十倍——踩过） |
| `r7s_shutdown_accept.py` | **关机终态验收器**：拉 `/user/ko_submit.log`（断电后唯一活下来的硬证据）判定「已关机」那一帧有没有上过面板。带 `tag=` 的 fb trace ⇒ 硬判据（存在性 / 整屏闪刷 / 断电前最后一帧 / 阶段1→终态间隔 ≈1 s）；**旧版 trace（无 tag）⇒ 只做「一致性检查」，分不出成败**（形状几乎一样）。`--before <epoch 秒>` 把窗口切到某次设备重启之前 |
| `r7s_evcap.lua` | **设备端事件捕获器**（推到设备跑）：抓 `/dev/input/event*` 的原始事件流，用来判定「驱动到底送不送 `EV_KEY` release」这类只有事件流能回答的问题 |
| `r7s_cut_watch.py` | 量「按下电源键 → PMIC 切电」的真实时延（Mac 侧测，**设备零改动**；锚点取设备 `/proc/uptime`，不用墙钟） |
| `r7s_shutdown_probe.lua` | **关机提示屏离线渲染探针**：不碰屏幕地把关机提示 widget 画一遍并导出 PNG，拉回 Mac 看（设备不在人跟前时的唯一验收路径） |
| `export_image.py` | **分区镜像导出器**：带逐块校验地拉分区镜像（朴素 64 MB FTP 拉取会静默损坏字节 ⇒ 必须分块 + 校验） |

## 设备端离线探针（**不用人到设备跟前就能验收 UI**）

> 2026-10-26 新增。起因：设备不在用户手边时，「屏上到底画没画出 K 和中文」
> 没法目视，而 **fb0 是恒零诱饵、面板读不回来** ⇒ 唯一能拿到的真值是**缓冲本身**。
> 这两个探针用**真实的 KOReader 模块**在设备上渲染/合并一次，把结果拉回 Mac 看。

| 探针 | 验什么 | 怎么用 |
|---|---|---|
| `r7s_lockscreen_probe.lua` | 锁屏 widget 画出来是什么样：K 的几何 + 「点击解锁」四个字 + 字体链路 | 推到设备 → `cd /user/koreader && ./luajit /tmp/r7s_lockscreen_probe.lua` → 产出 `/tmp/ko_lock.png` → 拉回 Mac 看 |
| `r7s_settings_probe.lua` | 「设置」页里那个条目**真的进去了吗**（不是孤儿）、反复开菜单会不会重复 | 同上（它 `dofile` 了 `patches/2-r7s-settings.lua` 再调 `MenuSorter:mergeAndSort`） |

**三个必须记住的坑**（不写下来下次一定再踩）：

1. **`require("ffi/loadlib")` 必须第一个 require** —— 它不返回模块，是**给 `ffi` 打补丁**的副作用模块
   （`ffi/mupdf.lua` 直接调 `ffi.loadlib(...)`）。顺序反了 ⇒ `attempt to call field 'loadlib' (a nil value)`。
2. **`document/canvascontext` 是单例** ⇒ 独立跑必须自己 `CanvasContext:init(device)`，
   否则 `fontlist` 里的 `CanvasContext:isKindle()` 是 nil。
3. **`BB.new(w, h, 第三参)` 的第三参是「缓冲区类型」不是颜色** ⇒ 传 `BB.COLOR_WHITE` 会报
   `unknown buffer type Color8(255)`；8 位灰度要用 `BB.TYPE_BB8`。

**安全前提**：两个探针都把 `package.loaded["device"]` 换成 **stub**
⇒ **不会 require 到真的 `device/r7s/device`** ⇒ **不会 open("/dev/disp")**、不会抢正在跑的
KOReader 的显示层。可以随时在设备上跑。

## 自检（改 guard/wrapper 前先跑）

| 脚本 | 覆盖 |
|---|---|
| `r7s_patch_logic_test.lua` | **残影补丁整体逻辑**离线测试（纯 Mac 端，`luajit tools/r7s_patch_logic_test.lua`）：用桩件替掉 KOReader 的 UIManager / blitbuffer、**原样加载补丁**，断言 ① close 后黑块被还原 ② 请求的是**普通 `ui`** 而不是 `flashui`（否则交互会被 GC16 闪堵死）③ 刷新区域 = 黑块的 UI 坐标 ④ 残墨抛光**延后**且**一次交互只一次** |
| `r7s_diff_test.lua` | **残影补丁差分算法**单元测试（纯 Mac 端，`luajit tools/r7s_diff_test.lua`）：**两套实现都测**（`ffi.C.memcmp` 指针路径 = 补丁默认，0.7 ms；字符串 fallback 路径，6.8 ms）；包围盒定位、单字节边界（首字节/末字节/中间）、UI 坐标反解、耗时测量。**上真机前先跑它** —— 算法错了会直接刷错区域 |
| `r7s_guard_check.sh` | guard 离线自检，**53 项**（含 v6.3 窄规则沙箱、85 分钟反例回归帧、源码一致性） |
| `r7s_apply_dryrun.py` | **装机器离线闸门**：造一棵最小 KOReader 树 → 实跑 `koreader-port/apply.sh` → 断言 9 个 userpatch、12 个端口模块、`isR7s` 声明、sunxi 闸门、`.r7sorig` 备份、以及**幂等**（跑两遍产物不变）。不用设备就能验装机器 |
| `r7s_wifi_probe_check.sh` | 探针沙箱自检，**33 项**（含"不许改名 / 不许动网卡 / 必须 ASCII"） |
| `r7s_kowatch_check.sh` | ko-watch 接线自检 |
| `r7s_chooser_check.sh` | 选择器自检 |
| `r7s_touch_filter_test.lua` | **触摸过滤器**离线单测（纯 Mac 端，`luajit tools/r7s_touch_filter_test.lua`）：嵌入真机抓到的失败事件流（伪双指，184 事件）+ 正常按压（23 事件）⇒ 断言「回写后恒为单指、正常按压**恒等变换**」。**改 `build/r7s/koreader-port/r7s-touch-filter.lua` 必须先跑它** |
| `r7s_port_logic_test.lua` | **端口层**离线单测（波形选择、灰块判定、EPDC 让路等待等） |
| `r7s_wave_logic_test.lua` | **e-ink 波形策略**离线单测（纯 Mac 端，`luajit tools/r7s_wave_logic_test.lua`，2026-11-24 新增，16 项）：桩件只替 KOReader 模块、**fb 补丁本体原样加载** ⇒ 断言 ① **残影账**的物理规则（初值保守 / GC16 后干净 / **CLEAR 写灰仍脏** / 写白清账 / 抗锯齿灰边不触发 / 1 阶只记黑）② 两个**端到端场景**：文件管理器挪选中项 ⇒ 判**不脏**（快档）、设置面板切 tab 且旧值压在灰药丸底下 ⇒ 判**脏**（复位档）。**改 `build/r7s/koreader-port/fb_sunxi.device.lua` 的波形/灰度路径必须先跑它** |
| `r7s_install.py` | **一键装机**：按 `build/r7s/manifest.tsv` 推文件 → 设备侧 `apply.sh` → 引导接管（`--takeover`）→ **逐项 md5 审计** → 自检报告。`--dry-run` 只出计划（**不需要设备在线**）；`--check` 只跑自检；`--takeover` 写 `/opt/script/startqpe`（**只写不重启**）。大文件（31 MB 字体）走 HTTP+wget，小文件走 telnet heredoc |
| `r7s_shell.py` | **通道抽象**：`run` / `push` / `pull` 两个动作，两个后端 —— `telnet`（改造过的设备）与 `http`（原厂设备：upload handler 的文件名注入 + 匿名 FTP）。两个后端的坑都收在这里，别再散装手拼 |
| `r7s_backup.py` | **装机前拍引导位快照**（`--host <IP> [--backend http]`）：**只读**，不改引导位。读 overlay 挂载 / 原厂引导文件（软链 → `startqpe_guowen_v6`）/ 当前引导位 / 回退位 / 分区表，把原厂那个 6 KB 引导文件拉到本地，写 `manifest.txt`（含实测 md5 + 可直接粘的恢复命令）。判据：`state: factory / modified / unknown`。**`--takeover` 之前跑一次，装完再跑一次做对比** |
| `r7s_install_test.py` | **装机器**离线单测（纯 Mac 端，`python3 tools/r7s_install_test.py`）：清单解析（**7 列的补丁行**、TSV 表头行）、行分类（file/fonts/stage/marker/manual）、md5 期望（接线后的 reader.lua 有自己的期望值）、干跑**不需要设备在线** |
| `r7s_reader_wiring_test.lua` | **选择器接线**离线单测（纯 Mac 端，`luajit tools/r7s_reader_wiring_test.lua`）：跑 `build/r7s/koreader-port/r7s-reader-wiring.lua` 打到一个假 reader.lua 上 ⇒ 断言 ① 打完带标记、**原锚点都还在** ② **幂等**（第二遍逐字节不变）③ 锚点缺失/重复 ⇒ **报错且不写文件**、不留 `.tmp` ④ 打完的结果与**设备当前那份**（md5 `adc3e7c6`）**字节一致** |
| `r7s_input_dev_test.lua` | **输入节点反查**离线单测（纯 Mac 端，`luajit tools/r7s_input_dev_test.lua`）：喂假的 `/proc/bus/input/devices` 文本 ⇒ 断言 ① 按 `Name=` 反查到正确 eventN ② **事件号变了也能对上**（本次改动的核心）③ 名字不认识 ⇒ 按 `EV_ABS` 能力兜底 + 告警 ④ 有别的同类设备 ⇒ 告警 ⑤ 反查不到 ⇒ 兜底路径 + 告警 |
| `r7s_progress_gate.py` | **PROGRESS.md 格式闸门**（本项目真源，随仓库走；`progressing` skill 里有一份等价副本）：单行 ≤ 256 字符、每条目有 `Done when:`/`Awaiting:`/`Restart:`、指针路径真实存在、段容量上限（Open 15 / Verify 10 / Paused 10）、总量上限。**每次写完 `PROGRESS.md` 都要跑** |

## 维护流程（固化后的「怎么干活」）

| 脚本 | 用途 |
|---|---|
| `r7s_update.py` | **三条维护流程的统一入口**（2026-12-06 新增）：`gates` 跑七道离线闸门（脚本语法 / 移植干跑 / 基线漂移 / 基线单测 / 引导链模拟 / 发布审计 / 台账格式）；`koreader-upgrade` 升上游 KOReader 基线（查官方 sha256 → 改 `baselines.tsv` + `make-dist.sh` → 重打包 → 干跑）；`plugin-release` 备插件发版物（spec → 打包 → 生成 `.sha256` 边车）；`publish` 发布公开仓；`status` 看三条基线。**离线、不碰设备、不重启**。配套流程文档在 `docs/runbooks/` |

## 部署

| 脚本 | 用途 |
|---|---|
| `r7s_deploy_guard.py` | **一键部署 guard**：推送 → 设备 `sh -n` → 按 md5 命名备份 → 原子替换（失败回滚）→ TERM 重启 → 校验 md5 |
| `r7s_docs_rename.py` | **改文档文件名用这个**：显式映射表 + `git mv` + 全仓引用改写。改完跑断链检查 |
| `r7s_linkcheck.py` | **断链检查**：扫 Markdown 链接与反引号里的仓库路径。批量 `git mv` 之后**必须跑它** —— 目录深度一变，文件里的相对链接（`../../AGENTS.md` 这类）会静默断掉。`docs/handoff/` 里的悬空引用算「历史时间切片」，不判失败；退出码 1 = 有真断链 |

## 环境陷阱（这个沙箱里）

- `grep` 是 **toybox 0.8.13**：不支持 `\s`、`\+`；`\|` 在 `-E` 下也不生效
  ⇒ 多模式检索用 `grep -E` 或 Grep 工具，**别把"grep 返回 0"当成"不存在"**。
- `nc -z` 对**子网外**主机会伪造握手 ⇒ 判断设备在线用 `r7s_find.py`。
- 设备侧 `/bin/sh` 是 **busybox ash**：没有 `?:` 三元运算符。
