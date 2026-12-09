--[[-- Frontlight for the Guowen R7s, driven through the sunxi disp driver.

Where the facts come from, because none of this is obvious from upstream
KOReader. The device has **no** /sys/class/backlight and no /sys/class/leds --
both class directories exist and are empty. The frontlight is not a Linux
backlight device at all; it hangs off the display controller:

  /opt/script/setbrightless.c   (on device)
      open("/dev/fb0"); ioctl(fd, 0x4688, bright)   -- bright = input*99/255
      ioctl(fd, 0x4689) on, ioctl(fd, 0x468a) off

  /opt/script/light_util.cpp    (on device)
      open(dev); ioctl(fd, args) with args = unsigned long[8]
      args[0] = 0 (screen index), args[1] = light
      0x102 SET, 0x103 GET, 0x104 BACKLIGHT_ENABLE, 0x105 BACKLIGHT_DISABLE
      and it keeps a toggle state file at /tmp/light.conf

  /opt/image/opt/Qtopia/lib/libbacklight.so.1.0.0
      the vendor UI does not touch the driver directly: it sends Qtopia IPC
      "QPE/System" message setBacklight(int). Consumer unknown, and it cannot
      exist on the --no-qpe product path, so it is not a candidate for us.

Note fb0 is *only* an ioctl handle here (AGENTS.md 0.3: fb0 is all zeroes while
the panel shows a picture). That does not make 0x4688 wrong -- it is how the
vendor's own helper does it -- but it does mean the fb0 route and the disp
route have to be measured against each other rather than assumed equivalent.

The vendor setting `Brightness = 80` lives in /home/Settings/qpe.conf
[Appearance], with `Dim = 1`, `Interval = 300`. That is the only hint about the
scale, so the probe below measures the range instead of trusting it.

Run as a script for the measurements:
    luajit r7s-frontlight.lua get          # disp GET, raw arg dump
    luajit r7s-frontlight.lua setfb <n>    # fb0 route, n as the vendor tool takes it
    luajit r7s-frontlight.lua set <n>      # disp route
    luajit r7s-frontlight.lua seq          # sweep + readback + restore
--]]

local ffi = require("ffi")
local C = ffi.C

ffi.cdef[[
int open(const char *pathname, int flags, ...);
int close(int fd);
int ioctl(int fd, unsigned long request, ...);
]]

local M = {}

local O_WRONLY = 1
local FB_DEV = "/dev/fb0"
local DISP_DEV = "/dev/disp"

-- fb0 (setbrightless.c). No size/direction bits in these numbers, so the
-- argument travels as the ioctl arg itself, not through a pointed-to buffer.
local FB_SET, FB_ON, FB_OFF = 0x4688, 0x4689, 0x468a

-- disp (light_util.cpp). Allwinner's disp driver takes its own command ids as
-- the request, with a pointer to an unsigned long[8].
local D_SET, D_GET, D_EN, D_DIS = 0x102, 0x103, 0x104, 0x105
local NSLOT = 8

local fb_fd, disp_fd

local function fail(what, errno)
    io.stderr:write(string.format("r7s-frontlight: %s failed (errno=%s)\n",
        what, tostring(errno)))
end

local function get_fb()
    if fb_fd and fb_fd >= 0 then return fb_fd end
    fb_fd = C.open(FB_DEV, O_WRONLY)
    if fb_fd < 0 then
        fail("open " .. FB_DEV, tonumber(ffi.errno()))
        fb_fd = nil
        return nil
    end
    return fb_fd
end

local function get_disp()
    if disp_fd and disp_fd >= 0 then return disp_fd end
    disp_fd = C.open(DISP_DEV, O_WRONLY)
    if disp_fd < 0 then
        fail("open " .. DISP_DEV, tonumber(ffi.errno()))
        disp_fd = nil
        return nil
    end
    return disp_fd
end

