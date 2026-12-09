# KOReader 里电源键不锁屏：根因（KOReader 侧 vs 原厂侧）

**日期**：2026-10-21 ｜ **状态**：根因已定位（纯代码/文档取证，未上真机） ｜ **设备状态**：本次会话设备离线（`r7s_find.py` rc=1），全部结论来自仓库内 KOReader 源码与已归档的原厂证据

> 提问：**「KOReader 开机启动之后，电源键没法锁屏，锁屏是不是在原生 Qtopia 里？」**
> 结论：**是**，真锁屏/睡眠在原厂；但 KOReader 侧电源键失效的原因**不是**「屏保不睡」，而是**按键事件被静默丢弃**——本文件给出逐段证据。

---

## 1. 一句话

KOReader 的电源键事件在 `Input → UIManager → Widget` 这条链上**断了**：它被转成字符串
`"PowerPress"`，而**没有任何处理器注册这个键**，字符串最终落到 widget 的
`self[event.handler]`（此时 `event` 是字符串、`event.handler` 是 `nil`）⇒ **静默丢弃，
不报错、不进日志**。

⇒ 现象是「按电源键**完全没反应**」，而不是「屏保出来了但不睡」。

---

## 2. 逐段证据（KOReader v2026.07.1，`build/r7s/dist/koreader/`）

### 2.1 端口映射是对的

`build/r7s/koreader-port/device-r7s.lua`：

```lua
power_dev = "/dev/input/event0",       -- :217
...
[116] = "Power",                        -- :294  KEY_POWER (pmu1736-powerkey)
...
self.input:open(self.power_dev)         -- :305
```

`event0` 确实是电源键：`docs/07-hardware/SPEC-device-facts.md:201` 记
`event0=pmu1736-powerkey`(KEY_POWER=116)，且**原厂 qpe 也持有 event0** ⇒ 该节点确实会产出事件
（原厂电源键能用就是证据）。内核侧 `B: KEY=100000` 只有 bit20 一个位 ⇒ 单键 KEY_POWER。

### 2.2 第一段：`Input:handleKeyBoardEv` 把 "Power" 变成字符串

`frontend/device/input.lua:832-840`：

```lua
if keycode == "Power" then
    -- Kobo generates Power keycode only, we need to decide whether it's
    -- power-on or power-off ourselves.
    if ev.value == KEY_PRESS then
        return "PowerPress"
    elseif ev.value == KEY_RELEASE then
        return "PowerRelease"
    end
end
```

注意它**不是** `Event:new("PowerPress")`，而是**裸字符串**。
（`fake_event_set` 的检查在它前面，而 `Power` 不在 `fake_event_set` 里，
所以一定走到这个分支。）

### 2.3 第二段：`UIManager` 找的是另一个键名

`frontend/ui/uimanager.lua:58-60`：

```lua
Power = function(input_event)
    Device:onPowerEvent(input_event)
end,
```

⇒ 这个 handler 的键是 **`"Power"`**，而第 2.2 段发出来的是 **`"PowerPress"`**。
**键名对不上 ⇒ 这个 handler 永远不会被调用。**

全仓只有 4 个平台注册了 `PowerPress` / `PowerRelease`
（`cervantes` / `sony-prstux` / `remarkable` / `sdl` 的 `setEventHandlers`），
**R7s 走的是 `generic`，没有注册** ⇒ `handleInputEvent` 找不到命名 handler，
落到 `__default__ → UIManager:sendEvent("PowerPress")`。

### 2.4 第三段：字符串在 widget 层被丢弃

`frontend/ui/widget/eventlistener.lua:34-39`：

```lua
function EventListener:handleEvent(event)
    if self[event.handler] then
        return self[event.handler](self, unpack(event.args, 1, event.args.n))
    end
end
```

`event` 是字符串 ⇒ `event.handler` 是 `nil` ⇒ `self[nil]` 为 `nil` ⇒ 事件消失。

**离线复现（LuaJIT，照抄上面两段源码）**：

```
== sendEvent("PowerPress") reaching a widget ==
  event type=string   event.handler ->  nil
  self[event.handler] ->  nil
  ==> NO HANDLER, event DROPPED
```

（`pcall` 返回 `true`，**不抛错** ⇒ 静默，符合「按了没反应」而不是「崩了」。）

### 2.5 顺带订正一处旧记录

`docs/handoff/2026-10-20-restore-scene-notes.md:95-99` 写的是
「电源键 event0(KEY_POWER=116) → UIManager:59 → Device:onPowerEvent() ⇒ 现在按电源键只刷一张屏保、设备根本不睡」。

**这条链的第 2 段就是错的**：`onPowerEvent` 在 generic/R7s 上**根本收不到**电源键。
那一段是在做技术路线推演时按「事件能到」假定的，不是实测结论。
⇒ 应订正为：**当前按电源键什么都不会发生**（连屏保都不出）。

