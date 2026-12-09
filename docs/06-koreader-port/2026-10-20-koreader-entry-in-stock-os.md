# 原厂系统内加一个 KOReader 入口：可行性评估（2026-10-20）

> 状态：**可行性评估，未实现**。用户 2026-10-20 决定"先把文档放着，后续再考虑要不要做"。
> 本文只回答三件事：能不能做、有哪几条路、每条路要付什么代价。
> 2026-10-20 09:2x 追加 §5：用户补充"既想开机选 reader，又想两个 reader 运行态切换"，
> 结论是两者不冲突，但卡在一个尚未测量的数字（内存）上。
> 前置阅读：`AGENTS.md` §0.1（生命通道）、§3.4（A/B 两条路径）、§0.3（显示真相 + evdev 重放）。

---

## 一句话结论

**能，而且不需要从零发明装载器**——原厂固件里本来就有 `/opt/script/koreader.sh`，
它的问题是 payload（`/user/koreader.img`）没随固件投放，所以入口不可见。
真正的工作量不在"加图标"，而在**让 qpe 让出屏幕、以及保证能干净地回来**。

---

## 1. 已经确证的事实（都有出处，别再重新推）

| # | 事实 | 出处 |
|---|---|---|
| 1 | 原厂有 `/opt/script/koreader.sh`（2089 B，2019-01-09）与 `clear_koreader`（287 B）：`mount /user/koreader.img` → `./luajit reader.lua` | `docs/06-koreader-port/2026-10-16-partition-image-koreader-entry-mystery.md` §1（来自 p5 镜像） |
| 2 | `koreader.img` 在 p5/p9/p10 **都不存在** ⇒ 原厂看不到入口是"payload 未投放"，不是"没做入口" | 同上 §2 |
| 3 | `/opt/image/opt/Qtopia/lib/libeinkkoreader.so` 是 Qtopia 的阅读 widget，**与开源 KOReader 只是撞名**，不要当线索 | 同上 §1 的"必须区分" |
| 4 | `/opt` 是 overlay：lower=`/opt_orig`、upper=`/overlay/system`（rw）⇒ 改 `/opt` 下的文件**持久且可回滚**（删 upper 层文件即还原） | `artifacts/images/README.md`（mount 表） |
| 5 | `rcS` 优先用 `/opt/script`，不存在才用 `/opt_orig/script` | `docs/06-koreader-port/2026-10-16-deployment-selector-and-custom-boot.md` §1 |
| 6 | 我们已经有一个替代品 `build/r7s/koreader-launch.sh`：不挂 img、不设 tcmalloc、支持无参数进文件管理器 | 同文件 §2 |
| 7 | `qpe` / `bookreader` / `quicklauncher`×2 / `obooktrackdraw` **都持有** `/dev/fb0` + `/dev/disp` | `docs/reviews/2026-10-19-fb0-display-path-retest.md` |
| 8 | B 路径已验证：`SIGSTOP` 冻 qpe → KOReader 正常出图 → **退出后** `SIGCONT` 恢复；冻结期间 `EVIOCGRAB event3` 能彻底阻断触摸重放 | `AGENTS.md` §0.3、§3.4 |
| 9 | **grab 的机制一直在 C 层**（`libs/libkoreader-input.so` 每个节点都 `EVIOCGRAB`，除非 `KO_DONT_GRAB_INPUT` 非空）；缺的是开关。2026-10-20 已加三档开关，默认关 | `AGENTS.md` §3.4「grab（输入独占）」 |

## 2. 一个入口要解决两件事，别混在一起

| | 问题 | 难度 |
|---|---|---|
| **触发** | 用户在哪里点、点了之后谁去起 KOReader | 取决于桌面是否数据驱动 —— **未知**，见 §6 |
| **进出** | qpe 家族持有 fb/disp，必须让位；退出必须恢复到原厂界面 | 机制已验证，但要写成可靠的执行体 + 看门狗 |

先做"进出"再谈"触发"是更合理的顺序：任何触发方式最终都调同一段执行体，
而这段可以**完全不改 UI** 就先验通（§6 的 E4）。

---

## 3. 四条候选路径

