--[[--
r7s-settings-patch.lua —— 给 KOReader 的「设置」加一个 **R7s 设置** 子菜单。

装到：/user/koreader/patches/2-r7s-settings.lua
（优先级说明同 2-r7s-network.lua：reader.lua 只认 "0"/"1"/"2"/"8"/"9" 开头。）

注入点为什么是 MenuSorter.mergeAndSort
-------------------------------------
这版 KOReader（v2026.07.1）**没有** menu_manager.lua，文件浏览器的菜单是这样
生成的（frontend/apps/filemanager/filemanagermenu.lua）：

    self.menu_items = { ... }                       -- init() 里建
    ...
    function FileManagerMenu:setUpdateItemTable()
        self.menu_items.xxx = { ... }               -- 一个一个填
        ...
        local order = require("ui/elements/filemanager_menu_order")
        local MenuSorter = require("ui/menusorter")
        self.tab_item_table = MenuSorter:mergeAndSort("filemanager", self.menu_items, order)
    end

`mergeAndSort` 只认 **`filemanager_menu_order.lua` 里列出来的 id**：
不在列表里的条目是「孤儿」，不会出现在任何一页里 ⇒ 光往 `menu_items` 里塞
没用，**必须同时改 order 表**。

⇒ 我们包住 `mergeAndSort`：在它排序之前，把自己的条目塞进 `menu_items`，
并把它的 id 追加到 `order.setting`（=「设置」那一页）。
包这个函数而不是 `setUpdateItemTable`，是因为 merge 就在那个函数**末尾**，
等它返回再塞就晚了。

菜单长什么样
------------
    设置 ▸ R7s 设置 ▸
        一直保活（原厂永不挂起，telnet 常在线）
        仅插电保活（拔电后允许挂起）
        允许挂起（省电/可充电，但 telnet 会断）   ← 切这一档要二次确认
        网络独占模式（guard 强制 solo）    ← 当前：关（coexist）
        ─────────────
        ▸ 微信读书时长上报的空闲阈值
              不设阈值（一直正常上报）
              空闲 1 分钟
              空闲 2 分钟
              空闲 5 分钟（推荐）
              空闲 10 分钟
        ▸ 锁屏
              K 图案（1-bit，不闪）
              书封面（框架屏保，会闪一下）
              离开时自动上锁              ← 当前：关
        ─────────────
        KOReader 详细日志                ← 当前：关

**当前值怎么标出来的**（2026-11-12 查清）：用上游**原生**的 `checked_func` + `radio = true`
⇒ 本机渲染这个菜单的是 **`touchmenu.lua`**（触屏路径），它**支持**这两个字段
⇒ 选中标记是**原生 radio 圆点**（「屏幕 DPI」那个设置就是靠它）。
⚠️ 真正的坑在**二段式确认**：状态改在确认框里，比上游那次自动刷新**晚一拍**
⇒ 需要在确认框里手动 `menu:updateItems()`（详见下面 `keepawake_entry` 的注释）。

三个旋钮的实现见 frontend/device/r7s/debug.lua 的注释。

**为什么只有一个条目**（2026-11-06 用户拍板）：合并前设置页里并排两个
「R7s 电源与网络」+「R7s 锁屏」⇒ 两个都叫「R7s …」反而更难找、
也让「设置里到底有多少个 R7s 入口」变得含糊 ⇒ 合成一个「R7s 设置」，
锁屏那部分降级成它下面的一个**嵌套子菜单**。

为什么「允许挂起」要二次确认：那一档会撤掉闸门文件 ⇒ 原厂挂起链恢复 ⇒
挂起期间 **telnet 断**（这台设备唯一的命令通道，AGENTS.md §0.1）⇒ 只能到设备
跟前按电源键唤醒。所以这是**唯一一个会让人失去远程控制权**的操作。

生效时延：guard 每轮读这几个文件 ⇒ 约 2~10 秒（`ac` 档另有 20 秒去抖）。
--]]

local MenuSorter = require("ui/menusorter")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local InfoMessage = require("ui/widget/infomessage")
local ConfirmBox = require("ui/widget/confirmbox")
local _ = require("gettext")

local dbg = require("device/r7s/debug")

--- 设置页里的条目 id。**只有这一个**（2026-11-06 合并）。
---
--- ⚠️ **id 字符串沿用旧的 "r7s_debug_mode"，不要改**：它是 KOReader 设置页里
---    **已持久化**的条目 id（`filemanager_menu_order.lua` 的 `order.setting`）
---    ⇒ 改名会让这个菜单条目跳到设置页末尾。
local ITEM_ID = "r7s_debug_mode"

