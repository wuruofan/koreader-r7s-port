--[[--
Two evdev nodes at once, so a silent channel is provable.

The single-node dumper left one question unanswerable: when event2 reports
zero events, is the side key silent or is the probe itself broken? Reading
the touch digitizer in the same loop answers it -- a tap on the panel proves
the loop is alive and flushing, so silence on the other node means silence,
not a dead reader.

Both nodes open O_RDONLY | O_NONBLOCK and are polled with a 20 ms sleep, so
one node's traffic never starves the other. Every event is flushed on its own
line: a buffered `cat` would lose exactly the events we are hunting.

Usage:
    ./luajit /tmp/ko-port/evdual.lua /dev/input/event3 /dev/input/event2 120
--]]

local ffi = require("ffi")
local C = ffi.C

ffi.cdef[[
int open(const char *pathname, int flags);
long read(int fd, void *buf, unsigned long count);
int close(int fd);
int usleep(unsigned int usec);
int gettimeofday(void *tv, void *tz);
]]

local a = (arg and arg[1]) or "/dev/input/event3"
local b = (arg and arg[2]) or "/dev/input/event2"
local dur = tonumber(arg and arg[3]) or 60

local fa = C.open(a, 2048)  -- O_RDONLY | O_NONBLOCK
local fb = C.open(b, 2048)
if fa < 0 then io.write("OPEN_FAILED ", a, "\n"); io.flush() end
if fb < 0 then io.write("OPEN_FAILED ", b, "\n"); io.flush() end
if fa < 0 and fb < 0 then os.exit(1) end

io.write("watching ", a, " and ", b, " for ", dur, "s\n")
io.write("alive\n")  -- proof of start, so "no output" cannot mean "never ran"
io.flush()

local buf = ffi.new("uint8_t[16]")
local na, nb = 0, 0
local t0 = os.time()

-- event codes worth naming; everything else prints its number
local names = {
    [1] = "KEY", [3] = "ABS", [0] = "SYN", [4] = "MSC",
}

while os.time() - t0 < dur do
    for _, side in ipairs({{fd = fa, tag = "T", path = a},
                          {fd = fb, tag = "K", path = b}}) do
        if side.fd >= 0 then
            local got = C.read(side.fd, buf, 16)
            if got == 16 then
                local sec  = buf[0] + buf[1]*256 + buf[2]*65536 + buf[3]*16777216
                local usec = buf[4] + buf[5]*256 + buf[6]*65536 + buf[7]*16777216
                local evtype = buf[8] + buf[9]*256
                local code   = buf[10] + buf[11]*256
                local value  = ffi.cast("int32_t *", buf + 12)[0]
                if side.tag == "T" then na = na + 1 else nb = nb + 1 end
                io.write(string.format("%s %d.%06d type=%d(%s) code=%d value=%d\n",
                    side.tag, sec, usec, evtype, names[evtype] or "?",
                    code, value))
                io.flush()
            end
        end
    end
    C.usleep(20000)
end

io.write("END touch=", na, " key=", nb, "\n")
io.flush()
if fa >= 0 then C.close(fa) end
if fb >= 0 then C.close(fb) end