| 路径 | 做法 | 需要先确认 | 代价 / 风险 |
|---|---|---|---|
| **A. 桌面图标** | 往 launcher 的配置/`.desktop` 目录加一项，指向执行体 | `quicklauncher` 是读配置还是写死在二进制里 | 最干净；若 launcher 是硬编码，此路直接作废 |
| **B. 劫持 `bookreader`** | overlay 里把 `/opt/Qtopia/bin/bookreader` 换成 stub（原文件留 `.r7sorig`），点书即进 KOReader，参数天然带 epub 路径 | qpe 调用它时传什么参数、是否还用于书城预览 | 用户体验最好（"打开书"就是 KOReader）；但影响面最大，出问题最先坏的是"读书"这个主功能 |
| **C. 修 `koreader.sh`** | 改 `/opt/script/koreader.sh` 让它跑 `/user/koreader`（一行级改动） | 谁调用它 —— **这才是真正的缺口** | 本身不提供入口，是 A/B 的补件；单独做没有意义 |
| **D. 组合键守护** | 常驻脚本读 `event2`（非独占，qpe 也读，不冲突），长按双键 → 执行体 | 无 | 不动任何 UI 文件，可随时删；但它是"快捷键"，不是"图标" |

判断要点：如果 §6 的 E3 证明"存在 payload 门控的入口"，A 几乎免费（只要放一个 img 或改 C），
这是四条路里唯一"原厂替你做完 UI"的可能，值得先试。

---

## 4. 执行体设计（`r7s-enter-koreader.sh`，尚未实现）

### 4.1 状态机

```
1. 取锁 /tmp/r7s_ko_entry.lock（内含 pid + t0）；已有活锁则退出，不叠第二次
2. 记录 qpe 家族 pid（按 /proc/*/cmdline 匹配 qpe|bookreader|quicklauncher|obooktrackdraw）
3. 逐个 SIGSTOP，回读 /proc/<pid>/stat 确认状态为 T（不看返回值，看状态）
4. 起一个 detached 看门狗（setsid），带超时 N 分钟
5. **fork 子进程**跑 koreader-launch.sh "$@"，主进程 wait（不能 exec —— 恢复逻辑要留在主进程）
6. 子进程退出 → 写 /user/r7s_ko_session.end → 逐个 SIGCONT → 删锁
7. 记录一行结果到 /user/r7s_ko_entry.log（起止时刻、pid 数、退出码、是否由看门狗兜底）
```

### 4.2 五条顺序约束（反了就出故障）

1. **先冻再起**：qpe 还在画的时候起 KOReader，会被 qpe 的帧盖掉（B 路径的既有结论）。
2. **不能 kill qpe**：kill 会牵动 `qpeentry`/服务重启链；`SIGSTOP`/`SIGCONT` 才是可逆的。
3. **先写 `.end` 再 SIGCONT**，且看门狗以 `.end` 存在与否判活，避免 KOReader 还在跑时被恢复。
4. **恢复必须在主进程的 `wait` 之后**，并给主进程装 INT/TERM trap —— 但真正兜底的是看门狗，
   因为主进程可能被 `kill -9`。
5. **grab 必须由 KOReader 自己持有**：C 层会把它 open 到的每个节点（`event3`/`event0`/`event2`）
   一起抓住，选不了、也不需要选。用 `evgrab.lua` 另开 fd 去抓是另一回事——那会让 KOReader
   自己变成非 grabber、一条触摸都收不到，只能用于机制实验（§4.3）。

### 4.3 grab 已经有了（2026-10-20 补：机制在 C 层，缺的只是开关）

先前写"grab 未实现"是错的，修正如下：`libs/libkoreader-input.so` 在 open 每个 evdev 节点时
就会 `EVIOCGRAB`，除非 `KO_DONT_GRAB_INPUT` 非空——而 `koreader-launch.sh:77` 一直是自己把它设成
`true`。现在改成了三档开关（`R7S_GRAB_INPUT=1` / `/user/r7s_grab_input` / 显式关，默认关），
执行体只要带 `R7S_GRAB_INPUT=1` 启动即可。

两个由此简化的事实：

- **不需要手工 ungrab / 交接**：chooser 与 KOReader 是同一个 `reader.lua` 进程、同一个 fd，
  不存在 `EBUSY`，也不存在"先 ungrab 再启动"的顺序问题；
- **它会连 `event0`/`event2` 一起抓**（C 层按节点抓，选不了），在 qpe 冻结的前提下这正是想要的。

仍保留的代价：卡在 D 状态时 grab 不释放，只能 `reboot -f`。因此默认关，只在"qpe 还活着"的
场景打开——包括本方案，也包括 B 路径里手动跑的那一类。

### 4.4 顺带的好处

qpe 冻结期间它的 `Dim` 定时器（`qpe.conf` 的 `Dim=1, Interval=300`）不会跑，
所以 `SPEC-frontlight-and-battery.md` §6.3 的"原厂抢亮度"在这个模式下不成立——这是冻结比 kill 更省的另一个理由。

