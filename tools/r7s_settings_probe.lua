--[[--
「R7s 设置」项注入 —— 离线验证探针（2026-10-26 首版；2026-11-06 合并为一个条目）

目的：在**不重启 KOReader、不碰屏幕**的前提下，证明
  patches/2-r7s-settings.lua 真的能把条目塞进「设置」页。

关键点（读源码得到的三个事实）：
  1. `MenuSorter:sort()` 只认 `filemanager_menu_order.lua` 里列出的 id；
     不在列表里的条目是**孤儿** ⇒ 会被加 orphaned_prefix 丢到第一个菜单里。
  2. `order.setting` = 「设置」页的**叶子 id 列表**（frontlight / night_mode / ...）。
  3. 「设置」页最终的内容 = `menu_table["KOMenu:menu_buttons"][i].sub_item_table`
     = `menu_table["setting"]`（那个 group 对象，数字下标是叶子）。

⇒ 判据：合并后的结果里能找到一个 `id == "r7s_debug_mode"` 的条目，
   **而且它不在孤儿堆里**（孤儿会被加前缀并塞进第一个菜单）。

跑法：cd /user/koreader && ./luajit /tmp/settingsprobe.lua
--]]

package.path = "./?.lua;./frontend/?.lua;./frontend/?/init.lua;./ffi/?.lua;" .. package.path
package.cpath = "./?.so;./ffi/?.so;" .. package.cpath
require("ffi/loadlib")

local function say(...)
    local t = {}
    for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
    print(table.concat(t, " "))
end

local FakeScreen = {}
function FakeScreen:getWidth() return 1404 end
function FakeScreen:getHeight() return 1872 end
function FakeScreen:getDPI() return 160 end
function FakeScreen:getSize() return { x = 0, y = 0, w = 1404, h = 1872 } end
function FakeScreen:scaleBySize(px) return px end
function FakeScreen:scaleByDPI(x) return x end
function FakeScreen:isColorEnabled() return false end
FakeScreen.fb_bpp = 8

local FakeDevice = {
    screen = FakeScreen,
    isAndroid = function() return false end,
    isDesktop = function() return false end,
    isEmulator = function() return false end,
    isKindle = function() return false end,
    isPocketBook = function() return false end,
    hasSystemFonts = function() return false end,
    canHWDither = false,
    hasBGRFrameBuffer = function() return false end,
    hasEinkScreen = function() return true end,
    scaleByDPI = function(x) return x end,
}
setmetatable(FakeDevice, {
    __index = function(t, k)
        local fn = function() return false end
        rawset(t, k, fn)
        return fn
    end,
})
package.loaded["device"] = FakeDevice
package.loaded["ui/uimanager"] = {
    show = function() end, close = function() end, repaint = function() end,
}
_G.G_reader_settings = {
    nilOrTrue = function() return false end,
    isTrue = function() return false end,
    isFalse = function() return true end,
    has = function() return false end,
    readSetting = function() return nil end,
    readSettingNumber = function() return 0 end,
}

local CanvasContext = require("document/canvascontext")
CanvasContext:init(FakeDevice)

-- `G_defaults`（iconwidget.lua:17）—— 用真的 defaults 模块，stub 会缺字段
local okd, defaults = pcall(require, "defaults")
say("require(defaults) ok=" .. tostring(okd) .. " type=" .. type(defaults))
if okd and type(defaults) == "table" and type(defaults.readSetting) == "function" then
    _G.G_defaults = defaults
else
    -- ⚠️ readSetting 必须是个**函数**（iconwidget.lua:17 直接调它）
    _G.G_defaults = setmetatable({}, {
        __index = function(t, k)
            if k == "readSetting" then
                return function() return nil end
            end
            return ""
        end,
    })
end

