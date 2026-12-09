# 原厂锁屏能力能否摘出 + 双 reader 的事件归属

**日期**：2026-10-21 ｜ **状态**：离线取证完成，未上真机 ｜ **设备**：本次会话离线（`r7s_find.py` rc=1）

> 两个问题：
> ① **原厂 Qtopia 的锁屏 / 锁按键能力，能摘出来给 KOReader 用吗？**
> ② **KOReader exit 后回 Qtopia，若 Qtopia 里再加"进入 KOReader"的入口，两套 reader 会不会抢事件？**
> ③ （附带）之前测试为什么要**冻 qpe + grab**，KOReader 退出后触屏事件会回放到 Qtopia？

---

## 0. 三句话结论

1. **锁屏能力「摘不出来」** —— 原厂那套锁屏是 **Qtopia 进程内的 Qt widget + 一段共享脚本**，
   不是可调用的接口；而且它的内核落点（`inputlock`）**在本机内核里不存在**。
2. **但「锁屏」这个效果不需要摘** —— KOReader 侧本来就有更干净的等价物
   （KOReader 的 screensaver + 手势锁），缺的只是**派发没接上**（见前一份文档）。
3. **抢事件的问题比你想的更小** —— 关键事实是：**原厂入口是 `QProcess::start(koreader.sh)`，
   qpe 是父进程、KOReader 是子进程** ⇒ **同一时刻只有一方持有输入 fd，不存在"两套 reader 同时读"**。
   你记忆里的"冻 qpe + grab"是**开发手测路径（B）**的做法，不是原厂入口路径的固有问题。

---

## 1. 原厂锁屏：为什么摘不出来

### 1.1 原厂锁屏的三个组成部分

| # | 组成 | 位置 | 能不能给 KOReader 用 |
|---|---|---|---|
| 1 | **锁屏 UI**（锁键盘 / 隐藏 taskbar） | `bookreader` 进程内的 Qt widget：`showLockKeypad()` / `hideLockKeypad()` / `screenLockHidded()` | ❌ 是 Qtopia 进程内的 widget，**没有跨进程接口**；`bookreader` 还依赖 `libeinkkoreader.so` 等一整套 Qtopia 栈 |
| 2 | **锁屏应用** | `zlsapplnk.conf` 的 `autolockscreen`（`plugins/application/libautolockscreen.so`） | ❌ 是 Qt 插件，**靠 QPluginManager 加载**，只能在 Qtopia 内跑 |
| 3 | **输入锁**（真正的"锁按键"） | `/proc/sys/inputlock` 或 `/sys/kernel/zlsobject/inputlock` + `/tmp/keypadlocked` 标记 | ❌ **本机内核里没有**（见 1.2） |

### 1.2 决定性一条：`inputlock` 在本机内核里**不存在**

**证据 A — 内核符号表**（`build/r7s/kernel/kallsyms.txt`，94 194 行，
经抽样确认表是完整的：含 `pmu1736_*`、`disp_write` 等本机专有符号）：

```bash
grep -icE "input_lock|inputlock|keypadlock" build/r7s/kernel/kallsyms.txt
→ 0
```

全表没有任何 `input_lock` 符号，也没有 `zlsobject` 相关导出。

**证据 B — 内核镜像的字符串**（`build/r7s/kernel/zImage.bin`）。
sysctl 的**名字必然以字符串形式存在于内核里**，所以这一条比符号表更直接：

```bash
strings -a build/r7s/kernel/zImage.bin | grep -icE "inputlock|keypadlock"
→ 0
```

**正对照**（证明检索方法有效、不是"压缩镜像里啥都搜不到"）：

```bash
strings -a build/r7s/kernel/zImage.bin | grep -xE "autosleep|power|hz|tainted"
→ autosleep      ← 与 SPEC §5.9 记录的 /sys/power/autosleep = off 吻合
```

**排除误判**：zImage 里确实有 `Keypad` 字样，但那是
**HID usage 名**（`Pointer` / `Joystick` / `Gamepad` / `Keypad` 那一组）和
**GPIO matrix keypad 驱动**（`GPIO Matrix Keypad Driver: Start keypad matrix for ...`），
与原厂那个 `inputlock` 无关。