--- 切完之后的统一反馈：一个信息框 + 重画（勾选状态变了）。
---
--- ⛔ **这里绝对不能调 `UIManager:repaint()`**（2026-10-28 真机踩死）：
--- 这版 KOReader（v2026.07.1）的 `frontend/ui/uimanager.lua` **没有 repaint 方法**
--- （只有 `UIManager:show(widget, refreshtype, refreshregion, ...)`）⇒ 调用它会抛
---     attempt to call method 'repaint' (a nil value)
--- 而异常发生在**菜单回调**里 ⇒ reader.lua 直接崩掉 ⇒ 屏幕停在最后一帧，
--- 现场看起来就是「点了开关之后卡住了」（ko-watch 判进程消失 ⇒ 不会自动重启）。
--- ⇒ `UIManager:show()` 本身就会安排一次重画，所以这里什么都不用补。
--- ⇒ 2026-10-26 那版开关带着同一颗雷（只是从没被人拨过，所以一直没暴露）。
local function report(err)
    UIManager:show(InfoMessage:new{
        text = err and ("切换失败: " .. tostring(err)) or dbg.status_line(),
        dismissable = true,
    })
end

--- 菜单回调的**兜底**：任何异常都不许把 KOReader 带走。
--- 菜单回调里抛出的异常会一路冒到 `UIManager:handleInputEvent` ⇒ 进程退出
--- （2026-10-28 那次就是这样死的）⇒ 这里一律 pcall 起来，转成信息框。
local function safe(fn)
    local ok, err = pcall(fn)
    if not ok then
        UIManager:show(InfoMessage:new{
            text = _("操作失败: ") .. tostring(err),
            dismissable = true,
        })
    end
end

--- 「当前值」的显示：走上游**原生**的 `checked_func` + `radio`（不要自己画文本标记）。
---
--- ⚠️ **别再改回文本标记**（2026-11-12 走过的弯路，结论记录在此）：
--- ① 本机渲染文件管理器菜单的是 **`touchmenu.lua`**（**不是** `menu.lua`！）——
---    `filemanagermenu.lua:1039`：`if Device:isTouchDevice() or Device:hasDPad() then TouchMenu:new{...}`
---    而本机 `device/r7s/device.lua:753` 是 `isTouchDevice = yes` ⇒ **走 TouchMenu**。
--- ② `touchmenu.lua` **原生支持** radio：`78-93` 行读 `item.checked_func()` 与 `item.radio`
---    ⇒ 画 `RadioMark`（`ui/widget/radiomark.lua`）。
---    「屏幕 DPI」那个设置就是同一套（上游 `screen_dpi_menu_table.lua` 也写 `checked_func` + `radio = true`）。
--- ③ 上游在**条目自己的 callback 返回后**自动刷新：
---    `touchmenu.lua:893-899` → `callback(self)` 之后
---    `if item.checked or item.checked_func then self:updateItems() end`
---    ⇒ **一段式**的切换（直接切）当场就生效，标记会跟着走。
--- ④ ⚠️ **两段式**（要二次确认的「允许挂起」）是唯一的例外：
---    状态是在**确认框的 ok_callback** 里改的（比 callback 晚一拍），
---    上游那次 `updateItems()` 早就跑完了 ⇒ **radio 标记停在旧的那一档**
---    （2026-11-12 用户实测：切到「允许挂起」后界面还显示「仅插电」）。
---    ⇒ 解法：`callback(self)` 把**菜单实例**传进来了（上游注释原文：「Provide callback with us,
---    so it can call our closemenu() or updateItems() when it sees fit」）
---    ⇒ **在 ok_callback 里改完状态后手动 `menu:updateItems()`**。
--- ⑤ `menu.lua`（键盘/DPad 路径）**没有** checked 支持 ⇒ 万一哪天走那条路标记会消失
---    ⇒ 那时才需要退回文本标记。
---
--- ⚠️ 另：**父菜单那一行的标题不能用动态值**：`FileManagerMenu:onShowMenu` 里
---    `if self.tab_item_table == nil then self:setUpdateItemTable() end`
---    ⇒ 父菜单的条目表**整个会话只建一次** ⇒ 父菜单标题里的动态值**必然过期**
---    ⇒ 父菜单标题一律写**静态文本**，当前值交给子菜单里的 radio 标记。

--- 切档位/开关时**留一行日志**（落 `/tmp/ko.out`）。
---
--- ⚠️ 为什么必须记：2026-11-12 真机才发现「切了但界面看不出」，
---    而**日志里也什么都没有** ⇒ 事后只能靠猜文件状态。
---    这些开关管的是「唯一命令通道会不会断」⇒ 必须留痕。
local function log_switch(what, value)
    logger.info("r7s settings:", what, "->", tostring(value))
end