say("=== SETTINGS PROBE START ===")
local ok, err = pcall(function()
    local MenuSorter = require("ui/menusorter")
    local order = require("ui/elements/filemanager_menu_order")

    say("order.setting BEFORE = " .. tostring(order.setting and #order.setting or 0) .. " entries")

    -- 装上 patch（userpatch 是 dofile 执行的）
    dofile("/user/koreader/patches/2-r7s-settings.lua")
    say("patch applied")

    -- 造一份最小但结构真实的 item_table
    local items = {
        ["KOMenu:menu_buttons"] = { { id = "setting" } },
        setting = { icon = "appbar.settings" },
        frontlight = { text = "Frontlight" },
        night_mode = { text = "Night mode" },
    }

    local merged = MenuSorter:mergeAndSort("filemanager", items, order)

    local n = 0
    for _, id in ipairs(order.setting or {}) do
        if id == "r7s_debug_mode" then n = n + 1 end
    end
    say("order.setting AFTER = " .. tostring(order.setting and #order.setting or 0) ..
        " entries; 'r7s_debug_mode' 出现 " .. n .. " 次")

    -- 走一遍最终菜单结构，找我们的条目
    local found, orphan = 0, 0
    local function walk(t, path, depth)
        if depth > 6 or type(t) ~= "table" then return end
        for k, v in pairs(t) do
            if type(v) == "table" then
                if v.id == "r7s_debug_mode" then
                    found = found + 1
                    say("  FOUND at " .. path .. "/" .. tostring(k) ..
                        " text=" .. tostring(v.text))
                end
                if type(v.text) == "string" and v.text:find("R7s") and v.id ~= "r7s_debug_mode" then
                    orphan = orphan + 1
                    say("  ORPHAN-LOOKING at " .. path .. "/" .. tostring(k) ..
                        " text=" .. tostring(v.text))
                end
                walk(v, path .. "/" .. tostring(k), depth + 1)
            end
        end
    end
    walk(merged, "", 0)
    say("found=" .. found .. "  orphan_looking=" .. orphan)

    -- 再合并一次（模拟第二次打开菜单）—— 条目必须还在，且不能重复
    local items2 = {
        ["KOMenu:menu_buttons"] = { { id = "setting" } },
        setting = { icon = "appbar.settings" },
        frontlight = { text = "Frontlight" },
        night_mode = { text = "Night mode" },
    }
    local merged2 = MenuSorter:mergeAndSort("filemanager", items2, order)
    local n2 = 0
    for _, id in ipairs(order.setting or {}) do
        if id == "r7s_debug_mode" then n2 = n2 + 1 end
    end
    say("第二次合并后 order.setting 里 'r7s_debug_mode' 出现 " .. n2 .. " 次（应为 1）")
    local found2 = 0
    local function walk2(t, depth)
        if depth > 6 or type(t) ~= "table" then return end
        for _, v in pairs(t) do
            if type(v) == "table" then
                if v.id == "r7s_debug_mode" then found2 = found2 + 1 end
                walk2(v, depth + 1)
            end
        end
    end
    walk2(merged2, 0)
    say("第二次合并后 found=" .. found2 .. "（应为 1）")

    -- ── 「微信读书时长上报的空闲阈值」子菜单（2026-11-06 改名）────────────
    -- 为什么必须**在设备上**验：这个菜单项是 userpatch 注入的，Mac 侧跑不出来；
    -- 而且它的 checked_func 会真调端口的 getter（`Device:r7s_idle_threshold()`）
    -- ⇒ 桩件（上面的 FakeDevice）必须能兜住它，否则探针自己先崩。
    -- 判据：① 「R7s 设置」条目在（id = r7s_debug_mode）；
    --       ② 里面有「微信读书时长上报的空闲阈值」子项；
    --       ③ 它有 5 个 radio 档（0/60/120/300/600），每个都有 checked_func + callback；
    --       ④ **恰好一个档打勾**（= 当前值；桩件下当前值 0 ⇒ 「不设阈值」档打勾）。
    -- ⚠️ 2026-11-05：用户把这一项**误读成「多少秒自动锁定」** ⇒
    --    标题必须说清是「微信读书上报」而且**不许出现「锁」字**
    --    （本机屏幕只在你按电源键时才锁；空闲绝不自锁）。
    -- ⚠️ 2026-11-06：措辞从「多久没操作就停止上报时长」改成
    --    「微信读书时长上报的空闲阈值」（旧的太口语）⇒ 判据跟着改。
    local idle_parent, idle_entry_found = nil, nil
    local function find_idle(t, depth)
        if depth > 6 or type(t) ~= "table" then return end
        for _, v in pairs(t) do
            if type(v) == "table" then
                if v.id == "r7s_debug_mode" then idle_parent = v end
                if type(v.text) == "string" and v.text:find("空闲阈值", 1, true) then
                    idle_entry_found = v
                end
                find_idle(v, depth + 1)
            end
        end
    end
    find_idle(merged2, 0)

    local problems = {}
    if not idle_parent then
        problems[#problems + 1] = "找不到 R7s 设置 条目"
    end
    if not idle_entry_found then
        problems[#problems + 1] = "找不到「微信读书时长上报的空闲阈值」子项"
    end
    if idle_entry_found then
        if not idle_entry_found.text:find("微信读书", 1, true) then
            problems[#problems + 1] = "标题必须点明是「微信读书」的上报阈值：" .. idle_entry_found.text
        end
        if idle_entry_found.text:find("锁", 1, true) then
            problems[#problems + 1] = "标题含「锁」字 ⇒ 会被误读成自动锁定：" .. idle_entry_found.text
        end
        if type(idle_entry_found.help_text) == "string"
           and not idle_entry_found.help_text:find("不会锁屏", 1, true) then
            problems[#problems + 1] = "帮助文字必须明说「不会锁屏」"
        end
        local kids = idle_entry_found.sub_item_table or {}
        if #kids ~= 5 then
            problems[#problems + 1] = "档位数 = " .. tostring(#kids) .. "（应为 5）"
        end
        local checked_true = 0
        for i, k in ipairs(kids) do
            if k.radio ~= true then
                problems[#problems + 1] = "第 " .. i .. " 档不是 radio"
            end
            if type(k.checked_func) ~= "function" then
                problems[#problems + 1] = "第 " .. i .. " 档没有 checked_func"
            else
                local okc, v = pcall(k.checked_func)
                if not okc then
                    problems[#problems + 1] = "第 " .. i .. " 档 checked_func 抛错: " .. tostring(v)
                elseif v == true then
                    checked_true = checked_true + 1
                end
            end
            if type(k.callback) ~= "function" then
                problems[#problems + 1] = "第 " .. i .. " 档没有 callback"
            end
            say("  idle 档位 [" .. i .. "] " .. tostring(k.text))
        end
        if checked_true ~= 1 then
            problems[#problems + 1] = "打勾的档数 = " .. tostring(checked_true) .. "（应为 1 = 当前值）"
        end
    end
    if #problems == 0 then
        say("IDLE_MENU_OK")
    else
        say("IDLE_MENU_FAIL " .. table.concat(problems, " | "))
    end

    -- ── 锁屏组（2026-11-06 合并进「R7s 设置」⇒ 变成**嵌套**子菜单）────────
    -- 判据：① 「锁屏」子菜单在「R7s 设置」下面（不再是设置页里的独立条目）；
    --       ② 它有 2 个 radio 档（k / framework），每个都有 checked_func + callback；
    --       ③ **恰好一个档打勾**（= 当前样式）；
    --       ④ 设置页里**没有第二个 R7s 条目**（合并前的 'r7s_lock_screen' 不该再出现）。
    local lock_group = nil
    if idle_parent then
        for _, v in pairs(idle_parent.sub_item_table or {}) do
            if type(v) == "table" and type(v.text) == "string"
               and v.text:find("锁屏", 1, true) then
                lock_group = v
            end
        end
    end

    local lproblems = {}
    local in_order, stale_in_order = 0, 0
    for _, id in ipairs(order.setting or {}) do
        if id == "r7s_debug_mode" then in_order = in_order + 1 end
        if id == "r7s_lock_screen" then stale_in_order = stale_in_order + 1 end
    end
    if in_order ~= 1 then
        lproblems[#lproblems + 1] = "order.setting 里 'r7s_debug_mode' 出现 " .. in_order .. " 次（应为 1）"
    end
    if stale_in_order ~= 0 then
        lproblems[#lproblems + 1] =
            "order.setting 里还留着废弃的 'r7s_lock_screen'（" .. stale_in_order .. " 次）"
    end
    if not lock_group then
        lproblems[#lproblems + 1] = "找不到「锁屏」子菜单（应嵌在 R7s 设置下面）"
    end
    -- ⚠️ 2026-11-06 合并：设置页里**只应有一个**「R7s …」条目。
    --    orphan_looking 数的是「text 含 R7s、但 id 不是 r7s_debug_mode」的条目
    --    ⇒ 合并前那个独立的「R7s 锁屏」正好会被它数出来。
    if orphan ~= 0 then
        lproblems[#lproblems + 1] =
            "设置页里还有 " .. orphan .. " 个别的「R7s …」条目（合并后应只剩一个「R7s 设置」）"
    end
    if lock_group then
        local kids = lock_group.sub_item_table or {}
        if #kids ~= 3 then
            lproblems[#lproblems + 1] = "锁屏组条目数 = " .. tostring(#kids) .. "（应为 3：2 个 radio + 1 个勾选）"
        end
        local radios, boxes = 0, 0
        local checked_true = 0
        for i, k in ipairs(kids) do
            if k.radio == true then
                radios = radios + 1
                if type(k.checked_func) ~= "function" then
                    lproblems[#lproblems + 1] = "第 " .. i .. " 个 radio 没有 checked_func"
                else
                    local okc, v = pcall(k.checked_func)
                    if not okc then
                        lproblems[#lproblems + 1] = "第 " .. i .. " 个 radio 的 checked_func 抛错: " .. tostring(v)
                    elseif v == true then
                        checked_true = checked_true + 1
                    end
                end
                if type(k.callback) ~= "function" then
                    lproblems[#lproblems + 1] = "第 " .. i .. " 个 radio 没有 callback"
                end
            else
                -- 勾选项：「离开时自动上锁」（默认关 ⇒ 桩件下应是 false）
                boxes = boxes + 1
                if type(k.checked_func) ~= "function" then
                    lproblems[#lproblems + 1] = "勾选项没有 checked_func"
                else
                    local okc, v = pcall(k.checked_func)
                    if not okc then
                        lproblems[#lproblems + 1] = "勾选项的 checked_func 抛错: " .. tostring(v)
                    elseif v == true then
                        lproblems[#lproblems + 1] = "勾选项默认应是**关**（桩件下 checked 应为 false）"
                    end
                end
                if type(k.callback) ~= "function" then
                    lproblems[#lproblems + 1] = "勾选项没有 callback"
                end
            end
            say("  lock 条目 [" .. i .. "] " .. tostring(k.text))
        end
        if radios ~= 2 then
            lproblems[#lproblems + 1] = "radio 档数 = " .. radios .. "（应为 2）"
        end
        if boxes ~= 1 then
            lproblems[#lproblems + 1] = "勾选项数 = " .. boxes .. "（应为 1：离开时自动上锁）"
        end
        if checked_true ~= 1 then
            lproblems[#lproblems + 1] = "打勾的 radio 档数 = " .. checked_true .. "（应为 1 = 当前样式）"
        end
    end
    if #lproblems == 0 then
        say("LOCK_MENU_OK")
    else
        say("LOCK_MENU_FAIL " .. table.concat(lproblems, " | "))
    end
end)
say("ok=" .. tostring(ok) .. "  err=" .. tostring(err))
say("=== SETTINGS PROBE END ===")