--[[-- Read the level the disp driver currently holds.

Returns nil when the ioctl fails, otherwise the raw slot values so the caller
can see *where* the driver reports it (slot 0, slot 1, or the return code) --
that is exactly the uncertainty this firmware does not document.
--]]
function M.get_raw()
    local fd = get_disp()
    if not fd then return nil end
    local args = ffi.new("unsigned long[?]", NSLOT)
    for i = 0, NSLOT - 1 do args[i] = 0 end
    local rc = C.ioctl(fd, D_GET, args)
    local out = {}
    for i = 0, NSLOT - 1 do out[i] = tonumber(args[i]) end
    return { rc = tonumber(rc), errno = tonumber(ffi.errno()), args = out }
end

--[[-- The level the driver holds right now.

Measured, not documented: DISP_CMD_LCD_GET_BRIGHTNESS reports the level as the
**ioctl return value**. Every slot of args stays 0, so the obvious "read the
buffer" implementation silently returns 0 at every brightness -- which is what
the first probe did before the vendor helper was run against it and the return
code turned out to be 20 for level 20.
--]]
function M.get()
    local r = M.get_raw()
    if not r or r.rc < 0 then return nil end
    return r.rc
end

function M.set_fb(level)
    local fd = get_fb()
    if not fd then return false end
    local rc = C.ioctl(fd, FB_SET, ffi.cast("int", level))
    return rc == 0
end

function M.set_disp(level)
    local fd = get_disp()
    if not fd then return false end
    local args = ffi.new("unsigned long[?]", NSLOT)
    for i = 0, NSLOT - 1 do args[i] = 0 end
    args[0] = 0
    args[1] = level
    local rc = C.ioctl(fd, D_SET, args)
    return rc == 0
end

function M.enable(on)
    local fd = get_disp()
    if not fd then return false end
    local args = ffi.new("unsigned long[?]", NSLOT)
    for i = 0, NSLOT - 1 do args[i] = 0 end
    args[0] = 0
    local rc = C.ioctl(fd, on and D_EN or D_DIS, args)
    return rc == 0
end

local function dump(r)
    if not r then return "get=nil" end
    local parts = {}
    for i = 0, NSLOT - 1 do parts[#parts + 1] = tostring(r.args[i]) end
    return string.format("rc=%d errno=%d args=[%s]",
        r.rc, r.errno, table.concat(parts, ","))
end

--[[-- CLI, only when this file is the script being run.

Guard on arg[0] rather than on `arg` being present: KOReader runs under luajit
too, and `arg` there holds the book path, which would make this file print its
usage line every time the module is required.
--]]
local this_source = debug.getinfo(1, "S").source
local is_main = arg and arg[0] and this_source == "@" .. arg[0]

local cmd = is_main and arg[1] or nil
local val = is_main and tonumber(arg[2]) or nil

local function cli()
    if cmd == "get" then
        print(dump(M.get_raw()))
    elseif cmd == "setfb" then
        print("setfb " .. tostring(val) .. " -> " .. tostring(M.set_fb(val)))
    elseif cmd == "set" then
        print("set " .. tostring(val) .. " -> " .. tostring(M.set_disp(val)))
    elseif cmd == "on" or cmd == "off" then
        print(cmd .. " -> " .. tostring(M.enable(cmd == "on")))
    elseif cmd == "seq" then
        local start = M.get_raw()
        local before = start and start.rc or 0
        print("baseline " .. dump(start))
        -- Step 1: disp route, sweep a few levels and read back after each.
        for _, lv in ipairs({ 10, 40, 80, 100 }) do
            local ok = M.set_disp(lv)
            local r = M.get_raw()
            print(string.format("disp set=%d ok=%s -> %s", lv, tostring(ok), dump(r)))
        end
        -- Step 2: fb0 route. The vendor helper scales input*99/255, so 255 is
        -- its maximum; if the route is live the level should move to 99.
        for _, lv in ipairs({ 0, 128, 255 }) do
            local ok = M.set_fb(lv)
            local r = M.get_raw()
            print(string.format("fb   set=%d ok=%s -> %s", lv, tostring(ok), dump(r)))
        end
        -- Step 3: restore whatever the driver held before the sweep.
        M.set_disp(before)
        print("restored " .. dump(M.get_raw()))
    else
        print("usage: r7s-frontlight.lua get|set <n>|setfb <n>|on|off|seq")
    end
end

if is_main then cli() end

return M
