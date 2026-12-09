--[[--
R7s touch-panel ground-truth probe.

Reads the kernel's own view of the digitizer instead of guessing from taps:
which axes exist, their min/max, and whether it speaks MT protocol B.

Why this matters: a tap only tells you "something happened", not "which range
the driver used". EVIOCGABS returns the range the driver itself advertises and
EVIOCGBIT says which axes exist at all -- the same data any evdev client uses,
so if KOReader's mapping disagrees with it, KOReader is the one that is wrong.

Usage (from /user/koreader):
    ./luajit /tmp/ko-port/touch-probe.lua [/dev/input/event3]
--]]

local ffi = require("ffi")
local bit = require("bit")

ffi.cdef[[
struct input_absinfo {
    int32_t value;
    int32_t minimum;
    int32_t maximum;
    int32_t fuzz;
    int32_t flat;
    int32_t resolution;
};
struct input_id { unsigned short bustype, vendor, product, version; };
int open(const char *path, int flags);
int close(int fd);
int ioctl(int fd, unsigned long request, ...);
]]

-- _IOC(dir, type, nr, size) on 32-bit arm:
--   dir<<30 | size<<16 | type<<8 | nr
local IOC_READ = 2
local function ioc(dir, typ, nr, size)
    return dir * 1073741824 + size * 65536 + typ * 256 + nr
end
local function EVIOCGABS(abs) return ioc(IOC_READ, 69, 0x40 + abs, 24) end
local function EVIOCGBIT(ev, len) return ioc(IOC_READ, 69, 0x20 + ev, len) end
local function EVIOCGNAME(len) return ioc(IOC_READ, 69, 0x06, len) end
local function EVIOCGID() return ioc(IOC_READ, 69, 0x02, 8) end

local ABS = {
    [0x00] = "ABS_X", [0x01] = "ABS_Y", [0x02] = "ABS_Z",
    [0x03] = "ABS_RX", [0x04] = "ABS_RY", [0x05] = "ABS_RZ",
    [0x18] = "ABS_PRESSURE", [0x1c] = "ABS_TOOL_WIDTH",
    [0x2f] = "ABS_MT_SLOT", [0x30] = "ABS_MT_TOUCH_MAJOR",
    [0x31] = "ABS_MT_TOUCH_MINOR", [0x32] = "ABS_MT_WIDTH_MAJOR",
    [0x33] = "ABS_MT_WIDTH_MINOR", [0x34] = "ABS_MT_ORIENTATION",
    [0x35] = "ABS_MT_POSITION_X", [0x36] = "ABS_MT_POSITION_Y",
    [0x37] = "ABS_MT_TOOL_TYPE", [0x38] = "ABS_MT_BLOB_ID",
    [0x39] = "ABS_MT_TRACKING_ID", [0x3a] = "ABS_MT_PRESSURE",
}

local path = arg and arg[1] or "/dev/input/event3"
local fd = ffi.C.open(path, 0)   -- O_RDONLY
if fd < 0 then
    io.stderr:write("cannot open ", path, "\n")
    os.exit(1)
end

local nbuf = ffi.new("char[256]")
if ffi.C.ioctl(fd, EVIOCGNAME(256), nbuf) >= 0 then
    print(string.format("device   : %s", ffi.string(nbuf)))
end

local idbuf = ffi.new("struct input_id")
if ffi.C.ioctl(fd, EVIOCGID(), idbuf) >= 0 then
    print(string.format("id       : bus=%04x vendor=%04x product=%04x version=%04x",
        idbuf.bustype, idbuf.vendor, idbuf.product, idbuf.version))
end

-- EV_ABS capability bitmap: 4 bytes covers axis codes 0..31, 8 covers 0..63
local absbits = ffi.new("uint8_t[8]")
local n = ffi.C.ioctl(fd, EVIOCGBIT(3, 8), absbits)
if n < 0 then
    io.stderr:write("EVIOCGBIT failed\n")
    ffi.C.close(fd)
    os.exit(1)
end

local function present(a)
    return bit.band(absbits[math.floor(a / 8)], 2 ^ (a % 8)) ~= 0
end

print("EV_ABS axes present:")
for a = 0, 63 do
    if present(a) then
        print(string.format("  %-22s (0x%02x)", ABS[a] or "?", a))
    end
end

print("axis ranges (driver truth):")
local range = {}
for a = 0, 63 do
    if present(a) then
        local info = ffi.new("struct input_absinfo")
        if ffi.C.ioctl(fd, EVIOCGABS(a), info) >= 0 then
            range[a] = { info.minimum, info.maximum }
            print(string.format("  %-22s min=%-6d max=%-6d fuzz=%-4d flat=%-4d res=%d",
                ABS[a] or "?", info.minimum, info.maximum, info.fuzz, info.flat, info.resolution))
        end
    end
end

local px = range[0x35] or range[0x00]
local py = range[0x36] or range[0x01]
if px and py then
    local w, h = px[2] - px[1] + 1, py[2] - py[1] + 1
    print(string.format("SPAN     : X=%d  Y=%d  (%s)", w, h,
        (w > h) and "X is the LONG axis" or "Y is the LONG axis"))
    print(string.format("MT_B     : %s", range[0x2f] and "yes (ABS_MT_SLOT present)" or "no"))
end

ffi.C.close(fd)