而 `/sys/kernel/zlsobject/` 在本机**整体不存在**
（`docs/07-hardware/SPEC-device-facts.md:218` 记：`/sys/kernel/zlsobject/backlight` **不存在**）。

⇒ 那段 `disable_inputlock()` 是**跨型号共享的厂商脚本 boilerplate**，不是本机专用逻辑：
同一份 `startqpe_guowen_v6` 里还留着 `jz4740_udc`（捷阳科芯片的 USB device），
而本机是 Allwinner B300 ⇒ **这段脚本是从别的型号抄来的**。

⇒ **结论：原厂"锁按键"在这台机器上是空操作。**
   （它开机时被调用一次 → 两个路径都不存在 → 什么都不做。）

### 1.3 那原厂锁屏在本机到底靠什么？

从已归档的证据看，原厂锁屏/睡眠的**实际落点**是：

```
电源键 → (PMU/硬件层判定) → Qtopia 事件 → Qt widget 显示锁屏
      → 原厂睡眠链：gotosleep_suspend → disconnect_wifi → alarm_suspend
```

⇒ 锁屏 **UI 部分**在 Qtopia 进程内（摘不出来），
**睡眠部分**靠原厂自己的脚本链（见 3.2，会拆网卡）。

### 1.4 那"锁屏"这个效果，KOReader 侧怎么做才不踩坑

**不要摘原厂的，做 KOReader 自己的** —— 它已经有等价物，而且更可控：

| 需求 | KOReader 侧现成机制 | 需要动的地方 |
|---|---|---|
| 按电源键 → 灭屏/显示提示 | `Screensaver:show()` | ① 注册 `PowerPress` handler（派发，见前一份文档）② `supportsScreensaver = yes`（出菜单）③ `screensaver_type` 不留在 `disable` |
| 醒来要手势/密码才能进 | `ScreenSaverLockWidget`（`screensaver_delay = "gesture"`）| 同上，配置项已有 |
| 真睡眠 | `canSuspend` + `Device:suspend()` | ⚠️ **建议不做**，见 3.2 |

⚠️ 特别提醒：**KOReader 的"锁"只是 UI 层的遮罩，不是内核级的输入锁。**
   屏保状态下触摸仍会进 KOReader 自己的事件队列（用于解锁手势），这是设计如此。

---

## 2. 抢事件：你的担心是对的，但**原厂入口路径下不会发生**

### 2.1 决定性事实：原厂入口是父子关系，不是并排

`docs/06-koreader-port/2026-10-21-stock-entry-chain-proven-offline.md` §1.2 已实证：

```
libkoreader.so  ──QProcess::start()──▶  /opt/script/koreader.sh  ──▶  luajit reader.lua
```

`QProcess::start()` ⇒ **qpe 是父进程，KOReader 是子进程**。
文档 §7 的结论原文：

> 「真正难点是让 qpe 让出 fb/disp 并保证回程」→ ✅ **不变，且仍是真正的难点**：
> `QProcess::start(koreader.sh)` 意味着 **qpe 是父、KOReader 是子**，
> KOReader 退出后 qpe 继续 —— **这正是我们想要的回程语义**，
> **不需要 `exec` 也不需要 SIGCONT/SIGSTOP**。

⇒ **KOReader 退出 → qpe 继续（回程自动发生）**，且**KOReader 进程活着的时候，
qpe 并没有"同时在读"输入 —— 它在等子进程**（`readStandardOutput()` / `finished()`）。

### 2.2 但显示层是真的会冲突 —— 这才是"让出 fb/disp"的难点

我们的端口用 `ffi/framebuffer_sunxi`（`device-r7s.lua:222`），它**继承 `framebuffer_ion` 的图层**：

- `framebuffer_ion.lua:144` → `layer.layer_id = 1`
- `framebuffer_sunxi.lua:337-338` → `self.update.layer_num = 1` / `self.update.lyr_cfg2 = self.layer`