---

## 3. 即使把派发修好，还有两道闸门

| # | 闸门 | 事实 | 后果 |
|---|---|---|---|
| 1 | **没有「Sleep screen」菜单** | `device-r7s.lua:330` `supportsScreensaver() return false` ⇒ `readermenu.lua:289` / `filemanagermenu.lua:496` 的菜单项不生成；`screenshoter.lua:101` 的「设为壁纸」也没了 | 用户**无法配置**屏保；`screensaver_type` 停在默认 `"disable"`（`screensaver.lua:33`）⇒ `Screensaver:show()` 在 `screensaver.lua:460-462` 直接 return，**画面是空的** |
| 2 | **挂起是空函数** | `generic/device.lua:133` `canSuspend = no`；`generic/device.lua:550` `function Device:suspend() end` ⇒ 真睡不了 | `dispatcher.lua:87` 的 "Sleep" 动作也因 `condition=Device:canSuspend()` 而不显示 |

⇒ 所以「电源键 ⇒ 锁屏」这件事在 KOReader 侧是**三层都没接**：
**事件派发** / **屏保开关** / **真挂起**。

---

## 4. 原厂那边：锁屏/睡眠确实在 Qtopia

四条互相独立的证据：

1. **原厂自带锁屏应用**：`docs/06-koreader-port/2026-10-21-stock-entry-chain-proven-offline.md:136`
   抄的 `/opt_orig/image/opt/Qtopia/etc/zlsapplnk.conf`：
   ```
   [Settings]
   apps=synchronizersetting,upan,remotemanager,pushbookreciever,networksetting,autopoweroff,autolockscreen,systeminfo,SettingMore
   ```
   ⇒ **`autolockscreen` 是原厂设置页里的一个应用**。

2. **原厂 UI 里确实有锁键盘**：`artifacts/probes/bookreader.bin` 字符串含
   `showLockKeypad()` / `hideLockKeypad()` / `screenLockHidded()`
   （另有 `eink::PageLocker::isLocked/startLock`，那是翻页锁，不是屏锁）。

3. **原厂有自己的输入锁开关**：`docs/debug/evidence/vendor-scripts/startqpe_guowen_v6.sh:81-92`
   ```sh
   disable_inputlock() {
       if   [ -f /proc/sys/inputlock ];              then echo 0 > /proc/sys/inputlock
       elif [ -f /sys/kernel/zlsobject/inputlock ]; then echo 0 > /sys/kernel/zlsobject/inputlock
       fi
       lockedfn="/tmp/keypadlocked"
       if [ -f "$lockedfn" ]; then rm -rf "$lockedfn"; fi
   }
   ```
   在开机流程里被调用（`:270`）⇒ 原厂锁屏时会置 `/proc/sys/inputlock` 或
   `/sys/kernel/zlsobject/inputlock`，并用 `/tmp/keypadlocked` 标记。
   ⇒ **这就是原厂锁屏的落点**（KOReader 侧完全没有对等物）。

4. **原厂电源键 ⇒ 睡眠 ⇒ 拆网**：`docs/07-hardware/SPEC-device-facts.md:126`
   ```
   gotosleep_suspend → disconnect_wifi → alarm_suspend（写 /sys/power/state）
   ```
   `docs/handoff/2026-10-18-suspend-rootcause-coldboot-link.md:23` 补：
   `suspend_guowen` 与 `gotosleep_suspend` 都调 `/opt/script/disablewifi`
   （= `ifconfig wlan0 down` + `rmmod bcmdhd`）。
   ⇒ **原厂电源键的完整语义 = 锁屏 + 挂起 + 拆 WiFi**，这条链在 KOReader 里没有对应物。

---

## 5. ⚠️ 一个会让「原厂电源键也不锁屏」的独立陷阱

`docs/07-hardware/SPEC-device-facts.md:127`：

> `always` 模式会让电源键「失灵」，且这个标志写在 flash 上。闸门就是
> `gotosleep_suspend:3` 的 `exit 0` ⇒ 表现为**点电源键不锁屏**；
> `/user/r7s_keepawake` 不随重启消失。

⇒ **如果用户是在原厂里测的**，「电源键不锁屏」可能根本不是 KOReader 的问题，
而是 `/user/r7s_keepawake` 处于 `always`（或 `ac`）把原厂睡眠闸门挡住了。
**排查时第一件事是看这个文件的内容**，两种情况的修法完全不同。

⇒ 而 KOReader 路径不受这个影响（KOReader 不走 `gotosleep_suspend`），
但也正因如此：**KOReader 侧永远不会有「原厂那种锁屏」，除非专门接**。

---

## 6. 修的话怎么修（**尚未实施，等决策**）

### 6.1 派发层（必须，且是唯一的真缺口）

