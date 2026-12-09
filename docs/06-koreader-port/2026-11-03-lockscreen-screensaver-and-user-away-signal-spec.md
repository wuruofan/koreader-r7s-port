# 锁屏归位框架 screensaver 栈 + 「用户离开」信号 —— 设计

> **状态**：2026-11-03 用户已批准（范围 B + 三项取舍：空闲用 KOReader 内部定时器、空闲不锁屏、上报保持关闭）。
> **版本**：v2.1（2026-11-03 评审后重写；v1 的两处错误在 §2.5 / §9.1 已订正，v2.1 在 §9.1 补「日志级别不够」这层原因）。
> **本文档**：设计，不是实施计划。实施步骤由 `writing-plans` 产出。
> **相关**：`docs/07-hardware/SPEC-device-facts.md` §9c / §10 / §11、
> `docs/handoff/2026-11-02-weread-reading-time-wall-clock-inflation.md`、
> `docs/plans/2026-11-02-auto-suspend-on-battery-plan.md`
>
> ---
>
> ⚠️ **2026-11-05 修订（G1 的范围扩大了 + 一条取舍被推翻）**：
> G1「归位到框架 screensaver **栈**」这条**一直成立**（`R7sScreenSaver = ScreenSaverWidget:extend{}`）。
> 但用户后来问「**K 锁屏能不能不要、换成框架的 screensaver**」⇒ 决策：
> **两条路并存**，`/user/r7s_lock_style`（`"k"` / `"framework"`）选：
> - `"k"` = 现在的实现（1-bit K 图案 ⇒ `"partial"` ⇒ **零闪**，但屏上是「书页 + K」）；
> - `"framework"` = 走框架**策略层** `Screensaver:setup()+show()`（**干净封面**，但**闪一下**）。
> ⇒ `supportsScreensaver()` 已改 **true**（框架的「Sleep screen」配置菜单因此出现）。
>
> ⛔ **推翻的取舍：「空闲不锁屏」** ⇒ 现在有「**离开时自动上锁**」开关
> （`/user/r7s_auto_lock`，**默认关** ⇒ 默认行为不变；开了就与电源键上锁共用同一套逻辑）。
> ⚠️ **框架给不了这个功能**：`Screensaver:show()` 只在电源键 / poweroff / reboot 时被调
> ⇒ KOReader **没有空闲定时器** ⇒ 「闲 N 分钟自动锁」**只能我们自己接 tick**
> （空闲判定判「离开」的同一刻调 `Device:lock_screen()`）。
> 详见 `docs/handoff/2026-11-03-lockscreen-screensaver-user-away-signal.md` §6.7 / §6.8。
>
> ⚠️ **2026-11-06 补记（框架睡眠屏的提示框）**：
> 走「书封面」那条路时，画面上会多一个**框架睡眠屏幕自带的提示框**（`InfoMessage`、默认图标
> `notice-info`、默认文案英文 `Sleeping`、垂直居中）—— **不是我们画的**：它是框架
> `screensaver_show_message` 在**首次加载时自动开启**的结果（`screensaver.lua:29-35`：
> `screensaver_type` 缺省 ⇒ 连带把 `screensaver_show_message` 置 true）。
> **用户拍板：保留框架原样** ⇒ 不改代码、不加开关。
> 机制与证据：`docs/07-hardware/SPEC-device-facts.md` §10.3 补记（五）
> ＋ `docs/handoff/2026-11-03-lockscreen-screensaver-user-away-signal.md` §6.9。

---

## 1. 目标与非目标

### 目标

| # | 目标 | 判据 |
|---|---|---|
| **G1** | 电源键锁屏**归位到 KOReader 框架的 screensaver 栈**（不再是自成一体的孤儿 widget） | 锁屏画面由框架 `ScreenSaverWidget` 承载；关闭时框架广播 `OutOfScreenSaver` |
| **G2** | 「用户离开」对插件**可见** ⇒ 微信读书插件的时长上报在用户离开期间停止 | 离开时插件 `read_report.suspended == true`；回来时回到 `false` |
| **G3** | 「用户离开」**不必按键**就能判定（空闲也算） | 空闲超过阈值 ⇒ 判定离开；任何输入 ⇒ 判定回来 |

### 非目标

| # | 非目标 | 理由 |
|---|---|---|
| N1 | **本次不重开微信读书时长上报** | 先验机制（读回插件自己的状态标志），零封号风险；恢复上报单独决策 |
| N2 | 不做真挂起、不关 wifi、不改 `disableWifi` 行为 | 真挂起 = `disableWifi` ⇒ 断 telnet ⇒ 违反 AGENTS §0.1 生命通道铁律 |
| N3 | **不改插件任何一个字节** | 见 §2.4：插件的闸门本来就写好了，只是从来没被触发 |
| N4 | 不新增设备端守护进程、不动 `/opt/script/startqpe`、不重启整机 | 超出本次范围；重启需人在旁且是最大未知风险面 |

---

## 2. 事实基础（2026-11-03 实机逐行核对）

> 这一节是设计的全部依据。每条都能指到设备上的具体文件行。
>
> ⚠️ **证据位置说明**：本节引用的 KOReader 框架文件在设备上 `/user/koreader/frontend/…`；
> **微信读书插件只在设备上**（`/user/koreader/plugins/weread.koplugin/…`），
> 仓库里**没有**它的快照（已核：`build/r7s/dist/koreader/plugins/` 无 `weread.koplugin`）
> ⇒ 插件侧的行号**只能在设备上复核**，实施计划里要把插件源码快照落进 `artifacts/`。

### 2.1 KOReader 自己的「锁屏」是三层，不是一件事

| 层 | 是什么 | 位置（设备上） |
|---|---|---|
| ① 息屏**画面**层 | `Screensaver:setup()` 读设置 → `Screensaver:show()` 弹全屏 `ScreenSaverWidget`（modal）；`screensaver_delay == "gesture"` 时再叠一层透明 `ScreenSaverLockWidget` 管手势解锁；`screensaver_delay` 是数字 = 画面停留 N 秒后自动关；`"disable"` = 立刻关 | `frontend/ui/screensaver.lua:346`（setup）/ `:450`（show）、`frontend/ui/widget/screensaverwidget.lua`、`frontend/ui/widget/screensaverlockwidget.lua` |
| ② **睡眠**层 | `Device:suspend()`（generic 里是**空函数**，各设备自己实现），由 `rescheduleSuspend()` 延迟 `suspend_wait_timeout` 后触发 | `frontend/device/generic/device.lua:551`、`:407-411` |
| ③ **广播**层 | `Device:_beforeSuspend()` 广播 `"Suspend"`；`Device:_afterResume()` 广播 `"Resume"` | `frontend/device/generic/device.lua:1095-1120` |

### 2.2 电源键路径的真实顺序：**screensaver 是 suspend 的前置画面**

`frontend/device/generic/device.lua:414-497`（`Device:onPowerEvent`）：

```
Screensaver:setup() → Screensaver:show()                     ← ①画面先出来
UIManager:forceRePaint()
if self:hasWifiToggle() then network_manager:disableWifi() end ← ②关 wifi
self.powerd:beforeSuspend()  →  _beforeSuspend(false)
                              →  UIManager:flushSettings()
                              →  UIManager:broadcastEvent(Event:new("Suspend"))  ← ③广播
self:rescheduleSuspend(...)                                    ← ④延迟后才真 Device:suspend()
```

再按一次电源键（此时已在 `screen_saver_mode`）→ `Screensaver:close()` + `powerd:afterResume()` → 广播 `"Resume"`。

**推论（对本设计至关重要）**：

- 框架本来就**把「画面」和「睡眠」分成两层** ⇒ 我们可以只取「画面 + 广播」，不取睡眠。
- **我们端口 `hasWifiToggle = yes`**（`build/r7s/koreader-port/device-r7s.lua:317`）⇒ 一旦走 generic 的电源键路径就会执行 ②`disableWifi()` ⇒ **绝不能走**。我们重写 `Device:onPowerEvent`（`device-r7s.lua:1063`）正是为此。
- KOReader 自己的空闲路径（AutoSuspend 插件）**不弹画面**：`UIManager:suspend()` → `event_handlers.Suspend` → `powerd:beforeSuspend()` → 只广播 `"Suspend"`。
  ⇒ **「空闲时只发信号、不锁屏」有框架先例。**

### 2.3 事件派发链：`Event` → `on<Name>` → 递到子 widget

| 环节 | 证据 |
|---|---|
| 事件名 → 方法名 | `frontend/ui/event.lua`：`Event:new(name)` ⇒ `handler = "on"..name` |
| 方法派发 | `frontend/ui/widget/eventlistener.lua:34-38`：`if self[event.handler] then return self[event.handler](self, unpack(event.args, ...)) end` |
| 递到子 widget | `frontend/ui/widget/container/widgetcontainer.lua:80-88`：`propagateEvent` 逐个 `widget:handleEvent(event)`；`:99-105` `WidgetContainer:handleEvent` 先递子、再自己 |
| 广播范围 | `frontend/ui/uimanager.lua:964-985`：`broadcastEvent` 遍历 `self._window_stack` 的**窗口级 widget**，**不因某个 handler 返回 true 而中断** |

### 2.4 插件为什么能收到 `Suspend`（**订正 2026-11-02 的结论**）

| 环节 | 证据（设备上） |
|---|---|
| 插件类是 WidgetContainer | `/user/koreader/plugins/weread.koplugin/main.lua:26`：`local WeReadPlugin = WidgetContainer:extend{ name = "weread", is_doc_only = false, version = "1.6.0" }` ⇒ 继承 `Widget` ⇒ 继承 `EventListener` ⇒ **有 `handleEvent`** |
| 插件实例进了 UI 的 widget 树 | `frontend/apps/reader/readerui.lua:94-104`：`registerModule` ⇒ `self[name] = ui_module` + **`table.insert(self, ui_module)`**；`readerui.lua:463-476` 加载插件并注册。**文件管理器同理**：`frontend/apps/filemanager/filemanager.lua:379-388`（同样的 `registerModule`）＋ `:417-429`（`if not plugin_module.is_doc_only` ⇒ 我们插件 `is_doc_only = false` ⇒ **在文件管理器里也会创建实例**） |
| 插件有 `onSuspend`/`onResume` | `weread/lib/reader_lifecycle.lua:329-341`（由 `main.lua:222-233` 的 `Mixin.apply(WeReadPlugin, {...})` 挂到插件类上） |