⇒ **KOReader 占着 disp 的 layer 1**；qpe 家族也持有 `/dev/disp` 的图层
（`docs/07-hardware/SPEC-device-facts.md:161`：「Qtopia：`/dev/disp` 的图层（ION buffer）」）。

⇒ **显示是独占的**，两套 UI 不能同时在上面画。
KOReader 退出时 `Device:exit()` → `self.screen:close()`
（`generic/device.lua:670`）→ `framebuffer_ion:close()` 关 fd、`ION_IOC_FREE` 释放缓冲
⇒ **图层被交还**（前提是进程正常退出；**卡在 D 状态时永不释放**，这正是 ko-watch 的存在理由）。

⚠️ 副作用（`docs/06-koreader-port/2026-10-20-koreader-entry-in-stock-os.md` §7.6）：
**回到原厂后可能只刷脏区** —— qpe 不知道屏幕被 KOReader 改过 ⇒ 可能留残影。**未验**。

### 2.3 输入：谁在读 event3

| 节点 | 原厂持有者 | KOReader |
|---|---|---|
| `event3`（触摸 goodix-ts） | qpe / bookreader / quicklauncher | `device-r7s.lua:216` `touch_dev` |
| `event0`（电源键 pmu1736-powerkey） | qpe | `device-r7s.lua:217` `power_dev` |
| `event2`（侧键 mygpio-keys） | qpe | `device-r7s.lua:218` `keys_dev` |

⇒ **两边都 open 着同一个 evdev 节点 ⇒ 事件是"广播"给所有客户端的，不是排他的。**
这正是你记忆里的问题根源。

---

## 3. 你记忆里的"冻 qpe + grab"：**那是 B 路径，不是原厂入口路径**

### 3.1 两条路径的本质区别

`docs/plans/2026-10-18-boot-sequence-wifi-takeover-spec.md` §11 的 A/B 矩阵：

| | **A 产品路径** | **B 开发手测路径** | **原厂入口路径（新）** |
|---|---|---|---|
| 引导 | 我们的 wrapper `--no-qpe` | 原厂 | 原厂 |
| Qtopia | **全程不启动** | 开机即起，一直驻留 | 一直驻留，**KOReader 是它的子进程** |
| 输入设备 | 只有 KOReader 在读 | **qpe 与 KOReader 同时读** ⇒ 积压/重放的前提成立 | 同 B，但 KOReader 活着时 qpe 在等子进程 |
| 重放风险 | **不存在** | **存在** | **存在**（qpe 一直持 fd） |
| 需要 grab？ | 不需要（无第二个读者） | **需要**（否则冻结期间的触摸解冻后重放） | **看 KOReader 退出那一刻** |

### 3.2 为什么"冻结期间按了会重放"

`docs/07-hardware/SPEC-device-facts.md` §7.2（**已实测**）：

> 停的是**进程**，不是内核的输入队列。冻结期间触摸照样被写进该客户端的 evdev ring buffer，
> `SIGCONT` 后一次性排空 backlog ⇒ **冻结期间点几下，解冻后就重放几下**。
> 已实测：冻结窗口内 9 次按下（18 条 `BTN_TOUCH`），`SIGCONT` 后屏上**依次响应了这几下**。

⇒ **你的记忆完全正确**：冻 qpe 后 KOReader 退出，`SIGCONT` 回原厂时，
冻结期间的触摸会**在原厂界面上重放一遍**。

### 3.3 但在"原厂入口"路径下，这个问题的解法比 B 路径干净得多

**因为 KOReader 退出 ⇒ qpe 继续（父进程语义），不需要 SIGCONT**：

- B 路径需要 `SIGSTOP qpe` → KOReader 退出 → `SIGCONT qpe` ⇒ **解冻那一刻重放**。
- 原厂入口路径：qpe 从没被冻过（它在 `waitpid` 子进程）⇒ **没有"解冻"这个时刻**
  ⇒ **冻结窗口的重放问题天然消失**。

