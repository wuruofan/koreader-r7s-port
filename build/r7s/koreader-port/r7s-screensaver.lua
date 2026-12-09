--[[--
R7s 锁屏 = **框架 screensaver 栈** + 我们自己画的 K 图案内容。

设计依据：`docs/06-koreader-port/2026-11-03-lockscreen-screensaver-and-user-away-signal-spec.md`
（§2.9 五件要复刻的事、§2.10 赋值绑定坑、§4.2 组件、§4.3 时序、§6 的 I8/I10）。

为什么自己构造 `ScreenSaverWidget` 而不调 `Screensaver:show()`
-----------------------------------------------------------
`Screensaver:show()` 是**策略层**：它按 `screensaver_type` 决定画什么
（图片/文字/封面/随机图），并顺带做了五件我们也需要的事。
我们要的是**它的容器与关闭语义**，不要它的内容选择
⇒ 自己构造 `ScreenSaverWidget`（`frontend/ui/widget/screensaverwidget.lua`），
把那五件事**逐条复刻**。

⚠️ 漏一条就出画面问题（SPEC §2.9）：
  1. `covers_fullscreen = true` —— 基类没有这个默认值；不传锁屏就不盖满，
     下面的正文会透出来
  2. `modal = true` —— `uimanager.lua:168-186` 用它决定压栈位置：
     **非 modal 的新窗口会被插到已开着的 modal 对话框下面**
     ⇒ 菜单没关时按电源键，锁屏会画在菜单背后
  3. `dithered = true`
  4. `UIManager:setIgnoreTouchInput(false)` —— ⚠️ **这一条框架其实白送**
     （2026-11-03 订正，原来的因果写错了）：
     `UIManager:show` 的尾部已经会做（`uimanager.lua:193-196`：
     `if UIManager._input_gestures_disabled then self:setIgnoreTouchInput(false);
     widget._restored_input_gestures = true end`），
     `close` 时再靠那个标志把手势禁回去（`uimanager.lua:278-281`）。
     ⇒ **漏了它也不会点屏解不了锁**。我们仍在 show **之后**显式调一次
     （无害、且让意图显式）—— 但**顺序不能换**：若在 show **之前**调，
     `_input_gestures_disabled` 已被清掉 ⇒ show 的复原分支不会跑 ⇒
     `_restored_input_gestures` 不会置位 ⇒ close 不会把手势禁回去
     （**悄悄改了框架语义**）。真正的调用在**端口**里
     （`device-r7s.lua` 的 `lock_screen()`），不在本文件。
  5. `UIManager:show(self, "full")` —— 局部刷新会画不全
--        ⚠️ **2026-11-04 订正：这一条我们只抄「意图」，不抄参数** ——
--          框架的 `"full"` 在本机端口上 = **升格** ⇒ GC16 整屏波形
--          ⇒ **锁屏时黑白闪**（用户实测：「展示 K 之后闪白两次，体验很差」）。
--          ⇒ 端口里改用 `show(ss, "partial")`：**不带 region** ⇒ `uimanager.lua`
--            把 region 补成整屏 ⇒ **照样画全**（上面那条「画不全」不成立），
--            但端口走 PARTIAL ⇒ **只加黑、不闪**。
--          代价：PARTIAL 写不了白 ⇒ 锁屏时是「书页 + K」而不是干净白底页。
--          **关闭侧仍是 `close(self, "full")`** —— 那次 GC16 是**必须**的
--          （PARTIAL 擦不掉 K 的黑像素 ⇒ 不擦就永久残影）。

⚠️ 关闭路径的两个坑（SPEC §4.3 / I8）：
  · 框架基类 `onClose` 调的是**无参** `UIManager:close(self)`
    ⇒ `_refresh(nil)` ⇒ `uimanager.lua:1122-1127` **直接 return，什么都不刷**
    （**不是**「局部刷新」！）⇒ 我们**必须**自己传 `"full"`，否则残影。
  · `onCloseWidget` 执行时锁屏**还在 `_window_stack` 上**
    （`uimanager.lua:225` 早于 `:232-237` 的摘栈）
    ⇒ **不在这里重绘、不在这里广播 Resume**；收尾挪到下一 tick。

⚠️ **不要顶层 require("ui/screensaver")**（2026-11-03 实测订正）：
  它的**模块作用域**有 25 个 require（`ui/widget/booklist` /
  `ui/widget/bookstatuswidget` / `document/documentregistry` /
  `ui/renderimage` / `apps/filemanager/filemanagerutil` /
  `ui/widget/screensaverlockwidget` …），
  而框架自己**全部**在函数内 require（`screensaverwidget.lua:50/77`、
  `screensaverlockwidget.lua:121/133`、`uimanager.lua:77/95`）——
  因为**正常阅读时这个模块根本没被加载过**
  （`screensaver_menu` 是 `apps/reader/modules/readermenu.lua:292` 的
  `dofile` 惰性加载，而且要 `Device:supportsScreensaver()` 为真才进 ——
  本机恒为 false）。
  ⇒ 我们在**第一次按电源键**的路径上加载它 = 在一张正在变坏的 SD 卡上
  一次性读几百 KB Lua 源码（端口自己的注释记过：一次 `io.open` 可能 ≈1 s）
  ⇒ **锁屏会迟到几秒**。
  ⇒ 改成**不主动加载**：`package.loaded` 里找；捡不到就手工复位那两个标志。
--]]