⇒ **广播一次 `Event:new("Suspend")` ⇒ `ReaderUI:handleEvent` → `propagateEvent` → 插件实例 `handleEvent` → `plugin.onSuspend()` 被调用。**

**2026-11-02 的判定「`onSuspend` 是死代码」是错的**：错在只 grep 了插件树内部，
没意识到框架的派发机制会**把事件递到插件实例**。
**它不是死代码，是从来没有被触发过** —— 因为我们从不真挂起，框架那条广播路径一次都没走过。

### 2.5 插件的闸门语义（这正是我们要的）

设备上 `/user/koreader/plugins/weread.koplugin/weread/lib/read_report.lua`：

```
:377  function ReadReport:on_suspend()  self.suspended = true;  self:stop("suspend") end
:382  function ReadReport:on_resume()   self.suspended = false; return self:maybe_start("resume") end
:296  -- tick 里：if self.suspended then state="suspended"; skip end
:321  -- if not enabled or self.suspended or not book_id then skip end
```

`.../weread/lib/progress_sync.lua`：

```
:751  function ProgressSync:on_suspend()  self.suspended_at = now; _upload_snapshot(position, "suspend", false) end
:764  function ProgressSync:on_resume()   睡超过 5 min 则清 verified、重新校验
```

⇒ 插件**本来就写好了「离开就停报」的闸门**；我们要做的只是**把事件送到它面前**。

⚠️ **这两个日志通道都不是必然可见的（v1 的判据错在这里）**：

| 通道 | 条件 | 结论 |
|---|---|---|
| `ReadReport:stop()` 的 `reading time report stopped: reason=suspend`（`read_report.lua:365`） | 只在 `had_task`（上报定时器在跑）时才打日志 | **上报关着 ⇒ 不打** ⇒ 不能作为判据 |
| `ReadReport:_log_skip("suspended")`（`:283-288`，info 级） | 只在 tick 跑时打 | 上报关着 ⇒ tick 不跑 ⇒ **不打** |
| `progress_sync` 的 `upload accepted: … reason=suspend`（`progress_sync.lua:387`，info 级） | 需要 `position` + `verified` + `dirty` + **`upload_on_close == true`** + 在线 | ⚠️ **`weread/lib/settings.lua:28` 默认 `upload_on_close = false`** ⇒ **默认根本不发** |

⇒ **上报关闭时，插件侧没有任何必然可见的日志** ⇒ 判据必须换成「**读回插件自己的状态标志**」（见 §9.1）。

### 2.6 广播 `Suspend`/`Resume` 的**全部**订阅者审计（框架 + 插件）

> v1 只列了框架侧，漏了插件侧一大半。本表是完整清单（`grep -rn -E 'function [A-Za-z_]+:on(Suspend|Resume|OutOfScreenSaver)' frontend/ plugins/`）。

**框架侧**

| 订阅者 | 副作用 | 本机状态 | 判定 |
|---|---|---|---|
| `NetworkListener:onSuspend`（`frontend/ui/network/networklistener.lua:205`） | `NetworkMgr:disableWifi()` **仅当 `Device:hasWifiManager()`** | `hasWifiManager = no`（generic 默认 `:103`，端口未覆盖） | **不会关 wifi** ✅ |
| `NetworkListener:onResume`（`:221`） | 只在 `Device:hasWifiRestore()` 为真时才定义 | `hasWifiRestore = no`（generic 默认 `:104`） | **该方法不存在** ⇒ 不会去动网络 ✅ |
| `NetworkListener:onSuspend` 其余部分 | `_unscheduleActivityCheck()` + `clearBeforeActionFlag()` | 该 activity check 是 KOReader 自己「空闲就杀 wifi」的机制（`:133-155`）；我们 wifi 由 guard 管，KOReader 从不启用它 | 无影响 ✅ |
| `ReaderDeviceStatus`（`readerdevicestatus.lua:336/341`） | 停/启电量与内存检查器 | 正常 | 成对、幂等 ✅ |
| `ReaderFooter`（`readerfooter.lua:2633`）、`ReaderCoptListener`（`readercoptlistener.lua:307`） | 停/启页脚、页眉刷新定时器 | 正常 | 成对 ✅ |
| `ReaderView:onResume`（`readerview.lua:1271`）、`ReaderRolling:onResume`（`:700`） | 重置自动存设置计时 / 更新电量显示 | 正常 | 无害 ✅ |
| `ScreenSaverWidget:onResume/onSuspend`（`screensaverwidget.lua:81/89`）、`ScreenSaverLockWidget`（`screensaverlockwidget.lua:143/152`） | 只翻 `Device.screen_saver_lock` | 我们自己控制这个 flag | **收尾时序要注意**（见 §4.3 / I8）⚠️ |
| `DeviceListener:onResume`（`devicelistener.lua:475`） | `UIManager:setIgnoreTouchInput(false)` | 正常 | 正是我们要的（解锁后触摸恢复）✅ |

**插件侧**（本机 `plugins_disabled == {}`、`profiles_autoexec == {}`（**键值引用**，见 §2.6 注）⇒ 没有被用户手动禁用的插件；但「装了」**≠**「装了就有钩子」：还有两道门 —— `pluginloader.lua:211-215` 的 `plugins_disable_external`、以及 `:247` 的**插件自禁用**（AutoSuspend 走的正是后者）。下面逐条列它**即使触发**会做什么）

| 插件 | 钩子 | 副作用 | 本机判定 |
|---|---|---|---|
| **AutoSuspend** | `autosuspend.koplugin/main.lua:344/368` | `_unschedule` + `UIManager:preventStandby()` / `allowStandby()` | ✅ **本机根本不加载**：`main.lua:3-6` `if not Device:canSuspend() then return { disabled = true } end`，而 `canSuspend = no`（generic 默认 `:133`，端口未覆盖）⇒ **它的 onSuspend/onResume 不会被调用 ⇒ 不会把我们引向真挂起**（⚠️ 以后若给端口加 `canSuspend = yes`，这条立刻变成最危险的一条） |
| **ReaderStatistics** | `statistics.koplugin/main.lua:2694/2700` | `onSuspend` → `insertDB()`；`onResume` → 暂停/恢复阅读统计 | ⚠️ `insertDB()` 有守卫 `if not (self.id_curr_book and self.is_doc_not_frozen) then return end`（`:913-915`）⇒ **只在打开文档时才真的写盘**（文件管理器里锁屏不写）⇒ 代价 = **阅读中每次锁屏一次 SQLite 事务（BEGIN/INSERT/COMMIT）**。我们的 `/user` 是正在变坏的 SD 卡（RTO）⇒ 要记账，也是不宜乱发 Suspend/Resume 的理由。（⚠️ **不能**用「`settings/statistics.sqlite3` 存在」证明它启用 —— 文件只能说明住过） |
| `SystemStat` / `SystemStatWidget` | `systemstat.koplugin/main.lua:269/274, 331/335` | 停/启系统信息定时器 | 已启用；无害 ✅ |
| `BatteryStat` / `BatteryStatWidget` | `batterystat.koplugin/main.lua:168/175, 301/305` | 停/启电池信息定时器 | 已启用；无害 ✅ |
| `HttpInspector` | `httpinspector.koplugin/main.lua:46/74` | 断/连 HTTP 检查连接 | 无害 ✅ |
| `Calibre` | `calibre.koplugin/main.lua:43` | 停 Calibre 同步 | 无害 ✅ |
| `AutoTurn` | `autoturn.koplugin/main.lua:116-118` | `onSuspend` → `self:_unschedule()`（**停自动翻页定时器**，避免挂起期间翻页） | 无害 ✅ |
| `ReadTimer` | `readtimer.koplugin/main.lua:404` | `onResume` 恢复计时器 | 无害 ✅ |
| **Profiles** | `profiles.koplugin/main.lua:1163/1167`（`onResume` + `onOutOfScreenSaver`） | 执行用户配置的 autoexec profile | ✅ 本机 `profiles_autoexec == {}`（键值引用）⇒ **没有任何自动执行配置** ⇒ 无动作 |
| **WeRead** | `weread/lib/reader_lifecycle.lua:329/336` | `read_report:on_suspend` + `progress_sync:on_suspend` | **目标** ✅ |

**结论（改写 v1 的笼统说法）**：

- **不会断网**：真正能碰 wifi 的只有 `NetworkListener`，而它的 `disableWifi()` 被 `hasWifiManager = no` 挡住。
- 但「不会断网」**不等于「已审计过」** ⇒ 本表是完整清单，且每条都给了**本机状态**；
  唯一「有副作用但语义正确」的是 **ReaderStatistics 每次锁屏多一次 SD 落盘**（要记账）。
- **唯一危险的那条（AutoSuspend）在本机被 `canSuspend = no` 挡在加载之前** ——
  这是**配置事实，不是「未启用」**：将来若给端口加 `canSuspend = yes`，它会立刻变成最危险的一条（它会调 `UIManager:suspend()`）。
- **「装了」≠「有钩子」**：本机 `plugins_disabled == {}` 只说明**没有**被用户手动禁用；
  还有 `plugins_disable_external`（`pluginloader.lua:211-215`）与**插件自禁用**（`:247`）两道门 ——
  **AutoSuspend 走的正是后者**（`canSuspend = no` ⇒ 它的 `main.lua:3-6` 返回 `{disabled = true}` ⇒ 钩子在本机**根本不存在**）。
  ⇒ 表里其余插件的钩子按「**即使触发也无害**」看待。
- ⇒ 补一条**实证验证**（V10）：锁屏后查日志里有没有 `AutoSuspend: init` / `AutoSuspend: onSuspend`。

### 2.7 输入活动信号与它的**时序陷阱**

