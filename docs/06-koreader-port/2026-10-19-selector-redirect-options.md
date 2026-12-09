# 选择器改道：路径、条件与安全边界

日期：2026-10-19 14:30
设备：R7s，`up≈15000s`，telnet 2323

**一句话**：劫持点早就在跑，而且已经过了四次真实开机；缺的只是"在 `exec`
原厂之前插一个分支"。绘图不要自己写 —— 用 KOReader 自己，它今天刚在四个
方向全部验证通过。

---

## 1. 现状核查（14:00–14:30 在设备上实测）

这几条都是刚测的，其中两条与既有文档不符，见 §8。

| 项目 | 实测结果 |
|---|---|
| `/opt` 挂载 | `overlay on /opt type overlay (ro, lowerdir=/opt_orig, upperdir=/overlay/system)` |
| `/opt` 可写 | `mount -o remount,rw /opt` 成功，`touch` 成功。写入落 `/overlay/system`，而 **`/overlay` 是独立分区 `mmcblk0p10`**（488 MB ext4），**rootfs p5 不动**，重启保留 |
| `/opt/script/startqpe` | **已是我们的 wrapper**，3992 B，md5 `e7c7cbf9`，mtime 10-18 23:09 |
| wrapper 内容 | ① telnetd 2323 `while true` 自愈 ② coldboot probe ③ guard（supervised，指数退避，`--expect-qpe`）④ `exec /opt/script/startqpe_guowen_v6` |
| 真实开机证据 | `/user/r7s_boot.log` 四组：07:43:50 / 07:53:04 / 08:41:44 / 17:20:28，每次三步全绿后 exec 原厂 |
| 当前网络 | `ssid=<OFFICE_SSID>`，`wpa_state=COMPLETED`，`ip=192.168.2.214` |
| USB gadget | `/config/usb_gadget/g1`，`UDC=5100000.udc-controller`；`functions/` = `accessory.gs2 ffs.adb ffs.mtp midi.gs5 ptp.gs1 mtp.gs0 audio_source.gs3` |
| `adbd` 二进制 | **不存在**（`which adbd` 空，`/sbin` `/usr/bin` `/system/bin` `/opt` 均无） |
| `ffs.adb/` 内容 | 空（无 `ep*` 文件 ⇒ 从未被 enable） |
| `/sys/class/android_usb/android0/` | 只有 `f_audio_source` `f_midi` `power` `state(=CONFIGURED)`，**没有 `functions` 写入点** |
| `koreader-launch.sh` | 末行 `exec "$KOREADER_DIR/luajit" "$KOREADER_DIR/reader.lua" "$@"` ⇒ 可用参数切换行为，退出码可传出 |
| 设备上的 `chooser.sh` | 10-17 旧版，`KO_DIR=/opt/koreader` —— **路径已错**，KOReader 实际在 `/user/koreader` |

## 2. 为什么"改道"的意思是"别再自己画"

两条独立理由，各自都足以否决原方案：

**① `fb0` 不是画布。** Qtopia 显示中 `fb0` 读出 21 MB 全零、两次 md5 相同；
bookreader / quicklauncher / obooktrackdraw 都开着它却一个字节不写。11:06
的正对照更狠：写满页 1 + `FBIOPAN_DISPLAY(yoffset=1404)` ⇒ rc=0，面板刷新
时钟（严格 60 s 一格）**没有多出任何一对** `set_eink_power_state`。
见 `docs/reviews/2026-10-19-fb0-display-path-retest.md`。

**② 触摸有个必须合成释放的坑。** 本机 `ABS_MT_TRACKING_ID` **恒为 0**
（按下不分配、抬起不置 -1），所以每个 tap 读起来都像"手指没松"，退化成
长按。`device-r7s.lua` 的解法是在 `BTN_TOUCH=0` 时把事件改写成
`ABS_MT_TRACKING_ID=-1`，而且 **type 也要改**（`EV_KEY`→`EV_ABS`），
因为 `Input:waitEvent` 在 adjust 之后按 type 路由。

自写 chooser 等于把这两条重新踩一遍。而 KOReader 那套今天刚验完：
竖屏正立、竖屏倒置、横屏两向，顶栏菜单落点与翻页方向全部正确。
⇒ **chooser 的绘制与触摸直接用 KOReader，风险归零。**

## 3. 方案