--- 保活档位（radio 组）。三个条目共用上游原生的 `checked_func` + `radio = true`。
local function keepawake_entry(mode, text, help_text)
    return {
        text = text,
        help_text = help_text,
        checked_func = function()
            return dbg.keepawake_mode() == mode
        end,
        radio = true,
        -- ★ 上游把**菜单实例**作为第一个参数传进来（`touchmenu.lua:894` 的 `callback(self)`）。
        callback = function(menu)
            safe(function()
                if mode ~= dbg.MODE_OFF then
                    local before = dbg.mode_label()
                    local err = dbg.set_keepawake(mode)
                    log_switch("保活档位", before .. " -> " .. dbg.mode_label())
                    report(err)
                    -- 一段式：上游在 callback 返回后会自动 updateItems() ⇒ radio 标记当场跟上
                    return
                end
                -- 危险档：撤闸门 ⇒ 原厂能挂起 ⇒ 挂起期间 telnet 断（唯一命令通道）。
                UIManager:show(ConfirmBox:new{
                    text = _("切到「允许挂起」后，原厂空闲锁屏可以把整机挂起。\n"
                           .. "挂起期间 telnet 与远程通道会断，只能到设备跟前按电源键唤醒。\n"
                           .. "确定要切吗？"),
                    ok_text = _("切到「允许挂起」"),
                    cancel_text = _("取消"),
                    ok_callback = function()
                        safe(function()
                            local before = dbg.mode_label()
                            local err = dbg.set_keepawake(dbg.MODE_OFF)
                            log_switch("保活档位", before .. " -> " .. dbg.mode_label())
                            report(err)
                            -- ★★ 状态是**在这里**改的（比 callback 晚一拍）⇒
                            --    上游那次自动刷新早就跑完了 ⇒ 必须手动刷一次，
                            --    否则 radio 标记停在旧的那一档（2026-11-12 用户实测）。
                            if menu and menu.updateItems then
                                menu:updateItems()
                            end
                        end)
                    end,
                })
            end)
        end,
    }
end

--- 微信读书时长上报的空闲阈值（秒）。0 = 不设阈值。
---
--- **它是什么**：超过这个时长**没有任何操作**（翻页 / 点屏 / 按键；**电源键不算**）
--- ⇒ 判「用户离开」⇒ 广播 `"Suspend"` ⇒ **微信读书插件停止上报阅读时长**
--- （书开着没人看时不再白送时长）。
--- 持久值在 **`/user/r7s_idle_seconds`**（普通文件）⇒ **跨重启有效**；端口**只读一次**进内存
--- （那张是正在变坏的 SD 卡 ⇒ 每分钟读一次是白付 RTO 代价）⇒ 这里改完**下一个 tick（60 s）就生效**。
---
--- ⚠️ **2026-11-15 订正（这段原来写错了，把人绕了很久）**：
--- 原文说「它跟锁屏毫无关系、`supportsScreensaver()` 恒为 false、KOReader 永远不会因为空闲
--- 自己上锁屏」—— **三条全过时了**：
---   ① `Device:supportsScreensaver()` 2026-11-05 起改成 **true**；
---   ② 同日加了「**离开时自动上锁**」开关 ⇒ **空闲到点真的会自己上锁**（用的就是这个阈值）；
---   ③ 「空闲自动挂起」也是同一个阈值 ⇒ 到点 ⇒ **反悔窗口**走完就整机挂起（⇒ 深睡时断网）；
---       反悔窗口长度 = `/user/r7s_suspend_confirm`（默认 300 秒 = 5 分钟，2026-11-15 用户拍板）。
--- ⇒ **这个秒数就是「多久算你离开」的那个计时器**：同时管 自动上锁 / 整机挂起 / 停时长上报。
---
--- **取值为什么要给死几个**：这台设备**没有物理键盘**，自由输入数字要拉起
--- 虚拟键盘（输入法、焦点、返回键一堆坑）⇒ 给出常用档位更稳。
--- 要别的数直接写 `/user/r7s_idle_seconds`（一个纯数字）⇒ 重启 KOReader 后生效。
local IDLE_CHOICES = {
    { sec = 0,   label = _("不自动（一直在线、不锁屏）") },
    { sec = 60,  label = _("空闲 1 分钟") },
    { sec = 120, label = _("空闲 2 分钟") },
    { sec = 300, label = _("空闲 5 分钟（推荐）") },
    { sec = 600, label = _("空闲 10 分钟") },
}

--- 当前阈值（读端口的内存值；端口没读过时它会去读一次持久文件）。
local function idle_threshold()
    local ok, d = pcall(require, "device")
    if not ok or not d then return 0 end
    local ok2, v = pcall(function() return d:r7s_idle_threshold() end)
    if not ok2 then return 0 end
    return tonumber(v) or 0
end

local function idle_entry(sec, label)
    return {
        text = label,
        checked_func = function()
            return idle_threshold() == sec
        end,
        radio = true,
        help_text = _([[超过这个时长**没有任何操作**（翻页 / 点屏 / 按键；电源键不算），
就算你已经离开 ⇒ 一次做完三件事：
① **自动上锁** ⇒ 屏幕显示锁屏壁纸；
② **停微信读书的阅读时长上报**（书开着没人看时，不再白送时长）；
③ 若下面「离开后深睡」开着 ⇒ **立刻整机挂起**并断网，睡 **48 小时**
   （醒来后强制回到锁屏；只能靠电源键或触摸唤醒）。

不自动 = 什么都不触发（一直在线、不锁屏、照常上报）。
立即生效（下一个 tick，最多 60 秒），并且跨重启保留。]]),
        callback = function()
            safe(function()
                local d = require("device")
                local ok, res = d:r7s_set_idle_threshold(sec)
                log_switch("空闲阈值", tostring(res) .. " 秒")
                if ok then
                    UIManager:show(InfoMessage:new{
                        text = _("阈值已设为 ") .. tostring(res) .. _(" 秒（立即生效，跨重启保留）"),
                        dismissable = true,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("设置失败: ") .. tostring(res),
                        dismissable = true,
                    })
                end
            end)
        end,
    }
