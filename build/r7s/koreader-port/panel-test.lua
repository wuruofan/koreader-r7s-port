--[[--
R7s panel control / geometry test.

Why this exists: an earlier marker used faint glyphs, and a faint glyph is
indistinguishable from a leftover ghost of an earlier run, so every reading was
ambiguous. This one paints half the panel solid black -- a cue that survives
heavy ghosting -- and prints the exact geometry it submitted.

Measured facts this encodes (2026-10-17, photo IMG_20261017_132214):

  A portrait 1404x1872 buffer comes out on the panel as a *transpose*, not a
  rotation: physical_x = buffer_y, physical_y = 1872 - buffer_x. Verified on two
  points of the half-screen cue (black left half -> 702 px band at the bottom;
  white notch at buffer (351,936) -> panel (940,1513)). A consequence is that
  buffer rows 1404..1872 are never shown, which is the same 1872-1404=468
  arithmetic as the old "ghost band".

  The driver says so itself, in dmesg:
      [DISP] copy_8bpp_to_img,line:729:
      h=1404,w=1872, area(0,0)~(1407,1403)
  i.e. its canvas is landscape 1872x1404 and it is reading a portrait buffer.

So the two modes here test the two possible fixes:

  half  portrait buffer, as KOReader does today. Reproduces the transpose.
  page  landscape 1872x1404 buffer whose content is the portrait page rotated
        90 deg CW. If the driver's transpose cancels that pre-rotation, the
        cue lands upright and full-size -- which is the whole fix.

Usage (from /user/koreader):
    ./luajit /tmp/ko-port/panel-test.lua 0 half
    ./luajit /tmp/ko-port/panel-test.lua 1 page
--]]

package.path  = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;" .. package.cpath

-- ffi.loadlib must exist before blitbuffer is required: ffi/png.lua calls
-- ffi.loadlib("lodepng") at *require* time.
require("ffi/loadlib")
local BB = require("ffi/blitbuffer")

local rota = tonumber(arg and arg[1]) or tonumber(os.getenv("KO_ROTA")) or 0
local mode = (arg and arg[2]) or "half"

local log = io.open("/tmp/panel-test.log", "w")
local function say(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        local tv = type(v)
        parts[i] = (tv == "string" or tv == "number") and tostring(v) or ("<" .. tv .. ">")
    end
    local line = table.concat(parts, " ")
    io.stderr:write("[ptest] ", line, "\n")
    if log then log:write(line, "\n"); log:flush() end
end

local dev = {
    isKobo = function() return false end,
    isR7s = function() return true end,
    isKindle = function() return false end,
    hasKeys = function() return false end,
}

local fb = require("ffi/framebuffer_sunxi"):new{
    device = dev,
    debug = function(...) say("DBG", ...) end,
    boot_rota = rota,
    is_always_portrait = true,
    mxcfb_bypass_wait_for = false,
}

-- Odd rotate => fbinfo_sunxi_fixup keeps the landscape layout, so the ION
-- buffer becomes 1872x1404, which is what the driver's canvas already is.
if mode ~= "half" then
    fb._vinfo.rotate = 1
    fb:reinit()
end

local bb = fb.bb
local w, h = fb:getWidth(), fb:getHeight()
local BLACK, WHITE = BB.COLOR_BLACK, BB.COLOR_WHITE

say(string.format("mode=%s geom %dx%d g2d_rota %s (KO_ROTA=%d)",
    mode, w, h, tostring(fb.g2d_rota and fb.g2d_rota[0]), rota))
say(string.format("layer screen_win %dx%d  fb.size %dx%d",
    fb.layer.info.screen_win.width, fb.layer.info.screen_win.height,
    fb.layer.info.fb.size[0].width, fb.layer.info.fb.size[0].height))

local floor = math.floor
local function rect(x, y, rw, rh, c) bb:paintRect(x, y, rw, rh, c or BLACK) end

if mode == "half" then
    -- Half the panel, solid black: no ghost can be mistaken for it.
    local half = floor(w / 2)
    bb:fill(WHITE)
    rect(0, 0, half, h, BLACK)
    local nw, nh = floor(w * 0.10), floor(h * 0.10)
    rect(floor(half / 2) - floor(nw / 2), floor(h / 2) - floor(nh / 2), nw, nh, WHITE)
else
    -- Page space is what the user sees; the buffer holds it turned 90 deg CW.
    -- page(x,y) -> buffer(bx = PH-1-y, by = x), so a page rect of (rw,rh) maps
    -- to a buffer rect of (rh, rw) at (PH-y-rh, x).
    local PW, PH = 1404, 1872
    local function prect(x, y, rw, rh, c)
        bb:paintRect(PH - (y + rh), x, rh, rw, c or BLACK)
    end
    local function ptri(x0, y0, bw, bh, apex_up, c)
        local half_w = floor(bw / 2)
        for i = 0, bh - 1 do
            local t = apex_up and i or (bh - 1 - i)
            local half = floor(bw * t / (2 * (bh - 1)) + 0.5)
            prect(x0 + half_w - half, y0 + i, math.max(half * 2, 1), 1, c)
        end
    end

    bb:fill(WHITE)
    say(string.format("page space %dx%d -> buffer %dx%d", PW, PH, w, h))

    -- Thin frame: if any physical edge is not black, the mapping is still wrong.
    local T = 12
    prect(0, 0, PW, T)
    prect(0, PH - T, PW, T)
    prect(0, 0, T, PH)
    prect(PW - T, 0, T, PH)

    -- The asymmetric cue: solid black quarter in the page's top-left, with a
    -- white arrow pointing at the page's top edge.
    local qw, qh = floor(PW * 0.42), floor(PH * 0.34)
    prect(0, 0, qw, qh, BLACK)
    local cx = floor(qw / 2)
    local head_h, head_hw, shaft_w = floor(qh * 0.42), floor(qw * 0.34), floor(qw * 0.16)
    local apex_y = floor(qh * 0.10)
    ptri(cx - head_hw, apex_y, head_hw * 2, head_h, true, WHITE)
    local shaft_top = apex_y + head_h - floor(head_h * 0.18)
    prect(cx - floor(shaft_w / 2), shaft_top, shaft_w, floor(qh * 0.86) - shaft_top, WHITE)
end

fb:refreshFull(0, 0, w, h)
say("refreshFull submitted")

local ok, err = pcall(bb.writePNG, bb, "/tmp/panel-test.png")
say("png dump:", ok and "ok" or tostring(err))

os.execute("sleep 3")
