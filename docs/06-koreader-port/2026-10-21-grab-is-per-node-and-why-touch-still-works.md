# grab 到底抓了哪些节点？为什么 grab 没开屏幕点击还有效

**日期**：2026-10-21 ｜ **状态**：离线取证完成（上游源码 + 我们设备上的 .so 反汇编双向验证）｜ **设备**：本次会话离线

> 用户的质疑：**「现在 grab 没开，屏幕点击还有效。之前记得说 grab 屏幕 event3？所以不影响电源键。」**
> 结论：**记忆基本正确，但仓库里那几条相关表述把两件事混成了一件。**
> ① **grab 确实是"按节点"的**——但不是"只抓 event3"，而是"**抓你 open 的每一个节点**"。
> ② **grab 没开时，触摸当然有效**——因为根本没人在抓。
> ③ **真正的关键**：仓库里那句「开了之后 event0/event2 也归 KOReader」**是准确的**，
>    但它描述的是**开了 grab 之后**；现在 grab 是**默认关**的，所以**电源键不受影响**。

---

## 0. 一张表说清

| | grab **关**（现在的默认） | grab **开** |
|---|---|---|
| 触摸 event3 | KOReader 收；**qpe 也收**（广播给所有客户端） | **只有 KOReader 收**（qpe 被饿死） |
| 电源键 event0 | KOReader 收；**qpe 也收** | **只有 KOReader 收**（qpe 收不到） |
| 侧键 event2 | KOReader 收；**qpe 也收** | **只有 KOReader 收** |
| 「屏幕点击还有效」 | ✅ 有效（且两边都动） | ✅ 有效（且只有 KOReader 动） |
| 「原厂电源键还有效」 | ✅ 有效 | ❌ **原厂收不到**（KOReader 侧又有独立的派发缺口，见另一份文档） |

⇒ **用户看到的现象（grab 没开、点击有效）与机制完全自洽，没有任何矛盾。**

---

## 1. 事实核对：grab 是「按你 open 的节点」抓，不是「只抓 event3」

### 1.1 上游源码（koreader-base `input/input.c`，`openInputDevice`）

```c
inputfds[fd_idx] = open(inputdevice, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
if (inputfds[fd_idx] != -1) {
    if (ko_dont_grab_input == NULL) {
        ioctl(inputfds[fd_idx], EVIOCGRAB, 1);
    }
```

`fdopen`（`openInputFD`）同理：

```c
const char* restrict ko_dont_grab_input = getenv("KO_DONT_GRAB_INPUT");
if (ko_dont_grab_input == NULL) {
    ioctl(fd, EVIOCGRAB, 1);
}
```

**没有任何按路径 / 设备名 / 能力的筛选**：
- 唯一的路径判断是 `if (!strcmp("fake_events", inputdevice))` —— 那是 Kindle 电源条与 Kobo USB 事件的**伪事件管道**，不是 evdev，本来就不该抓；
- 没有查 `EVIOCGBIT` / `EVIOCGABS`，没有看设备名，没有看路径前缀。

⇒ **对每一个 `input.open()` 打开的普通 evdev 节点都尝试 grab。**

### 1.2 我们设备上的 `.so` 反汇编（双向印证）

`build/r7s/dist/koreader/libs/libkoreader-input.so`（ARM Thumb，已 strip），
用 capstone 反汇编 `.text`（0xd7c, 0x13fc 字节），全部 `EVIOCGRAB` 构造点：

| 地址 | 形式 | r2（grab 参数） | 含义 |
|---|---|---|---|
| `0x0f8c` | `movw/movt r1,#0x40044590` | `r2 = r5`（**运行时值**） | `closeInputDevice` 路径的 ungrab |
| `0x13c0` | 同上 | `r2 = 0` | **ungrab**（释放） |
| `0x17b4` | 同上 | `r2 = 0` | **ungrab**（释放） |
| `0x1912` | 同上 | **`r2 = 1`**（`movs r2,#1`） | **grab** —— `fdopen` 路径 |
| `0x2094` | 同上 | **`r2 = 1`**（`movs r2,#1`） | **grab** —— `open()` 路径 |

**常量核对**（这一步我自己一开始算错过，值得留档）：