end

-- ============================================================================
-- 锁屏画面（2026-11-05）
-- ============================================================================
--
-- **两条路并存**（2026-11-15 用户拍板：**默认走 KOReader 原生那条** = "framework"）：
--   "framework" = 框架的 `Screensaver:show()`（书封面等 ⇒ 画面干净但**会闪一下**）
--                 ⚠️ 框架那条路原本有两个坑（**自己反锁** + **关闭不重画留残帧**）
--                 ⇒ 已在端口里于 **widget 实例上**修好（2026-11-15）：
--                    关闭带 `"full"`（重画 ⇒ 无残帧）+ 上锁后 4 s 宽限期
--                    （⇒ 用来上锁的那一下按键不会把自己刚建的锁屏关掉）。
--   "k"         = 我们的 K 图案（`device/r7s/lockscreen.lua`，1-bit ⇒ **不闪**；
--                 但局部刷新擦不掉正文 ⇒ 屏上是「书页 + K + 提示字」）
-- 持久值在 `/user/r7s_lock_style` ⇒ 跨重启保留；端口**只读一次**进内存。
--
-- ⚠️ 两条路的**停报行为完全一样**（都靠我们广播 Suspend/Resume）⇒
--    换画面**不会**改变「多久算离开」那个阈值。
local LOCK_STYLE_CHOICES = {
    { style = "framework", label = _("书封面（框架屏保，会闪一下）") },
    { style = "k",         label = _("K 图案（黑白，不闪屏）") },
}

--- 当前锁屏画面样式（读端口的缓存值）。
local function lock_style()
    local ok, d = pcall(require, "device")
    if not ok or not d then return "framework" end
    local ok2, v = pcall(function() return d:r7s_lock_style() end)
    if not ok2 then return "framework" end
    return tostring(v or "framework")
end

local function lock_style_entry(style, label)
    return {
        text = label,
        checked_func = function()
            return lock_style() == style
        end,
        radio = true,
        help_text = _([[按电源键上锁时，屏幕上显示什么。
· **K 图案**：1-bit 黑白 ⇒ 走局部刷新 ⇒ **不闪**；但局部刷新擦不掉正文
  ⇒ 屏上是「书页 + K + 提示字」，不是干净的白底页。
· **书封面（框架屏保）**：整屏重画 ⇒ **画面干净**，但**会闪一下**
  （墨水屏要显示灰度图必须整屏刷，物理上躲不掉）；还能在
  「Sleep screen」菜单里换封面 / 随机图 / 阅读进度 / 文字。
两者的「停报」行为完全一样（都广播 Suspend/Resume）。]]),
        callback = function()
            safe(function()
                local d = require("device")
                local ok, res = d:r7s_set_lock_style(style)
                log_switch("锁屏画面", tostring(res))
                if ok then
                    UIManager:show(InfoMessage:new{
                        text = _("锁屏画面已改为 ") .. tostring(res) .. _("（下一个上锁生效，跨重启保留）"),
                        dismissable = true,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("设置失败: ") .. tostring(res),
                        dismissable = true,
                    })
                end
            end)
        end,
    }
end

--- 「离开时自动上锁」开关状态（true = 开）。
local function auto_lock_on()
    local ok, d = pcall(require, "device")
    if not ok or not d then return false end
    local ok2, v = pcall(function() return d:r7s_auto_lock() end)
    if not ok2 then return false end
    return tostring(v or "") == "on"
end

--- 「离开时自动上锁」勾选项（2026-11-05，用户拍板：**加开关，默认关**）。
---
--- ⚠️ **2026-11-15 起不再进菜单**（用户拍板「只留一个数字」）：「离开」现在**必然**
---    包含上锁（空闲到点 ⇒ 上锁 ⇒ 睡）⇒ 这个开关只剩一种组合、没有意义。
---    ⇒ **保留本函数仅作记录**；端口仍然认 `/user/r7s_auto_lock`（文件留着，值 on）。
---
--- ⚠️ **框架给不了这个功能**：`Screensaver:show()` 只在电源键 / poweroff / reboot
---    时被调 ⇒ KOReader **没有空闲定时器** ⇒ 「闲 N 分钟自动锁」是我们自己接的
---    （端口的空闲 tick 里，判「离开」的同一刻调 `Device:lock_screen()`）。
local function auto_lock_entry()
    return {
        text = _("离开时自动上锁"),
        -- 布尔项：上游用 **CheckMark（✓）**，不加 radio ⇒ radio=false
        checked_func = function()
            return auto_lock_on()
        end,
        help_text = _([[超过**空闲阈值**（当前 ]] .. tostring(idle_threshold()) .. [[ 秒）没有任何操作
（翻页 / 点屏 / 按键；电源键不算）就判「你离开了」，**顺带把屏幕锁上**
（显示下面选的锁屏画面）⇒ 回来时点屏或按电源键解锁。

⚠️ 用的阈值和上面那个「空闲阈值」是**同一个**（一个阈值，三件事）。
⚠️ 阈值在**上一个条目**里改。]]),
        callback = function()
            safe(function()
                local d = require("device")
                local want = auto_lock_on() and "off" or "on"
                local ok, res = d:r7s_set_auto_lock(want)
                log_switch("离开时自动上锁", want == "on" and "开" or "关")
                if ok then
                    UIManager:show(InfoMessage:new{
                        text = (want == "on")
                            and _("已开启：离开时自动上锁")
                            or _("已关闭：离开时只停止上报，不锁屏"),
                        dismissable = true,
                    })
                else
                    UIManager:show(InfoMessage:new{
                        text = _("设置失败: ") .. tostring(res),
                        dismissable = true,
                    })
                end
            end)
        end,
        separator = true,
    }
