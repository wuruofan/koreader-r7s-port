--[[--
R7s 锁屏的**内容** widget —— 一个自己画的「K」图案 + 下面一行「点屏幕或按电源键解锁」。

它现在只是**框架 screensaver 栈里的内容**：被 `device/r7s/screensaver.lua`
（`R7sScreenSaver = ScreenSaverWidget:extend{}`）当作 `widget` 塞进框架的
`ScreenSaverWidget`；**关闭/解锁一律由框架负责**（任意键或点击 → `onClose`）。

⚠️ **本文件只管画**（2026-11-03 改）：
   旧的 `onTap` / `unlock()` / `on_unlock` **已删** ——
   留着会出现两条解锁路径（框架的 + 我们的），且我们的那条会在
   widget 已被 `UIManager:close` 关掉之后再动一次前光。

为什么当初不用 KOReader 自带的 screensaver
--------------------------------------
**那个理由已经被证伪**（2026-11-03）：当时的注释说「上游 screensaver 在
portrait 下会切屏幕旋转」，但 `screensaver.lua:330` 的 `modeExpectsPortrait()`
只对**图片类**模式为真，**message 模式不切旋转**；旋转只发生在 `:474` 的
图片模式块内。
⇒ 现在**直接用框架的 `ScreenSaverWidget`**（只借它的容器与关闭语义，
不碰它的策略层 `Screensaver:show()`；那五件必须复刻的事见 SPEC §2.9）。

坐标
----
画布是**逻辑竖屏** 1404x1872（`Screen:getWidth()` / `getHeight()`），
**面板**才是横屏 1872x1404 —— blitbuffer 在提交时替我们转置
（见 `device-r7s.lua` 的 `bb:setRotation(3)` 与 SPEC §6.5）。
所以这里只需要管逻辑坐标：x ∈ [0,1404)，y ∈ [0,1872)。

中文字
------
`/user/koreader/fonts/noto/NotoSansCJKsc-Regular.otf` 随包就有。
`Font:getFace()` 先试 `<fontdir>/<名字>`，再按**文件名**在
`FontList:getFontList()` 里找 ⇒ 传文件名（不是全路径）就能拿到。
⚠️ 上游的 `fontlist.lua` 缓存里没有它（`grep -c CJK cache/fontlist` = 0），
   但 `FontList:getFontList()` 是**递归扫字体目录**的，`.otf` 在白名单里
   （`font_exts`），所以列表里**有** `./fonts/noto/NotoSansCJKsc-Regular.otf`。
   这条链路要真机验：拿不准就 dump 一张 PNG 出来看（见文末 R7S_DUMP_LOCK）。

用法
----
    -- 只由 device/r7s/screensaver.lua 使用：
    local LockScreen = require("device/r7s/lockscreen")
    local content = LockScreen:new{}
--]]

-- ⚠️ 必须在任何 writePNG 之前加载：ffi/png.lua 在 **require** 时就会去
--    ffi.loadlib("lodepng")，加载不到就在刷屏**之前**抛错。
require("ffi/loadlib")