```
ARM 的 asm-generic _IOC 布局是  dir<<30 | type<<8 | nr | size<<16
_IOW('E', 0x90, int) = 0x40044590        ← 与二进制里的值一致 ✓
（x86 布局会算成 0x40459004 —— 那是错的那一个）
```

`evgrab.lua:34` 用的正是 `0x40044590` ⇒ **我们的探针和上游用的同一个号**。

### 1.3 我们的端口 open 了哪三个节点

`build/r7s/koreader-port/device-r7s.lua:304-306`：

```lua
self.input:open(self.touch_dev)   -- /dev/input/event3  (goodix-ts, 触摸)
self.input:open(self.power_dev)   -- /dev/input/event0  (pmu1736-powerkey, 电源键)
self.input:open(self.keys_dev)    -- /dev/input/event2  (mygpio-keys, 侧键)
```

⇒ **三个都是真实 evdev 节点 ⇒ 三个都会被 grab。**
⇒ **没有"只抓 event3"这回事**；也**没有"能只抓 event3"的开关**（上游层面）。

---

## 2. 那为什么现在「grab 没开，点击还有效」？

因为 **grab 现在是默认关的**，而关的机制是**环境变量**：

- 上游：`if (ko_dont_grab_input == NULL) { ioctl(fd, EVIOCGRAB, 1); }`
  ⇒ **变量只要存在（哪怕是空串）就跳过 grab**；
- 我们的 `koreader-launch.sh:88-99` 三档开关的默认分支：
  ```sh
  else
      grab=off; grab_why="default"
      export KO_DONT_GRAB_INPUT=true
  fi
  ```
  ⇒ 默认就设了 `KO_DONT_GRAB_INPUT=true` ⇒ **上游那个 `ioctl(EVIOCGRAB,1)` 根本不执行**。

⇒ 所以：
- **触摸有效**（本来就没人抓，事件广播给所有客户端，KOReader 正常收）；
- **电源键也不受 grab 影响**（同样没被抓）；
- **但代价是**：qpe 也在收同样的事件 ⇒ 退出 KOReader 时原厂界面可能被"动一下"（这才是需要 grab 的原因）。

---

## 3. 订正：仓库里几处表述需要改口径

以下四处**结论是对的**（都说了"开了 grab 之后 event0/event2 也归 KOReader"），
但**容易读成"grab 只抓 event3"或"现在就会影响电源键"**。逐条订正：

| 位置 | 原文 | 订正 |
|---|---|---|
| `docs/plans/2026-10-18-boot-sequence-wifi-takeover-spec.md:414` | 「**按节点抓，不能只挑 event3**：C 层对每个 open 到的节点都抓」 | ✅ 正确。建议补一句「**本机 open 了 event0/event2/event3 三个节点 ⇒ 三个都被抓**」 |
| `docs/06-koreader-port/2026-10-20-koreader-entry-in-stock-os.md:95` | 「它会连 `event0`/`event2` 一起抓（C 层按节点抓，选不了）」 | ✅ 正确，「选不了」是上游事实 |
| `docs/handoff/2026-10-20-restore-scene-notes.md:67` | 「C 层按 open 到的节点抓，抓不了单个 event3」 | ✅ 正确 |
| `build/r7s/koreader-launch.sh:86-87` | 「C 层是**按 open 到的每个节点**grab，不是只挑 event3 ⇒ 开了之后 event0(电源键)与 event2(侧键) 也只有 KOReader 收得到」 | ✅ 正确 |

⇒ **没有一条是错的**。真正缺的是把「**默认关**」这个前提说清楚 ——
现在这些句子都容易被读成「grab 是开的」。

⚠️ **本文件要记的一条教训**：
上游把「不 grab」实现成**环境变量存在即跳过**，而我们默认导出 `KO_DONT_GRAB_INPUT=true`
⇒ **默认关**。这意味着**任何"grab 到底抓了什么"的问题，答案都取决于那一行环境变量**，
不能只看代码路径。

---

## 4. 如果只想抓触摸、不动电源键——有办法吗？

**上游层面：没有开关。** 但**有实现路径**（不是改上游，是在我们这一侧）：

