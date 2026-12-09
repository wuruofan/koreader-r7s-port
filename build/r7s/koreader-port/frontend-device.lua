local isAndroid, _ = pcall(require, "android")
local lfs = require("libs/libkoreader-lfs")
local util = require("ffi/util")

-- Guowen R7s: Allwinner sun8i (sunxi disp2 + EINK) e-reader.
-- No /proc/usid, no Kobo hwdetect, no SDL3 -- so it needs its own probe.
local function isR7s()
    if not lfs.attributes("/dev/disp") then
        return false
    end
    local f = io.open("/proc/cpuinfo", "r")
    if not f then
        return false
    end
    local info = f:read("*a")
    f:close()
    return info ~= nil and info:find("sun8i", 1, true) ~= nil
end

local function probeDevice()
    if isAndroid then
        return require("device/android/device")
    end

    local kindle_test_stat = lfs.attributes("/proc/usid")
    if kindle_test_stat then
        return require("device/kindle/device")
    end

    local kobo_test_stat = lfs.attributes("/bin/kobo_config.sh") or lfs.attributes("/usr/bin/hwdetect.sh") or lfs.attributes("/usr/bin/hwdetect")
    if kobo_test_stat then
        return require("device/kobo/device")
    end

    local pbook_test_stat = lfs.attributes("/ebrmain")
    if pbook_test_stat then
        return require("device/pocketbook/device")
    end

    local remarkable_test_stat = lfs.attributes("/usr/bin/xochitl")
    if remarkable_test_stat then
        return require("device/remarkable/device")
    end

    local sony_prstux_test_stat = lfs.attributes("/etc/PRSTUX")
    if sony_prstux_test_stat then
        return require("device/sony-prstux/device")
    end

    local cervantes_test_stat = lfs.attributes("/usr/bin/ntxinfo")
    if cervantes_test_stat then
        return require("device/cervantes/device")
    end

    -- add new ports here:
    if isR7s() then
        return require("device/r7s/device")
    end

    if util.loadSDL3() then
        return require("device/sdl/device")
    end

    error("Could not find hardware abstraction for this platform. If you are trying to run the emulator, please ensure SDL is installed.")
end

local dev = probeDevice()
dev:init()
return dev
