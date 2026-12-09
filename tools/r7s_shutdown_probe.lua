--[[--
关机提示屏离线渲染探针（2026-10-26）

目的：**不碰屏幕**地把关机提示 widget 画一遍并导出 PNG，拉回 Mac 上直接看。
为什么要离线验：设备不在人跟前时，「屏上到底画没画出图标和中文」没法目视；
而 fb0 是恒零诱饵、面板读不回来 ⇒ 唯一能拿到的真值就是**缓冲本身**。

安全前提（与 tools/r7s_lockscreen_probe.lua 相同）：
  - `package.loaded["device"]` 被换成 **stub** ⇒ 不会 require 到真的
    `device/r7s/device` ⇒ 不会 open("/dev/disp")、不会抢正在跑的 KOReader 的显示层。
  - `package.loaded["ui/uimanager"]` 同样是 stub。
  - 只读：字体、字体目录、缓存目录。

跑法：cd /user/koreader && ./luajit /tmp/shutprobe.lua
--]]

package.path = "./?.lua;./frontend/?.lua;./frontend/?/init.lua;./ffi/?.lua;" .. package.path
package.cpath = "./?.so;./ffi/?.so;" .. package.cpath

-- ⚠️ **必须第一个 require**：`ffi/loadlib` 不返回模块，它**给 ffi 模块打补丁**
require("ffi/loadlib")

local function say(...)
    local t = {}
    for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
    print(table.concat(t, " "))
end

-- ---- stub：逻辑竖屏画布 1404x1872（SPEC §6.5：面板横屏，逻辑竖屏） ----
local FakeScreen = {}
function FakeScreen:getWidth() return 1404 end
function FakeScreen:getHeight() return 1872 end
function FakeScreen:getDPI() return 160 end
function FakeScreen:getSize() return { x = 0, y = 0, w = 1404, h = 1872 } end
function FakeScreen:scaleBySize(px) return px end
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
    enableCPUCores = function() end,
}
package.loaded["device"] = FakeDevice
package.loaded["ui/uimanager"] = { close = function() end, show = function() end }

setmetatable(FakeDevice, {
    __index = function(t, k)
        local fn = function() return false end
        rawset(t, k, fn)
        return fn
    end,
})

_G.G_reader_settings = {
    nilOrTrue = function(_, _k) return false end,
    has = function() return false end,
    readSetting = function() return nil end,
}

local CanvasContext = require("document/canvascontext")
CanvasContext:init(FakeDevice)

say("=== SHUTDOWN PROBE START ===")
local ok, err = pcall(function()
    local Font = require("ui/font")
    local size = math.floor(math.min(1404, 1872) * 0.060)
    local face = Font:getFace("NotoSansCJKsc-Regular.otf", size)
    say("getFace(NotoSansCJKsc-Regular.otf, " .. size .. ") = " .. tostring(face))
    if not face then
        say("!! 中文字体没拿到 ⇒ 关机提示只会画图标，没有『正在关机』")
    end

    local BB = require("ffi/blitbuffer")
    local ShutdownScreen = require("device/r7s/shutdown")
    local w = ShutdownScreen:new{}
    -- ⚠️ BB.new 的第三个参数是**缓冲区类型**（TYPE_BB8 = 1，8 位灰度）。
    local bb = BB.new(1404, 1872, BB.TYPE_BB8)
    bb:fill(BB.COLOR_WHITE)
    w:paintTo(bb)
    say("canvas = " .. tostring(bb:getWidth()) .. "x" .. tostring(bb:getHeight()))
    say("icon r=" .. tostring(w.icon_r) .. " thick=" .. tostring(w.icon_thick) ..
        " cx=" .. tostring(w.icon_cx) .. " cy=" .. tostring(w.icon_cy))
    say("title widget = " .. tostring(w.title and "present" or "MISSING") ..
        "  hint widget = " .. tostring(w.hint and "present" or "MISSING"))
    if w.title then
        local s = w.title:getSize()
        say("title size = " .. tostring(s.w) .. "x" .. tostring(s.h) ..
            "  at y=" .. tostring(w.title_y))
    end
    if w.hint then
        local s = w.hint:getSize()
        say("hint  size = " .. tostring(s.w) .. "x" .. tostring(s.h) ..
            "  at y=" .. tostring(w.hint_y))
    end

    -- ⚠️ 名字要**区分开**：widget 的 paintTo 里带取证 dump，会把
    --    /tmp/ko_shutdown.png 写成**最后一次**画的状态 ⇒ 第一阶段用独立文件名。
    local okpng, errpng = pcall(function() bb:writePNG("/tmp/ko_shutdown_phase1.png") end)
    say("writePNG(phase1) ok=" .. tostring(okpng) .. " err=" .. tostring(errpng))

    -- ---- 终态：断电前 2 秒标题换成「已关机」、副标题撤掉 ----
    -- 断电后 e-ink 保留最后一帧 ⇒ 这一帧就是设备关机后屏上看到的东西。
    w:setFinalState()
    say("final state: title present=" .. tostring(w.title and "yes" or "no") ..
        "  hint present=" .. tostring(w.hint and "yes" or "no"))
    if w.title then
        local s2 = w.title:getSize()
        say("final title size = " .. tostring(s2.w) .. "x" .. tostring(s2.h) ..
            "  at y=" .. tostring(w.title_y))
    end
    local bb2 = BB.new(1404, 1872, BB.TYPE_BB8)
    bb2:fill(BB.COLOR_WHITE)
    w:paintTo(bb2)
    local okpng2, errpng2 = pcall(function() bb2:writePNG("/tmp/ko_shutdown_final.png") end)
    say("final writePNG ok=" .. tostring(okpng2) .. " err=" .. tostring(errpng2))
end)
say("ok=" .. tostring(ok) .. "  err=" .. tostring(err))
say("=== SHUTDOWN PROBE END ===")