---

## 5. 回程与「两个 reader 常驻」（2026-10-20 09:2x 追加）

> 用户补充诉求：**既想开机时选 reader，又想两个 reader 运行态切换**。
> 结论：这两件事不冲突，是同一根旋钮的两档。本节写清回程怎么走、常驻值不值、以及唯一的否决项。

### 5.1 回程其实已经实现了，只是很贵

`startqpe-wrapper.sh` 是同步的：它把 `koreader-launch.sh` 当子进程调（launcher 最后一行
`exec luajit reader.lua`），所以 KOReader **无论正常退出、崩溃还是被杀**，控制权都会回到 wrapper，
最后一步 `exec /opt/script/startqpe_guowen_v6` 起原厂。

⇒「KOReader → 原厂」**已经是运行态切换**，代价是冷启动一整套 Qtopia
（`qpe` + `bookreader` + 2×`quicklauncher` + `obooktrackdraw`），并且回到书架顶层 ——
**原厂的会话状态丢了**（在哪个列表、翻到哪；除非原厂自己持久化了，未验）。

缺的只有另一个方向：原厂模式下「原厂 → KOReader」没有触发方式，那正是 §3 的四条路。

### 5.2 两根独立的轴，不是二选一

| | KOReader 期间 qpe **不存在**（今天的产品路径 `--no-qpe`） | qpe **常驻但冻结** |
|---|---|---|
| 内存基线 | 最低，只有 KOReader | 双份，最高 ← **唯一的否决项**（§5.5） |
| 原厂 UI 能否进 KOReader | 不能 | 能（本方案 §3/§4 的前提） |
| KOReader → 原厂 | 冷启动 Qtopia，回书架顶层 | `SIGCONT`，**回到离开时那一页** |
| 新增失败态 | 无 | 「qpe 冻着而 KOReader 已挂」→ 看门狗（§4.1 第 4 步、§7.1） |

所以开机选择器**不用废弃**，它的语义从「起哪个 reader」降级成「**开机先进哪个 + 原厂要不要常驻**」：

- 选 KOReader → `--no-qpe`，最省资源，产品形态（今天这套，不动）；
- 选原厂 → qpe 起来，可从 UI 进 KOReader，秒回、保会话（本方案）。

两种模式里 KOReader 都能用，差别只在回程质量和内存基线。默认档保持省内存那一档。

### 5.3 常驻的真正收益是会话，不是速度

「秒回」只是副作用。真正的差别是**回程落在哪一页**：`SIGCONT` 让原厂从被冻的那一刻接着跑，
从书城哪一页进去、回来还在那一页；`exec` 是全新进程，从头开始。

对「读着读着想回书城查一本书再回来」这种动线，这是质变；如果日常只走「开机进 KOReader 一直读到关机」，
常驻一分钱不值 —— **这条决定要不要做**，比内存更先决。

### 5.4 回程实现：一个 marker，不要两条代码路径

wrapper 最后一步（现在是裸 `exec`）改成先判一次：

```
S=/user/r7s_ko_session              # 不放 /tmp：tmpfs 一重启就没，而崩溃恢复要靠它
if [ -f "$S" ]; then
  读出 pid 列表 + t0
  逐个确认 /proc/<pid>/stat 状态仍是 T     # 防 pid 复用
  全 T  → 逐个 SIGCONT → 记一行日志 → rm "$S" → exit
  否则  → rm "$S"（陈旧标记）→ 继续往下
fi
exec /opt/script/startqpe_guowen_v6
```

三个要点：

1. **必须回读 `T` 状态再 CONT**：只信 marker 存在会踩 pid 复用（开机久了 pid 会回绕），
   把 SIGCONT 发给一个无辜进程比不恢复更糟；
2. **marker 放 `/user` 不放 `/tmp`**：进程崩溃但设备没重启时 `/tmp` 还在，这份标记正是看门狗要用的；
   重启后 `/tmp` 自然清空，`/user` 里那份由「状态不是 T」判为陈旧 —— 两种失效都能自愈；
3. **不区分退出码**：沿用 wrapper 现有注释的判断（KOReader 只在「选了原厂 / 超时 / 崩了」时才返回），
   三种都该回原厂，**回原厂的方式由 marker 决定**，不是由退出码决定。

### 5.5 唯一的否决项：内存，而仓库里没有任何数字