end

--- 「空闲自动挂起」开关状态（true = 开）。
local function suspend_on()
    local ok, d = pcall(require, "device")
    if not ok or not d then return false end
    local ok2, v = pcall(function() return d:r7s_suspend_enabled() end)
    if not ok2 then return false end
    return tostring(v or "") == "on"
end

--- 「空闲自动挂起」勾选项（2026-11-13，方案 A：把真挂起接到框架内已有的空闲信号上）。
---
--- ⚠⚠ **这是全项目最危险的一个开关**：勾上之后，设备会在「空闲到点 + 已拔电」时
---   **真的挂起** ⇒ 挂起期间 WiFi 断、telnet 断 ⇒ **只能用电源键唤醒**
---   ⇒ **必须有人在设备旁边**。
--- ⚠️ **2026-11-15 起不再进菜单**：与「深睡」合成一个开关
---    （`deepsleep_combined_entry`）—— 「挂起但不断网」是坏形态（短睡只有
---    2/44/47/451 秒，SPEC §5 第 33 条）⇒ 有意义的组合只有「深睡」一种。
---    ⇒ **保留本函数仅作记录**。
local function suspend_entry()
    return {
        text = _("空闲自动挂起（拔电后）"),
        -- 布尔项：上游用 CheckMark（✓），不加 radio ⇒ radio=false
        checked_func = function()
            return suspend_on()
        end,
        help_text = _([[超过「空闲阈值」没有任何操作、且**已经拔掉外接电源**时，
让设备真的**挂起**以省电（走厂商链 /opt/script/gotosleep，唤醒靠电源键）。

⚠⚠ **挂起期间 WiFi 会断、telnet 连不上** ⇒ 只能用电源键唤醒
⇒ **必须有人在设备旁边**才敢开。
⚠ 用的阈值和「微信读书时长上报的空闲阈值」是**同一个**。
⚠ 保活档位若是「一直保活」，闸门一直在 ⇒ 这一项不会触发。
未勾选 = 设备只会息屏、不会自己睡。]]),
        callback = function(menu)
            safe(function()
                local d = require("device")
                local want = suspend_on() and "off" or "on"
                -- 关：直接关（无风险）。
                if want == "off" then
                    local ok, res = d:r7s_set_suspend_enabled(want)
                    log_switch("空闲自动挂起", "开 -> 关")
                    if ok then
                        UIManager:show(InfoMessage:new{
                            text = _("已关闭：空闲只息屏，不会自己挂起"),
                            dismissable = true,
                        })
                    else
                        UIManager:show(InfoMessage:new{
                            text = _("设置失败: ") .. tostring(res),
                            dismissable = true,
                        })
                    end
                    if menu and menu.updateItems then menu:updateItems() end
                    return
                end
                -- 开：二次确认（这一步会把唯一的远程通道交出去）。
                UIManager:show(ConfirmBox:new{
                    text = _("确定打开「空闲自动挂起」？\n\n"
                           .. "设备会在「空闲到点 + 已拔电」时**真的挂起**。\n"
                           .. "挂起期间 **WiFi 断、telnet 断**，只能用电源键唤醒。\n\n"
                           .. "**必须有人在设备旁边**。"),
                    ok_text = _("确定打开"),
                    cancel_text = _("取消"),
                    ok_callback = function()
                        safe(function()
                            local ok, res = d:r7s_set_suspend_enabled(want)
                            log_switch("空闲自动挂起", "关 -> 开")
                            if ok then
                                UIManager:show(InfoMessage:new{
                                    text = _("已开启：空闲到点且拔电时会挂起（电源键唤醒）"),
                                    dismissable = true,
                                })
                            else
                                UIManager:show(InfoMessage:new{
                                    text = _("设置失败: ") .. tostring(res),
                                    dismissable = true,
                                })
                            end
                            if menu and menu.updateItems then menu:updateItems() end
                        end)
                    end,
                })
            end)
        end,
    }
end

--- 「深睡（断网睡到人按键醒）」开关状态（true = 开）。
local function deepsleep_on()
    local ok, d = pcall(require, "device")
    if not ok or not d then return false end
    local ok2, v = pcall(function() return d:r7s_deepsleep_enabled() end)
    if not ok2 then return false end
    return tostring(v or "") == "on"