| 事实 | 证据 |
|---|---|
| 框架有全局输入钩子容器 | `frontend/ui/hook_container.lua:46` `registerWidget(name, widget)` ⇒ 调用 `widget["on"..name]`；`frontend/ui/uimanager.lua` 里 `self.event_hook` |
| 每次输入都会触发 | `frontend/ui/uimanager.lua:1537`（另一处 `:1451`）：`self.event_hook:execute("InputEvent")` |
| ⚠️ **它在事件处理之前** | 同上：`execute("InputEvent")` 之后才是 `for __, ev in ipairs(input_events) do self:handleInputEvent(ev) end`（`:1541-1543`）⇒ **钩子先于 `Device:onPowerEvent` 触发** |
| KOReader 自己也这么用 | `plugins/autosuspend.koplugin/main.lua:198` `UIManager.event_hook:registerWidget("InputEvent", self)` + `:246-249` `AutoSuspend:onInputEvent()` 记 `last_action_time = UIManager:getElapsedTimeSinceBoot()` |
| 电源键也走这条通路 | `frontend/ui/uimanager.lua:59` `event_handlers.Power = function(input_event) Device:onPowerEvent(input_event) end`；我们端口只重写 `onPowerEvent`，不拦截输入 |
| 我们端口已有一个设备级输入钩子 | `device-r7s.lua:468-472` `self.input:registerEventAdjustHook(r7sTouchAdjust / r7sKeyDebounce / r7sActivityStamp)` ⇒ **拿得到事件对象**（能分辨 KEY_POWER） |

⇒ **空闲判定用设备级 `registerEventAdjustHook`**（能分辨电源键），**不用** `event_hook`（拿不到事件对象），
**时钟用 `UIManager:getElapsedTimeSinceBoot()`**（单调、照抄 AutoSuspend），**不用 `os.time()`**
（墙钟刚在 SPEC §10 咬过我们：Qtopia 每次启动都会把系统时钟拨成 UTC −8 h）。

### 2.8 我们端口的现状

| 事实 | 位置 |
|---|---|
| 自绘锁屏 widget（K 图案 + 「点屏幕或按电源键解锁」，点屏/按键解锁） | `build/r7s/koreader-port/r7s-lockscreen.lua`（193 行） |
| 锁屏/解锁入口 | `device-r7s.lua:1111` `lock_screen()` / `:1136` `unlock_screen()` |
| 锁屏 widget 的「已有就复用」 | `device-r7s.lua:1116-1120` ⇒ ⚠️ **新方案里不能用**：被 `UIManager:close` 关掉的 widget 不能再次 `show`，必须改成「按状态判断」 |
| 电源键分支 | `device-r7s.lua:1063` `Device:onPowerEvent(ev)`（只接管 `"Power"`，其余交 generic） |
| `supportsScreensaver()` 返回 false | `device-r7s.lua:500`（框架里只有 kindle/kobo 查它，无副作用 ⇒ 保持不动） |
| `hasWifiToggle = yes` | `device-r7s.lua:317`（⇒ 绝不能走 generic 电源键路径） |
| 前光 | `r7s-powerd.lua:48-51` `fl_min = 0, fl_max = 100`；**未**覆盖 `turnOnFrontlight` ⇒ 沿用 `generic/powerd.lua:156-170`：`if self.fl_intensity == self.fl_min then return false end` ⇒ **本机 `fl_min = 0`，所以「最低档 = 关」，解锁不亮是正确行为**（只有 `fl_min > 0` 的设备才会中招）——记一笔，不是 bug |
| **旧注释里的错误理由** | `r7s-lockscreen.lua:4-10`「上游 screensaver 在 portrait 下会切屏幕旋转」—— **已证伪**：`screensaver.lua:330` `modeExpectsPortrait()` 只对图片类模式为真，**message 模式不切旋转**；旋转只发生在 `:474` 的图片模式块内 |

### 2.9 框架 `Screensaver:show()` 做的、我们绕开它就**必须复刻**的五件事

> v1 只写了「把 `R7sLockScreen` 塞进去」，漏了这五项。证据（设备上 `frontend/ui/screensaver.lua`）：

| # | 框架做的 | 位置 | 不复刻的后果 |
|---|---|---|---|
| 1 | `covers_fullscreen = true`（框架显式算出来再传给 widget） | `:552`（"Assume that we'll be covering the full-screen by default"）、`:664` | `Widget` 基类**没有**这个默认值 ⇒ 不传就是 falsy ⇒ 锁屏**不再盖满**，下面的正文会透出来 |
| 2 | `screensaver_widget.modal = true` | `:666` | `uimanager.lua:168-186` 用 `modal` 决定压栈位置：**非 modal 的新窗口会被插到已开着的 modal 对话框下面** ⇒ 菜单没关时按电源键，锁屏画在菜单背后 |
| 3 | `screensaver_widget.dithered = true` | `:667` | 抖动刷新提示丢失（e-ink 上影响观感） |
| 4 | `UIManager:setIgnoreTouchInput(false)` —— ⚠️ **这一条框架其实白送** | 框架自己在 `screensaver.lua:649-650` 做（"Make sure InputContainer gestures are not disabled…"）；**而且 `UIManager:show` 的尾部也会做**（`uimanager.lua:193-196`：`if UIManager._input_gestures_disabled then self:setIgnoreTouchInput(false); widget._restored_input_gestures = true end`，`close` 时再靠那个标志把手势禁回去 —— `uimanager.lua:278-281`） | ⚠️ **原写的因果是错的**：漏了它**不会**「点屏解不了锁」⇒ `show` 会替你办。我们仍在 show **之后**显式调一次（无害、且让意图显式）—— 但**顺序不能换**（见下面的注） |
| 5 | `UIManager:show(widget, "full")` | `:669` | 局部刷新 ⇒ 锁屏画不全。⚠️ **2026-11-04 订正**：本机端口上 `"full"` = **升格** ⇒ GC16 整屏波形 ⇒ **锁屏时黑白闪**（用户实测：「展示 K 之后闪白两次，体验很差」）⇒ 端口实际改用 **`show(ss, "partial")`**：**不带 region** ⇒ `uimanager.lua` 的 `_refresh` 把 region 补成**整屏** ⇒ 锁屏照样**画全**（上表这条顾虑不成立），但端口走 `refreshPartialImp` ⇒ **PARTIAL（只加黑、不闪）**。代价：PARTIAL 写不了白 ⇒ 锁屏时屏上是「书页 + K」而非干净白底页（要干净白底**必须** GC16 ⇒ 必然闪，两全不了） |

> ⚠️ **第 4 条的顺序陷阱**：我们的 `setIgnoreTouchInput(false)` **必须在 `show` 之后**。
> 若在 `show` **之前**调 ⇒ `_input_gestures_disabled` 已被清成 false
> ⇒ `show` 的复原分支**不会**跑 ⇒ `widget._restored_input_gestures` **不会**置位
> ⇒ `close` 时不会把手势禁回去 ⇒ **悄悄改了框架语义**（框架本想「临时放开、关时复原」，
> 我们变成了「永久放开」）。
> ⚠️ 这条写清楚，是为了避免后来人看到「框架白送」就**把这一项整个删掉** ——
> 删掉是安全的（`show` 会做），但**顺序写反**是不安全的。

> ⚠️ **`ui/screensaver` 这个模块在正常阅读时根本没被加载过**（2026-11-03 实测）：
> 它的**模块作用域**有 **25 个 require**（`ui/widget/booklist`、
> `ui/widget/bookstatuswidget`、`document/documentregistry`、`ui/renderimage`、
> `apps/filemanager/filemanagerutil`、`ui/widget/screensaverlockwidget` …），
> 而框架**全部**在函数内 require（`screensaverwidget.lua:50/77`、
> `screensaverlockwidget.lua:121/133`、`uimanager.lua:77/95`）——
> 因为 `screensaver_menu` 是 `apps/reader/modules/readermenu.lua:292` 的
> `dofile` **惰性加载**，而且要 `Device:supportsScreensaver()` 为真才进（本机恒为 false）。
> ⇒ **我们绝不能在顶层 require 它** —— 那正好落在「第一次按电源键」的路径上，
> 要在一张正在变坏的 SD 卡上一次性读几百 KB Lua 源码
> （端口自己的注释记过：一次 `io.open` 可能 ≈1 s）⇒ **锁屏会迟到几秒**。
> ⇒ 只用 `package.loaded["ui/screensaver"]` 捡现成的；捡不到就手工复位
> `cleanup()` 里**对我们有意义**的那两行 Device 标志（`screensaver.lua:752-753`）。
> ⚠️ **这个查找必须放在 `onCloseWidget` 里，不能放模块作用域**（2026-11-03 订正）：
> 我们的文件是**第一次锁屏时**才被 require 的（`lock_screen()` 里），
> 那一刻 `ui/screensaver` **必然还没加载** ⇒ 模块作用域那次快照**恒为 nil**
> ⇒ 「若别的路径已经加载过它，这里能捡到现成的」永远不成立。
> ⇒ 改成**每次 close 查一次**（零成本）。

### 2.10 框架的**赋值绑定**坑：子类覆盖 `onClose` **不会**让点屏/按键走我们的实现

> 2026-11-03 第三轮评审补入。**这是「点屏解锁根本走不到我们的 `onClose`」的根因。**

框架基类 `frontend/ui/widget/screensaverwidget.lua:58-60` 是这样写的：

```lua
ScreenSaverWidget.onAnyKeyPressed = ScreenSaverWidget.onClose
ScreenSaverWidget.onTap           = ScreenSaverWidget.onClose
ScreenSaverWidget.onExitScreensaver = ScreenSaverWidget.onClose
```

⚠️ 这是**赋值**，不是虚方法调用 —— 三个字段在**基类定义时**就绑定了「基类当时那个函数对象」。
子类（我们的 `R7sScreenSaver`）只覆盖 `onClose`，**不会**影响这三个字段：
`onTap` 沿 metatable 链查到的是**基类那个值**。

⇒ 后果链（逐条可复现）：

1. 点屏 ⇒ 走**基类** `onClose` ⇒ `UIManager:close(self)`（**无参**）
2. 无参 `close` ⇒ `_refresh(nil)` ⇒ `uimanager.lua:1122-1127` **直接 `return`，什么都不刷**
3. e-ink 保持最后一帧 ⇒ **锁屏画面不消失** ⇒ 用户只觉得「点屏没反应」

⇒ **解法**：在 `r7s-screensaver.lua` 里把三个字段**重新绑到我们自己的 `onClose`**：

```lua
R7sScreenSaver.onTap             = R7sScreenSaver.onClose
R7sScreenSaver.onAnyKeyPressed   = R7sScreenSaver.onClose
R7sScreenSaver.onExitScreensaver = R7sScreenSaver.onClose
```