这是唯一能让"常驻"直接作废的东西。已核实：`docs/`、`AGENTS.md`、`.workbuddy/memory/` 全 grep 过
`MemTotal` / `MemFree` / RSS / swap，**一个都没有**；2026-10-20 09:11 设备也不在公司网段
（`r7s_find.py` 找不到 `<DEVICE_MAC>`）。

设备一上线，三条命令定生死：

```
head -3 /proc/meminfo            # MemTotal / MemFree
# qpe 家族 5 个进程的 VmRSS 求和
cat /proc/swaps                  # 有 swap ⇒ 冻结页可换出，压力小很多
```

粗判据（工程经验，非实测）：家族 RSS 之和 **< MemTotal 的 25%** 基本安全；**接近 40%** 就别做常驻，
退回互斥（开机选谁就是谁，切回靠重启 / `exec`）。

#### 实测结果（2026-10-20 10:38–10:45，闸门已解除，否决项**不成立**）

| 项 | 实测值 | 占 MemTotal（940884 kB） |
|---|---|---|
| MemTotal | 940884 kB | 100% |
| MemAvailable（KOReader 运行时） | 711 500–712 100 kB | — |
| SwapTotal | **0** | — |
| qpe 家族 4 进程 RSS 合计 | 277 812 kB | 29.5% |
| KOReader 自身 RSS（开 278 MB 的 epub） | **35 668 kB** | 3.8% |
| **合计** | **313 480 kB** | **33.3%** |

⇒ **33.3% < 40%，内存不是否决项**，"双 reader 常驻"在内存上可行。

但有三个不能被这个数字掩盖的约束：

1. **swap = 0**：冻结的 qpe 页**不能换出**。常驻方案里 qpe 必须是 `SIGSTOP` 状态且持有
   `event3` 的 fd，所以这部分常驻内存是硬占的，不会被内核回收。
2. **余量不宽裕**：33.3% 离 40% 只有 6.7 个百分点。若以后在 KOReader 里开大图 / 字典 / 渲染缓存，
   这个数会涨。
3. **KOReader 的数是"静置"值**：18 次 5 s 采样全程恒定 35668 kB，说明它**没有**把整本书
   解进内存（走 cr3cache 流式渲染，`/proc/<pid>/fd` 里能看到 cache 文件）。翻页时的瞬时峰值
   **未测**。

取证方式与可复现命令见 `PROGRESS.md` Verify（探针 `build/r7s/koreader-port/test-rss.sh`
与 `test-rss2.sh`；B 路径、冻 qpe、`KO_DONT_GRAB_INPUT=1` 显式关 grab、300 s 无条件解冻看门狗）。

### 5.6 若决定要做，落地顺序

1. **量内存**（§5.5）→ 不可行则本节作废，退回 §3 的单入口（D 或 A）；
2. 把 §4 抽成 `r7s-enter-koreader.sh`，**两个调用者共用**：开机「原厂 + 入口」模式、原厂 UI 的按钮/组合键；
3. 改 wrapper 最后一步为 §5.4 的 marker 判定（**回程不用新写**）；
4. 触发路径仍按 §3 选，优先级不变。

> 顺带一条：常驻模式下 **grab 从"可选"变"必要"**。qpe 冻着时它对触摸处理为零，但内核队列照收，
> 解冻必重放（`AGENTS.md` §0.3）—— §4.3 那个开关正是为这个场景准备的。

---

## 6. 判定实验（按顺序，前两条只读）

| # | 实验 | 判据 | 风险 |
|---|---|---|---|
| **E1** | 离线看 p5 镜像：`--ls /opt/Qtopia/apps`、`--ls /opt/Qtopia/plugins/application`、全文找 `koreader.sh` 的引用 | 有 `apps/*.desktop` ⇒ 桌面数据驱动，A 可行；有二进制引用 ⇒ 存在入口，C 有意义 | 无。**但本机 `artifacts/images/` 已无 `p5_rootfs.bin`**，需重新导出或改为在线查 |
| **E2** | 在线只读：`ls -l /opt/script/koreader.sh`、`ls /opt/Qtopia/apps`、在 `/opt/script /opt/Qtopia/bin /opt/Qtopia/lib` 里 `grep -rl koreader.sh` | 同上；同时确认 overlay 没删过原厂脚本 | 无 |
| **E3** | `touch /user/koreader.img`（空文件）→ 让 launcher 重扫或重启一次 → 看桌面是否冒出图标 | 冒出 ⇒ **入口一直存在，只被 payload 门控**，A 免费；没冒出 ⇒ 要自己加 | 低。真点进去只会 `mount` 失败退出；回退 `rm /user/koreader.img`。**重启须满足 `AGENTS.md` §3.4 硬规则 2（人在场 + 白天 + p10 备份可查 + 口头同意）** |
| **E4** | 不改 UI，手动跑执行体：冻 qpe → `koreader-launch.sh`（零点击）→ 退出 → SIGCONT | KOReader 正常出图、退出后 qpe 恢复刷新、2323 与 `wlan0` 正常、无残留 luajit | 中。这是"进出"的完整证据，也是 A/B/D 共同的地基 |

