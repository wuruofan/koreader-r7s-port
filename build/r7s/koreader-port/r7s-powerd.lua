--[[-- Frontlight power management for the Guowen R7s.

Deploys to: frontend/device/r7s/powerd.lua

Why this file exists at all. KOReader v2026.07.1 has no
`Device:setFrontlightLevel`; the frontlight lives in the PowerD abstraction
(frontend/device/generic/powerd.lua), and the UI slider reads
`powerd.fl_max` as its maximum (frontend/ui/widget/frontlightwidget.lua:54).
So the only way to get a working brightness slider on this device is to
provide a PowerD of our own -- which is what this is.

Why the disp driver. The device has **no** /sys/class/backlight and no
/sys/class/leds: both class directories exist and are empty, so the
`sysfs_light.lua` route (the Kobo one) cannot work here. The frontlight is
one PWM channel of the sunxi display controller, driven through
/dev/disp:

    ioctl(fd, DISP_CMD_LCD_SET_BRIGHTNESS /* 0x102 */, args)  -- args[0]=screen
    ioctl(fd, DISP_CMD_LCD_GET_BRIGHTNESS /* 0x103 */, args)

with `args` being an `unsigned long[8]`, args[0] = screen index (0) and
args[1] = level, range 0..255. The GET reports the level as the **ioctl
return value**; every slot of args stays 0, so reading the buffer instead
would silently report 0 at every brightness. All of that ioctl handling
lives in r7s-frontlight.lua (deployed next to this file as
frontend/device/r7s/frontlight.lua) and this module only does the scale
mapping, so that the code under test and the code in production are the
same code.

The /dev/fb0 route (0x4688/0x4689/0x468a, as the vendor's own
setbrightless.c uses it) is **inert on this firmware**: setting 128 or 255
leaves the driver level where it was. It is not used here.

Scale. The driver is 0..255 but the UI is happiest on 0..100, which is also
the scale of the vendor's own setting (Brightness = 80 in
/home/Settings/qpe.conf). The mapping is linear with one rounding step
each way, and the round trip must not drift: 100 -> 255 -> 100 has to come
back as exactly 100, or the slider would creep on every touch.
--]]

local BasePowerD = require("device/generic/powerd")
local frontlight = require("device/r7s/frontlight")
local logger = require("logger")

-- The generic powerd's constructor takes fl_min/fl_max and asserts
-- fl_min < fl_max, so the scale has to be declared here as well as in the
-- device's :new() call.
local PowerD = BasePowerD:new{
    fl_min = 0,
    fl_max = 100,
}

-- A missing /dev/disp must not take the reader's UI down with it, so every
-- failure path degrades to "no frontlight" instead of raising. The warning
-- is printed once per process: a broken device would otherwise log the same
-- line on every slider tick.
local warned = false

local function warn_once(msg)
    if warned then return end
    warned = true
    logger.warn(msg)
end

-- 0..100 (UI scale) -> 0..255 (driver scale)
local function to_driver_level(intensity)
    return math.floor(intensity * 255 / 100 + 0.5)
end

-- 0..255 (driver scale) -> 0..100 (UI scale)
local function from_driver_level(level)
    return math.floor(level * 100 / 255 + 0.5)
end

--- Set the frontlight. `intensity` is already clamped to [fl_min, fl_max].
function PowerD:setIntensityHW(intensity)
    if not frontlight.set_disp(to_driver_level(intensity)) then
        warn_once("r7s: cannot set the frontlight (disp ioctl failed)")
        return
    end
    -- The generic powerd expects the state to be re-decided after a change;
    -- our isFrontlightOnHW() reads the driver, so this also picks up a level
    -- that something else changed behind our back.
    self:_decideFrontlightState()
end

--- The current frontlight level, in the 0..100 UI scale.
function PowerD:frontlightIntensityHW()
    local level = frontlight.get()
    if not level then
        warn_once("r7s: cannot read the frontlight level (disp ioctl failed)")
        return 0
    end
    return from_driver_level(level)
end

--- Whether the frontlight is lit, as the driver sees it.
function PowerD:isFrontlightOnHW()
    local level = frontlight.get()
    if not level then
        warn_once("r7s: cannot read the frontlight level (disp ioctl failed)")
        return false
    end
    return level > 0
end

--[[-- Battery.

Three files under /sys/class/power_supply, all plain text:

    battery/capacity   the charge percentage the fuel gauge reports (0..100)
    battery/status     Charging / Discharging / Full / Not charging
    ac/online          1 while a charger is plugged in

`capacity` is used as-is rather than being derived from charge counters:
the node exists and is already on the 0..100 scale, while
CHARGE_COUNTER/ENERGY_FULL_DESIGN come from different gauges (2.35 and 3000,
in different units) and would need a calibration nobody has done.

Charging is decided by `battery/status`, not by `ac/online`. Measured on this
firmware (2026-10-20): `ac/online` = 1, `battery/status` = Charging, but
`battery/uevent` also reports POWER_SUPPLY_ONLINE=0 for the cell itself, so the
cell's own `online` flag is not a charger indicator and is not read. `ac/online`
is only consulted when `status` cannot be read at all (file missing/empty), so
that a dead sysfs node degrades to "charging while plugged in" instead of to a
constant "not charging".
--]]

local BATT_CAPACITY = "/sys/class/power_supply/battery/capacity"
local BATT_STATUS = "/sys/class/power_supply/battery/status"
local AC_ONLINE = "/sys/class/power_supply/ac/online"

--- Charge percentage, 0..100.
function PowerD:getCapacityHW()
    local capacity = self:read_int_file(BATT_CAPACITY)
    if capacity < 0 then return 0 end
    if capacity > 100 then return 100 end
    return capacity
end

--- Whether the cell is taking charge. See the block comment above for why
--- `status` wins over `ac/online`.
function PowerD:isChargingHW()
    local status = self:read_str_file(BATT_STATUS)
    if status == "" then
        return self:read_int_file(AC_ONLINE) == 1
    end
    return status == "Charging"
end

--- Whether the charger has stopped because the cell is full.
function PowerD:isChargedHW()
    return self:read_str_file(BATT_STATUS) == "Full"
end

return PowerD
