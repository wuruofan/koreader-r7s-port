--[[--
R7s panel-orientation calibration marker.

Why this exists: fb0 is a decoy on the R7s (it stays zeroed; the panel is driven
through an ION buffer + disp layer), so the only way to learn what a given
`boot_rota` looks like is to draw a known pattern and have a human look at the
panel. This script draws a pattern whose reading is unambiguous *and* whose
full-screen coverage is self-evident, so a single run (ideally: one photo)
settles the rotation, without trusting any corner->rotation table.

What it draws, in buffer coordinates (origin = top-left of the 1404x1872 buffer):

    +--------------------------------------------------+
    | [square]                  [triangle apex up]      |   <- square marks buffer TL
    |                                                   |
    |                    ^  (big arrow)                 |   <- arrow points at buffer top
    |                    |                              |
    | [plus]                        (circle)            |
    +--------------------------------------------------+

    - 20px black frame on all four edges -> if the panel does not show the frame
      on every edge, the disp layer does not cover the whole panel (this is what
      "Qtopia ghosting" actually looks like when the rotation is dimensionally
      wrong: the layer windows onto part of the panel and the rest keeps the
      previous image).
    - Exactly one square, one triangle, one circle, one plus: reporting which
      glyph landed in which physical corner yields the full permutation, so the
      rotation can be inverted instead of guessed.

Usage (from the KOReader root, i.e. /user/koreader):

    KO_ROTA=0 ./luajit /tmp/ko-port/orient-marker.lua
    ./luajit /tmp/ko-port/orient-marker.lua 2      # same, arg form

The effective G2D angle is boot_rota * 90 (framebuffer_ion:_computeG2DAngle with
vinfo.rotate forced to UR), so KO_ROTA=0..3 <=> g2d_rota 0/90/180/270.
--]]

package.path  = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;" .. package.cpath

-- KOReader installs ffi.loadlib here; ffi/png.lua (used by bb:writePNG) needs it.
require("ffi/loadlib")
local BB = require("ffi/blitbuffer")

local rota = tonumber(arg and arg[1]) or tonumber(os.getenv("KO_ROTA")) or 0

local log = io.open("/tmp/orient-marker.log", "w")
local function say(...)
    -- debug() is also fed tables (the fb info dump); don't let that blow up concat.
    local parts = {}
    for i = 1, select("#", ...) do
        local v = select(i, ...)
        local tv = type(v)
        parts[i] = (tv == "string" or tv == "number") and tostring(v) or ("<" .. tv .. ">")
    end
    local line = table.concat(parts, " ")
    io.stderr:write("[orient] ", line, "\n")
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
    -- Do *not* bypass the update-complete wait here: we want the flash to have
    -- finished before this process exits.
    mxcfb_bypass_wait_for = false,
}

local bb = fb.bb
local w, h = fb:getWidth(), fb:getHeight()
local BLACK = BB.COLOR_BLACK
say(string.format("geom %dx%d effective_g2d_rota %s (KO_ROTA=%d)",
    w, h, tostring(fb.g2d_rota and fb.g2d_rota[0]), rota))

local floor = math.floor
local function rect(x, y, rw, rh) bb:paintRect(x, y, rw, rh, BLACK) end

-- Filled triangles inscribed in a box, row by row.
local function tri(x0, y0, bw, bh, apex_up)
    local half_w = floor(bw / 2)
    for i = 0, bh - 1 do
        local t = apex_up and i or (bh - 1 - i)
        local half = floor(bw * t / (2 * (bh - 1)) + 0.5)
        rect(x0 + half_w - half, y0 + i, math.max(half * 2, 1), 1)
    end
end

bb:fill(BB.COLOR_WHITE)

-- Frame (20px, all four edges) => coverage probe.
local T = 20
rect(0, 0, w, T)
rect(0, h - T, w, T)
rect(0, 0, T, h)
rect(w - T, 0, T, h)

local M = 100          -- margin from the frame
local G = 320          -- glyph box
local off = T + M      -- glyph origin offset

-- Buffer top-left: solid square.
rect(off, off, G, G)

-- Buffer top-right: apex-up triangle.
tri(w - off - G, off, G, G, true)

-- Buffer bottom-right: filled circle.
bb:paintCircle(w - off - floor(G / 2), h - off - floor(G / 2), floor(G / 2), BLACK, floor(G / 2))

-- Buffer bottom-left: plus.
local py = h - off - G
rect(off, py + floor(G / 2) - 45, G, 90)
rect(off + floor(G / 2) - 45, py, 90, G)

-- Centre: big arrow pointing at the buffer's top edge.
local cx, cy = floor(w / 2), floor(h / 2)
local head_h, head_hw, shaft_w, shaft_h = 340, 220, 120, 420
rect(cx - floor(shaft_w / 2), cy - head_h + 20, shaft_w, head_h + shaft_h)
tri(cx - head_hw, cy - head_h - 180, head_hw * 2, head_h, true)
say(string.format("drawing: frame=%dpx glyph=%dx%d off=%d centre=(%d,%d)", T, G, G, off, cx, cy))

fb:refreshFull(0, 0, w, h)
say("refreshFull done")

-- Best effort only: the dump is for offline comparison, the panel is the output
-- that matters, so a PNG failure must not abort before/after the refresh.
local ok, err = pcall(bb.writePNG, bb, "/tmp/ko-dump.png")
say("png dump:", ok and "ok" or ("failed: " .. tostring(err)))

-- Give the panel time to finish its waveform before we exit.
os.execute("sleep 3")
if log then log:close() end