⚠️ **同理，`onCloseWidget` 的状态复位必须放在我们自己覆盖的那个函数里** ——
因为**点屏解锁根本不走 `unlock_screen()`**（它走的是框架的 `onTap → onClose → close` 这条链）。
若复位只写在 `unlock_screen()` 里 ⇒ 点屏解锁后 `Device.r7s_lock` 仍指向一个已 close 的 widget、
`r7s_screen_off` 仍是 true ⇒ 下一 tick 的收尾被 `if self.r7s_lock then return end` 挡掉
⇒ 前光不亮、**`Resume` 不广播** ⇒ 插件**永久停报**（正是 I6 要防的），
而且之后再按电源键会走「解锁」分支 ⇒ **再也上不了锁**，直到 KOReader 重启。

⇒ **状态复位放在 `R7sScreenSaver:onCloseWidget`（唯一写入口）**，并且**只当「我才是当前锁屏」时才复位**：

```lua
if Device.r7s_lock == self then
    Device.r7s_lock = nil
    Device.r7s_screen_off = nil
end
```

### 2.11 读回判据**只能用 `package.loaded`**，不能 `require`

> 2026-11-03 第四轮评审补入。

框架自己读 UI 实例是这么写的（`screensaver.lua:347`）：

```lua
require("apps/reader/readerui").instance or require("apps/filemanager/filemanager").instance
```

⚠️ **我们不能照抄**：`apps/filemanager/filemanager` 在**阅读态根本没被加载**
⇒ `require` 会把整个文件管理器（`menu` / `booklist`）**现装一遍** ——
而这一步正好落在「按电源键 → 锁屏」这条路径上（同 §2.9 的加载成本问题）。
`apps/reader/readerui` 同理。

⇒ 改成**只查不装**：

```lua
local ui = (package.loaded["apps/reader/readerui"] or {}).instance
        or (package.loaded["apps/filemanager/filemanager"] or {}).instance
```

⚠️ **读回失败时日志要带标记**：`pcall` 失败时第二个返回值是**错误字符串**，
`suspended` 会变成那段错误文本 ⇒ 日志打成「插件 suspended=<错误文本>」，
V1 一眼看过去像「状态不对」而不是「读回失败」。
⇒ 失败时补一个 `（读回抛错）` 标记。

⚠️ **广播之后必须立刻 `io.stdout:flush()`**（2026-11-03 实测）：
`logger.lua:87` 最后一行就是 `return io.write(...)`，**全仓没有任何 `io.stdout:flush()`**
⇒ stdout 重定向到 `/tmp/ko.out` 时是 4 KB **块缓冲**
⇒ 启动那批日志刷得出去，后面这一两行 `r7s: 广播 …` 却**一直躺在缓冲里**
⇒ 按完电源键立刻 grep `/tmp/ko.out` **什么都没有** ⇒ **看起来像「广播没发生」（假失败）**。
⇒ 只在状态翻转时 flush 一次 ⇒ 代价可忽略。

---

## 3. 方案比较与选择

| | **A（选中）** 锁屏挂框架栈 + 广播 Suspend/Resume | B 只加信号，锁屏维持自绘 | C 插件侧打补丁读自有标志位 |
|---|---|---|---|
| 插件改动 | **零** | 零 | 要维护分叉，每次插件升级重打 |
| 归位框架栈（G1） | 是 | 否（以后还要再迁一次） | 无关 |
| 语义污染 | 借用框架 `"Suspend"`，**全部**订阅者已逐个审计（§2.6，含插件侧与唯一能碰 wifi 的那个） | 同左 | 无 |
| 与上游 issue 的关系 | 「我们补上自己缺的这一半」⇒ 上游 PR 只需补 `rt` 真实耗时与 idle 闸门 | 同左 | 变成「插件得改」，推高上游改动量 |
| 额外结构 | 多一个 `ScreenSaverWidget` 子类文件 | 无 | 插件补丁 + 标志文件协议 |

**选 A。** 理由：① 零插件改动是本设计最大的价值（§2.4/§2.5）；② G1 是用户的原始诉求；
③ 借用框架事件正是「上游死钩子该接的事件」，一鱼两吃；④ B 的「以后还要再迁一次」是纯浪费。

---

## 4. 目标架构

### 4.1 状态机

```
                 ┌──────────── 用户按电源键 ────────────┐
                 │                                      ▼
        ┌────────────────────┐              ┌──────────────────────┐
        │  PRESENT（在场）   │              │ ABSENT（离开）        │
        │                    │              │                      │
        │  · 屏幕正常        │  电源键 →    │  · 锁屏画面（电源键） │
        │  · 插件在计时      │─────────────►│  · 插件 suspended     │
        │                    │              │                      │
        │  空闲超时 →        │              │  任何输入 →           │
        │  （不锁屏，仅停报）│◄─────────────│                      │
        └────────────────────┘   Resume     └──────────────────────┘
                 ▲                            ▲
                 └── 有输入（**不含电源键**）─┘
```

不变式：
- **ABSENT ⟺ 已经广播过 `"Suspend"`**；PRESENT ⟺ 已经广播过 `"Resume"`。**成对，不重复发。**
- 电源键锁屏是 **ABSENT 的一个子状态**（`locked = true`）；空闲判定是另一个（`locked = false`）。
- **电源键不算「用户回来」**（否则空闲态按电源键会连发 Resume+Suspend，见 I9）。
- **「离开」必须能回到「在场」（I12）** —— 空闲判定**只会**把状态置为离开；
  **恢复的唯一路径是输入钩子**（任何**非电源键**输入 ⇒ 广播 `"Resume"`）。
  没有这条 ⇒ 插件**永久停在 suspended**（`read_report.suspended` 再也回不来 ⇒ 时长闸门永远关着）。
- **回到「在场」时必须刷新空闲计时（I12 的配套）** —— 解锁走的是**电源键**，
  而电源键按 I9 **不算输入** ⇒ 若不刷新 `last_input`，
  下一个 tick 会因为「距上次输入太久」**立刻又判「离开」** ⇒
  用户明明在读，时长闸门却关上了。⇒ 状态切回「在场」的那一瞬间就要刷新计时。

### 4.2 组件

| 组件 | 位置 | 职责 |
|---|---|---|
| `R7sLockScreen`（改造） | `build/r7s/koreader-port/r7s-lockscreen.lua` → 装机为 `frontend/device/r7s/lockscreen.lua` | **纯绘制内容**：K 图案 + 中文提示。删掉 `onTap` / `unlock()` / `on_unlock`（解锁交给框架，单一路径）；**文件头的「用法」注释同步改**（§5） |
| `R7sScreenSaver`（新增） | `build/r7s/koreader-port/r7s-screensaver.lua` → 装机为 `frontend/device/r7s/screensaver.lua` | `ScreenSaverWidget:extend{}`：① 把 `R7sLockScreen` 作为 `widget` 塞进框架的 `ScreenSaverWidget`；② **复刻 §2.9 的五项**（`covers_fullscreen` / `modal` / `dithered` / `setIgnoreTouchInput(false)` / `show(...,"full")`）；③ **覆盖 `onClose`**：`UIManager:close(self, "full")` —— ⚠️ 机制要说准：基类 `onClose` 调的是无参 `UIManager:close(self)` ⇒ `_refresh(nil)` ⇒ **`uimanager.lua:1122-1127` 直接 `return`，什么都不刷**（**不是**「局部刷新」）；框架之所以不残影，靠的是基类 `onCloseWidget` 里那句 `setDirty(nil, "full")`（`screensaverwidget.lua:70`）排了一次全刷。**我们不调基类 ⇒ 必须自己传 `"full"`** ⇒ `close` 走 `setDirty(剩余窗口) + _refresh("full")` ⇒ **一次全刷、无残影**。⚠️ 同时**保留基类的 `arg.keep_screensaver` 提前返回**（`screensaverwidget.lua:48`；`uimanager.lua:83/101` 的 poweroff/reboot 靠它保住息屏画面）；④ **覆盖 `onCloseWidget`**：**不调基类**（基类会 `setDirty(nil,"full")`，此刻锁屏还在栈上 ⇒ 全刷会把锁屏再画一遍），只做「广播 `OutOfScreenSaver` + `Screensaver:cleanup()`」**+ 状态复位**（`Device.r7s_lock` / `Device.r7s_screen_off`，**只当 `Device.r7s_lock == self` 才复位** —— §2.10：状态复位**必须**在这里，因为点屏解锁**根本不走** `unlock_screen()`）；⑤ **解锁收尾（开前光 + 广播 Resume）挪到下一 tick**（锁屏离栈之后）；⑥ ⚠️ **必须把 `onTap` / `onAnyKeyPressed` / `onExitScreensaver` 三个字段重新绑到我们自己的 `onClose`** —— 基类那是**赋值绑定**，子类覆盖 `onClose` 不会影响它们（§2.10）⇒ 不重绑则点屏走基类的无参 `close` ⇒ `_refresh(nil)` 什么都不刷 ⇒ **锁屏画面不消失**；⑦ ⚠️ **不顶层 require `ui/screensaver`**（§2.9 的加载成本：它会拖进 25 个依赖，正好落在第一次按电源键上）⇒ 只从 `package.loaded` 捡，捡不到就手工复位 `cleanup()` 里**对我们有意义**的那两行 Device 标志；⑧ ⚠️ `onCloseWidget` 里**状态复位与 `require` 分开两个 pcall** —— 否则 `require` 抛了会把复位一起吃掉 ⇒ `r7s_lock` 卡住 ⇒ 再也上不了锁 |
| `Device:r7s_set_user_present(present)`（新增） | `device-r7s.lua` | 状态机的唯一写入口：置状态 ⇒ 广播 `"Suspend"`/`"Resume"`（成对、幂等）⇒ **广播后立刻读回插件自己的 `read_report.suspended/state` 并记日志**（§9.1 的验证判据）。⚠️ **参数语义是 `present`**：`true` = 在场 ⇒ 广播 **`"Resume"`**；`false` = 离开 ⇒ 广播 **`"Suspend"`**。⚠️ **实现是模块级函数** `r7s_set_user_present(present)`，`Device:` 这个只是薄包装 —— 因为输入钩子（`:180`）在 `local Device = Generic:extend{`（`:291`）**之前**，且端口里的 `Device` 是**类表不是实例**，钩子里既取不到 `Device` 也不能 `require("device")`（加载期会循环 require ⇒ KOReader 起不来，见 `device-r7s.lua:888-894`）⇒ 状态机必须是**模块级函数**且定义在钩子之前 |
| `Device:r7s_idle_watch`（新增） | `device-r7s.lua` | **不新增钩子**：复用已有的 `r7sActivityStamp`（`device-r7s.lua:472`，本来就在每条输入事件上跑、拿得到同一个 `ev`）—— 在它里面顺手记 `last_input`（**要写在 10 s 节流之前**，否则时间戳会被节流拖后）**并把状态置回「在场」**（I12 的恢复路径）；⇒ 空闲时广播 Suspend；⚠️ **时钟用 `/proc/uptime` 的整秒**（**不是** `UIManager:getElapsedTimeSinceBoot()` —— 那个是微秒定点数 ⇒ 量纲错 10⁶ 倍，见 I11）；用自续 `UIManager:scheduleIn` 定时器比对阈值。⚠️ 阈值来源是**普通文件** `/user/r7s_idle_seconds`（**跨重启有效**；端口**只读一次**进内存 ⇒ 每分钟不再动那张坏卡，见 I13） |
| `Device:lock_screen()` / `unlock_screen()`（改造） | `device-r7s.lua:1111` / `:1136` | 改用 `R7sScreenSaver`；**「已有就复用」改成「按状态判断」**（被 close 掉的 widget 不能再次 show）；进入/退出时调 `r7s_set_user_present` |

