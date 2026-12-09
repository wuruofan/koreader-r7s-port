--[[--
Raw evdev dumper that flushes every event.

Why not just `cat /dev/input/event3 > file`: busybox cat uses stdio with a
4 KiB buffer, so a handful of events sit in memory and are lost when the
process is killed. That produced a convincing but false "the digitizer sends
nothing" reading. This reads 16-byte structs itself and flushes per line.

Usage:
    ./luajit /tmp/ko-port/evdump.lua /dev/input/event3 90 > /tmp/tap3.log
--]]

local ffi = require("ffi")
local C = ffi.C

ffi.cdef[[
int open(const char *pathname, int flags);
long read(int fd, void *buf, unsigned long count);
int close(int fd);
int usleep(unsigned int usec);
]]

local path = (arg and arg[1]) or "/dev/input/event3"
local dur  = tonumber(arg and arg[2]) or 60

-- O_RDONLY | O_NONBLOCK
local fd = C.open(path, 2048)
if fd < 0 then
    io.write("OPEN_FAILED\n"); io.flush()
    os.exit(1)
end

local buf = ffi.new("uint8_t[16]")
local t0 = os.time()
local n = 0

while os.time() - t0 < dur do
    local got = C.read(fd, buf, 16)
    if got == 16 then
        local sec  = buf[0] + buf[1]*256 + buf[2]*65536 + buf[3]*16777216
        local usec = buf[4] + buf[5]*256 + buf[6]*65536 + buf[7]*16777216
        local evtype = buf[8] + buf[9]*256
        local code   = buf[10] + buf[11]*256
        local value  = ffi.cast("int32_t *", buf + 12)[0]
        n = n + 1
        io.write(string.format("%d.%06d\t%d\t%d\t%d\n", sec, usec, evtype, code, value))
        io.flush()
    else
        C.usleep(20000)
    end
end

io.write("END count=", n, "\n")
io.flush()
C.close(fd)