⚠️ **但仍有一个真实的残留风险**：KOReader 跑着的那段时间，
qpe **仍然 open 着 event3** ⇒ 触摸事件**同时**被 KOReader 和 qpe 收到。
这意味着：

- 用户在 KOReader 界面上滑动 → **原厂界面也"跟着滑"**（qpe 收到了但窗口不可见，可能无感）
- 用户退出 KOReader → **qpe 的 ring buffer 里堆了这段时间的触摸** ⇒ 退出瞬间原厂界面**动一下**

⇒ **这正是 grab 唯一真正必要的场合**：原厂入口路径下，**KOReader 运行期间必须 grab**，
才能让 qpe 收不到事件、退出时不重放。

### 3.4 grab 的开关已经就绪，而且**默认是关的** —— 这里必须改

`build/r7s/koreader-launch.sh:88-99`（三档开关）：

| 条件 | 结果 |
|---|---|
| `KO_DONT_GRAB_INPUT` 非空 | off |
| `R7S_GRAB_INPUT=1` | **on** |
| `/user/r7s_grab_input` 存在 | **on** |
| 都没有 | **off（默认）** |

⚠️ **默认关的理由是「产品路径 `--no-qpe` 下没有第二个读者」**（脚本注释原文）。
   **一旦走原厂入口路径，这个前提不成立 ⇒ 那条路径必须显式开 grab。**
   ⇒ 实现上**不要改默认值**（A 路径 `--no-qpe` 下 grab 无收益、只有 D 状态风险），
   而是**让原厂入口那条路显式设 `R7S_GRAB_INPUT=1`**（或放 `/user/r7s_grab_input` 标记）。
   ⚠️ 这也符合 `AGENTS.md` §3.4 的纪律：按路径区分，不搞全局默认。

⚠️ 另外：上游 KOReader 自己的 `koreader.sh` 在**杀掉 Nickel 之后**才设
`KO_DONT_GRAB_INPUT="true"`（`build/r7s/dist/koreader/koreader.sh:236-238`），
理由是"我们不需要 grab 输入设备"。**对 Kobo 成立，对我们不成立** ——
我们不杀 Qtopia，qpe 一直在 ⇒ **必须 grab**。
⇒ 若我们让原厂 `koreader.sh` 转调我们的 `koreader-launch.sh`，
**绝不能沿用上游那句 `KO_DONT_GRAB_INPUT=true`**。

⚠️ grab 的代价（D 状态）：`docs/07-hardware/SPEC-device-facts.md` §10.2 第 4 条 ——
**D 状态下 grab 永不释放**（fd 关不掉），触摸全死，只能 `reboot -f`。
⇒ 这正是默认关 grab 的**唯一**理由，也是它必须与 ko-watch 一起上线的理由。

### 3.5 grab 的副作用（要提前知道）

- **按节点抓，不是只抓 event3**（C 层对每个 open 到的节点都 grab）
  ⇒ 开了之后 **event0（电源键）和 event2（侧键）也只有 KOReader 收得到**
  ⇒ **qpe 收不到电源键** ⇒ 原厂的"按电源键息屏/睡眠"在 KOReader 运行期间失效。
  （spec §10.2 第 1 条：**别把它当 bug 查**。）
- **长按断电是否仍有效取决于 PMIC 是否硬件级，本机未验证**（SPEC §7.3）
  ⇒ ⚠️ **这是安全相关的**：长按 ≥6 秒断电是设备失联时唯一的物理出口（AGENTS.md §0.1）。
  ⇒ **grab 开着的时候，长按断电的有效性必须在真机上验一次。**

---

## 4. 「原厂入口 + KOReader exit 回原厂」的完整输入归属表

| 时刻 | event0 电源键 | event2 侧键 | event3 触摸 | 谁能收到 |
|---|---|---|---|---|
| Qtopia 前台 | qpe | qpe | qpe | 只有 qpe |
| **KOReader 运行中（grab on）** | **KOReader** | **KOReader** | **KOReader** | 只有 KOReader（qpe 被排除） |
| KOReader 运行中（grab off） | KOReader + qpe | KOReader + qpe | KOReader + qpe | **两边都收 ⇒ 退出瞬间可能重放** |
| KOReader 退出后 | qpe | qpe | qpe | 只有 qpe（fd 随进程退出而关闭） |