end

--- 「深睡」勾选项（2026-11-15）。
---
--- ⚠⚠ **它比「空闲自动挂起」更狠**：挂起前会**真的断掉 WiFi**（`disablewifi`
---   = `ifconfig wlan0 down` + `rmmod bcmdhd`）⇒ 挂起期间设备**彻底不可达**，
---   只能靠**电源键**唤醒；醒来后由网络守护用 `ins_wifi_mod` 重建链路
---   （2026-11-15 真机实测走通）。
--- ⚠ 为什么必须断网：不断的话，WiFi 芯片的 SDIO 中断会在 **~45 秒**后把系统
---   叫醒（实测：请求 900 秒、实睡 44 秒）；断了才能睡满（实测 844 秒）。
--- ⚠ 时长会临时改成 48 小时（厂商配置的队列第 0 档），醒来后自动还原。
--- ⚠️ **2026-11-15 起不再进菜单**：与「空闲自动挂起」合成一个开关
---    （`deepsleep_combined_entry`）⇒ **保留本函数仅作记录**。
---    ⚠ 顺带把时长从 **48 小时改成 30 天**（用户：「超过 48 小时网络又恢复了？
---    不符合逻辑吧」⇒ 那 48 小时其实是**厂商 RTC 闹钟的兜底**，会自己醒。
---    改成 30 天后就是「一直睡到你按键/触摸」，网络也就一直断着）。
local function deepsleep_entry()
    return {
        text = _("深睡（断网睡到电源键唤醒）"),
        checked_func = function()
            return deepsleep_on()
        end,
        help_text = _([[在「空闲自动挂起」之上再加两件事：
① **挂起前真的断网**（不断的话只睡 45 秒就被 WiFi 中断叫醒）；
② 挂起时长临时改成 **48 小时**（厂商默认 15 分钟 ⇒ 会自己醒）。
唤醒后设备会**强制回到锁屏**，不会「解锁着」回来。

⚠⚠ **挂起期间设备彻底不可达**（WiFi 断、telnet 断）⇒ 只能用电源键唤醒
⇒ **必须有人在设备旁边**才敢开。]]),
        callback = function(menu)
            safe(function()
                local d = require("device")
                local want = deepsleep_on() and "off" or "on"
                if want == "off" then
                    local ok, res = d:r7s_set_deepsleep_enabled(want)
                    log_switch("深睡", "开 -> 关")
                    if ok then
                        UIManager:show(InfoMessage:new{
                            text = _("已关闭深睡：仍是 45 秒的短睡（WiFi 不断）"),
                            dismissable = true,
                        })
                    else
                        UIManager:show(InfoMessage:new{
                            text = _("设置失败: ") .. tostring(res),
                            dismissable = true,
                        })
                    end
                    if menu and menu.updateItems then menu:updateItems() end
                    return
                end
                UIManager:show(ConfirmBox:new{
                    text = _("确定打开「深睡」？\n\n"
                           .. "设备挂起前会**真的断掉 WiFi**，挂起期间\n"
                           .. "**telnet 完全连不上**，只能用电源键唤醒。\n\n"
                           .. "**必须有人在设备旁边**。"),
                    ok_text = _("确定打开"),
                    cancel_text = _("取消"),
                    ok_callback = function()
                        safe(function()
                            local ok, res = d:r7s_set_deepsleep_enabled(want)
                            log_switch("深睡", "关 -> 开")
                            if ok then
                                UIManager:show(InfoMessage:new{
                                    text = _("已开启：空闲挂起会断网，睡到电源键唤醒"),
                                    dismissable = true,
                                })
                            else
                                UIManager:show(InfoMessage:new{
                                    text = _("设置失败: ") .. tostring(res),
                                    dismissable = true,
                                })
                            end
                            if menu and menu.updateItems then menu:updateItems() end
                        end)
                    end,
                })
            end)
        end,
    }
end