### 4.3 时序

**电源键 → 锁屏（离开）**

```
Device:onPowerEvent("Power")            ← 框架 uimanager.lua:58-60 调进来
  └─ lock_screen()
       ├─ 构造 R7sScreenSaver（每次新建，不复用旧对象）
       ├─ uimgr:show(ss, "full")   ← 框架栈；modal / covers_fullscreen / dithered 已复刻
       ├─ UIManager:setIgnoreTouchInput(false)   ← 复刻框架行为，否则点屏解不了锁
       ├─ powerd:turnOffFrontlight()
       └─ （先 forceRePaint 把 K 画出来 —— 见下面的「为什么先出画面」）
       └─ r7s_set_user_present(false)  ⇒  UIManager:broadcastEvent(Event:new("Suspend"))
            ├─ 插件 onSuspend → read_report:on_suspend()（suspended=true ⇒ 停表）
            │                  → progress_sync:on_suspend()
            ├─ 其余订阅者（§2.6，已审计；注意 ReaderStatistics 会多一次 SD 落盘）
            └─ 广播后读回插件字段并记日志 + **立刻 `io.stdout:flush()`**（§9.1）
```

⚠️ **为什么先出画面、再广播**（2026-11-03 订正）：
`UIManager:show()` 只是**标脏**，真正的 paint 在本轮末尾的 `_repaint`；
而广播 `"Suspend"` 会**同步**跑 `ReaderStatistics:onSuspend` → `insertDB()`
（一次 SQLite 事务），后面还跟着 `r7s_log` 写 `/user`
⇒ **两次 SD I/O 夹在「按电源键」与「K 出现」之间**（这张卡的 RTO ≈1 s）。
⇒ 端口在 `show` 之后补一次 `forceRePaint()`（`uimanager.lua:1326` = `_repaint()`；
它画完就 `self._dirty[widget] = nil` ⇒ 本轮末尾**不会二次刷新**）。
⚠️ **绝不能改成延后广播**（`scheduleIn`）：那会出现「Suspend 晚于下一次输入的 Resume」的
**倒序** —— 此时状态还是「在场」⇒ 钩子里的 Resume 被幂等吞掉
⇒ 人明明回来了却停在 suspended。**广播必须同步。**

> ⚠️ **参数语义**：`r7s_set_user_present(present)` —— `false` = **离开** ⇒ 广播 `"Suspend"`；
> `true` = **在场** ⇒ 广播 `"Resume"`。**别写反**（v3 之前的草稿在这里写反过）。

**解锁（回来）** —— 两条入口必须汇到同一个幂等收尾：

```
入口① 用户点屏
  └─ 框架 ScreenSaverWidget:onTap
       ⚠️ onTap 在基类里是**赋值**绑到 ScreenSaverWidget.onClose 的（screensaverwidget.lua:58-60）
          ⇒ 我们必须把它**重新绑到自己的 onClose**（§2.10），否则走的是基类的无参 close
       └─ 【我们的 onClose】UIManager:close(self, "full")

入口② 用户再按电源键
  └─ Device:onPowerEvent("Power") → 已在锁屏 → unlock_screen()
       └─ 关闭 R7sScreenSaver（同样走 "full"）⇒ 触发 ① 的关闭链

UIManager:close(widget, "full") 的内部顺序（uimanager.lua:215-284）
  1. widget:handleEvent("FlushSettings")
  2. widget:handleEvent("CloseWidget")  ← 我们的 onCloseWidget 在这里跑
       ├─ 广播 "OutOfScreenSaver"
       ├─ Screensaver:cleanup()（**只在它已被加载时**；否则手工复位那两行 Device 标志 —— §2.9）
       ├─ ⚠️ 这里**不做** setDirty / forceRePaint（锁屏此刻还在栈上）
       └─ ⚠️ **状态复位放这里**（不是 unlock_screen）：Device.r7s_lock = nil、
          Device.r7s_screen_off = nil（**只当 Device.r7s_lock == self 才复位**）
          —— §2.10：点屏解锁根本不走 unlock_screen()，复位只写在那边 ⇒
          状态机卡死 ⇒ 插件永久停报 + 再也上不了锁
  3. 从 _window_stack 摘掉锁屏、_dirty[锁屏] = nil
  4. 给剩余窗口标脏 + self:_refresh("full")  ← **一次全屏刷新，无残影**
     （`_refresh` 是**入队**的：实际绘制发生在主循环里、close 返回之后 ⇒ 此时锁屏已不在栈上）

下一 tick（锁屏已离栈）—— 我们的收尾
  UIManager:scheduleIn(0, function()
      ⚠️ 先判互斥：if self.r7s_lock then return end    ← 又上锁了就别收尾
         （或用 epoch/token：收尾只对「自己发起的那次解锁」生效）—— 否则
         「解锁 → 立刻再按电源键上锁」的间隙里，这个回调会去开前光并广播 Resume，
         而屏幕其实锁着（unlock_screen() 与 onCloseWidget() 各排一个回调时更易触发）
      powerd:turnOnFrontlight()
      r7s_set_user_present(true) ⇒ broadcast "Resume"
        ├─ 插件 onResume → read_report:on_resume()（suspended=false）
        ├─ 广播后读回插件字段并记日志
        └─ ⚠️ 同时**刷新空闲计时**（I12 的配套：解锁走电源键，电源键不算输入）
  end)
```

⚠️ **为什么收尾必须挪到下一 tick（I8）** —— 机制要说准：

① `onCloseWidget` 执行时锁屏**还在 `_window_stack` 上**（`uimanager.lua:225` 的 `handleEvent("CloseWidget")`
早于 `:232-237` 的摘栈）⇒ 此刻 `setDirty("all")` 会把**锁屏自己**标脏（它还是栈顶），
而 `forceRePaint()` ⇒ `_repaint()` 是**同步**的 ⇒ **当场把锁屏再画一遍** ⇒ 随后摘栈 + `_refresh("full")`
又刷一次正文 ⇒ **两次全刷**。
（⚠️ 对比：基类那句 `setDirty(nil, "full")` 只**入队**不立即画，且不标脏任何东西 ⇒ 它本身无害；
**真正有害的是「标脏 + 同步重绘」这个组合**。）
② 此刻广播 `"Resume"` 会命中 `ScreenSaverWidget:onResume`（`screensaverwidget.lua:81`）⇒ 把
`Device.screen_saver_lock` 翻成 `true`，而基类 `Screensaver:cleanup()` 刚把它置 `false`
⇒ 顺序变成 false→true，**留一个假 flag**（目前没人读它，因为 generic 的 `onPowerEvent` 被我们 override，
但和 ① 一起修掉更干净）。
③ 排队的收尾回调**必须与「再次上锁」互斥**（回调开头 `if self.r7s_lock then return end`，
或用 epoch/token）—— 否则解锁后立刻再按电源键上锁的间隙里，收尾会去开前光并广播 `Resume`。

⚠️ **`unlock_screen()` 与 `onCloseWidget()` 都可能先跑到**（电源键路径里我们先关 widget、
widget 的 `onCloseWidget` 又回头调 `unlock_screen()`）⇒ **两处都要过同一个幂等闸门**
（同一个 `r7s_user_present` 状态 ⇒ `r7s_set_user_present` 幂等 ⇒ `Resume` 只广播一次，I6）。
⚠️ **但状态复位只写在 `onCloseWidget`**（§2.10）—— `unlock_screen()` 里**不**清 `r7s_lock`：
两处各写一半 ⇒ 点屏解锁后状态机卡死。

**空闲（离开，但不锁屏）**

```
定时器（每 60 s）
  └─ now - last_input > IDLE_SEC 且当前 PRESENT
       └─ r7s_set_user_present(false) ⇒ broadcast "Suspend"     ← 屏幕不变、无画面
          （插件停报；用户看不到任何变化）

设备级输入钩子（registerEventAdjustHook，r7sActivityStamp）
  ├─ 事件是 KEY_POWER ⇒ 【不】当作「用户回来」（I9：否则会连发 Resume+Suspend）
  ├─ 其余输入 ⇒ 更新 last_input
  ├─ 若当前 ABSENT 且不是电源键 ⇒ r7s_set_user_present(true) ⇒ broadcast "Resume"
  │     （I12 的恢复路径 —— 没有它，插件会永久停在 suspended）
  └─ 回到「在场」时**刷新空闲计时**（解锁走电源键 ⇒ 不刷新的话下一个 tick 会立刻又判「离开」）
```

---

## 5. 文件改动清单