### 3.1 wrapper 尾部（示意）

```sh
# 3) 开机选择：只在 marker 存在时启用
if [ -f /user/r7s_chooser_on ] && [ -x /user/koreader/koreader-launch.sh ]; then
    /user/koreader/koreader-launch.sh --r7s-chooser
    # 只要 KOReader 返回（选原厂 / 超时 / 崩），一律交回原厂
    echo "[$(date)] chooser returned rc=$?, handing over to factory" >>/user/r7s_boot.log
fi
exec /opt/script/startqpe_guowen_v6
```

关键：**不区分退出码**。选 KOReader 时 KOReader **不退出**（弹完框继续
init 进书架），所以它一旦返回到 wrapper，只有三种可能 —— 用户选了原厂、
超时、崩了。三种都该回原厂。零重启、零分支。

### 3.2 KOReader 侧

`reader.lua` 在 `Device` 初始化之后、`ReaderUI` 之前插一个 `--r7s-chooser`
分支（5~10 行），弹一个两按钮的全屏对话框：

```
┌──────────────────────────────┐
│   R7s 启动选择                │
│                              │
│   ┌──────────┐ ┌──────────┐  │
│   │ KOReader │ │ 原厂阅读器│  │
│   └──────────┘ └──────────┘  │
│                              │
│   20 秒后默认进入原厂          │
└──────────────────────────────┘
```

- 点 KOReader → 什么都不做，继续 `ReaderUI:showReader()` 进书架
- 点原厂 → `os.exit(0)`，wrapper 接回
- 20 s 无操作 → `os.exit(0)`（同原厂）

## 4. 安全设计：四道闸

**闸 1 —— 网络先行（已存在的最大安全网）。**
wrapper 里 telnetd 与 guard 都是 `setsid ... &`，在 chooser **之前**启动，
与前台进程无父子依赖。所以 chooser 不管怎么卡、黑屏、挂死，**telnet 2323
和 WiFi 都还在**。这一条不需要新增任何工作，是现有结构性保证。

**闸 2 —— marker 开关 + 逻辑外置。**
选择器只在 `/user/r7s_chooser_on` 存在时启用。删文件即回原厂，而删文件
通过 telnet 就能做。更彻底的一步：把全部启动逻辑放 `/user/r7s_boot.sh`，
`/opt/script/startqpe` 只剩"`. /user/r7s_boot.sh` + `exec 原厂`"两行 ——
这样不仅语法错误概率趋零，而且**改逻辑不需要写 `/opt`**，MTP 也能改
（MTP 根目录就是 `/user`）。分区与救援细节见
`docs/02-device/2026-10-19-allwinner-b300-flashing-and-rescue.md` §4。

**闸 3 —— 超时默认原厂。**
无人操作 20 s 走原厂。防止"用户不知情 + 屏幕停在选择界面 = 以为设备坏了"。

**闸 4 —— 连续失败计数（可选，P3 之后再加）。**
chooser 启动写 `/user/chooser_attempt`，成功进书架后清零；连续 3 次没进成
→ 自动 `rm /user/r7s_chooser_on`。应对"改了 KOReader 导致起不来"。

## 5. 条件清单

| 条件 | 状态 |
|---|---|
| 劫持点可写且持久 | ✅ `/overlay` 是独立分区 p10（488 MB），rootfs p5 不动；remount rw 已验 |
| 劫持点不破坏开机 | ✅ 四次真实开机日志 |
| 屏幕绘制能力 | ✅ KOReader 四向验证 |
| 触摸（含释放合成） | ✅ 同上 |
| chooser 能拿到退出码 | ✅ `launch` 用 `exec`，退出码直达 |
| **KOReader 退出后接回原厂** | ❌ 未实测（P1 验） |
| **`startqpe` 阻塞对 `rcS` 后续的影响** | ❌ 未查（原厂路径 `qpeentry &` 不阻塞；KOReader 路径会阻塞到退出） |
| **网络不依赖单一热点** | ❌ 当前唯一可用 SSID 是手机热点 |

前四条够开工，后三条分别是 P1、P0 和一件独立的可靠性改进（§7）。

## 6. 推进顺序