--- 「离开后深睡」合并开关（2026-11-15 用户拍板：菜单里只留一个数字 + 少量开关）。
---
--- ⚠ **为什么把「空闲自动挂起」和「深睡」合并成一个开关**：
---   两者原本是 `r7s_suspend`（挂起）与 `r7s_deepsleep`（挂起前断网）两个文件，
---   但**「挂起但不断网」是个坏形态** —— 实测那种「短睡」只有 2 / 44 / 47 / 451 秒
---   （SPEC §5 第 33 条）⇒ 会在最不该断链的时候断链。
---   ⇒ 有意义的组合**只有「深睡」一种** ⇒ 合成一个开关，菜单少一半条目。
---   （两个文件都还在、都还生效；这个开关一次写两个。）
local function deepsleep_combined_entry()
    local function both_on()
        return suspend_on() and deepsleep_on()
    end
    return {
        text = _("深睡（断网，睡到人按键/触摸醒）"),
        checked_func = function()
            return both_on()
        end,
        help_text = _([[勾上 ⇒ 「空闲多久后睡下去」到点时，**自动上锁 + 停时长上报 +
立刻整机挂起**，而且挂起前**真的断掉 WiFi** ⇒ **一直睡到你按键或触摸它为止**。

⚠⚠ 睡着的这段时间里设备**彻底不可达**（WiFi 断、telnet 断）
⇒ 只能用电源键或触摸唤醒 ⇒ **必须有人在设备旁边**才敢开。
⚠ 不勾 = 到点只锁屏 + 停上报，设备一直在线、不会自己睡。

（厂商 RTC 闹钟只做兜底：**30 天**后才会自己醒一次 —— 正常情况下它一直睡到你碰它。）]]),
        callback = function(menu)
            safe(function()
                local d = require("device")
                if both_on() then
                    -- 关：无风险，直接关（两个文件都关）。
                    d:r7s_set_suspend_enabled("off")
                    d:r7s_set_deepsleep_enabled("off")
                    log_switch("离开后深睡", "开 -> 关")
                    UIManager:show(InfoMessage:new{
                        text = _("已关闭：到点只锁屏，设备不会自己睡"),
                        dismissable = true,
                    })
                    if menu and menu.updateItems then menu:updateItems() end
                    return
                end
                -- 开：二次确认（这一步会把唯一的远程通道交出去）。
                UIManager:show(ConfirmBox:new{
                    text = _("确定打开「离开后深睡」？\n\n"
                           .. "空闲到点时设备会**真的挂起**并**断掉 WiFi**。\n"
                           .. "睡着的 48 小时里 **telnet 完全连不上**，\n"
                           .. "只能用电源键或触摸唤醒。\n\n"
                           .. "**必须有人在设备旁边**。"),
                    ok_text = _("确定打开"),
                    cancel_text = _("取消"),
                    ok_callback = function()
                        safe(function()
                            d:r7s_set_suspend_enabled("on")
                            d:r7s_set_deepsleep_enabled("on")
                            log_switch("离开后深睡", "关 -> 开")
                            UIManager:show(InfoMessage:new{
                                text = _("已开启：空闲到点会锁屏 + 断网睡 48 小时"),
                                dismissable = true,
                            })
                            if menu and menu.updateItems then menu:updateItems() end
                        end)
                    end,
                })
            end)
        end,
    }
end

