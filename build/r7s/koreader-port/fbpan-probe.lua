#!/usr/bin/env luajit
--[[
fbpan-probe.lua —— R7s 显示后端 P0 探测（spec §5）

目的：判定厂商那条 /dev/fb0 + FBIOPAN_DISPLAY 路径在本固件上到底能做到哪一档：
    D1  pan 不触发刷屏（需要别的提交手段）
    D2  pan 触发刷新，但只能全屏
    D3  pan 触发刷新，且支持区域更新

用法（设备上，root）：
    /user/koreader/luajit /tmp/fbpan-probe.lua info
    /user/koreader/luajit /tmp/fbpan-probe.lua map
    /user/koreader/luajit /tmp/fbpan-probe.lua fill 0 0      # 页0 全黑
    /user/koreader/luajit /tmp/fbpan-probe.lua fill 1 255    # 页1 全白
    /user/koreader/luajit /tmp/fbpan-probe.lua nopan         # 对照：pan 到当前页
    /user/koreader/luajit /tmp/fbpan-probe.lua block         # 页0 白底 + 300x300 黑块
    /user/koreader/luajit /tmp/fbpan-probe.lua hash
    /user/koreader/luajit /tmp/fbpan-probe.lua zero          # 两页清零并 pan 回 0

输出同时进 stdout 与 /tmp/fbpan.log（追加）。

设计约束：
  * 只 require("ffi")，不依赖 frontend/，可单独跑。
  * 结构体全部用 uint32_t 显式定宽 —— kernel 那边是 unsigned long，本机是 32 位，
    两者等宽；这样写既不会在 64 位主机上错位，也能自检 sizeof。
]]

local ffi = require("ffi")
local bit = require("bit")

--------------------------------------------------------------------------- FFI

ffi.cdef[[
typedef struct { long tv_sec; long tv_usec; } probe_timeval;

int  open(const char *pathname, int flags, ...);
int  close(int fd);
int  ioctl(int fd, unsigned long request, void *argp);
void *mmap(void *addr, unsigned long length, int prot, int flags, int fd, long offset);
int  munmap(void *addr, unsigned long length);
int  gettimeofday(probe_timeval *tv, void *tz);

struct probe_bitfield { uint32_t offset, length, msb_right; };
typedef struct probe_bitfield probe_bitfield;

typedef struct probe_fix_screeninfo {
  char     id[16];
  uint32_t smem_start;
  uint32_t smem_len;
  uint32_t type;
  uint32_t type_aux;
  uint32_t visual;
  uint16_t xpanstep;
  uint16_t ypanstep;
  uint16_t ywrapstep;
  uint32_t line_length;
  uint32_t mmio_start;
  uint32_t mmio_len;
  uint32_t accel;
  uint16_t capabilities;
  uint16_t reserved[2];
} probe_fix_screeninfo;

typedef struct probe_var_screeninfo {
  uint32_t xres, yres, xres_virtual, yres_virtual;
  uint32_t xoffset, yoffset;
  uint32_t bits_per_pixel, grayscale;
  struct probe_bitfield red, green, blue, transp;
  uint32_t nonstd, activate, height, width, accel_flags;
  uint32_t pixclock, left_margin, right_margin, upper_margin, lower_margin;
  uint32_t hsync_len, vsync_len, sync, vmode, rotate, colorspace;
  uint32_t reserved[4];
} probe_var_screeninfo;
]]

local FB_PATH       = "/dev/fb0"
local FBIOGET_VSCREENINFO = 17920   -- 0x4600
local FBIOGET_FSCREENINFO = 17922   -- 0x4602
local FBIOPUT_VSCREENINFO = 17921   -- 0x4601
local FBIOPAN_DISPLAY     = 17926   -- 0x4606  ← 上游 linux_fb_h.lua 里没有这个常量

local O_RDWR       = 2
local PROT_RW      = 3              -- PROT_READ|PROT_WRITE
local MAP_SHARED   = 1

local LOG_PATH     = "/tmp/fbpan.log"
local EXPECT_FIXSZ = 68             -- 32 位下 struct fb_fix_screeninfo
local EXPECT_VARSZ = 160            -- 32 位下 struct fb_var_screeninfo