| 步 | 动作 | 风险 | 回退 |
|---|---|---|---|
| **P0** | 离线写 `--r7s-chooser` lua 分支 + wrapper 补丁，只落本地 review | 零 | 不部署 |
| **P1** | telnet 手动跑 `koreader-launch.sh --r7s-chooser`（**不劫持**） | 低（只占屏） | kill reader |
| **P2** | wrapper 换成"marker 存在才走选择器"版，**不创建 marker** | 低（行为应与现在完全一致） | `cp startqpe.bak startqpe` |
| **P3** | 创建 marker，真实重启验一次 | 中 | telnet 删 marker |
| **P4** | 验"删 marker 即回原厂" | 低 | — |

P1 的验收点：出框、两个按钮都能点中、选原厂后 `koreader-launch.sh` 返回
且屏上回到原厂、选 KOReader 能进书架。

P2 的验收点：重启后 `/user/r7s_boot.log` 与现在格式一致，Qtopia 正常起，
**没有任何 chooser 痕迹** —— 证明"开关关着时零影响"。

## 7. 网络生命通道的可信边界

分三层看，"可信"不在同一档：

| 层 | 结论 | 依据 |
|---|---|---|
| **链路**（guard 逻辑对不对） | **可信** | v6.1 三源合一；拔插实测 `usb 1→0→1`、`gate` 23 s 撤 / 3 s 恢复；watch 托管已修；telnetd `while true` 自愈 |
| **接入**（连的是谁的 WiFi） | **不可信** | 当前唯一可用 SSID 是 `<OFFICE_SSID>`（手机热点）。热点一关、人一走远，设备立刻失联，且**没有第二个已知网络可切** |
| **系统**（guard 能否被拉起） | **依赖 startqpe** | guard 由 wrapper 拉起。wrapper 写坏 = guard 不起 = 双重失联 |

结论：**"设备起来了 + 热点在"时可信度很高；"设备起不来"或"热点不在"时完全不可信。**

改进按收益排：

1. **配第二个网络**（收益最大）。`wpa_cli` 在（`/usr/sbin/wpa_cli`），可以加多个
   `network=` 块并用 `priority` 排序，设备在热点消失时自动切。至少把家里
   `<HOME_SSID>` 加进去，让"公司 / 家里"两端都有已知网络。
2. **guard 加 SSID 变化监控**。现在 guard 只看 `wlan0` 状态与 IP，不看 SSID
   漂移，也没记录"掉线多少次"。加一行 `wpa_cli -i wlan0 status | grep ssid`
   进日志，事后才有据可查。
3. **接受单点，用闸 1 兜底**。即使热点断了，只要设备能开机，telnetd 就在
   等 —— 恢复现场不需要 WiFi 之外的通道。

## 8. USB 通道：修正两条旧结论

10-16 那份 `2026-10-16-usb-mode-investigation.md` 的全部依据是镜像 `strings`。今天在运行时核对，
有两条要改（已同步回原文）：

| 旧结论 | 运行时实测 | 影响 |
|---|---|---|
| "无 ADB（`f_adb`/`android.c` 未出现）⇒ USB shell 不可行" | `/config/usb_gadget/g1/functions/ffs.adb` **存在**，`android0` 类也在 | 内核这一关是通的，不是被编译裁掉 |
| "`start_mtp.sh` 写 `/sys/class/android_usb/android0/functions` 切模式" | 该节点**不存在**；`android0/` 下只有 `f_audio_source` `f_midi` `power` `state` | 切 mass_storage 的入口在 configfs，不在 sysfs |

**结论不变，但原因变了：**

- **ADB 仍不可行**：内核有 `ffs.adb`，可**没有 adbd 用户态 daemon**，`ffs.adb/`
  下连 `ep*` 都没有（从未 enable）。Android 的 `adbd` 依赖 bionic，跑不进这个
  glibc/Qtopia 环境。自己实现 ADB 协议栈 = 又一个内核级别的工程，不值。
- **mass_storage 仍不推荐，但理由要换**：不是怕"遮蔽 `/opt`"（可以让渡
  `/user`，`mmcblk0p1`，不碰 rootfs），而是**它解决不了真问题** —— 系统起不来
  时你没法改 gadget 配置；系统起来了又能 telnet，也就不需要它。

**所以：USB 不投入。** 兜底思路从"准备起不来之后的通道"换成"让起不来这件事
不发生"：

