-- peek.lua: read another process's memory via /proc/<pid>/mem, dump hex.
-- Usage: luajit peek.lua <pid> <hexaddr> [len]
local ffi = require("ffi")

ffi.cdef[[
int open(const char *pathname, int flags, ...);
long pread64(int fd, void *buf, unsigned long count, long long offset);
long lseek64(int fd, long long offset, int whence);
long read(int fd, void *buf, unsigned long count);
int close(int fd);
int strerror_r(int errnum, char *buf, unsigned long buflen);
]]

local pid = arg[1]
local addr = tonumber(arg[2])
local len = tonumber(arg[3] or "64")

if not pid or not addr then
    io.stderr:write("usage: luajit peek.lua <pid> <hexaddr> [len]\n")
    os.exit(1)
end

local path = "/proc/" .. pid .. "/mem"
local fd = ffi.C.open(path, 0)
if fd < 0 then
    io.stderr:write("open failed: ", path, "\n")
    os.exit(2)
end

local buf = ffi.new("uint8_t[?]", len)
local n = ffi.C.pread64(fd, buf, len, addr)
io.write(string.format("pread64(fd=%d, addr=0x%x, len=%d) -> %d\n", fd, addr, len, n))
ffi.C.close(fd)

if n <= 0 then
    os.exit(3)
end

-- hex + ascii, 16 bytes per line
for i = 0, n - 1, 16 do
    local hex, asc = {}, {}
    for j = 0, 15 do
        if i + j < n then
            local b = buf[i + j]
            hex[#hex + 1] = string.format("%02x", b)
            asc[#asc + 1] = (b >= 32 and b < 127) and string.char(b) or "."
        else
            hex[#hex + 1] = "  "
            asc[#asc + 1] = " "
        end
    end
    io.write(string.format("0x%08x  %s  %s\n", addr + i, table.concat(hex, " "), table.concat(asc)))
end

-- interpret as sunxi_disp_eink_update2: 7 x 32-bit words
if n >= 28 then
    local w = {}
    for k = 0, 6 do
        local b0, b1, b2, b3 = buf[k * 4], buf[k * 4 + 1], buf[k * 4 + 2], buf[k * 4 + 3]
        w[k] = b0 + b1 * 256 + b2 * 65536 + b3 * 16777216
    end
    local names = { "area*", "layer_num", "update_mode", "lyr_cfg2*", "frame_id*", "rotate*", "cfa_use" }
    io.write("\n-- sunxi_disp_eink_update2 --\n")
    for k = 0, 6 do
        io.write(string.format("  +0x%02x %-12s = 0x%08x (%d)\n", k * 4, names[k + 1], w[k], w[k]))
    end
end

-- if argv[4] given as a second pointer, dump it too
local addr2 = tonumber(arg[4] or "0")
if addr2 and addr2 > 0 then
    local fd2 = ffi.C.open(path, 0)
    if fd2 >= 0 then
        local b2 = ffi.new("uint8_t[?]", 32)
        local m = ffi.C.pread64(fd2, b2, 32, addr2)
        io.write(string.format("\n-- area_info @0x%x (read %d) --\n", addr2, m))
        if m >= 16 then
            local v = {}
            for k = 0, 3 do
                local b0, b1, b2b, b3 = b2[k * 4], b2[k * 4 + 1], b2[k * 4 + 2], b2[k * 4 + 3]
                v[k] = b0 + b1 * 256 + b2b * 65536 + b3 * 16777216
            end
            io.write(string.format("  x_top=%u y_top=%u x_bottom=%u y_bottom=%u\n", v[0], v[1], v[2], v[3]))
        end
        ffi.C.close(fd2)
    end
end
