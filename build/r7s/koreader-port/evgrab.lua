--[[--
Grab probe: is somebody holding EVIOCGRAB on this evdev node?

Context (2026-10-17): tapping the panel produces `gtp_touch_down: x y` lines in
dmesg and the Goodix IRQ counter climbs, yet *no* reader -- our own evdump,
KOReader, anything -- sees a single event on /dev/input/event3. The one
mechanism that produces exactly that split (driver reports, no client sees it)
is EVIOCGRAB: once a client grabs, evdev delivers to the grabber only, and every
other client's read() simply stays empty.

The probe is one ioctl: grabbing a device that is already grabbed fails with
EBUSY, so the return code alone tells us whether a grabber exists. If it
succeeds we also hold the grab ourselves, which makes the follow-up count a
clean measurement of what the driver actually emits.

Usage:
    ./luajit /tmp/ko-port/evgrab.lua /dev/input/event3 0    # just ask
    ./luajit /tmp/ko-port/evgrab.lua /dev/input/event3 15   # grab, count 15 s
--]]

local ffi = require("ffi")
local C = ffi.C

ffi.cdef[[
int   open(const char *pathname, int flags);
long  read(int fd, void *buf, unsigned long count);
int   close(int fd);
int   ioctl(int fd, unsigned long request, ...);
int   usleep(unsigned int usec);
int  *__errno_location(void);
]]

-- _IOW('E', 0x90, int): EVIOCGRAB
local EVIOCGRAB = 0x40044590

local path = (arg and arg[1]) or "/dev/input/event3"
local dur  = tonumber(arg and arg[2]) or 0

local fd = C.open(path, 2048)          -- O_RDONLY | O_NONBLOCK
if fd < 0 then
    io.write("OPEN_FAILED\n"); io.flush(); os.exit(1)
end

local rc = C.ioctl(fd, EVIOCGRAB, ffi.cast("int", 1))
if rc == 0 then
    io.write(string.format("GRAB %s: ok (nobody else held it)\n", path))
else
    local errno = C.__errno_location()[0]
    io.write(string.format("GRAB %s: failed rc=%d errno=%d%s\n",
        path, tonumber(rc), errno, errno == 16 and " (EBUSY: someone holds it)" or ""))
end
io.flush()

if rc == 0 and dur > 0 then
    local buf = ffi.new("uint8_t[16]")
    local t0, n = os.time(), 0
    while os.time() - t0 < dur do
        if C.read(fd, buf, 16) == 16 then n = n + 1 else C.usleep(20000) end
    end
    io.write(string.format("COUNT %d events in %d s\n", n, dur))
    io.flush()
end

if rc == 0 then
    C.ioctl(fd, EVIOCGRAB, ffi.cast("int", 0))
    io.write("UNGRAB ok\n"); io.flush()
end
C.close(fd)