- wrapper 改动永远用「marker 开关 + 默认原厂」结构，最坏结果是多等 20 s 后正常开机
- 每次改完先 `sh -n` 语法检查，并保留 `/overlay/system/script/startqpe.bak`
- telnetd 在 wrapper 第一行起，比任何选择器都早

## 9. Done when

- [ ] P1：`--r7s-chooser` 出框、两点都命中、两条退出路径都对
- [ ] P2：marker 不存在时行为与现状**逐字节一致**（boot.log 格式、启动时间）
- [ ] P3：真实开机出选择界面，选 KOReader 能进书架、选原厂能起 Qtopia
- [ ] P4：`rm /user/r7s_chooser_on` 后重启，直接进原厂
- [ ] 闸 4 计数逻辑在"KOReader 起不来"时真的会自杀（人为把 `--r7s-chooser` 改坏验一次）

---

## 10. P0 产出（17:50–18:10，离线，未部署）

设备带离公司，以下三个产出**只落本地**，等接回设备后从 P1 开始。

| 文件 | 作用 |
|---|---|
| `build/r7s/koreader-port/r7s-chooser.lua` | 选择器 UI。`chooser.show()` 弹两按钮框，`chooser.run()` 是给 `reader.lua` 调的入口 |
| `build/r7s/startqpe-wrapper.sh` | wrapper 加了 §3.1 的分支 + guard 模式按 marker 分流 |
| `tools/r7s_chooser_check.sh` | **离线自检**，不需要设备 |

### 10.1 离线自检能覆盖什么

```
$ tools/r7s_chooser_check.sh
1) shell syntax        sh -n wrapper
2) lua load check      loadfile + 顶层 require 计数（必须只有 gettext）
3) guard mode dispatch marker 有/无 → --no-qpe / --expect-qpe
4) attempt/fuse        成功清零；1、2 次失败保留；3 次起删 marker
5) wrapper structure   exec 原厂在最后一行；chooser 必须前台（非 &）；
                       telnetd 行号 < chooser 行号
ALL CHECKS PASSED
```

第 5 项里的两条是**结构不变量**，值得单独说：

- **`exec` 必须是最后一条语句。** 如果分支插错位置，`exec` 后面还会有东西，
  那些行永远不执行 —— 设备开机进不了任何界面，而日志看起来一切正常。
- **chooser 不能带 `&`。** 一旦后台化，原厂会在选择器还在屏上时就起来了，
  两边抢显示层。这是今天上午实测过会发生的冲突（Qtopia 不冻结就重绘盖掉 KOReader）。

### 10.2 自检已经抓到的两个真问题

**① 原 wrapper 的监督循环传不进参数。** 它写的是 `setsid sh -c '...' </dev/null`，
单引号里的 `$mode` 在**外层**就展开了，无论怎么赋值都只会传 `--expect-qpe`。
将来 chooser 走 `--no-qpe` 时永远走不到。已改成 `sh -c '...' _ "$GUARD_MODE"`，
用 `_` 占 `$0`。

**② 熔断需要一个"成功"信号，否则第三次开机必自杀。**
`koreader-launch.sh` 在选 KOReader 时**不返回**（弹完框继续进书架），
所以 wrapper 拿到的是"用户选了原厂 / 超时 / 崩了"三种情况共用一个退出码 ——
**没有"成功进书架"这个信息**。若只按"进程返回了就算失败"计数，
用户 happy 的开机也会被算成失败，第三次就把 marker 删了。

解法：lua 侧在**决定继续进书架时**写 `/user/r7s_chooser_ok`，
wrapper 在 chooser 之前删它，跑完看它有没有回来。已实现（`mark_ok()`）。

### 10.3 接回设备后的第一步

**不是 P1，先做这个**：

```sh
sh tools/r7s_chooser_check.sh                      # 本地已过
# 推 wrapper 时先做语法门禁，比 boot 了才发现安全得多
sh -n startqpe-wrapper.sh
# 装 chooser.lua（暂不接线，只验证能被 luajit 加载）
cp r7s-chooser.lua /user/koreader/r7s-chooser.lua
/user/koreader/luajit -e 'if loadfile("/user/koreader/r7s-chooser.lua") then print("OK") else print("BROKEN") end'
```

然后 P1（手动跑，不劫持）：

```sh
cd /user/koreader && setsid ./koreader-launch.sh --r7s-chooser >/tmp/cho.out 2>&1 &
```