--- 锁屏组（2026-11-06 合并后降级成「R7s 设置」里的**嵌套**子菜单）。
---
--- ⚠️ 它**不再是设置页里的独立条目** ⇒ **没有 id**，也不进 `order.setting`。
--- 锁屏画面条目（2026-11-15：并进「锁屏与睡眠」组 ⇒ **不再单独占一层子菜单**）。
---
--- ⚠ 它**不是设置页里的独立条目** ⇒ **没有 id**，也不进 `order.setting`。
local function lock_style_items()
    local t = {}
    for _, c in ipairs(LOCK_STYLE_CHOICES) do
        t[#t + 1] = lock_style_entry(c.style, c.label)
    end
    -- ⚠ 「离开时自动上锁」**不再进菜单**（2026-11-15 用户拍板「只留一个数字」）：
    --   「离开」现在**必然**包含上锁（空闲到点 ⇒ 上锁 ⇒ 睡），
    --   这个开关只剩「到点锁不锁」一种组合没有意义。
    --   ⇒ 端口仍然认 `/user/r7s_auto_lock`（文件留着，值是 on）。
    return t
end

local function build_item()
    -- 两个开关（布尔）：上游用 **CheckMark（✓）**（不加 radio）。
    -- 一段式切换 ⇒ 上游在 callback 返回后自动 updateItems() ⇒ ✓ 会当场跟上。
    local solo_entry = {
        text = _("网络独占模式（guard 强制 solo）"),
        checked_func = function()
            return dbg.solo()
        end,
        help_text = _([[勾上 ⇒ 后台网络守护独占链路、真的锁网；
不勾 ⇒ 留在 coexist，给 Qtopia 让位、不硬抢网卡（AGENTS.md §0.0 的硬约束）。
⚠️ 这个开关写在 flash 上，重启也还在；行为不对时回来取消即可。]]),
        callback = function()
            safe(function()
                local want = not dbg.solo()
                local err = dbg.set_solo(want)
                log_switch("网络独占模式", want and "开（solo）" or "关（coexist）")
                report(err)
            end)
        end,
    }

    local verbose_entry = {
        text = _("KOReader 详细日志"),
        checked_func = function()
            return dbg.verbose()
        end,
        help_text = _([[输出屏幕几何、窗口栈、电源键事件、前光 duty、
wlan0 carrier/IP 与 up= 挂起时钟。立即生效，不需要重启 KOReader。]]),
        callback = function()
            safe(function()
                local want = not dbg.verbose()
                local err = dbg.set_verbose(want)
                log_switch("详细日志", want and "开" or "关")
                report(err)
            end)
        end,
        separator = true,
    }

    return {
        text = _("R7s 设置"),
        -- ⚠️ 标题**必须静态**：父菜单的条目表整个会话只建一次
        --    （`FileManagerMenu:onShowMenu` 只在 `tab_item_table == nil` 时重建）
        --    ⇒ 这里的动态值必然是过期的（2026-11-12 就是被它骗了）。
        --    当前档位在**子菜单**里标（每次打开现读文件）。
        help_text = _([[这台设备的三组设置：锁屏与睡眠、电源与网络、调试。]]),
        sub_item_table = {
            -- ① 锁屏与睡眠（2026-11-15 重排）：**手机的说法** —— 锁屏和睡眠是同一件事，
            --    放在一组里；而且**只留一个数字**（原来的「空闲阈值」+「离开多久真的
            --    睡下去」是同一件事的两段，用户原话：「这两个应该是一件事情吧」）。
            {
                text = _("锁屏与睡眠"),
                help_text = _([[锁屏画面、离开多久算你离开、离开后要不要真的睡下去。]]),
                sub_item_table = (function()
                    local t = {}
                    t[#t + 1] = {
                        text = _("空闲多久后睡下去"),
                        help_text = _([[超过这个时长**没有任何操作**（翻页 / 点屏 / 按键；电源键不算），
就算你已经离开 ⇒ 一次做完三件事：
① **自动上锁** ⇒ 屏幕显示锁屏壁纸；
② **停微信读书的阅读时长上报**（书开着没人看时，不再白送时长）；
③ 若下面「深睡」开着 ⇒ **立刻整机挂起**并断网 ⇒ 一直睡到你按键或触摸它。

不自动 = 什么都不触发（一直在线、不锁屏、照常上报）。
立即生效（下一个 tick，最多 60 秒），并且跨重启保留。]]),
                        sub_item_table = (function()
                            local tt = {}
                            for _, c in ipairs(IDLE_CHOICES) do
                                tt[#tt + 1] = idle_entry(c.sec, c.label)
                            end
                            return tt
                        end)(),
                    }
                    t[#t + 1] = deepsleep_combined_entry()
                    -- 锁屏画面（书封面 / K 图案）跟睡眠放在一起 —— 手机也是这么分的。
                    for _, it in ipairs(lock_style_items()) do t[#t + 1] = it end
                    return t
                end)(),
                separator = true,
            },
            -- ② 电源与网络
            {
                text = _("电源与网络"),
                help_text = _([[保活档位（要不要让设备自己睡过去）与网络归属。]]),
                sub_item_table = {
                    keepawake_entry(
                        dbg.MODE_ALWAYS,
                        _("一直保活（原厂永不挂起，telnet 常在线）"),
                        _([[保持 /tmp/ignorepowerbutton 闸门 ⇒ 原厂的挂起脚本直接退出 ⇒
设备不会自己睡过去，telnet 始终在线。代价：电池一直掉（实测开机时净 −23 mA）。]])
                    ),
                    keepawake_entry(
                        dbg.MODE_AC,
                        _("仅插电保活（拔电后允许挂起）"),
                        _([[只在插着外接电源时保持闸门；拔电 20 秒去抖后恢复原厂睡眠。
插电时 telnet 在线，离电时可能睡过去 ⇒ 远程会失联。]])
                    ),
                    keepawake_entry(
                        dbg.MODE_OFF,
                        _("允许挂起（省电/可充电，但 telnet 会断）"),
                        _([[撤掉闸门 ⇒ 原厂挂起链恢复 ⇒ 挂起期间 telnet 与远程通道全断。
好处是负载归零后电池才真的能充电（开机时负载会把充电电流吃光）。
这一档会让人失去远程控制权，切换时要二次确认。]])
                    ),
                    solo_entry,
                },
                separator = true,
            },
            -- ④ 调试
            {
                text = _("调试"),
                help_text = _([[诊断用的日志开关。]]),
                sub_item_table = {
                    verbose_entry,
                },
            },
        },
    }
end

local orig_merge = MenuSorter.mergeAndSort
function MenuSorter:mergeAndSort(config_prefix, item_table, order)
    if config_prefix == "filemanager" then
        -- 条目本体：**2026-11-06 起只有这一个**（「R7s 电源与网络」+「R7s 锁屏」已合并）
        item_table[ITEM_ID] = build_item()
        -- order 表是 require 缓存的模块（同一个进程里一直有效）。
        -- ⚠️ `setUpdateItemTable` **不是**每次开菜单都调（`onShowMenu` 只在
        --    `tab_item_table == nil` 时才重建 ⇒ 整个会话一次）⇒ 这里必须去重。
        --
        -- ⚠️ `filemanager_menu_order.lua` 是**静态表**（menusorter 自己不落盘）
        --    ⇒ 我们塞进去的 id 只活在内存里，KOReader 重启后由本补丁重新注入；
        --    合并前的 'r7s_lock_screen' 也从来不会被持久化 ⇒ **不需要清理残留**。
        local have = {}
        for _, id in ipairs(order.setting or {}) do have[id] = true end
        if not have[ITEM_ID] then
            order.setting = order.setting or {}
            table.insert(order.setting, ITEM_ID)
        end
    end
    return orig_merge(self, config_prefix, item_table, order)
end
