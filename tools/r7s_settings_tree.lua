--[[--
「R7s 设置」菜单**结构树**转储（2026-11-15）

为什么要有这个工具（旧的 r7s_settings_probe.lua 不够用）：
  旧探针只判「条目在不在设置页、是不是孤儿」，**看不见条目内部的结构**。
  2026-11-15 把设置重排成三组（锁屏与睡眠 / 电源与网络 / 调试）、并把两个数字
  合并成一个之后，必须能**机器判**「组名对不对、每个组里有哪几个条目、
  有没有残留的旧条目」—— 否则只能靠人眼看屏，而墨水屏刷新一次要好几秒、
  还得人盯着。

**关键性质：不需要重启。** userpatch 是 `dofile` 执行的（见下面），
  所以这个探针直接加载**设备上此刻那一份** `patches/2-r7s-settings.lua`
  ⇒ 装机后立刻就能验结构，不用等 KOReader 重启。

跑法（设备上）：
  cd /user/koreader && ./luajit /tmp/r7s_settings_tree.lua

输出：一棵树，每行一个条目，缩进表示层级：
  [R7s 设置]
    [锁屏与睡眠]
      空闲多久后睡下去
      ...
--]]

package.path = "./?.lua;./frontend/?.lua;./frontend/?/init.lua;./ffi/?.lua;" .. package.path
package.cpath = "./?.so;./ffi/?.so;" .. package.cpath
require("ffi/loadlib")

local function say(...)
    local t = {}
    for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
    print(table.concat(t, " "))
end

-- ── 桩件：设置页的菜单构造要真的跑起来，必须有 screen/device ──────────────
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

local okd, defaults = pcall(require, "defaults")
if okd and type(defaults) == "table" and type(defaults.readSetting) == "function" then
    _G.G_defaults = defaults
else
    _G.G_defaults = setmetatable({}, {
        __index = function(t, k)
            if k == "readSetting" then
                return function() return nil end
            end
            return ""
        end,
    })
end

-- ── 装上 userpatch 并把设置页合并出来 ─────────────────────────────────────
say("=== SETTINGS TREE START ===")
local ok, err = pcall(function()
    local MenuSorter = require("ui/menusorter")
    local order = require("ui/elements/filemanager_menu_order")

    dofile("/user/koreader/patches/2-r7s-settings.lua")
    say("patch applied")

    local items = {
        ["KOMenu:menu_buttons"] = { { id = "setting" } },
        setting = { icon = "appbar.settings" },
        frontlight = { text = "Frontlight" },
        night_mode = { text = "Night mode" },
    }
    local merged = MenuSorter:mergeAndSort("filemanager", items, order)

    -- 找到我们的条目（id = r7s_debug_mode）
    local root = nil
    local function find_root(t, depth)
        if depth > 8 or type(t) ~= "table" then return end
        for _, v in pairs(t) do
            if type(v) == "table" then
                if v.id == "r7s_debug_mode" then root = v end
                find_root(v, depth + 1)
            end
        end
    end
    find_root(merged, 0)

    if not root then
        say("FAIL: 没找到 r7s_debug_mode 条目")
        return
    end
    say("FOUND root: text=" .. tostring(root.text) .. " id=" .. tostring(root.id))

    -- 递归转储 sub_item_table
    local function dump(t, depth)
        if type(t) ~= "table" or depth > 8 then return end
        for _, v in ipairs(t) do
            if type(v) == "table" then
                local flags = {}
                if v.separator then flags[#flags + 1] = "sep" end
                if v.id then flags[#flags + 1] = "id=" .. tostring(v.id) end
                if v.checked_func then flags[#flags + 1] = "check" end
                if v.keep_menu_open then flags[#flags + 1] = "keep" end
                say(string.rep("  ", depth) .. "- " .. tostring(v.text) ..
                    (next(flags) and ("   {" .. table.concat(flags, ",") .. "}") or ""))
                if v.sub_item_table then
                    dump(v.sub_item_table, depth + 1)
                end
            end
        end
    end
    dump(root.sub_item_table, 0)
    say("=== SETTINGS TREE END ===")
end)
if not ok then say("ERROR: " .. tostring(err)) end