⚠️ **P1 会占屏**，且 Qtopia 必须先冻结那三个绘制进程
（上午实测：不停就抢显示层）。验收点：出框、两点都命中、
选原厂后返回且屏上回到原厂、选 KOReader 能进书架。

### 10.4 还没写的部分

| 缺口 | 为什么现在不写 |
|---|---|
| `reader.lua` 里插 `--r7s-chooser` 分支 | 需要看设备上 `reader.lua` 的实际结构（`Device` 初始化后、`ReaderUI` 前）。改 KOReader 入口文件是唯一"动了可能起不来"的一步，必须在能立刻 revert 的现场做 |
| `UIManager:runTasks` 循环的真机行为 | 上午验证方向/触摸时用的是 KOReader 自己的路径，没单独验过手写的 modal 循环 |
| KOReader 内 WiFi UI（PROGRESS 里那条） | 与本项目主线无关，且缺 `lj-wpaclient`（软浮点 armel），暂不动 |

## 11. 真机验证记录（2026-10-19 / 2026-10-20）

### 11.1 P1：出框 + 超时回落（零点击）

手动起 `reader.lua --r7s-chooser`（Qtopia 冻结 + 自动解冻看护），`/user/r7s_chooser.log`：
`20:56:47 show 1404x1872 timeout=15` → `20:57:03 timed out -> factory` → `exiting for factory`；
随后 `reader.lua` 退出、qpe 全回 `S`、guard 存活、wlan0 IP 不变；`/user/r7s_chooser_ok` 正确**缺席**（超时不算成功，不许清零熔断计数）。
零点击 = 零重放，屏上无残留对话框，也反面印证了输入重放诊断。
⇒ **「超时后屏幕是否残留对话框」这一悬项关闭。**

### 11.2 Factory 按钮命中（人点，留一次重放）

冻结 qpe（`state=T`）→ `R7S_CHOOSER_TIMEOUT=900 koreader-launch.sh --r7s-chooser`
（`00:23:22 show 1404x1872 timeout=900`）→ 用户点右侧「Factory reader」→
`/user/r7s_chooser.log`：`00:24:54 chooser: chose factory` → `UIManager: Tearing down ... exit code: 0` → `exiting for factory`；
`luajit` 退出、`/user/r7s_chooser_ok` 正确**缺席**（选原厂不算成功）。

**「看起来没反应」是正常的**：选择器退出后 e-ink 保留最后一帧，手动 harness 又没有 wrapper 去 `exec` 原厂。
连点两下只记一次 `chose factory`（`finish()` 的 first-tap-wins），第二下留在 qpe 队列；
`00:26:03` `SIGCONT` 后面板刷新成对出现（`17849.565978` / `17849.896249`）⇒ 即重放被 qpe 执行。

⛔ **顺带定死一条边界：grab 不能用于按钮验证** —— `EVIOCGRAB` 跨 fd 互斥，grab 一开选择器自己就收不到触摸。

仍缺：真路径 `os.exit(0)` → wrapper 起原厂（随 P2）。

### 11.3 R3 / R4：成功路径上的两处计数永不清零（已修，待真机复验）

同一个根因：wrapper 的两处清零（第 4 步 `r7s_ko_reboot_count`、闸 4 的 `chooser_attempt`）**都排在 `koreader-launch.sh` 之后**，
而选 KOReader 时那次调用**永不返回**（弹完框继续 ReaderUI，一直跑到用户退出）⇒ 两条清零只在「回原厂 / 超时」里执行。

- **R3**：`ko-watch.sh` 只增不减，累计 3 次卡死即永久熔断，自动重启恢复失效，`r7s_ko_wedged` 只写不删。
- **R4**：闸 4 退化 —— `chooser_attempt` 每次成功启动都 +1 且从不归零 ⇒「连续 3 次失败」实际变成「成功 3 次后的第一次失败」
  ⇒ **一次无人值守的超时就 `rm` 掉 marker，选择器从此消失**。

**修法**：在 `r7s-chooser.lua` 的 `mark_ok()` 里把两个计数都写 0 —— 那是唯一能确定「选择器真的成了」的时刻；
wrapper 的两处清零保留给另外两条路径，同时改掉 `:116` 那条「由 mark_ok 分支负责」的错误注释（那分支当时只重置了 `chooser_attempt`）。
已推设备、设备 luajit `loadfile` 语法 OK。