local Event = require("ui/event")
local ScreenSaverWidget = require("ui/widget/screensaverwidget")
local UIManager = require("ui/uimanager")

local R7sScreenSaver = ScreenSaverWidget:extend{
    name = "R7sScreenSaver",
}

function R7sScreenSaver:init()
    -- ⚠️ 必须**先**填 self.widget 再调基类 init：
    --    基类 init 会把它塞进 `self[1] = FrameContainer{ background, screen_w/h, self.widget }`
    local LockScreen = require("device/r7s/lockscreen")
    self.widget = LockScreen:new{}

    ScreenSaverWidget.init(self)

    -- ↓ 复刻 Screensaver:show() 的五项（SPEC §2.9）
    self.covers_fullscreen = true
    self.modal = true
    self.dithered = true
end

--- 覆盖框架的 `onShow`：**不要**它那次 `"full"` 刷新。
---
--- 框架原文（`frontend/ui/widget/screensaverwidget.lua`）：
---     function ScreenSaverWidget:onShow()
---         UIManager:setDirty(self, function()
---             return "full", self[1].dimen
---         end)
---         return true
---     end
---
--- ⚠️ **这一条才是「锁屏还闪」的真正来源**（2026-11-04 真机账本定位）：
---   它把刷新塞进 `_refresh_func_stack` ⇒ `_repaint` 里**画完之后**才执行
---   ⇒ 端口又收到一次 `"full"` ⇒ 端口判成**升格** ⇒ **GC16 整屏波形**
---   ⇒ 锁屏时「先黑 → 展示 K → 闪白」（用户实测原话）。
---   ⇒ ⚠️ **只把端口里的 `show(ss, "full")` 改成 `"partial"` 是不够的**：
---     这一条会把它又变回 `"full"`（账本实测：改完之后锁屏**仍然**有一笔
---     `flash_req ... note=mode=full`，且它出现在 `action=snapshot`（画完 K）**之后**）。
---
--- 覆盖成**什么都不排**：锁屏的刷新由端口的 `show(ss, "partial")` 负责
--- （**不带 region** ⇒ `uimanager.lua` 的 `_refresh` 把 region 补成**整屏**
---   ⇒ 锁屏照样画全；但端口走 PARTIAL ⇒ **只加黑、不闪**）。
function R7sScreenSaver:onShow()
    return true
end

--- 覆盖框架的关闭路径。
--- 1) 保留基类的 `keep_screensaver` 提前返回（poweroff/reboot 靠它保住息屏画面：
---    `uimanager.lua:83/101` 广播 `Event:new("Close", {keep_screensaver=true})`，
---    基类在 `screensaverwidget.lua:48` 提前返回）；
--- 2) 把无参 `close(self)` 换成 `close(self, "full")` ⇒ 关闭后有**一次全刷**，不残影。
function R7sScreenSaver:onClose(arg)
    if arg and arg.keep_screensaver then return true end
    -- ⚠️ 基类还会取消「延迟关闭」的定时器（`if Screensaver.delayed_close then
    --    UIManager:unschedule(Screensaver.close_widget) end`）——
    --    **那是死代码**：我们从没调过 `Screensaver:setup()/show()`，
    --    `delayed_close` 永远是 nil ⇒ 整段删掉
    --    （顺带避免为了它去顶层 require `ui/screensaver`）。
    UIManager:close(self, "full")
    return true
end