local Widget = require("ui/widget/widget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local Device = require("device")
local Font = require("ui/font")
local BB = require("ffi/blitbuffer")
local Geom = require("ui/geometry")

local CJK_FONT = "NotoSansCJKsc-Regular.otf"
-- 2026-10-26 用户实测反馈：「点击解锁」四个字**太大** ⇒ 字号从 0.052 降到 0.031
--   （0.031 * 1404 = 43 px）。
-- 2026-11-03：锁屏归位框架 screensaver 栈之后，**点屏幕也能解锁**（框架的 onTap）
--   ⇒ 文案跟着改，否则 V5 按屏上文案验收会判「文案与设计不符」。
--   字号**不变**：十个字 ≈ 430 px，只有 1404 画布宽的 31%
--   （TextBoxWidget 的 width = 画布宽、alignment = center ⇒ 自动居中、不换行）
--   ⇒ 不必再为字数调字号。
local UNLOCK_TEXT = "点屏幕或按电源键解锁"
local UNLOCK_TEXT_SIZE_RATIO = 0.031

-- ---------------------------------------------------------------------------
-- 画图的基础件
-- ---------------------------------------------------------------------------

--- 把一条有宽度的直线画成一个四边形再逐行填充。
-- 边缘干净（不像用小圆点沿线走那样有锯齿），e-ink 上更利落。
local function fill_quad(bb, x1, y1, x2, y2, x3, y3, x4, y4, color)
    local min_y = math.min(y1, y2, y3, y4)
    local max_y = math.max(y1, y2, y3, y4)
    local pts = { { x1, y1 }, { x2, y2 }, { x3, y3 }, { x4, y4 } }
    for y = math.floor(min_y), math.ceil(max_y) do
        local xs = {}
        for i = 1, 4 do
            local a, b = pts[i], pts[i % 4 + 1]
            -- 只取跨过这一行的边（半开区间，避免顶点算两次）
            if (a[2] <= y and b[2] > y) or (b[2] <= y and a[2] > y) then
                xs[#xs + 1] = a[1] + (y - a[2]) * (b[1] - a[1]) / (b[2] - a[2])
            end
        end
        if #xs >= 2 then
            table.sort(xs)
            for i = 1, #xs - 1, 2 do
                local xa = math.floor(xs[i])
                local xb = math.ceil(xs[i + 1])
                bb:paintRect(xa, y, math.max(1, xb - xa), 1, color)
            end
        end
    end
end

--- 有宽度的线段（把线的两端沿法线方向各推 t/2，得到一个四边形）。
local function thick_line(bb, x0, y0, x1, y1, t, color)
    local dx, dy = x1 - x0, y1 - y0
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 0.001 then return end
    local nx, ny = -dy / len * t / 2, dx / len * t / 2
    fill_quad(bb,
        x0 + nx, y0 + ny,
        x1 + nx, y1 + ny,
        x1 - nx, y1 - ny,
        x0 - nx, y0 - ny,
        color)
end

-- ---------------------------------------------------------------------------
-- 锁屏 widget
-- ---------------------------------------------------------------------------

local R7sLockScreen = Widget:extend{
    --- 本 widget 被装进框架 `ScreenSaverWidget` 的全屏 FrameContainer 里
    --- ⇒ 自己也是全屏尺寸（`init` 里按 Screen 尺寸算）
    covers_fullscreen = true,
}

function R7sLockScreen:init()
    local Screen = Device.screen
    self.dimen = Geom:new{ x = 0, y = 0, w = Screen:getWidth(), h = Screen:getHeight() }

    -- K 图案的几何（先算好，paintTo 与 dump 共用）
    local w, h = self.dimen.w, self.dimen.h
    self.k_size = math.floor(math.min(w, h) * 0.30)
    self.k_top = math.floor(h * 0.28)
    self.k_cx = math.floor(w / 2)
    self.k_thick = math.max(6, math.floor(self.k_size * 0.14))
    self.k_width = math.floor(self.k_size * 0.62)

    -- 提示文字：用随包的中文字体（字号见 UNLOCK_TEXT_SIZE_RATIO）
    self.text = nil
    local face = Font:getFace(CJK_FONT, math.floor(math.min(w, h) * UNLOCK_TEXT_SIZE_RATIO))
    if face then
        self.text = TextBoxWidget:new{
            text = UNLOCK_TEXT,
            face = face,
            width = w,
            alignment = "center",
        }
        self.text:getSize()    -- 触发排版，把字形先算出来
    end
end

function R7sLockScreen:paintTo(canvas, x, y)
    -- 只填自己的框（不 fill 整个 canvas）：这个 widget 现在装在框架的
    -- FrameContainer 里，理论上二者同尺寸，但显式画框更不容易出意外。
    -- ⚠️ x/y 是**框架给的位置**（不是恒为 0）⇒ 白底和里面的图案都要跟着它走。
    canvas:paintRect(x, y, self.dimen.w, self.dimen.h, BB.COLOR_WHITE)
    self:_paint_k(canvas, x, y)
    self:_paint_text(canvas, x, y)

    -- 取证：面板读不回来（fb0 是恒零诱饵），所以把刚画好的缓冲存成 PNG，
    -- 拉回 Mac 上直接看。设 R7S_DUMP_LOCK=1 才做（写 PNG 有点慢）。
    if os.getenv("R7S_DUMP_LOCK") then
        pcall(function() canvas:writePNG("/tmp/ko_lock.png") end)
    end
end

--- 一个 K：竖干 + 右上臂 + 右下臂。
function R7sLockScreen:_paint_k(canvas, ox, oy)
    local size = self.k_size
    local top = self.k_top + oy
    local thick = self.k_thick
    local kw = self.k_width
    local stem_x = self.k_cx - kw / 2 + ox
    local mid_y = top + size / 2

    -- 竖干
    canvas:paintRect(math.floor(stem_x - thick / 2), math.floor(top),
        thick, math.floor(size), BB.COLOR_BLACK)
    -- 右上臂
    thick_line(canvas, stem_x, mid_y, stem_x + kw, top, thick, BB.COLOR_BLACK)
    -- 右下臂
    thick_line(canvas, stem_x, mid_y, stem_x + kw, top + size, thick, BB.COLOR_BLACK)
end

function R7sLockScreen:_paint_text(canvas, ox, oy)
    if not self.text then return end
    local th = self.text:getSize().h
    local y = math.floor(self.k_top + self.k_size + self.k_size * 0.22) + oy
    -- TextBoxWidget 自己的宽度 = 整个画布宽且 alignment=center
    -- ⇒ 传 ox（自己的框左边）即居中
    -- ⚠️ **只有 ox = 0 时才真的居中**：`self.text` 的 width 在 `init()` 里按
    --    `Screen:getWidth()` 算（整屏宽），而 `alignment=center` 是**相对那个宽度**居中
    --    ⇒ ox ≠ 0 时文本框从 ox 起铺满整屏宽 ⇒ 右边会溢出自己的框。
    --    今天 ox 恒为 0（框架那个 FrameContainer 的 padding/bordersize/margin 都是 0），
    --    但这属于「恰好成立」⇒ 记在这里，别以后想当然。
    self.text:paintTo(canvas, ox, y)
    return th
end

return R7sLockScreen