----------------------------------------------------------------------- logging

local acc = {}
local function say(fmt, ...)
    local s = string.format(fmt, ...)
    io.write(s, "\n")
    acc[#acc + 1] = s
end

local function dump_log()
    local f = io.open(LOG_PATH, "a")
    if f then
        f:write(os.date("=== %Y-%m-%d %H:%M:%S ===\n"))
        f:write(table.concat(acc, "\n"), "\n")
        f:close()
    end
end

local function now_ms()
    local tv = ffi.new("probe_timeval")
    ffi.C.gettimeofday(tv, nil)
    return tonumber(tv.tv_sec) * 1000 + math.floor(tonumber(tv.tv_usec) / 1000)
end

local function errmsg(rc)
    if rc >= 0 then return "ok" end
    return string.format("rc=%d errno=%d", rc, ffi.errno())
end

----------------------------------------------------------------------- fb 操作

local function open_fb()
    local fd = ffi.C.open(FB_PATH, O_RDWR)
    if fd < 0 then
        say("!! 打开 %s 失败: %s", FB_PATH, errmsg(fd))
        os.exit(1)
    end
    return fd
end

local function get_fix(fd)
    local fix = ffi.new("probe_fix_screeninfo")
    local rc = ffi.C.ioctl(fd, FBIOGET_FSCREENINFO, fix)
    if rc ~= 0 then say("!! FBIOGET_FSCREENINFO %s", errmsg(rc)); os.exit(1) end
    return fix
end

local function get_var(fd)
    local var = ffi.new("probe_var_screeninfo")
    local rc = ffi.C.ioctl(fd, FBIOGET_VSCREENINFO, var)
    if rc ~= 0 then say("!! FBIOGET_VSCREENINFO %s", errmsg(rc)); os.exit(1) end
    return var
end

local function do_pan(fd, yoffset, xoffset)
    local var = get_var(fd)
    local prev_y = var.yoffset
    var.xoffset = xoffset or 0
    var.yoffset = yoffset

    -- 先试正主 FBIOPAN_DISPLAY；失败才退到 FBIOPUT_VSCREENINFO
    -- （PUT 顺带是 mode set，能不动就不动）
    local t0 = now_ms()
    local rc1 = ffi.C.ioctl(fd, FBIOPAN_DISPLAY, var)
    local e1 = ffi.errno()
    local t1 = now_ms()
    if rc1 == 0 then
        say("  PAN yoffset=%d (prev %d) rc=0  %dms", yoffset, prev_y, t1 - t0)
        return true
    end

    say("  FBIOPAN_DISPLAY 失败 rc=%d errno=%d → 退回 FBIOPUT_VSCREENINFO", rc1, e1)
    local t2 = now_ms()
    local rc2 = ffi.C.ioctl(fd, FBIOPUT_VSCREENINFO, var)
    local e2 = ffi.errno()
    local t3 = now_ms()
    if rc2 == 0 then
        say("  PAN via PUT yoffset=%d rc=0  %dms", yoffset, t3 - t2)
        return true
    end
    say("  PUT 也失败 rc=%d errno=%d ⇒ pan 这条路不通", rc2, e2)
    return false
end

local function mmap_fb(fd, len, offset)
    local p = ffi.C.mmap(nil, len, PROT_RW, MAP_SHARED, fd, offset or 0)
    if p == ffi.cast("void *", -1) then
        return nil
    end
    return ffi.cast("uint8_t *", p)
end

----------------------------------------------------------------- hash / 统计

-- 逐字节 hash（*31+xor），不做 FNV 的大数乘法，避免浮点丢精度
local function hash_region(p, len)
    local h = 2166136261
    for i = 0, len - 1 do
        h = bit.tobit(h * 31 + p[i])
        h = bit.tobit(bit.bxor(h, bit.rshift(h, 13)))
    end
    return bit.band(h, 0xffffffff)
end

local function count_zero(p, len)
    local z = 0
    for i = 0, len - 1 do
        if p[i] == 0 then z = z + 1 end
    end
    return z
end

--------------------------------------------------------------- actions

local function cmd_info()
    local fd = open_fb()
    say("sizeof(fix)=%d (expect %d)  sizeof(var)=%d (expect %d)",
        ffi.sizeof("probe_fix_screeninfo"), EXPECT_FIXSZ,
        ffi.sizeof("probe_var_screeninfo"), EXPECT_VARSZ)
    local fix = get_fix(fd)
    local var = get_var(fd)
    say("fix.id            = [%s]", ffi.string(fix.id, 16))
    say("fix.smem_start    = 0x%08x", fix.smem_start)
    say("fix.smem_len      = %d", fix.smem_len)
    say("fix.line_length   = %d", fix.line_length)
    say("fix.type/aux/vis  = %d / %d / %d", fix.type, fix.type_aux, fix.visual)
    say("fix.xpan/ypan/ywrap = %d / %d / %d", fix.xpanstep, fix.ypanstep, fix.ywrapstep)
    say("fix.accel         = %d", fix.accel)
    say("var.xres/yres     = %d x %d", var.xres, var.yres)
    say("var.virtual       = %d x %d", var.xres_virtual, var.yres_virtual)
    say("var.xoffset/yoffset = %d / %d", var.xoffset, var.yoffset)
    say("var.bpp/gray      = %d / %d", var.bits_per_pixel, var.grayscale)
    say("var.rotate        = %d", var.rotate)
    say("var.rgb bits      = r%d/g%d/b%d/t%d",
        var.red.length, var.green.length, var.blue.length, var.transp.length)
    say("var.rgb offsets   = r%d/g%d/b%d/t%d",
        var.red.offset, var.green.offset, var.blue.offset, var.transp.offset)
    local page_bytes = var.xres * var.yres * math.floor(var.bits_per_pixel / 8)
    say("推断 page_bytes   = %d   （smem_len=%d ⇒ 页数 %d）",
        page_bytes, fix.smem_len, math.floor(fix.smem_len / page_bytes))
    say("⇒ 反相分支判定：finfo.id 前 7 字节 == 'eink_fb' ? %s",
        (ffi.string(fix.id, 7) == "eink_fb") and "是（会 bb:invert！）" or "否")
    ffi.C.close(fd)
end

local function cmd_map()
    local fd = open_fb()
    local fix = get_fix(fd)
    local var = get_var(fd)
    local p = mmap_fb(fd, fix.smem_len, 0)
    if not p then say("!! mmap(%d) 失败: %s", fix.smem_len, errmsg(-1)); os.exit(1) end
    local page = var.xres * var.yres * math.floor(var.bits_per_pixel / 8)
    say("mmap %d B ok  page_bytes=%d", fix.smem_len, page)
    for i = 0, math.floor(fix.smem_len / page) - 1 do
        local off = i * page
        say("  page %d: hash=0x%08x  zero_bytes=%d/%d (%.3f%%)",
            i, hash_region(p + off, page), count_zero(p + off, page), page,
            count_zero(p + off, page) * 100 / page)
    end
    ffi.C.munmap(p, fix.smem_len)
    ffi.C.close(fd)
end

local function cmd_fill(page_idx, byte)
    local fd = open_fb()
    local fix = get_fix(fd)
    local var = get_var(fd)
    local page = var.xres * var.yres * math.floor(var.bits_per_pixel / 8)
    local p = mmap_fb(fd, fix.smem_len, 0)
    if not p then say("!! mmap 失败"); os.exit(1) end
    local t0 = now_ms()
    ffi.fill(p + page_idx * page, page, byte)
    local t1 = now_ms()
    say("fill page %d with 0x%02x (%d B) in %dms", page_idx, byte, page, t1 - t0)
    do_pan(fd, page_idx * var.yres, 0)
    local t2 = now_ms()
    say("  fill→pan total %dms", t2 - t0)
    ffi.C.munmap(p, fix.smem_len)
    ffi.C.close(fd)
end

local function cmd_pan(yoffset)
    local fd = open_fb()
    local fix = get_fix(fd)
    local var = get_var(fd)
    say("当前 yoffset=%d → 目标 %d", var.yoffset, yoffset)
    do_pan(fd, yoffset, 0)
    ffi.C.close(fd)
end

local function cmd_nopan()
    local fd = open_fb()
    local var = get_var(fd)
    say("对照实验：内容不变，pan 到当前页 yoffset=%d", var.yoffset)
    do_pan(fd, var.yoffset, var.xoffset)
    ffi.C.close(fd)
end

local function cmd_block()
    local fd = open_fb()
    local fix = get_fix(fd)
    local var = get_var(fd)
    local page = var.xres * var.yres * math.floor(var.bits_per_pixel / 8)
    local bpp = math.floor(var.bits_per_pixel / 8)
    local p = mmap_fb(fd, fix.smem_len, 0)
    if not p then say("!! mmap 失败"); os.exit(1) end

    local SIDE = 300
    local X, Y = 100, 100
    ffi.fill(p, page, 255)                       -- 页0 白底
    for row = 0, SIDE - 1 do
        ffi.fill(p + (Y + row) * var.xres * bpp + X * bpp, SIDE * bpp, 0)
    end
    say("page 0: 白底 + 黑块 %dx%d @(%d,%d)", SIDE, SIDE, X, Y)

    local t0 = now_ms()
    do_pan(fd, 0, 0)
    local t1 = now_ms()
    say("  block→pan %dms", t1 - t0)

    -- 终态自检：黑块区应几乎全 0，其余区应几乎非 0（极性与驱动有关，两边都报）
    local inz = count_zero(p + Y * var.xres * bpp + X * bpp, SIDE * bpp * SIDE)
    local outside = count_zero(p + (Y + SIDE + 50) * var.xres * bpp + 400 * bpp, 100000)
    say("  块内零字节占比 = %.4f   块外零字节占比 = %.4f",
        inz / (SIDE * SIDE * bpp), outside / 100000)
    say("  判读：两者相差悬殊 ⇒ 写入与回读一致；都接近 0 或都接近 1 ⇒ 该区域没写进去")

    ffi.C.munmap(p, fix.smem_len)
    ffi.C.close(fd)
end

local function cmd_hash()
    local fd = open_fb()
    local fix = get_fix(fd)
    local var = get_var(fd)
    local page = var.xres * var.yres * math.floor(var.bits_per_pixel / 8)
    local p = mmap_fb(fd, fix.smem_len, 0)
    if not p then say("!! mmap 失败"); os.exit(1) end
    for i = 0, math.floor(fix.smem_len / page) - 1 do
        say("  page %d: hash=0x%08x  zero=%d", i, hash_region(p + i * page, page),
            count_zero(p + i * page, page))
    end
    ffi.C.munmap(p, fix.smem_len)
    ffi.C.close(fd)
end

local function cmd_zero()
    local fd = open_fb()
    local fix = get_fix(fd)
    local var = get_var(fd)
    local p = mmap_fb(fd, fix.smem_len, 0)
    if not p then say("!! mmap 失败"); os.exit(1) end
    ffi.fill(p, fix.smem_len, 0)
    say("两页已清零")
    do_pan(fd, 0, 0)
    ffi.C.munmap(p, fix.smem_len)
    ffi.C.close(fd)
end

----------------------------------------------------------------------- main

local a = arg or {}
local cmd = a[1] or "info"

say("### fbpan-probe %s  %s", cmd, os.date("%H:%M:%S"))

if cmd == "info" then
    cmd_info()
elseif cmd == "map" then
    cmd_map()
elseif cmd == "fill" then
    cmd_fill(tonumber(a[2] or "0"), tonumber(a[3] or "0"))
elseif cmd == "pan" then
    cmd_pan(tonumber(a[2] or "0"))
elseif cmd == "nopan" then
    cmd_nopan()
elseif cmd == "block" then
    cmd_block()
elseif cmd == "hash" then
    cmd_hash()
elseif cmd == "zero" then
    cmd_zero()
else
    say("未知动作: %s", tostring(cmd))
    say("可用: info | map | fill <page> <byte> | pan <yoffset> | nopan | block | hash | zero")
end

dump_log()