-- ⚠️⚠️ **必须重新绑定这三个**（框架的坑，见 SPEC §2.10）：
--   基类是用**赋值**绑的（`screensaverwidget.lua:58-60`）：
--       ScreenSaverWidget.onAnyKeyPressed = ScreenSaverWidget.onClose
--       ScreenSaverWidget.onTap           = ScreenSaverWidget.onClose
--       ScreenSaverWidget.onExitScreensaver = ScreenSaverWidget.onClose
--   ⇒ 绑的是**基类当时那个函数对象**。子类只覆盖 `onClose` **不会**影响它们
--   （`onTap` 沿 metatable 链查到的是基类那个值）⇒ 点屏/按键会走**基类**的
--   `UIManager:close(self)`（无 "full"）⇒ `_refresh(nil)` 直接 return、什么都不刷
--   ⇒ e-ink 保持最后一帧 ⇒ **锁屏画面不消失，用户只觉得「点屏没反应」**。
-- ⇒ 在子类里重新绑到我们自己的 onClose。
R7sScreenSaver.onTap             = R7sScreenSaver.onClose
R7sScreenSaver.onAnyKeyPressed   = R7sScreenSaver.onClose
R7sScreenSaver.onExitScreensaver = R7sScreenSaver.onClose

--- 覆盖基类：**不**调基类。
--- 基类那句 `UIManager:setDirty(nil, "full")` 会多排一次全刷（我们自己已经用
--- `"full"` 安排了正确的全刷）；我们要保留的只有它该做的三件事：
--- 广播 `OutOfScreenSaver` + `Screensaver:cleanup()`（**只在它已被加载时**，
--- 见文件头：我们不主动加载它）+ **状态复位**。
--- 解锁收尾（开前光 + 广播 Resume）**必须等锁屏离开窗口栈之后** ⇒ 下一 tick。
function R7sScreenSaver:onCloseWidget()
    UIManager:broadcastEvent(Event:new("OutOfScreenSaver"))

    -- ① Screensaver 的收尾 —— **只在它已经被加载过时**才调。
    --    ⚠️ `package.loaded` 的查找**必须放在这里**，不能放模块作用域（2026-11-03 订正）：
    --    本文件是**第一次锁屏时**才被 require 的（`lock_screen()` 里），
    --    那一刻 `ui/screensaver` **必然还没加载** ⇒ 模块作用域那次快照**恒为 nil**
    --    ⇒ 「若别的路径已经加载过它，这里能捡到现成的」永远不成立。
    --    现在改成**每次 close 查一次**（零成本）。
    --    我们不走 `Screensaver:setup()/show()` ⇒ `cleanup()` 里那些字段
    --    （delayed_close / screensaver_widget / image …）本来就是 nil，
    --    对我们**有意义**的只有最后两行 Device 标志（`screensaver.lua:752-753`）
    --    ⇒ 捡不到模块时手工复位这两个标志即可（幂等）。
    pcall(function()
        local Screensaver = package.loaded["ui/screensaver"]
        if Screensaver then
            Screensaver:cleanup()
        else
            local Device = require("device")
            Device.screen_saver_mode = false
            Device.screen_saver_lock = false
        end
    end)

    -- ② 状态复位 —— **独立的一个 pcall**（P0-2 的教训）：
    --    ①里就算 `require` 抛了（理论上不该），②也必须照做
    --    ⇒ 否则 r7s_lock 卡住 ⇒ 再按电源键永远走 unlock 分支 ⇒ 再也上不了锁。
    pcall(function()
        local Device = require("device")
        -- ⚠️ **状态复位必须放在这里**（而不是只放在 Device:unlock_screen 里）：
        --    **点屏解锁根本不走 unlock_screen()** —— 它走的是框架的
        --    `onTap → onClose → UIManager:close` 这条链。
        --    若这里不复位：`Device.r7s_lock` 仍指向一个已 close 的 widget、
        --    `r7s_screen_off` 仍是 true
        --    ⇒ 下一 tick 的收尾被 `if self.r7s_lock then return end` 挡掉
        --    ⇒ 前光不亮、**Resume 不广播** ⇒ 插件永久停报（I6 要防的正是这个）
        --    ⇒ 之后再按电源键也走 unlock 分支 ⇒ **再也上不了锁**，直到 KOReader 重启。
        --    「只有我才是当前锁屏」才复位 ⇒ 不会被上一次锁屏的收尾误伤。
        if Device.r7s_lock == self then
            Device.r7s_lock = nil
            Device.r7s_screen_off = nil
        end
        Device:r7s_lock_screen_closed()
    end)
end

return R7sScreenSaver