| 文件 | 改动 | 性质 |
|---|---|---|
| `build/r7s/koreader-port/r7s-lockscreen.lua` | 删 `onTap`/`unlock()`/`on_unlock`，改为纯绘制内容；**改文件头的「用法」注释**（现在还写着 `LockScreen:new{on_unlock=...}` 的旧用法）；**订正「不用上游 screensaver 因为 portrait 切旋转」那段错误注释** | 改 |
| `build/r7s/koreader-port/r7s-screensaver.lua` | **新增**：`R7sScreenSaver = ScreenSaverWidget:extend{}`（复刻五项 + 覆盖 `onClose`/`onCloseWidget`） | 新增 |
| `build/r7s/koreader-port/device-r7s.lua` | 新增**模块级** `r7s_set_user_present(present)`（唯一写状态的地方）+ `Device:r7s_set_user_present()` 薄包装 + `r7s_idle_watch`；改造 `lock_screen()` / `unlock_screen()`（去掉「已有就复用」；`lock_screen` 里 **show 与 setIgnoreTouchInput 拆两个 pcall** + **先 `forceRePaint` 再广播**）；空闲钩子挂到已有的 `registerEventAdjustHook` 上，并在其中**恢复「在场」+ 刷新空闲计时**；**读回判据用 `package.loaded`（不 `require`，§2.11）+ 广播后立刻 `io.stdout:flush()`（§9.1）** | 改 |
| `build/r7s/koreader-port/apply.sh` | 安装新增文件（`r7s-screensaver.lua` → `frontend/device/r7s/screensaver.lua`）、保留 `.r7sorig` 幂等回退；同步更新文件清单注释 | 改 |
| `artifacts/` | **落一份微信读书插件源码快照**（`weread.koplugin/` 至少 `main.lua` + `weread/lib/{read_report,reader_lifecycle,progress_sync,settings}.lua`）⇒ 让 §2.4/§2.5 的行号在仓库里可复核 | 新增 |
| `docs/07-hardware/SPEC-device-facts.md` | 订正 §10.3 / §10.4 | **已改**（2026-11-03，commit `f1edee4`） |
| `docs/handoff/2026-11-02-weread-reading-time-wall-clock-inflation.md` | 订正 §9.3 / §9.4 / §9.5 | **已改**（2026-11-03，commit `f1edee4`） |
| `PROGRESS.md` | 新增本条 Open；订正微信读书那条 Verify 的 `Awaiting` | **已改**（2026-11-03，commit `f1edee4`） |

**装机路径**：**统一走 `apply.sh`**（幂等 + 装前语法自检 + 备份）——
「Mac 改源 → `/tmp/ko-port/` → 设备 `wget` → `sh /tmp/ko-port/apply.sh /user/koreader /tmp/ko-port`
→ `sh /user/r7s_ko_switch.sh reload`（只重启 KOReader，不碰 Qtopia）→ 抓日志验证」。
⚠️ **不许手工 `cp` 绕过 `apply.sh`**（否则两套装机路径、`.r7sorig` 不会生成）。
⚠️ `apply.sh` 的 `backup()` 只覆盖 `frontend/device.lua` 与 `frontend/device/generic/device.lua`
⇒ **`frontend/device/r7s/*` 必须另留一份日期备份**，落在 `/user/r7s_bak/<日期>/`
（**不能**放 `/tmp` —— 那是 tmpfs，重启即丢）。
⚠️ **设备写操作前先向用户确认。**

---

## 6. 不变量（安全边界）

> 这几条是「出事了就断网/断 telnet/出画面问题」的清单，实现时逐条守。

| # | 不变量 | 怎么守 |
|---|---|---|
| **I1** | **绝不调用 `Device:suspend()` / `Device:_beforeSuspend()`** | 我们只取 `Screensaver` 的**画面**层（自己构造 `ScreenSaverWidget`，不调 `Screensaver:show()` 的策略层）+ 自己广播事件 |
| **I2** | **绝不碰 `disableWifi` / `NetworkMgr`** | 我们端口 `hasWifiToggle = yes` ⇒ generic 电源键路径会关 wifi ⇒ 我们继续**重写** `onPowerEvent`，只接管 `"Power"`，不委托 generic |
| **I3** | **广播 `Suspend` 不会关 wifi** | `hasWifiManager = no`（generic 默认，端口不覆盖）⇒ `NetworkListener:onSuspend` 的 `disableWifi()` 分支进不去（§2.6） |
| **I4** | **新增代码全部 pcall** | 端口里任何未捕获的 Lua 错误会杀 KOReader ⇒ 交还原厂 ⇒ 可能被拆链（AGENTS §0.1）。所有新增路径整体 `pcall` |
| **I5** | **不写 `/user`、不新增设备端进程、不占 evdev 节点** | 状态全在内存；日志写 `/tmp`。⚠️ 空闲阈值也放 **`/tmp`**（不是 `/user`）⇒ 这条不变量**没有例外** |
| **I6** | **广播成对** | 状态机单一写入口保证 `Suspend`/`Resume` 一一对应；否则插件会永久停报 |
| **I7** | **不改插件文件、不改 KOReader 框架文件** | 只改我们自己的 `frontend/device/r7s/*` |
| **I8** | **锁屏收尾（`Resume` 广播 + 前光恢复 + 全量重绘）必须在 widget 真正离开 `_window_stack` 之后执行，且必须与「再次上锁」互斥** | 收尾放 `UIManager:scheduleIn(0, …)`；`onCloseWidget` 里**不**调 `setDirty`/`forceRePaint`；关闭一律用 `UIManager:close(self, "full")`（§4.3）；**收尾回调开头要判 `if self.r7s_lock then return end`**（或用 epoch/token，只对「自己发起的那次解锁」生效）—— 否则「解锁 → 立刻再按电源键上锁」的间隙里，排队的收尾会去开前光并广播 `Resume`，而屏幕其实锁着 |
| **I9** | **空闲唤醒不得由电源键输入触发** | 空闲钩子在设备级 `registerEventAdjustHook` 里分辨 KEY_POWER ⇒ 电源键不触发「Resume」；否则空闲态按电源键会连发 Resume+Suspend（上报开着时 = start→stop 抖动） |
| **I10** | **框架 `Screensaver:show()` 做的五件事必须复刻** | `covers_fullscreen` / `modal` / `dithered` / `setIgnoreTouchInput(false)` / `show(...,"full")`（§2.9）—— 漏任何一项都会出画面问题。⚠️ **第 4 条其实框架白送**（`show` 自己会做，`uimanager.lua:193-196`）⇒ 漏了它**不会**点屏解不了锁；但我们的显式调用**必须在 `show` 之后**，否则会悄悄改掉框架「临时放开、关时复原」的语义。⚠️ **第 5 条只抄意图、不抄参数**（2026-11-04 订正）：本机端口上 `"full"` = 升格 ⇒ GC16 ⇒ 锁屏黑白闪 ⇒ **改用 `"partial"`**（§2.9 表注）；**关闭侧仍是 `close(self, "full")`** —— 那次 GC16 是必须的（PARTIAL 擦不掉 K 的黑像素） |
| **I11** | **空闲判定用单调时钟，且单位是「秒」** | ⚠️ **2026-11-04 真机订正（这条原来写错了）**：**不能用** `UIManager:getElapsedTimeSinceBoot()` —— 它返回 `self._now`，而 `self._now = time.now()` = `time.monotonic_coarse()` = **微秒定点数**（`tv_sec * 1e6`，`ui/time.lua:96,252-259`）**且是 UI 帧缓存值**（KOReader 自己的注释：「不保证新鲜、粒度=一帧」）⇒ 拿它跟秒级阈值比是**量纲错 10⁶ 倍** ⇒ 空闲判定必然误触发。真机实录：报「空闲 **67876000** 秒」= **67.9 秒**（÷ 10⁶），**小于** 120 秒阈值 ⇒ 那次是**误触发**。⇒ **统一用 `/proc/uptime` 的整秒**（CLOCK_BOOTTIME，真单调、墙钟被拨也不受影响）。**禁用 `os.time()`**（墙钟被拨过，SPEC §10） |
| **I12** | **「离开」必须能回到「在场」；且回到「在场」时必须刷新空闲计时** | 空闲判定**只会**置为离开 ⇒ **恢复的唯一路径是输入钩子**（任何非电源键输入 ⇒ 广播 `"Resume"`）；否则插件**永久停在 suspended**（时长闸门永远关着）。⚠️ 解锁走的是**电源键**（按 I9 不算输入）⇒ 状态切回「在场」的那一刻**必须刷新 `last_input`**，否则下一个 tick 会因为「距上次输入太久」**立刻又判「离开」**（用户明明在读却被停报）。⚠️ **例外见 I14**：屏幕还锁着时，输入钩子**不**广播 `"Resume"` |
| **I13** | **空闲阈值放 `/user` 的普通文件（跨重启有效）；**不用** KOReader settings；端口**只读一次**进内存** | ⚠️ **2026-11-05 订正（原文写的是 `/tmp`）**：阈值 = **普通文件** **`/user/r7s_idle_seconds`**（内容 = 秒数；缺/空/非法/越界 ⇒ 0 = 关闭）。**为什么从 `/tmp` 挪走**：`/tmp` 是 tmpfs ⇒ **重启即清** ⇒ 阈值一丢，空闲判定**静默失效**（`threshold == 0` ⇒ 永不上报 `"Suspend"` ⇒「书开着没人看也计时长」照旧发生）⇒ 用户要求这条防护**跨重启有效**。**为什么不用 KOReader settings**：`flushSettings` 退出时会把那个文件**整个重写** ⇒ 运行中手改的那行被冲掉 ⇒ 白测一轮（且这版 KOReader **没有** `G_device_settings`，只有 `G_reader_settings`）。**代价**（`/user` 是正在变坏的 SD 卡，一次 open 可能 ≈1 s）⇒ 端口**只读一次**进模块级缓存，之后每分钟 tick 只用内存值 ⇒ **运行时对坏卡的 I/O = 零**（只有改阈值那一下）。⇒ 菜单里改 ⇒ 写 `.tmp` 再 `os.rename` 原子替换 + 更新内存 ⇒ **下一个 tick（≤60 s）生效**且**跨重启保留**。⚠️ 外部直接改文件 ⇒ **运行中不立刻生效**（要重启 KOReader）——这是「只读一次」的代价，不是 bug。 |
| **I14** | **屏幕还锁着时，任何输入都不得触发「Resume」** | ⚠️ **2026-11-05 真机 bug**：锁屏时用户的手指可能还在屏上（**同一秒**的触摸）⇒ 输入钩子把它当成「用户回来了」⇒ 广播 `"Resume"` ⇒ **插件在锁屏期间重新开始上报**。实录：12:49:29 锁屏 ⇒ `Suspend`（插件确实停报）⇒ 同秒一次触摸 ⇒ `Resume`（又开报）⇒ 直到 12:52:17 空闲判定才停住 ⇒ **多计 2.5 分钟**（`success_count` 17 → 22）。⇒ 判据 = **锁屏 widget 还在窗口栈上**（**不是**「按过电源键」）⇒ 锁着就只更新活动戳、不广播。⚠️⚠️ **栈里放的是「窗口记录」`{x=,y=,widget=}`，不是 widget 本身**（`uimanager.lua:167`）⇒ 必须比 `win.widget`；第一版直接比记录 ⇒ 守卫恒假 ⇒ **13:40 真机复验又触发了一次 Suspend→Resume**（`tools/r7s_port_logic_test.lua` 场景 [13] 已把这条锁死）。✅ **真机复验通过（2026-11-05 15:01:43）**：同一个手势（手指在屏上 + 电源键锁屏）⇒ 锁屏后只有 `广播 Suspend`、**再无 `广播 Resume`**（13:40 旧版本同一手势必定跟一条 Resume）。⇒ **解锁那条路不依赖输入钩子**：`R7sScreenSaver:onCloseWidget`（**先**清 `Device.r7s_lock`，**再**调 `Device:r7s_lock_screen_closed()`）→ 下一 tick 广播 `"Resume"` ⇒ 语义不变（`r7s_set_user_present` 幂等 ⇒ 不会重复广播）。⚠️ 判据用**窗口栈**而不是只看 `Device.r7s_lock` ⇒ 万一 widget 被关掉而 `onCloseWidget` 没跑（状态没复位），输入钩子仍能恢复上报（不会把插件永久卡在 suspended） |

