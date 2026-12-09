--[[--
电源键原始事件流捕获器（2026-10-26）

目的：判定「驱动到底送不送 EV_KEY release」——
      KOReader 的 `PowerPress` 是**按下就动作**，
      而长按是硬件断电手势（PMIC 6 s 切电）⇒ 长按会先白刷一屏锁屏。
      要修成「只认短按」，必须先知道内核送的事件序列长什么样。

为什么不用 `dd`：
      `dd if=/dev/input/event0 of=... bs=16` 会 0 字节（**实测过**）：
      evdev 的 read 只有在**有事件**时才返回，dd 卡在第一次 read 上，
      而我们之前按下按键时 dd 还没启动 ⇒ 采不到。
      本脚本是**主动循环 read + 立刻解码落盘**，每条事件一行，
      不用等进程退出就能 `cat` 出结果。

读出来的每行格式：
    <uptime秒> EV=<type> code=<code> value=<value>  [<人类可读>]
  type 1 = EV_KEY / type 0 = EV_SYN / type 3 = EV_ABS
  KEY_POWER=116, value 1=按下 0=松开 2=自动重复

用法（设备上）：
    cd /user/koreader && ./luajit /tmp/evcap.lua /user/ev0_decoded.log &
    # 压住不放 2~3 s（不要超过 6 s，那是硬件断电），然后：
    cat /user/ev0_decoded.log

⚠️ **安全**：本脚本只 **open + read** event0，**不做 EVIOCGRAB**、
   不改网卡、不动任何状态 ⇒ 不会切断 telnet 生命通道。
   （另开一个 fd 读事件与 KOReader 自己的 fd 互不干扰。）
--]]

local ffi = require("ffi")
ffi.cdef[[
  int open(const char *pathname, int flags, ...);
  int close(int fd);
  ssize_t read(int fd, void *buf, size_t count);
  struct r7s_input_event {
    long tv_sec;
    long tv_usec;
    unsigned short type;
    unsigned short code;
    int value;
  };
]]

local EV_SIZE = 16                 -- 32 位 ARM: 8(timeval) + 2 + 2 + 4
local O_RDONLY = 0
local KEY_POWER = 116

local out_path = arg[1] or "/user/ev0_decoded.log"

local TYPE_NAME = { [0] = "EV_SYN", [1] = "EV_KEY", [3] = "EV_ABS", [4] = "EV_MSC" }
local KEY_NAME = { [116] = "KEY_POWER" }

local function uptime()
    local f = io.open("/proc/uptime", "r")
    if not f then return "?" end
    local v = f:read("*all") or ""
    f:close()
    return (v:match("^(%S+)")) or "?"
end

local function describe(ev)
    local t = TYPE_NAME[ev.type] or ("T" .. tostring(ev.type))
    local kn = KEY_NAME[ev.code]
    local vs = tostring(ev.value)
    if ev.type == 1 then
        if ev.value == 1 then vs = vs .. " (PRESS)"
        elseif ev.value == 0 then vs = vs .. " (RELEASE)"
        elseif ev.value == 2 then vs = vs .. " (REPEAT)" end
    end
    return t, kn, vs
end

local fd = ffi.C.open("/dev/input/event0", O_RDONLY)
if fd < 0 then
    print("open /dev/input/event0 failed errno=" .. tostring(ffi.errno()))
    os.exit(1)
end

local out = io.open(out_path, "a")
if not out then
    print("cannot open " .. out_path)
    os.exit(1)
end
out:write("=== evcap started " .. os.date("%Y-%m-%d %H:%M:%S") .. " ===\n")
out:flush()

local buf = ffi.new("struct r7s_input_event[1]")
local n = 0
print("evcap: capturing /dev/input/event0 -> " .. out_path)
while true do
    local r = ffi.C.read(fd, buf, EV_SIZE)
    if r == EV_SIZE then
        local ev = buf[0]
        local t, kn, vs = describe(ev)
        local line = string.format("up=%s %s code=%d%s value=%s",
            uptime(), t, ev.code, kn and ("(" .. kn .. ")") or "", vs)
        out:write(line .. "\n")
        out:flush()
        n = n + 1
        print(line)
    elseif r < 0 then
        out:write("read errno=" .. tostring(ffi.errno()) .. "\n")
        out:flush()
        break
    else
        -- r == 0：理论上不该发生（evdev 只在有事件时返回），防呆退出
        out:write("read returned 0, exiting\n")
        out:flush()
        break
    end
end
ffi.C.close(fd)
out:close()
print("evcap: captured " .. n .. " events")
