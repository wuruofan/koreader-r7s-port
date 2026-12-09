--[[--
R7s 电源键的「此刻还按着没有」查询（EVIOCGKEY）

为什么需要它（2026-10-26）
------------------------
长按电源键时，驱动（`pmu1736-powerkey`）**不送** `EV_KEY` release，
所以 KOReader 只能靠「短窗口到期时按键是否已经松开」来区分长按/短按。
这个信息**只能从内核问**：`EVIOCGKEY` 返回当前按键位图。

ioctl 号怎么来的（本机实测确定）
--------------------------------
本机内核用**老 ARM 编码**：

    _IOC(dir,type,nr,size) = (dir<<30) | (size<<16) | (type<<8) | nr

**证据**：`EVIOCGVERSION` = `_IOR('E', 0x01, int=4)`
  · 老 ARM 编码算出 `0x80044501`  ← **与实测成功的号完全一致**（rc=0）
  · asm-generic 编码算出 `0x80010004` ← 内核不接受（EINVAL）
⇒ 本机是老 ARM 编码。

`EVIOCGKEY(len)` = `_IOR('E', 0x18, len)`，len = sizeof(evdev->key)
  = 32 位下 24 * sizeof(unsigned long) = **96 字节**
  ⇒ ioctl 号 = **0x80604518**（实测 rc=96, errno=0 ⇒ 内核认）

⚠️ **size 只能取 96**：内核 `memcpy(arg, evdev->key, size)`，
   传 128 会越界读 32 字节。

KEY_POWER = 116 ⇒ 位图第 14 字节的 bit 4（0x10）。

用法
----
    local powerkey = require("device/r7s/powerkey")
    if powerkey.released() then ... end   -- true=已松开 false=还按着 nil=查不到

**永不抛错**：任何异常都退化成 nil（=不知道 ⇒ 上层按「还按着」处理，
⇒ 长按被忽略 ⇒ 宁可少一次锁屏，也不要把长按误判成短按）。

⚠️ **不抢事件**：`open()` 只是开一个自己的 fd 读位图，**从不 read()**，
   所以不会和 KOReader 自己的 event0 fd 抢事件流。
--]]

local ffi = require("ffi")
-- KOReader 自带的 posix_h 已经声明了 open/close/ioctl ⇒ ffi.C.xxx 直接可用。
-- （不 require 的话 `ffi.C.open` 会报 "missing declaration for symbol 'open'"。）
require("ffi/posix_h")

local KEY_POWER = 116
local EVIOCGKEY = 0x80604518
local EV_KEY_LEN = 96
local O_RDONLY = 0

local M = {}

local fd = nil
local probe_failed = false

--- 电源键节点：按 `/proc/bus/input/devices` 的 `Name=` 反查（2026-11-12）
-- 原来这里写死 `/dev/input/event0` ⇒ 驱动重载后号码会变 ⇒ 静默读错节点。
-- 解析在 `device/r7s/input_dev`（纯逻辑、可离线测）。
-- ⚠️ 本模块**永不抛错** ⇒ 反查失败就用兜底路径（= 今天的实况）。
local function resolve_node()
    local ok, inputdev = pcall(require, "device/r7s/input_dev")
    if ok and inputdev then
        local pok, paths = pcall(inputdev.detect)
        if pok and paths and paths.power then
            return paths.power
        end
    end
    return "/dev/input/event0"
end

local function ensure_fd()
    if fd then return fd end
    if probe_failed then return nil end
    local node = resolve_node()
    local ok, res = pcall(function()
        return ffi.C.open(node, O_RDONLY)
    end)
    if not ok or not res or res < 0 then
        probe_failed = true
        return nil
    end
    fd = res
    return fd
end

--- true = 此刻已松开；false = 还按着；nil = 查不到（不知道）
function M.released()
    local f = ensure_fd()
    if not f then return nil end
    local ok, bit = pcall(function()
        local buf = ffi.new("unsigned char[96]")
        ffi.fill(buf, 96, 0)
        -- ⚠️ posix_h 里 ioctl 的原型是 `int ioctl(int, unsigned long, ...)`
        local rc = ffi.C.ioctl(f, EVIOCGKEY, buf)
        if rc ~= EV_KEY_LEN then return nil end
        local byte = buf[KEY_POWER / 8]
        return math.floor(byte / 2 ^ (KEY_POWER % 8)) % 2
    end)
    if not ok or bit == nil then return nil end
    return bit == 0
end

--- 关掉 fd（进程退出时 OS 会回收；这里给测试用）
function M.close()
    if fd then
        pcall(function() ffi.C.close(fd) end)
        fd = nil
    end
end

return M
