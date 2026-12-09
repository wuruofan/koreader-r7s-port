--[[-- Device-side acceptance for the R7s battery half of the PowerD.

Run on the device, from the KOReader tree:

    cd /user/koreader && ./luajit /tmp/ko-port/test-battery.lua

It reads the deployed module (device/r7s/powerd.lua) but compares it against
the sysfs files directly, read here with a separate reader, so the module is
not being checked against itself.

Cases:

    B1  getCapacityHW()      == battery/capacity, and within 0..100
    B2  isChargingHW()       == (battery/status == "Charging")
    B3  isChargedHW()        == (battery/status == "Full")

Every case line prints the raw sysfs value it compared against, so the report
can point at a number. Branches that cannot be reached in the current state
(discharging, full, missing status) are printed as `uncovered=` rather than
being silently skipped.

Nothing is written to sysfs: this is a read-only test.
--]]

package.path = "/tmp/ko-port/?.lua;/user/koreader/frontend/?.lua;/user/koreader/frontend/?/init.lua;"
    .. package.path

local PowerD = require("device/r7s/powerd")

local BATT_CAPACITY = "/sys/class/power_supply/battery/capacity"
local BATT_STATUS = "/sys/class/power_supply/battery/status"
local AC_ONLINE = "/sys/class/power_supply/ac/online"

local failures = {}

local function fail(case, msg)
    failures[#failures + 1] = case .. ": " .. msg
    print("FAIL case=" .. case .. " " .. msg)
end

-- An independent reader: no BasePowerD helper, no caching, no clamping.
local function slurp(path)
    local fh = io.open(path, "r")
    if not fh then return nil end
    local text = fh:read("*a")
    fh:close()
    return text
end

local function strip(text)
    if not text then return "" end
    return (text:gsub("%s+$", ""))
end

-- hasBattery is what makes BasePowerD:getCapacity() call getCapacityHW() at
-- all; hasFrontlight is asked by the constructor. No real device is opened.
local stub_device = {
    hasFrontlight = function() return true end,
    hasNaturalLight = function() return false end,
    hasBattery = function() return true end,
}

local powerd = PowerD:new{ device = stub_device, fl_min = 0, fl_max = 100 }

-- B1: the percentage is passed through from the fuel gauge.
local function case_b1()
    local raw = strip(slurp(BATT_CAPACITY))
    local want = tonumber(raw)
    local got = powerd:getCapacityHW()
    print(string.format("case=B1 want=%s got=%s file=%s", tostring(want), tostring(got), raw == "" and "NA" or raw))
    if want == nil then
        fail("B1", "cannot read " .. BATT_CAPACITY)
        return
    end
    if got ~= want then
        fail("B1", string.format("capacity file says %s, getCapacityHW says %s", raw, tostring(got)))
    end
    if got < 0 or got > 100 then
        fail("B1", "capacity out of range: " .. tostring(got))
    end
end

-- B2: charging is the cell's own status word. ac/online is printed as context
-- only -- it is what the module falls back to when status is unreadable.
local function case_b2()
    local status = strip(slurp(BATT_STATUS))
    local ac = strip(slurp(AC_ONLINE))
    local want = status == "Charging"
    local got = powerd:isChargingHW()
    print(string.format("case=B2 want=%s got=%s status=%s ac_online=%s",
        tostring(want), tostring(got), status == "" and "NA" or status, ac == "" and "NA" or ac))
    if status == "" then
        -- The fallback branch: with no status file the module must follow ac.
        local want_ac = ac == "1"
        if got ~= want_ac then
            fail("B2", "status missing, ac_online=" .. ac .. " but isChargingHW=" .. tostring(got))
        end
        return
    end
    if got ~= want then
        fail("B2", "status=" .. status .. " but isChargingHW=" .. tostring(got))
    end
end

-- B3: "full" is the same status word, a different value.
local function case_b3()
    local status = strip(slurp(BATT_STATUS))
    local want = status == "Full"
    local got = powerd:isChargedHW()
    print(string.format("case=B3 want=%s got=%s status=%s",
        tostring(want), tostring(got), status == "" and "NA" or status))
    if got ~= want then
        fail("B3", "status=" .. status .. " but isChargedHW=" .. tostring(got))
    end
end

case_b1()
case_b2()
case_b3()

-- Reachable only by unplugging (Discharging) or by waiting for a full charge.
print("uncovered=Discharging,Full,status-missing(fallback tested only if status was unreadable)")

if #failures > 0 then
    print("N_FAILURES=" .. #failures)
    os.exit(1)
end
print("ALL_OK")
