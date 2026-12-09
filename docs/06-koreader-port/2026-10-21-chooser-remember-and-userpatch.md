# 「记住上次选择」+ 选择器用 userpatch 接线

**日期**：2026-10-21 ｜ **状态**：已实现、离线自检 34 项全过、**未部署** ｜ **待办**：真机走完 §6 的 4 步

> 用户诉求：「开机选 reader、记住上一次选择」。本文件是该诉求的实现记录与判据。
> 台账条目见 `PROGRESS.md` 的 `## Open`。

---

## 1. 「记住」与「开关」是两个文件，不是两个开关

| 文件 | 角色 | 取值 |
|---|---|---|
| `/user/r7s_chooser_on`（marker） | **开关**：要不要有选择器 | 存在 = 有 |
| `/user/r7s_last_reader` | **值**：上次选了什么 | `koreader` / `factory` |

⇒ 「每次都问」与「记住」成为**同一个开关的两档**，而不是两个互相打架的开关。
⇒ **恢复「每次都问」只需一条 telnet 命令**：`rm -f /user/r7s_last_reader`（不动 marker）。

### 四种组合

| marker | `r7s_last_reader` | 行为 |
|---|---|---|
| 有 | 无 | **弹框**（走 chooser） |
| 有 | `koreader` | 直接进 KOReader（**不带** `--r7s-chooser`） |
| 有 | `factory` | 直接进原厂 |
| 无 | — | 原厂 |

## 2. 两条计数纪律

1. **超时不被记住**：超时 = 没人做选择，不该把「没做过的决定」继承给下一次无人值守开机 ⇒ 超时路径**不写** `r7s_last_reader`。
2. **主动选原厂要清 attempt 计数**：否则「连选三次原厂」这种正常使用会触发熔断、删掉 marker ⇒ 与 R4 是同一类退化（见 `docs/06-koreader-port/2026-10-19-selector-redirect-options.md`）。

## 3. guard 模式跟着「记住的选择」走

- 只有 `koreader` 才用 `--no-qpe`（Qtopia 整场不起）。
- **弹框那条路必须留 `--expect-qpe`** —— 弹框期间 Qtopia 还没起来，guard 抢链路正是 Qtopia 回头拆链的起因（`AGENTS.md` §0.2）。

## 4. 用官方 userpatch 接线，不改 `reader.lua`

接线件：`build/r7s/koreader-port/r7s-chooser-patch.lua` → 装成 `patches/2-r7s-chooser.lua`（`apply.sh` 已含）。
（**2026-10-23 订正**：原写 `data/patches/...` 是错的 —— 目录是 `<安装目录>/patches/`，见 `docs/handoff/2026-10-23-ko-reader-network-backend-and-patch-path-correction.md` §2.1。）

**为什么不动 `reader.lua`**：它是唯一「改坏就起不来」的文件（`AGENTS.md` §3.4）。userpatch 的爆炸半径小得多 ——

- `reader.lua` 与厂商版**逐字节相同**；
- 删掉一个文件即**完整回退**；
- 失败被 userpatch 自带的 `pcall` 兜住。

**选 late 优先级（`reader.lua:190`）的三个理由**（已核对）：① `Device:init()` 已跑（屏与触摸管线在）；② `UIManager` 已就绪；③ 应用尚未启动。
并已确认 `UIManager:runOnce` 结束会把 `_exit_code` 置回 `nil` ⇒ 后续 `UIManager:run()` 不受影响。

## 5. 启动模拟器扩到 9 场景，抓到一处**既有**潜伏 bug

工具：`tools/r7s_boot_sim.py`（把 wrapper 原文改写进沙箱真跑，不建模）。

- **原版只有 6 个场景，且完全不认识 `r7s_last_reader`** ⇒ 6/6 全绿是**假绿**。
- 现为 **9 个场景**，断言分两类：
  - **I1–I5 安全断言**（telnetd 最早、无 `wlan0 down`/`rmmod`、工厂交接后于 telnetd）；
  - **D1–D3 分发断言**（是否弹框 / guard 模式 / 是否停在 KOReader）。
- **两类必须分别判红绿** —— 只看安全断言时，一个「完全忽略 `last_reader` 的 wrapper」也能全过。

### 5.1 模拟器抓到的既有 bug（不是新功能缺失）

照**旧版** wrapper 跑新模拟器 = **5/9，4 条失败**。旧代码：

```sh
if [ -f r7s_chooser_on ]; then GUARD_MODE=--no-qpe
```

⇒ 在**要弹框**那条路也传 `--no-qpe` ⇒ guard 在 Qtopia 尚未起来时就抢下链路，之后 Qtopia 起来会拆链 —— 正是 `AGENTS.md` §0.2 那条让 telnet 断过 3 次的 R2 模式争抢。
**已修**：只有「记住的是 `koreader`」才 `--no-qpe`。

### 5.2 顺带修正 I6 的误报

`mark_ok()` 已会清 KO 计数，且 `koreader-launch.sh` 还有 `KO_WATCH_GRACE=180s` 宽限期兜底 ⇒ 「停在 KOReader 时计数仍为 2」是**设计**（启动即清等于每次开机都赦免，熔断永不生效），**不该报 WARN**。

## 6. 待验证（设备在线，4 步）

1. 推 `r7s-chooser.lua` + patch（`apply.sh` 已含）。
2. 手动跑一次 `koreader-launch.sh --r7s-chooser`，验 userpatch 路径能出框。
3. 选一次，看 `/user/r7s_last_reader` 是否落盘。
4. 再选一次，验「记住」生效。

## 7. 相关

- 选择器总体设计与闸门：`docs/06-koreader-port/2026-10-19-selector-redirect-options.md`
- A/B 两条运行路径、grab 约束：`docs/plans/2026-10-18-boot-sequence-wifi-takeover-spec.md` §10 / §11
- 设备事实：`docs/07-hardware/SPEC-device-facts.md`
