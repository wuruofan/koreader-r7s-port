--[[--
Replay raw evdev events through a remap function and print what KOReader would
see, so a mapping can be verified against a real capture *without* restarting
the reader and looking at the panel.

Why this exists: the first version of the release fix in device-r7s.lua rewrote
only code/value on the BTN_TOUCH=0 event and looked correct, but it changed
nothing on the panel -- because Input:waitEven (input.lua:1684-1691) reads
event.type *after* the adjust hook and routes on it, so a lift still arrived as
EV_KEY and was dropped as an unknown key. Reading that off the source is cheap;
proving it against a capture like this is what stops the next one from shipping.

Usage:
    ./luajit /tmp/ko-port/evfilter.lua /tmp/tap7.log
--]]

local path = (arg and arg[1]) or "/tmp/tap7.log"
local fh = assert(io.open(path, "r"), "cannot open " .. path)

-- Codes as this firmware declares them (ffi/linux_input_h.lua), NOT as upstream
-- linux/input-event-codes.h: here TRACKING_ID is 57 and TOUCH_MAJOR is 48. Reading
-- a capture against the upstream table mislabels every line.
local NAMES = {
    [0] = "SYN_REPORT", [2] = "SYN_MT_REPORT", [1] = "EV_KEY", [3] = "EV_ABS",
    [48] = "TOUCH_MAJOR", [50] = "WIDTH_MAJOR", [53] = "POSITION_X",
    [54] = "POSITION_Y", [57] = "TRACKING_ID", [58] = "PRESSURE", [330] = "BTN_TOUCH",
}
local ABS_MT_POSITION_X, ABS_MT_POSITION_Y = 53, 54
local ABS_MT_TRACKING_ID, BTN_TOUCH = 57, 330
local EV_ABS, EV_KEY = 3, 1

-- Byte-for-byte the same logic as r7sTouchAdjust in device-r7s.lua.
local function r7sTouchAdjust(_, ev)
    if ev.type == EV_KEY and ev.code == BTN_TOUCH and ev.value == 0 then
        ev.type = EV_ABS
        ev.code = ABS_MT_TRACKING_ID
        ev.value = -1
        return
    end
    if ev.type ~= EV_ABS then return end
    if ev.code == ABS_MT_POSITION_X then
        ev.code = ABS_MT_POSITION_Y
        ev.value = 1871 - ev.value
    elseif ev.code == ABS_MT_POSITION_Y then
        ev.code = ABS_MT_POSITION_X
    end
end

local function name(t, c) return (NAMES[t] or "?" ) .. ":" .. (NAMES[c] or c) end

local total, changed, lifts, drops = 0, 0, 0, 0
local frame = {}
for line in fh:lines() do
    local sec, usec, et, code, value = line:match("^(%d+)%.(%d+)%s+(%d+)%s+(%d+)%s+(-?%d+)$")
    if sec then
        local ev = { type = tonumber(et), code = tonumber(code), value = tonumber(value) }
        local before = name(ev.type, ev.code)
        r7sTouchAdjust(nil, ev)
        local after = name(ev.type, ev.code)
        total = total + 1
        if before ~= after then
            changed = changed + 1
            if after == "EV_ABS:TRACKING_ID" and ev.value == -1 then lifts = lifts + 1 end
            if total <= 40 then
                print(string.format("%s.%s  %-24s -> %-24s value %d",
                    sec, usec, before, after, ev.value))
            end
        end
        if ev.type == EV_ABS and ev.code == ABS_MT_TRACKING_ID and ev.value == -1 then
            drops = drops + 1
        end
        if ev.type == 0 and ev.code == 0 then
            if #frame > 0 and total <= 40 then
                print("        frame ends with slot state: " .. table.concat(frame, " "))
                frame = {}
            end
        end
    end
end
fh:close()

print(string.format("\nTOTAL %d events, %d rewritten, %d lifts synthesised, %d TRACKING_ID=-1 seen",
    total, changed, lifts, drops))
if lifts == 0 then
    print("FAIL: KOReader would never see a release -> every tap stays a long press")
else
    print("OK: handleTouchEv gets a tracking-id drop on every BTN_TOUCH=0")
end