---

## 7. 错误处理与降级

| 失败点 | 表现 | 降级 |
|---|---|---|
| `require("ui/widget/screensaverwidget")` 失败 | 锁屏弹不出来 | pcall 兜住 ⇒ 退回「不显示画面但仍广播 Suspend」（信号优先于画面） |
| 构造 `R7sScreenSaver` 抛错 | 同上 | 同上 |
| 广播事件抛错 | 插件没收到 | 整体 pcall；记日志；状态机仍推进（避免状态与实际不一致） |
| 空闲钩子注册失败 | 空闲判定失效 | 记日志；**电源键路径仍工作**（G2 的主路径不依赖空闲判定） |
| 插件不在 reader 里（在文件管理器） | 插件实例是另一个对象 | `filemanager.lua:417-429` 也会加载插件（我们插件 `is_doc_only = false`）⇒ FM 里也有实例，且 `broadcastEvent` 遍历**所有**窗口 ⇒ 同样生效。**读回判据时两个 UI 的实例都要查**（§9.1） |
| 空闲阈值设为 0 / 未配置 | 空闲判定关闭 | 默认关闭；只有显式配置才启用 |
| **降级态下没有画面** | 用户看不见锁屏 | ⚠️ **解锁入口只剩电源键**（点屏无效，因为没有 widget 接管 tap）⇒ **必须记日志**（"锁屏画面不可用，解锁只能按电源键"），否则用户会以为设备死了；且此时 `r7s_screen_off` 仍为 true ⇒ 电源键仍能解锁 ✓ |

---

## 8. 配置与阈值

| 配置 | 位置 | 默认 | 说明 |
|---|---|---|---|
| 空闲阈值（秒） | **普通文件** `/user/r7s_idle_seconds`（内容 = 纯数字） | **缺/空/非法/越界 = 关闭（0）** | >0 ⇒ 超过该秒数无输入即判离开。⚠️ **不放 KOReader settings**（I13：`flushSettings` 会整个重写 ⇒ 手改被冲掉）；✅ **放 `/user` ⇒ 跨重启有效**（2026-11-05 从 `/tmp` 挪来：tmpfs 重启即清 ⇒ 阈值一丢空闲判定**静默失效**）。⚠️ **端口只读一次**（那张是坏卡，一次 open 可能 ≈1 s）⇒ 外部直接改文件要**重启 KOReader** 才生效；**菜单里改则立即生效**（下一个 tick ≤60 s）。菜单项：**设置 ▸ R7s 设置 ▸ 微信读书时长上报的空闲阈值**（radio：0 / 60 / 120 / 300 / 600；⚠️ **它跟锁屏无关** —— 本机 `supportsScreensaver()` 恒 false ⇒ 空闲绝不自锁，锁屏只走电源键；菜单里必须写清这一点，2026-11-05 用户就误读过；⚠️ **措辞 2026-11-06 改过**：旧的「多久没操作就停止上报时长」太口语 ⇒ 改成「微信读书时长上报的空闲阈值」，档位标签改成「空闲 N 分钟」，且「不会锁屏」那句必须留着） |
| 定时器周期 | 常量 | 60 s | 自续 `UIManager:scheduleIn`（`scheduleIn` **没有返回值** ⇒ 守卫用布尔量 `r7s_idle_started`） |
| 时基 | 固定 | **`/proc/uptime` 的整秒** | 真单调、墙钟被拨也不受影响。⚠️ **不是** `getElapsedTimeSinceBoot()`（**微秒**定点数 ⇒ 量纲错 10⁶ 倍 ⇒ 必然误触发，见 I11 的 2026-11-04 订正） |
| 「离开」判定是否锁屏 | 编译期固定 | **不锁屏** | 用户 2026-11-03 拍板：与 KOReader AutoSuspend 行为一致 |

**默认关闭空闲判定**的理由：本次先验「电源键 → 离开 → 插件停报」这条主路径（G2），
空闲判定（G3）是第二层；阈值取多少是**口味问题**，等主路径验完、看到真实行为再定，
免得一个猜测的阈值把「正在看书但没翻页」误判成离开。

---

## 9. 验证方案

**全程不重开微信读书上报**（N1）⇒ 零封号风险。

> ⚠️ **日志真源会随启动路径变**（2026-11-03 实测）：KOReader 的 `logger` **只写 stdout**
> （设备上没有独立的 log 文件）⇒ **落哪个文件由启动方决定**：
> stock entry 路径（`r7s-stock-entry-patch.sh:156`）⇒ `/tmp/ko_ko.log`；
> **`r7s_ko_switch.sh reload`（`:155`）⇒ `/tmp/ko.out`**。
> 本设计用 `reload` 重启 ⇒ 验收读 **`/tmp/ko.out`**。

### 9.1 判据选型（v1 写错过，已改）

v1 打算用「`progress_sync` 的 suspend 快照上传」当证据 —— **错的**：
`weread/lib/settings.lua:28` `upload_on_close = false`（默认关）⇒ 那条快照**默认永远不发**；
`ReadReport:stop()` 的日志也只在「上报定时器在跑」时才打 ⇒ 上报关着就没有插件侧日志（§2.5）。

⚠️ **还有第二层原因：日志级别也不够。** 能当证据的框架/插件行大多是 `dbg` 级
（`AutoSuspend: onSuspend`、`book updated.`、`close widget:` / `show widget:`），
而 `logger.lua:123` 默认 `Logger:setLevel(LOG_LVL.info)` ⇒ `dbg` 被换成 `noop` ⇒
**默认级别下「grep 不到」同样不构成判据**。开关与验证方式见 §9.2 的 V10 行（「必须先开 debug」）。

**改用「读回插件自己的状态标志」**：
插件实例挂在 UI 的 `self[name]` 上（`readerui.lua:96` / `filemanager.lua:381`，`name = "weread"`），
框架自己也这么拿 UI（`screensaver.lua:347`：`require("apps/reader/readerui").instance or require("apps/filemanager/filemanager").instance`）——
⚠️ 但**我们不能照抄那个 `require`**（§2.11：会把整个文件管理器现装一遍）⇒ 只查 `package.loaded`：

```
local ok2, suspended, state = pcall(function()
    local ui = (package.loaded["apps/reader/readerui"] or {}).instance
            or (package.loaded["apps/filemanager/filemanager"] or {}).instance
    if not ui then return nil end
    local plugin = ui.weread        -- registerModule 挂在 ui[name]（name = "weread"）
    if not plugin then return nil end
    local rr = plugin.read_report  -- ⚠️ 逐层判空：ui.weread 存在 ≠ read_report 存在
    if not rr then return nil end
    return rr.suspended, rr.state
end)
-- Suspend 后 suspended == true 且 state == "suspended"；Resume 后 suspended == false
-- ⚠️ 整段必须 pcall（I4）：任何一层缺失都只是「读不到」，**不能抛**
-- ⚠️ pcall 失败时 suspended 拿到的是**错误字符串** ⇒ 日志要带「（读回抛错）」标记
--    （否则 V1 一眼看过去像「状态不对」而不是「读回失败」）
```

这是**插件自己的字段**，不是我们的猜测 ⇒ **直接证明插件收到了事件并执行了闸门**，
而且**零上报**（上报关着时 `read_report` 不跑，但 `on_suspend()` 照样把 `suspended` 置 true）。

⚠️ **三个字段语义（2026-11-03 实测插件源码）**：

| 字段 | 语义 | 坑 |
|---|---|---|
| `read_report` | 在**插件的 `init`** 里就建好（`main.lua:97`）⇒ 文件管理器里**也有**这个对象 | —— |
| `suspended` | `new()`（`read_report.lua:166-192`）**没有初始化**它 ⇒ 第一次 `on_suspend()` 之前是 **nil** | 看到 `nil` 不代表「读不到」，只代表「还没被 suspend 过」 |
| `state` | `on_suspend()` → `stop("suspend")` ⇒ `"suspended"`；**`on_resume()` 不一定改它** —— `suspended=false` 之后调 `maybe_start()`，而上报**关着** ⇒ `maybe_start` 在 `if not config.enabled then return false, nil, "disabled"` 处**提前返回、不改 `state`** | ⇒ **Resume 之后 `state` 可能仍是 `"suspended"`**，这是**正常**的 ⇒ **V2 只看 `suspended`** |

