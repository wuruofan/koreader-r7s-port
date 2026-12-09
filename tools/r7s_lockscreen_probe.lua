--[[--
锁屏离线渲染探针（2026-10-26）

目的：**不碰屏幕**地把锁屏 widget 画一遍并导出 PNG，拉回 Mac 上直接看。
为什么要离线验：设备不在人跟前时，「屏上到底画没画出 K 和中文」没法目视；
而 fb0 是恒零诱饵、面板读不回来 ⇒ 唯一能拿到的真值就是**缓冲本身**。

安全前提：
  - `package.loaded["device"]` 被换成 **stub** ⇒ 不会 require 到真的
    `device/r7s/device` ⇒ 不会 open("/dev/disp")、不会抢正在跑的 KOReader 的显示层。
  - `package.loaded["ui/uimanager"]` 同样是 stub（锁屏只在 unlock() 里用它）。
  - 只读：字体、字体目录、缓存目录。

跑法：cd /user/koreader && ./luajit /tmp/lockprobe.lua
--]]

package.path = "./?.lua;./frontend/?.lua;./frontend/?/init.lua;./ffi/?.lua;" .. package.path
package.cpath = "./?.so;./ffi/?.so;" .. package.cpath

-- ⚠️ **必须第一个 require**：`ffi/loadlib` 不返回模块，它**给 ffi 模块打补丁**
--    （`ffi.loadlib = ...`）。而 `ffi/mupdf.lua` 直接调 `ffi.loadlib("wrap-mupdf")`
--    ⇒ 谁先拉起 document 链、谁先 require，顺序反了就是
--    「attempt to call field 'loadlib' (a nil value)」。
require("ffi/loadlib")

local function say(...)
    local t = {}
    for i = 1, select("#", ...) do t[#t + 1] = tostring((select(i, ...))) end
    print(table.concat(t, " "))
end

-- ---- stub：逻辑竖屏画布 1404x1872（SPEC §6.5：面板横屏，逻辑竖屏） ----
-- `document/canvascontext` 会把 device 上的这些方法**抄成自己的字段**再当方法调
-- ⇒ 它们必须是「不碰 self」的普通函数（canvascontext.lua:44 的原话）。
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

-- 兜底：任何没显式定义的 device 方法都返回一个「返回 false 的空函数」。
-- KOReader 的 widget 层到处问 device（isTouchDevice / hasKeys / ...），
-- 一个个补太慢 —— 这里让它们统一返回 false 即可（**不影响绘制**）。
setmetatable(FakeDevice, {
    __index = function(t, k)
        local fn = function() return false end
        rawset(t, k, fn)
        return fn
    end,
})

-- `frontend/ui/font.lua` 在**模块加载时**就读 G_reader_settings（font.lua:33）
-- ⇒ 独立跑必须给一个最小的替身。
_G.G_reader_settings = {
    nilOrTrue = function(_, _k) return false end,
    has = function() return false end,
    readSetting = function() return nil end,
}

-- `document/canvascontext` 是**单例**，正常由 reader.lua 调 `init(device)`。
-- 独立跑没人调 ⇒ `CanvasContext:isKindle()` 是 nil ⇒ fontlist 直接炸。
local CanvasContext = require("document/canvascontext")
CanvasContext:init(FakeDevice)

say("=== PROBE START ===")
local ok, err = pcall(function()
    -- 1) 字体目录里到底有什么
    local FontList = require("fontlist")
    local list = FontList:getFontList()
    say("fontlist size = " .. #list)
    local cjk = {}
    for _, p in ipairs(list) do
        local low = tostring(p):lower()
        if low:find("cjk") or low:find("noto") then cjk[#cjk + 1] = tostring(p) end
    end
    say("CJK/Noto candidates (" .. #cjk .. "):")
    for _, p in ipairs(cjk) do say("  " .. p) end

    -- 2) getFace 能不能拿到中文字体
    local Font = require("ui/font")
    local size = math.floor(math.min(1404, 1872) * 0.052)
    local face = Font:getFace("NotoSansCJKsc-Regular.otf", size)
    say("getFace(NotoSansCJKsc-Regular.otf, " .. size .. ") = " .. tostring(face))
    if not face then
        say("!! 中文字体没拿到 ⇒ 锁屏只会画 K，没有『点击解锁』")
    end

    -- 3) 真的画一遍
    local BB = require("ffi/blitbuffer")
    local LockScreen = require("device/r7s/lockscreen")
    local w = LockScreen:new{ on_unlock = function() end }
    -- ⚠️ BB.new 的第三个参数是**缓冲区类型**，不是颜色！
    --    传 BB.COLOR_WHITE 会报 "unknown buffer type Color8(255)"。
    --    TYPE_BB8 = 1（8 位灰度，和 e-ink 的 Y8 一致）。
    local bb = BB.new(1404, 1872, BB.TYPE_BB8)
    bb:fill(BB.COLOR_WHITE)
    w:paintTo(bb)
    say("canvas = " .. tostring(bb:getWidth()) .. "x" .. tostring(bb:getHeight()))
    say("widget dimen = " .. tostring(w.dimen.w) .. "x" .. tostring(w.dimen.h))
    say("k_size=" .. tostring(w.k_size) .. " k_top=" .. tostring(w.k_top) ..
        " k_cx=" .. tostring(w.k_cx) .. " k_thick=" .. tostring(w.k_thick) ..
        " k_width=" .. tostring(w.k_width))
    say("text widget = " .. tostring(w.text and "present" or "MISSING"))
    if w.text then
        local s = w.text:getSize()
        say("text size = " .. tostring(s.w) .. "x" .. tostring(s.h))
    end

    -- 4) 导出 PNG（用缓冲真值，不看照片猜）
    local okpng, errpng = pcall(function() bb:writePNG("/tmp/ko_lock.png") end)
    say("writePNG ok=" .. tostring(okpng) .. " err=" .. tostring(errpng))
end)
say("ok=" .. tostring(ok) .. "  err=" .. tostring(err))
say("=== PROBE END ===")