E4 不依赖 E1–E3 的任何结论，可以先做；E1/E2 只决定"用哪条触发路径"。

---

## 7. 风险与不可逆性

1. **qpe 僵死是唯一的新故障态**：执行体异常退出而 qpe 仍 `T` ⇒ 屏上点什么都没反应，
   但 telnet 仍在（qpe 不持网络）。恢复手段：`kill -CONT`，或直接删锁 + 手动 CONT。
   **看门狗就是为这个存在的**，没有看门狗不要上线。
2. **A/B 的改动落在 `/opt` overlay**：可回滚，但回滚要能进系统 —— 所以 `bookreader` 的替换
   必须留 `.r7sorig`，且改完先 `md5sum` 两侧比对（沿用 `apply.sh` 的惯例）。
3. **不动引导链**：`/opt/script/startqpe` 保持 md5 `e7c7cbf9`；本方案不需要重启，
   与 P2（两段式安装）是两件独立的事，不要合并做。
4. **D 状态下 grab 永不释放**（10-17 那次卡在 `disp_ioctl`）：若将来做了 grab 又卡在 D，
   只剩 `reboot -f`。这也是第一版不依赖 grab 的理由之一。
5. **冻结窗口里别碰电源键**：电源键走 `event0` 不受 grab 影响，但会补投一次，
   可能把原厂唤醒/屏保逻辑插进来。
6. **回到原厂后可能只刷脏区**（常驻模式新增）：`SIGCONT` 之后 qpe 并不知道屏幕被 KOReader 改过，
   它按自己的脏区策略刷新 ⇒ 可能留残影。未验；验法就是 E4 结束后看一眼，必要时在 CONT 前后各来一次全屏刷。
7. **常驻会挤占 KOReader 的可用内存**（常驻模式新增）：OOM killer 更可能选中 KOReader（大内存户）
   而不是冻结的 qpe。若观察到 KOReader 无故消失，先看 `dmesg` 的 oom 记录，再按 §5.5 判据回退。

---

## 8. 验收口径（区分机器可验与人眼）

| 能自动验 | 只能人看 |
|---|---|
| 日志序列（STOP 的 pid 集合、`T` 状态回读、CONT 之后的 `S`）、KOReader 退出码、无残留 `luajit`、恢复后 2323 在听 / `wlan0` 有 IP | 图标是否出现、点进去的画面是否正确、退出后原厂界面是否完好（方向/残影）、触摸是否被重放过 |

不要把"日志全绿"写成"入口可用"——这两层在这次评估里必须分开记。

**常驻模式再加两条人眼项**（§5）：回到原厂是否**停在你离开的那一页**（这是常驻唯一真正的收益）、
以及回来那一刻**有没有整屏残影**（§7.6，未验）。

---

## 9. 决定与停放

- 用户 2026-10-20：**先不做，只留文档**。触发条件：如果日常使用里"每次都要重启/敲命令才能进
  KOReader"变成主要摩擦，再回来做 E4 → E1/E2 → 选 A 或 B。
- 2026-10-20 09:2x 追加：用户想要「开机选 + 运行态切换」两样。§5 的结论是**不冲突**
  （开机选择器语义降级为"默认启动偏好"，常驻与否是另一个开关），但**卡在一个没量过的数字上**。
  当前状态 = 等设备上网，先跑 §5.5 那三条只读命令，再决定常驻做不做。
- 如果只想要"少一次重启"，成本最低的是 **D（组合键）**；如果想让家人/自己像打开一本书那样用，
  才值得动 **A/B**；如果想要"读着读着回原厂再回来还在那一页"，才需要 §5 的常驻。
- 与既有路线的关系：`docs/06-koreader-port/2026-10-16-deployment-selector-and-custom-boot.md` 的**开机选择器（A 路径）**
  已经覆盖"开机时选 KOReader"；§5 把它的语义从"选谁"放宽到"选谁 + 原厂是否常驻"，
  两者不冲突而是同一份配置的两个字段。