⇒ **单实例 + grab on ⇒ 任何时刻输入只有一个主人 ⇒ 没有"抢"。**
⇒ KOReader 的 fd 在进程退出时关闭 ⇒ **grab 自动释放**（spec §10.2 第 4 条）

---

## 5. 结论与建议

### 5.1 原厂锁屏：**不摘，自己做**

- 锁屏 UI 在 Qtopia 进程内（Qt widget / Qt 插件），**无跨进程接口**；
- 锁按键的内核落点 `inputlock` **本机内核不存在**（kallsyms 命中 0）⇒ 原本厂锁屏
  在这台机器上**本来就没有真正的输入锁**；
- ⇒ 正确做法是**用 KOReader 自己的 screensaver + 手势锁**，
  把缺的那一环（派发）补上，而不是移植原厂那套。

### 5.2 抢事件：**原厂入口路径下不存在，前提是 grab 开**

- `QProcess::start()` ⇒ **父子关系** ⇒ 同一时刻一个读者；
- **回程不需要 SIGCONT** ⇒ 不存在"解冻重放"；
- 但 KOReader 运行期间 qpe 仍持有 fd ⇒ **必须 grab**，否则退出瞬间原厂界面会被"动一下"；
- ⇒ **`koreader-launch.sh` 的 grab 默认值要从 off 改成 on（或由入口路径显式设 `R7S_GRAB_INPUT=1`）**。

### 5.3 顺带修正一处：`always` 模式与本问题的关系

`/user/r7s_keepawake` = `always`/`ac` 会让**原厂**电源键也不锁屏
（`docs/07-hardware/SPEC-device-facts.md:127`）。
但**这与 KOReader 侧的派发缺口无关** —— 后者是代码问题，与 keepawake 无关。

---

## 6. 待验项（按优先级，都要设备在线）

| # | 验什么 | 怎么验 | 风险 |
|---|---|---|---|
| 1 | **长按断电在 grab on 时是否仍有效** | 开 grab → 长按 ≥6 秒 → 看是否出现关机充电界面 | ⚠️ **最高优先级**（安全出口）；失败则 grab 方案要改设计 |
| 2 | KOReader 运行期间 qpe 是否真的收不到事件 | `evgrab.lua /dev/input/event3 0` 看是否 `EBUSY`；或开 grab 后在原厂界面滑动，看是否无反应 | 低 |
| 3 | KOReader 退出后原厂界面是否被"动一下" | grab off 时对比 on | 低 |
| 4 | 退出后原厂界面是否留残影 | 人眼（§7.6 未验项） | 低 |
| 5 | `inputlock` 在本机是否真的不存在 | `ls /proc/sys/inputlock /sys/kernel/zlsobject/inputlock 2>&1` + `grep input_lock /proc/kallsyms` | 无（只读） |

---

## 7. 相关文件索引

- 原厂入口链（父子关系实证）：
  `docs/06-koreader-port/2026-10-21-stock-entry-chain-proven-offline.md` §1.2、§7
- grab 三档开关与五条约束：`build/r7s/koreader-launch.sh:69-103`、
  `docs/plans/2026-10-18-boot-sequence-wifi-takeover-spec.md` §10
- A/B 路径矩阵：`docs/plans/2026-10-18-boot-sequence-wifi-takeover-spec.md` §11
- evdev 回放实测：`docs/07-hardware/SPEC-device-facts.md` §7.2
- 图层与显示独占：`docs/07-hardware/SPEC-device-facts.md` §6.2、
  `build/r7s/dist/koreader/ffi/framebuffer_ion.lua:144`、
  `build/r7s/dist/koreader/ffi/framebuffer_sunxi.lua:337-338`
- 电源键/锁屏根因（上一份）：
  `docs/06-koreader-port/2026-10-21-power-key-and-lock-screen-rootcause.md`
- 内核符号表：`build/r7s/kernel/kallsyms.txt`
