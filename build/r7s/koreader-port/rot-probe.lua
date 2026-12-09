--[[--
Which blitbuffer rotation reproduces the panel's known-good layout?

Context: on this panel the display canvas is landscape 1872x1404 while the page
is portrait 1404x1872, and the driver transposes rather than rotates. The
recipe that was verified on the panel (panel-test.lua, mode=page) is:

    page(x, y) -> buffer(bx = PH - 1 - y, by = x)      -- page turned 90 deg CW

That was produced by hand-mapping every rectangle. Before wiring it into the
framebuffer backend we need to know which `bb:setRotation(k)` gives the same
layout, so the UI can keep drawing in plain portrait coordinates.

This script answers that without a panel: it paints one pixel at a known
*logical* coordinate under each rotation, then inspects the raw bytes through a
rotation-0 view of the same memory, and prints where the pixel actually landed.

Usage (from /user/koreader):
    ./luajit /tmp/ko-port/rot-probe.lua
--]]

package.path  = "common/?.lua;frontend/?.lua;" .. package.path
package.cpath = "common/?.so;" .. package.cpath

require("ffi/loadlib")
local BB = require("ffi/blitbuffer")

local PW, PH = 1404, 1872   -- page / logical size
local BW, BH = 1872, 1404   -- buffer / canvas size

local dev = {
    isKobo = function() return false end,
    isR7s = function() return true end,
    isKindle = function() return false end,
    hasKeys = function() return false end,
}

local fb = require("ffi/framebuffer_sunxi"):new{
    device = dev,
    debug = function() end,
    boot_rota = 1,          -- odd => landscape layout after the sunxi fixup
    is_always_portrait = true,
    mxcfb_bypass_wait_for = false,
}
-- Force the landscape branch and rebuild.
fb._vinfo.rotate = 1
fb:reinit()

local bb = fb.bb
print(string.format("buffer geom %dx%d", bb:getWidth(), bb:getHeight()))

-- A rotation-0 view of the very same memory, used to read the raw layout.
local raw = BB.new(BW, BH, bb:getType(), bb.data, BW, BW)

-- Logical probe point, far from the edges so sign errors are unambiguous.
local LX, LY = 10, 20
-- Expected raw landing for "page turned 90 deg CW" (the verified recipe):
local EX, EY = PH - 1 - LY, LX

for _, k in ipairs({ 1, 3 }) do
    bb:setRotation(k)
    local lw, lh = bb:getWidth(), bb:getHeight()
    bb:fill(BB.COLOR_WHITE)
    bb:setPixel(LX, LY, BB.COLOR_BLACK)

    -- getPixel is expected to be rotation-aware, so this must read back black
    local logical_ok = bb:getPixel(LX, LY) ~= BB.COLOR_WHITE
    -- And the raw bytes tell us where it physically landed.
    local hit_expected = raw:getPixel(EX, EY) ~= BB.COLOR_WHITE

    -- Find the actual landing spot, scanning only the two candidate columns to
    -- keep it cheap on a slow CPU.
    local found = "?"
    for y = 0, BH - 1 do
        if raw:getPixel(EX, y) ~= BB.COLOR_WHITE then
            found = string.format("(%d,%d)", EX, y)
            break
        end
    end

    print(string.format("rot=%d logical=%dx%d getPixel=%s expected_raw(%d,%d)=%s found_in_col=%s %s",
        k, lw, lh, tostring(logical_ok), EX, EY, tostring(hit_expected), found,
        hit_expected and "MATCH" or "NO-MATCH"))
end
