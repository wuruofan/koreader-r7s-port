--[[-- Device-side acceptance for the R7s frontlight PowerD.

Run on the device, from the KOReader tree:

    cd /user/koreader && ./luajit /tmp/ko-port/test-powerd.lua

It is staged next to the module under test (both live under /tmp/ko-port) and
never touches the deployed KOReader tree.

The printed case lines are the whole result; the exit code is 0 only when
every case passed:

    case=<id> want=<expected> level=<driver level written> get=<driver level
    read back> duty=<PWM duty in ns, or NA>

`want` is expressed in the unit the case asserts on: the driver scale
(0..255) for A1/A2, the UI scale (0..100) for A3/A5, a boolean for A4. The
extra `ui=` key carries the UI-scale reading where it matters.

Whatever happens, the frontlight is put back to 80 (the UI scale) before the
script exits, and the last line is `restored=<ui level read back>`.
--]]

package.path = "/tmp/ko-port/?.lua;/user/koreader/frontend/?.lua;/user/koreader/frontend/?/init.lua;"
    .. package.path

local PowerD = require("device/r7s/powerd")
local frontlight = require("device/r7s/frontlight")

local failures = {}

local function fail(case, msg)
    failures[#failures + 1] = case .. ": " .. msg
    print("FAIL case=" .. case .. " " .. msg)
end

--[[-- The PWM duty of the lcd channel, straight from the kernel.

/sys/kernel/debug/pwm lists every PWM of the SoC, and the other controller
exports "pwm-0" lines of its own -- but those belong to a null channel, so
the lcd one is picked by name. NA (nil) is not a failure: the duty is only
asserted by A2.
--]]
local function read_pwm()
    local fh = io.open("/sys/kernel/debug/pwm", "r")
    if not fh then return nil, nil end
    local text = fh:read("*a")
    fh:close()
    if not text then return nil, nil end
    for line in text:gmatch("[^\n]+") do
        if line:find("lcd", 1, true) then
            local period = tonumber(line:match("period: (%d+) ns"))
            local duty = tonumber(line:match("duty: (%d+) ns"))
            if period and duty then return period, duty end
        end
    end
    return nil, nil
end

-- The documented mapping, re-derived here so the test does not check the
-- module against itself.
local function to_driver_level(intensity)
    return math.floor(intensity * 255 / 100 + 0.5)
end

local function to_ui_level(level)
    return math.floor(level * 100 / 255 + 0.5)
end

local function duty_str(duty)
    return duty and tostring(duty) or "NA"
end

-- A stub device is enough: the PowerD only asks whether there is a
-- frontlight, and the real screen must not be initialized for this.
-- hasNaturalLight is asked too (the generic powerd constructor asks both),
-- and this device has no warmth channel at all.
local stub_device = {
    hasFrontlight = function() return true end,
    hasNaturalLight = function() return false end,
}

local powerd = PowerD:new{ device = stub_device, fl_min = 0, fl_max = 100 }

-- Read the driver and the duty, and print them the way the case lines
-- expect. Returns the driver level.
local function observe(case, want, level, extra)
    local got = frontlight.get()
    local _, duty = read_pwm()
    print(string.format("case=%s %swant=%s level=%s get=%s duty=%s",
        case, extra or "", tostring(want), tostring(level), tostring(got),
        duty_str(duty)))
    return got, duty
end

-- A1: setIntensity(i) for i in {0,1,37,100} -> the driver holds round(i*255/100).
local function case_a1()
    for _, i in ipairs({ 0, 1, 37, 100 }) do
        local want = to_driver_level(i)
        powerd:setIntensity(i)
        local got = observe("A1", want, want, string.format("i=%d ", i))
        if got == nil then
            fail("A1", "no driver readback at i=" .. i)
        elseif math.abs(got - want) > 1 then
            fail("A1", string.format("i=%d want level %d, driver holds %d", i, want, got))
        end
    end
end

-- A2: at 100% the duty is the whole period, at 0% it is zero.
local function case_a2()
    powerd:setIntensity(100)
    local got, duty = observe("A2", 255, 255, "i=100 ")
    local period = read_pwm()
    if got == nil or math.abs(got - 255) > 1 then
        fail("A2", string.format("i=100 driver holds %s, expected 255", tostring(got)))
    end
    if duty == nil then
        print("SKIP case=A2 duty=NA (no /sys/kernel/debug/pwm)")
    elseif period == nil or period <= 0 then
        fail("A2", "no PWM period to compare the duty against")
    elseif duty < period * 0.97 then
        fail("A2", string.format("i=100 duty %d ns is below 97%% of period %d ns",
            duty, period))
    end

    powerd:setIntensity(0)
    local got0, duty0 = observe("A2", 0, 0, "i=0 ")
    if got0 == nil or math.abs(got0) > 1 then
        fail("A2", string.format("i=0 driver holds %s, expected 0", tostring(got0)))
    end
    if duty0 == nil then
        print("SKIP case=A2 duty=NA (no /sys/kernel/debug/pwm)")
    elseif duty0 ~= 0 then
        fail("A2", string.format("i=0 duty is %d ns, expected 0", duty0))
    end
end

-- A3: the round trip must not drift. Every round goes to 0 and back to 100,
-- because BasePowerD:setIntensity() short-circuits on an unchanged value --
-- so all five rounds really do write to the driver.
local function case_a3()
    for n = 1, 5 do
        powerd:setIntensity(0)
        powerd:setIntensity(100)
        local got = frontlight.get()
        local _, duty = read_pwm()
        local ui = got and to_ui_level(got) or nil
        print(string.format("case=A3 n=%d want=100 level=%s get=%s ui=%s duty=%s",
            n, tostring(got and to_driver_level(100) or nil), tostring(got),
            tostring(ui), duty_str(duty)))
        if got == nil then
            fail("A3", "no driver readback at round " .. n)
        elseif math.abs(got - 255) > 1 then
            fail("A3", string.format("round %d: driver holds %d, expected 255", n, got))
        elseif ui ~= 100 then
            fail("A3", string.format("round %d: round trip drifted to %s, expected 100",
                n, tostring(ui)))
        end
    end
end

-- A4: the light is off at 0 and on from 1 up.
local function case_a4()
    for _, i in ipairs({ 0, 1, 100 }) do
        powerd:setIntensity(i)
        local on = powerd:isFrontlightOnHW()
        local got = frontlight.get()
        local _, duty = read_pwm()
        print(string.format("case=A4 i=%d want=%s level=%s get=%s duty=%s",
            i, tostring(i > 0), tostring(got and to_driver_level(i) or nil),
            tostring(got), duty_str(duty)))
        if on ~= (i > 0) then
            fail("A4", string.format("i=%d isFrontlightOnHW()=%s, expected %s",
                i, tostring(on), tostring(i > 0)))
        end
    end
end

-- A5: the restore, which also happens when something above failed.
local RESTORE = 80

local function restore()
    local restored
    for attempt = 1, 3 do
        powerd:setIntensity(RESTORE)
        local got = frontlight.get()
        if got then
            restored = to_ui_level(got)
            if restored == RESTORE then break end
        end
    end
    local got = frontlight.get()
    local _, duty = read_pwm()
    print(string.format("case=A5 want=%d level=%d get=%s ui=%s duty=%s",
        RESTORE, to_driver_level(RESTORE), tostring(got),
        tostring(restored), duty_str(duty)))
    print("restored=" .. tostring(restored))
    if restored ~= RESTORE then
        fail("A5", string.format("frontlight is at %s, expected %d",
            tostring(restored), RESTORE))
    end
end

-- Every case is run, even after a failure, and the restore runs last
-- whatever happened -- a failed assertion must not leave the light off.
for _, case in ipairs({ { "A1", case_a1 }, { "A2", case_a2 }, { "A3", case_a3 }, { "A4", case_a4 } }) do
    local ok, err = pcall(case[2])
    if not ok then
        fail(case[1], "error: " .. tostring(err))
    end
end
restore()

if #failures > 0 then
    print(string.format("FAILED %d case(s):", #failures))
    for _, f in ipairs(failures) do print("  " .. f) end
    os.exit(1)
end

print("ALL_OK")
os.exit(0)