在 `device-r7s.lua` 里注册 handler，照抄 `sony-prstux/device.lua:202-205` 的做法：

```lua
function Device:setEventHandlers(uimgr)
    UIManager.event_handlers.PowerPress = function()
        self:onPowerEvent("Power")     -- 复用 generic 的 onPowerEvent
    end
    UIManager.event_handlers.PowerRelease = function() end
end
```

（`generic/device.lua:457` 的 `onPowerEvent` 分支认的正是 `ev == "Power"`。）

### 6.2 屏保层（要一起做，否则按了还是"没反应"）

- `supportsScreensaver = yes` ⇒ 「Sleep screen」菜单出现；
- 同时把 `screensaver_type` 从默认 `"disable"` 改成可见内容（如 `cover` / `random_image`），
  否则 `Screensaver:show()` 空跑（`screensaver.lua:460-462`）。

### 6.3 挂起层（**建议不做**）

`canSuspend = yes` + 实现 `Device:suspend()` 会踩两条已知的雷：

1. **原厂睡眠链会拆网卡** —— 一旦真挂起，`gotosleep_suspend` 的 `disablewifi`
   会 `ifconfig wlan0 down` + `rmmod bcmdhd` ⇒ **切掉唯一生命通道**
   （`AGENTS.md` §0.1）。
2. KOReader 的 `onPowerEvent` 里还会 `network_manager:disableWifi()`。
   目前**侥幸**不会出事，两条都是"恰好不触发"而非设计：
   - `generic/device.lua:103` `hasWifiManager = no`
     ⇒ `networklistener.lua:210` 的 `if Device:hasWifiManager() and ...` 条件为假；
   - `manager.lua:182-186` 的 `isWifiOn()` 在 `hasWifiToggle = yes` 时**一个值都不返回**
     （函数体只有 `if not Device:hasWifiToggle() then return true end`，
     条件不成立就直接落到函数末尾）⇒ `generic/device.lua:483` 的
     `if network_manager:isWifiOn()` 为假。

   离线实测（LuaJIT，照抄该函数）：
   ```
   return value count with hasWifiToggle=yes :  0    -> if 条件为 FALSE
   return value count with hasWifiToggle=no  :  1    -> if 条件为 TRUE
   ```
   ⇒ 一旦有人把 `hasWifiToggle` 改成 `no`（那个 Wi-Fi 开关本来就是空的、点了没反应），
   `isWifiOn()` 立刻变成 `true` ⇒ **电源键开始拆 WiFi**。这是一个装在代码里的地雷。

⇒ **推荐范围：只做「电源键 ⇒ 屏保（关屏/提示）」，不做真挂起。**
   语义上这就是用户要的「锁屏」；真睡眠留给设备在场时的专项验证
   （`docs/handoff/2026-10-20-restore-scene-notes.md:100-105` 已列了要查的四件事：
   `/sys/power/state` 支持什么、PMU 是否登记 wakeup source、墨水屏配合、
   别和原厂 `autopoweroff` / Dim 抢）。

---

## 7. 待验项（都需要设备在线）

| # | 验什么 | 怎么验 | 注意 |
|---|---|---|---|
| 1 | `/user/r7s_keepawake` 的当前内容 | `cat /user/r7s_keepawake` | 决定「原厂也不锁屏」是不是另一个原因 |
| 2 | 电源键事件确实到达 `event0` | `luajit evdump.lua /dev/input/event0 60`（`build/r7s/koreader-port/evdump.lua`） | 人按一次；看到 `code=116` 才算 KOReader 侧有输入 |
| 3 | 装上 handler 后是否出屏保 | 改 `device-r7s.lua` → `apply.sh` → 真机按电源键 | 需人在设备旁 |
| 4 | 屏保是否真关机（不睡） | 看屏 + `cat /proc/uptime` | 只能人眼 |

---

## 8. 相关文件索引

- 端口实现：`build/r7s/koreader-port/device-r7s.lua`
- KOReader 派发链：`build/r7s/dist/koreader/frontend/device/input.lua:832`、
  `frontend/ui/uimanager.lua:58`、`frontend/ui/widget/eventlistener.lua:34`
- 参考实现（注册 PowerPress 的平台）：
  `build/r7s/dist/koreader/frontend/device/sony-prstux/device.lua:202`
- 屏保默认设置：`build/r7s/dist/koreader/frontend/ui/screensaver.lua:30-60`
- 原厂锁屏证据：`docs/debug/evidence/vendor-scripts/startqpe_guowen_v6.sh:81-92`、
  `artifacts/probes/bookreader.bin`（`showLockKeypad` / `hideLockKeypad` / `screenLockHidded`）、
  `docs/06-koreader-port/2026-10-21-stock-entry-chain-proven-offline.md:136`
- 生命通道铁律：`AGENTS.md` §0.1
