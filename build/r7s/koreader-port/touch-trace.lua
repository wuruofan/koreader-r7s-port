--[[--
Trace what KOReader's input layer does with a touch, end to end.

Context (2026-10-17). Two rounds of guessing at the release protocol were wrong
in ways that all *looked* right in the source:

  1. rewriting only code/value on BTN_TOUCH=0 -- silently dropped, because
     Input:waitEvent branches on event.type *after* the adjust hook;
  2. rewriting type as well, which replayed correctly offline (evfilter.lua said
     "17 lifts synthesised, OK") and still changed nothing on the panel.

So the next question cannot be answered from the capture or from reading the
source. It has to be answered from inside the process: is the hook even reached,
does handleTouchEv see the -1, and what does the gesture detector emit?

This script instantiates the real Input with the real device file, then feeds it
one recorded tap frame by frame. It prints, per event: the hook's verdict, the
slot state handleTouchEv ends up with, and the gestures the detector produced.

Usage:
    ./luajit /tmp/ko-port/touch-trace.lua            # built-in tap
    ./luajit /tmp/ko-port/touch-trace.lua /tmp/frame.txt
--]]

-- KOReader's Lua tree is rooted at frontend/, not at the install dir (reader.lua
-- is the only file in the top level, and it sets this path up before requiring
-- anything). Getting this wrong shows up as "module 'device/input' not found".
package.path = table.concat({
    "/user/koreader/frontend/?.lua",
    "/user/koreader/frontend/?/init.lua",
    "/user/koreader/?.lua",
    "/user/koreader/?/init.lua",
    package.path,
}, ";")

-- linux_input_h declares its constants into the global ffi C namespace as a side
-- effect of the require; it returns nothing usable (module returns true).
local ffi = require("ffi")
require("ffi/linux_input_h")
local C = ffi.C

local abs_x, abs_y = C.ABS_MT_POSITION_X, C.ABS_MT_POSITION_Y
local abs_tid  = C.ABS_MT_TRACKING_ID
local btn_touch = C.BTN_TOUCH
local syn_report = C.SYN_REPORT

local function ev(type_, code, value)
    return { type = type_, code = code, value = value, time = { sec = 0, usec = 0 } }
end

-- A realistic single tap, as captured from the device: BTN_TOUCH down, an ABS
-- burst while held, then BTN_TOUCH up -- with no TRACKING_ID=-1 anywhere.
local function recorded_tap()
    return {
        ev(1, btn_touch, 1),
        ev(3, abs_x, 1344), ev(3, abs_y, 743),
        ev(3, abs_tid, 212), ev(3, 57, 0),
        ev(0, 2, 0), ev(0, syn_report, 0),
        ev(3, abs_x, 1344), ev(3, abs_y, 743),
        ev(3, abs_tid, 212), ev(3, 57, 0),
        ev(0, 2, 0), ev(0, syn_report, 0),
        ev(1, btn_touch, 0),
        ev(0, 2, 0), ev(0, syn_report, 0),
    }
end

local events = recorded_tap()

-- The exact same function the device file installs.
local function r7sTouchAdjust(_, e)
    if e.type == 1 and e.code == btn_touch and e.value == 0 then
        e.type = 3
        e.code = abs_tid
        e.value = -1
        return
    end
    if e.type ~= 3 then return end
    if e.code == abs_x then
        e.code = abs_y
        e.value = 1871 - e.value
    elseif e.code == abs_y then
        e.code = abs_x
    end
end

local HOOK_HITS = 0
local HOOK_REWRITES = {}
local function traced_hook(_, e)
    local before = string.format("t=%d c=%d v=%d", e.type, e.code, e.value)
    HOOK_HITS = HOOK_HITS + 1
    r7sTouchAdjust(nil, e)
    local after = string.format("t=%d c=%d v=%d", e.type, e.code, e.value)
    if before ~= after then
        HOOK_REWRITES[#HOOK_REWRITES + 1] = before .. "  ->  " .. after
    end
end

-- Minimal stand-in for the device object: Input touches exactly these fields.
local fake_device = {
    model = "Guowen R7s",
    isTouchDevice = function() return true end,
    hasKeys = function() return true end,
    isSDL = function() return false end,
    getRotation = function() return 0 end,
    hasKeysEvent = function() return true end,
}

local ok, Input = pcall(require, "device/input")
if not ok then
    io.write("FAIL require device/input: ", tostring(Input), "\n")
    os.exit(1)
end

local made, input = pcall(function()
    local i = Input:new{ device = fake_device, event_map = { [104] = "LPgBack", [109] = "RPgFwd" } }
    return i
end)
if not made then
    io.write("FAIL Input:new: ", tostring(input), "\n")
    os.exit(1)
end

-- Open the real device nodes so slot bookkeeping mirrors production, but do NOT
-- read from them; we drive waitEven-equivalent dispatch by hand.
for _, dev in ipairs{ "/dev/input/event3", "/dev/input/event2" } do
    pcall(function() input:open(dev) end)
end
input:registerEventAdjustHook(traced_hook)

io.write(string.format("input slots: MT slots=%d, cur=%s\n",
    #(input.ev_slots or {}), tostring(input.cur_slot)))
io.write("\n-- feeding a recorded tap frame by frame --\n")

local all_ges = {}
for i, e in ipairs(events) do
    HOOK_REWRITES = {}
    -- Same branch order as Input:waitEvent (input.lua:1684-1691).
    if e.type == 1 then
        input:handleKeyBoardEv(e)
        io.write(string.format("%2d  in t=%d c=%-3d v=%-5d  -> EV_KEY branch (no gesture)\n",
            i, e.type, e.code, e.value))
        for _, r in ipairs(HOOK_REWRITES) do io.write("      hook ", r, "\n") end
    elseif e.type == 3 or e.type == 0 then
        local ges = input:handleTouchEv(e)
        for _, r in ipairs(HOOK_REWRITES) do io.write("      hook ", r, "\n") end
        io.write(string.format("%2d  in t=%d c=%-3d v=%-5d  -> EV_ABS/SYN branch", i, e.type, e.code, e.value))
        if ges then
            for _, g in ipairs(ges) do
                all_ges[#all_ges + 1] = g
                io.write(string.format("      GESTURE %s (%s)", tostring(g.ges), tostring(g.pos)))
            end
        end
        -- Show what the detector now believes about the contact.
        for _, s in ipairs(input.ev_slots or {}) do
            io.write(string.format("      slot %s id=%s x=%s y=%s\n",
                tostring(s.slot), tostring(s.id), tostring(s.x), tostring(s.y)))
        end
        io.write("\n")
    end
end

io.write(string.format("hook reached %d times, %d rewrites\n", HOOK_HITS, #HOOK_REWRITES))
io.write(string.format("gestures emitted: %d\n", #all_ges))
for i, g in ipairs(all_ges) do
    io.write(string.format("  %d. ges=%s pos=%s\n", i, tostring(g.ges), tostring(g.pos)))
end

if #all_ges == 0 then
    io.write("\nFAIL: a completed tap produced NO gesture => taps cannot page or link-select\n")
else
    io.write("\nOK: the tap produced at least one gesture\n")
end