| 方案 | 做法 | 代价 |
|---|---|---|
| **A. 事后 ungrab** | 三个节点 open 之后，对 event0/event2 补一次 `ioctl(fd, EVIOCGRAB, 0)`，把 grab 还给 qpe | ⚠️ **qpe 随后会再抢回去吗？** 不会自动抢，但 qpe 一直在读 event0 ⇒ 电源键两边都能收 ⇒ 正是想要的 |
| **B. 走 `fdopen` 自己管 fd** | 不用 `input.open()`（它会 grab），改成自己 `open()` + `input.fdopen(fd)` —— 但 `fdopen` **也 grab** | ❌ 没用，除非之后自己 ungrab（同 A） |
| **C. 分两次启动** | 先在 `KO_DONT_GRAB_INPUT` 环境下开 event0/event2，再开 event3 | ❌ 做不到：环境变量是**进程级**的，open 时统一生效 |
| **D. 接受"全抓"** | 原厂入口路径下开全抓，接受 qpe 在 KOReader 运行期间收不到电源键 | ✅ **最简单**；代价是 KOReader 侧的电源键必须有实现（否则彻底没反应） |

⇒ **推荐 D**（全抓），理由：
1. 上游机制不可选，绕过它要写 C 或做 ungrab 的时序竞态，**结构最小原则**不支持；
2. 原厂入口路径下 KOReader 运行时，**电源键本来就该归 KOReader**（它要负责锁屏/退出）；
3. ⚠️ **但必须先解决另一份文档里的派发缺口** —— 否则开了全抓，电源键就**彻底没反应**了
   （现在是无反应；全抓后仍然无反应，且原厂也收不到 ⇒ 变成"三不管"）。

---

## 5. 待验项（设备在线时）

| # | 验什么 | 怎么验 | 判据 |
|---|---|---|---|
| 1 | **grab 关时，qpe 是不是真的也在收 event3** | 开 KOReader，`evgrab.lua /dev/input/event3 0` 看是否 `ok`（没人抓） | 预期 `ok`；若 `EBUSY` 说明还有别人在抓 |
| 2 | **grab 开时，三个节点是否都被抓** | `R7S_GRAB_INPUT=1` 起 KOReader，然后 `evgrab.lua` 逐个问 event3/event0/event2 | 预期三个都 `EBUSY` |
| 3 | **长按 ≥6 秒断电在 grab 开时是否仍有效** | 开 grab → 长按 → 看是否出关机充电界面 | ⚠️ **安全相关，最高优先**（AGENTS.md §0.1 的唯一物理出口） |
| 4 | KOReader 退出后原厂界面是否被"动一下" | grab 关 vs 开 各跑一次，比对 | 预期：开 ⇒ 不动；关 ⇒ 可能动 |

工具已就绪：`build/r7s/koreader-port/test-grab.sh`（逐节点 A/B）、
`build/r7s/koreader-port/evgrab.lua`（单次问/抓/计数）。
⚠️ `test-grab.sh` 至今**没有真机跑过**（spec §10.2 第 5 条）。

---

## 6. 相关文件索引

- 我们端口 open 的节点：`build/r7s/koreader-port/device-r7s.lua:216-218, 304-306`
- grab 三档开关与默认关：`build/r7s/koreader-launch.sh:69-103`
- 我们的抓取探针（ioctl 号 `0x40044590`）：`build/r7s/koreader-port/evgrab.lua:33-51`
- 逐节点 A/B 自测：`build/r7s/koreader-port/test-grab.sh`
- 上游语义（`koreader-base/input/input.c`）：`openInputDevice` / `openInputFD` / `closeInputDevice`
- 上游在杀掉 Nickel 后关 grab：`build/r7s/dist/koreader/koreader.sh:236-238`
- 抓取边界与节点清单：`docs/07-hardware/SPEC-device-facts.md` §7.3
- 电源键派发缺口（另一份）：
  `docs/06-koreader-port/2026-10-21-power-key-and-lock-screen-rootcause.md`
- 原厂锁屏与事件归属（另一份）：
  `docs/06-koreader-port/2026-10-21-stock-lock-extraction-and-event-ownership.md`
