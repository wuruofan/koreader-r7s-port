--[[--
R7s one-glance rotation calibrator.

Problem this solves: the panel's real output cannot be read back (fb0 is a
zeroed decoy, /dev/disp exposes no GET-layer ioctl), so someone has to *look*
at the panel. This script is built so that looking costs exactly one sentence.

Design rules, each earned by a failed earlier attempt:

  * Clear first. A stale image under the new one makes a photo unreadable and
    invalidates any geometric fit. Phase 1 paints white and completes a full
    waveform before Phase 2 paints anything. The extra ~2 s is the whole point.
  * One cue that cannot be misread. A big arrow answers "which edge is up"
    directly, and a solid block in one quarter answers it a second time in case
    the arrow's apex is ambiguous at a glance.
  * No corner->rotation table. Earlier attempts tried to infer the rotation from
    which glyph landed in which corner; the mapping's sign is exactly what is
    unknown, so that reasoning was circular. Ask an absolute question instead.

Usage (from /user/koreader):
    KO_ROTA=1 ./luajit /tmp/ko-port/calib-marker.lua 1

Effective G2D angle is boot_rota * 90 (vinfo.rotate is forced to UR), so
KO_ROTA=0..3 <=> g2d_rota 0/90/180/270.
--]]

package.path  = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;" .. package.cpath

-- ffi.loadlib must exist before blitbuffer is required: ffi/png.lua (pulled in
-- by bb:writePNG) calls ffi.loadlib("lodepng") at *require* time.
require("ffi/loadlib")
local BB = require("ffi/blitbuffer")

local rota = tonumber(arg and arg[1]) or tonumber(os.getenv("KO_ROTA")) or 0

local log = io.open("/tmp/calib-marker.log", "w")
local function say(...)
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        local tv = type(v)
        parts[i] = (tv == "string" or tv == "number") and tostring(v) or ("<" .. tv .. ">")
    end
    local line = table.concat(parts, " ")
    io.stderr:write("[calib] ", line, "\n")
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

-- Same geometry recipe as device-r7s.lua:Device:init(). Without it this marker
-- would draw through the old portrait-buffer path, which the driver transposes,
-- so what the panel showed would not match what the assertions checked.
fb._vinfo.rotate = 1          -- odd => landscape 1872x1404 canvas
fb:reinit()
fb.bb:setRotation(1)          -- logical canvas stays 1404x1872
fb.screen_size = fb:getRawSize()

local bb = fb.bb
local w, h = fb:getWidth(), fb:getHeight()
local BLACK, WHITE = BB.COLOR_BLACK, BB.COLOR_WHITE
say(string.format("geom %dx%d effective_g2d_rota %s (KO_ROTA=%d)",
    w, h, tostring(fb.g2d_rota and fb.g2d_rota[0]), rota))

local floor = math.floor
local function rect(x, y, rw, rh, c) bb:paintRect(x, y, rw, rh, c or BLACK) end

local function tri(x0, y0, bw, bh, apex_up, c)
    local half_w = floor(bw / 2)
    for i = 0, bh - 1 do
        local t = apex_up and i or (bh - 1 - i)
        local half = floor(bw * t / (2 * (bh - 1)) + 0.5)
        rect(x0 + half_w - half, y0 + i, math.max(half * 2, 1), 1, c)
    end
end

-- ---------------------------------------------------------------- phase 1: clear
-- A full white page with its own waveform. Without this, the previous frame
-- (vendor UI, an earlier rotation, an earlier boot) bleeds through and every
-- later observation is contaminated.
bb:fill(WHITE)
fb:refreshFull(0, 0, w, h)
say("clear refresh done")
os.execute("sleep 2")

-- ---------------------------------------------------------------- phase 2: cue
bb:fill(WHITE)

-- Thin frame: if any edge of the panel is NOT black, the layer does not cover
-- the whole panel, i.e. the layer window and the panel disagree in size.
local T = 12
rect(0, 0, w, T)
rect(0, h - T, w, T)
rect(0, 0, T, h)
rect(w - T, 0, T, h)

-- The asymmetric cue: the buffer's top-left quarter is solid black. Whatever
-- edge of the physical panel this block appears on *is* the buffer's top-left,
-- in one glance, with no table lookup and no sign ambiguity.
local qw, qh = floor(w * 0.42), floor(h * 0.34)
rect(0, 0, qw, qh, BLACK)

-- A white arrow inside that block, pointing at the buffer's top edge. Its apex
-- is at the block's top centre; the shaft runs down to the block's bottom.
local cx = floor(qw / 2)
local head_h, head_hw, shaft_w = floor(qh * 0.42), floor(qw * 0.34), floor(qw * 0.16)
local apex_y = floor(qh * 0.10)
tri(cx - head_hw, apex_y, head_hw * 2, head_h, true, WHITE)
local shaft_top = apex_y + head_h - floor(head_h * 0.18)
rect(cx - floor(shaft_w / 2), shaft_top, shaft_w, floor(qh * 0.86) - shaft_top, WHITE)

-- Four corner glyphs, for a cross-check and for `r7s_verify.py geom`-style
-- assertions. Kept clear of the black quarter.
local G = floor(w * 0.16)
local off = floor(w * 0.06)
-- top-right: apex-up triangle
tri(w - off - G, off, G, G, true, BLACK)
-- bottom-right: filled circle
bb:paintCircle(w - off - floor(G / 2), h - off - floor(G / 2), floor(G / 2), BLACK, floor(G / 2))
-- bottom-left: plus
local py = h - off - G
rect(off, py + floor(G / 2) - floor(G * 0.14), G, floor(G * 0.28), BLACK)
rect(off + floor(G / 2) - floor(G * 0.14), py, floor(G * 0.28), G, BLACK)

say(string.format("cue: quarter=%dx%d frame=%d glyph=%dx%d off=%d", qw, qh, T, G, G, off))
fb:refreshFull(0, 0, w, h)
say("cue refresh done")

local ok, err = pcall(bb.writePNG, bb, "/tmp/ko-dump.png")
say("png dump:", ok and "ok" or ("failed: " .. tostring(err)))

os.execute("sleep 3")
if log then log:close() end