⚠️ **V1/V2/V7/V8 一律在书里验**：文件管理器里 `read_report` 虽然在，
但**本来就没在计时长** ⇒ 那个闸门在那里没有意义 ⇒ 判据的含义是空的。

### 9.2 验什么

| # | 验什么 | 前置条件 | 怎么验 | 判据 |
|---|---|---|---|---|
| V1 | 广播到得了插件 | KOReader 在跑；**当前 UI 里插件实例存在**；⚠️ **必须先打开一本书、回到正文页**（文件管理器里 `read_report` 也在，但那个闸门本来就没在计时长 ⇒ 判据含义是空的） | 锁屏 ⇒ 读回插件字段 | `read_report.suspended == true` 且 `state == "suspended"` |
| V2 | 回来能恢复 | 同上 | 解锁 ⇒ 再读回 | `read_report.suspended == false`（**不得永久停报**）。⚠️ **`state` 可能仍是 `"suspended"`**（上报关着 ⇒ `maybe_start` 提前返回不改 `state`，见 §9.1）⇒ **只看 `suspended`** |
| V3 | 成对、不重复 | 同上 | 连续按电源键多次 | `Suspend`/`Resume` 计数严格相等；状态机日志无抖动 |
| V4 | 没关 wifi、telnet 不断 | — | 锁屏期间从 Mac 连 | `nc -z $IP 2323` 仍通；`wpa_cli -i wlan0 status` 的 `ip_address=` 不变 |
| V5 | 屏幕画面正常 | — | 人眼 | 锁屏仍是 K 图案 + **「点屏幕或按电源键解锁」**（文案随「点屏也能解锁」改了）；**解锁后无残影**（这是 I8 的验收点：不能出现「锁屏→锁屏→正文」两次全刷） |
| V6 | 解锁路径 | — | 人眼 | 点屏可解锁；再按电源键可解锁；两种都能恢复 |
| V7 | 空闲判定 | 阈值设 60 s（写 **`/tmp/r7s_idle_seconds`**）；**在书里** | **完全静置** 2 分钟 | 日志出现 `r7s: 空闲 … 秒 ⇒ 判为用户离开（不锁屏）`；`suspended == true`；**再碰一下屏幕 ⇒ 立刻 `false`**（这条验的是 I12 的恢复路径） |
| V8 | 不误伤 | 同上 | **每 30 s 至少翻一页或点一次屏，连续 3 分钟** | 日志里**不出现** `判为用户离开`；`suspended` 保持 false。⚠️ 原写法「正常阅读 3 分钟不出现 Suspend」**必然失败**（阈值 60 s 时「3 分钟没翻页」就是合法的「离开」）⇒ 判据必须是**持续有输入** |
| V9 | **端到端（下一阶段才做）** | 需重开上报 | 重开上报后锁屏 5 min ⇒ 查服务端 | 服务端 `totalReadTime` 在锁屏期间**不增长**，解锁后恢复增长 |
| V10 | 订阅者实证（**判据已重写**） | ⚠️ **必须先开 debug**：`settings.reader.lua` 的 `debug` 键（`reader.lua:73` **只在启动时读** ⇒ 改完要重启 KOReader）。**为什么必须开**：`logger.lua:123` 默认 `Logger:setLevel(LOG_LVL.info)`，而 `setLevel`（`:108-117`）会把 `dbg` 换成 `noop` ⇒ 默认级别下 `AutoSuspend: onSuspend`、`book updated.` 这些**永远不会输出** ⇒ 「grep 不到」**什么都没证明** | 锁屏后查日志 **+ 查设备层事实** | **① 阳性对照**：`close widget:`/`show widget:`（`uimanager.lua:220/165` 的 dbg 行）计数 **> 0** ⇒ debug 确实开着；**拿不到 ⇒ 判「未验」，不是「通过」**。**②** `AutoSuspend: onSuspend`（`autosuspend/main.lua:345`，dbg 级）**不应**出现 —— ⚠️ 但这是**结构性不可能**（`main.lua:4-6`：`if not Device:canSuspend() then return { disabled = true, } end` ⇒ 插件根本没被实例化）⇒ 只是**旁证**；出现了 ⇒ 立刻停下重新评估（I1/I2）。**③** `book updated.`（`statistics/main.lua:907`，dbg 级）**阅读中**锁屏应多一行 ⇒ 核对 R8 记账（文件管理器里锁屏**不该**多，守卫 `:913-915`）。**④ 主判据（设备层事实，比日志硬）**：`wlan0` 还在、telnet 还通、KOReader 进程还在、`/proc/uptime` **没有跳变**（跳变 = 进过 standby = 发生了真挂起） |
| V11 | 锁屏 widget 不可复用 | — | 连续锁屏/解锁 3 轮 | 第 2 轮起锁屏**照常出现**（不复用已 close 的对象 ⇒ 不崩、不空屏） |

**可自动验**：V1–V4、V7–V8、V10–V11（读插件字段 + 端口日志 + `nc` 探活）。
**必须人眼**：V5、V6（面板实际出图 + 真实触控手感 + 有无残影/双刷）。
**V9 属于 R2**（重开上报的决策），本次不做。

---

## 10. 明确不做（YAGNI）

- 不做「锁屏密码」「指纹」「手势解锁」——框架的 `ScreenSaverLockWidget` 已有手势解锁，我们不用它。
- 不做多屏/彩屏/图片息屏主题——用户要的是自己的 K 图案。
- 不启用 KOReader 的 AutoSuspend 插件（本机已被 `canSuspend = no` 挡在加载之前；**不要**给端口加 `canSuspend = yes`）。
- 不让 `supportsScreensaver()` 变 true（框架里只有 kindle/kobo 查它，无收益）。
- 不改 `Screensaver:show()` 的策略层（`screensaver_type` 等设置对 R7s 无意义）——但**它的五项副作用要复刻**（§2.9）。
- 不重开微信读书上报（本次只验机制）。
- 不引入「锁屏密码」「多锁屏模式」等新概念。

---

## 11. 旧结论订正（**已改**，2026-11-03，commit `f1edee4`）

| 位置 | 旧结论 | 订正 | 状态 |
|---|---|---|---|
| `docs/07-hardware/SPEC-device-facts.md` §10.3 | 「插件的 `onSuspend` 是**死代码**」 | **错**：它是**从未被触发**的活代码；只要广播 `"Suspend"` 就会自动生效（§2.3/§2.4） | ✅ 已改 |
| 同上 §10.4 | 「自绘息屏只动面板、不通知 reader 生命周期」 | 事实成立，但**解法不需要改插件**（广播即可） | ✅ 已改 |
| `docs/handoff/2026-11-02-weread-reading-time-wall-clock-inflation.md` §9.4 | 「插件两处真问题：② `onSuspend` 是死代码」 | 订正为「`onSuspend` 接线在**插件侧是好的**，缺的只是**有人广播事件**」 | ✅ 已改 |
| 同上 §9.5 | 「要干净必须动插件」「`onSuspend` 接线指望不上」 | 订正：「停报」这一环**我们自己能补**（零插件改动）；仍需上游改的是 `rt` 真实耗时与 idle 闸门 | ✅ 已改 |
| `build/r7s/koreader-port/r7s-lockscreen.lua` 头部注释 | 「不用上游 screensaver 因为 portrait 会切旋转」 | **证伪**：`modeExpectsPortrait()` 只对图片类模式为真 | ⬜ 待改（实施时一起） |

---

## 12. 遗留与后续

| # | 事项 | 状态 |
|---|---|---|
| R1 | 上游 issue 怎么提 | **暂缓**（用户拍板：先补能力、看缓解效果，再定 issue 形态）。本设计让 issue 的内容变简单：我们已补上「事件接线」，上游要补的是 `rt` 真实耗时 + idle 闸门 |
| R2 | 是否重开微信读书上报 | V1–V11 验完再定；端到端证据是 V9。**2026-11-03 用户拍板：开发完再开，现在不开**（上报保持关闭 ⇒ 零封号风险） |
| R3 | 空闲阈值取多少 | 等 V7/V8 的真实观感再定（默认关） |
| R4 | 泄漏的 WeRead api_key / cookies 是否轮换 | **2026-11-03 用户决定：不轮换**（「算了，下次注意」）。已做的补救：仓库里那两处 `api_key` **真实值已脱敏**（`docs/handoff/2026-10-28-weread-qr-shown-and-device-freeze-rootcause.md`）⇒ 当前工作树不再带凭据；⚠️ **原始值仍在 git 历史里**（要彻底抹掉需要改写历史 + 强推，且只有配合轮换才有意义）。「下次注意」已落成机制：实施计划 Task 1 Step 4 的**密钥扫描**扩大到**全仓**（不只是 `artifacts/`） |
| R5 | 「插电保活 + 空闲」与本设计的空闲信号叠加 | 两者独立：一个是**设备睡**（拔电），一个是**插件停报**（任何时候）。同时存在时行为需在实施计划里写清优先级 |
| R6 | **前光最低档**：`generic/powerd.lua:160` `fl_intensity == fl_min` ⇒ `turnOnFrontlight` 直接 `return false` | 本机 `fl_min = 0` ⇒ 「最低档 = 关」⇒ 解锁不亮是**正确行为**，不是 bug；但 `fl_min > 0` 的设备会中招 ⇒ 记一笔，不改 |
| R7 | **插件源码 + KOReader 设置快照**落 `artifacts/` | 实施计划第一步做 ⇒ 让 §2.4/§2.5 的行号在仓库里可复核（AGENTS：结论要能指到可复现证据）。⚠️ `settings.reader.lua` 这类 **Lua 表序列化文件行号会随写入顺序漂移** ⇒ 文档里只引**键值**（`plugins_disabled == {}`、`profiles_autoexec == {}`），快照进 `artifacts/` 后再引行号 |
| R8 | `ReaderStatistics` 在**阅读中**每次锁屏多一次 SQLite 事务（BEGIN/INSERT/COMMIT） | `insertDB()` 有守卫（`:913-915`）⇒ **文件管理器里锁屏不写**，只有打开文档时才写。已知代价（我们的 `/user` 是正在变坏的 SD 卡）⇒ 不在本次解决；但它也说明**不宜乱发 Suspend/Resume** ⇒ 与 I6/I9 呼应。判据：开 dbg 后看 `statistics` 的 `"book updated."` 是否随每次锁屏多一行 |
