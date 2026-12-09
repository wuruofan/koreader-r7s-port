--[[-- 单测：`build/r7s/koreader-port/r7s-reader-wiring.lua`（选择器接线打进 reader.lua）
--
--     luajit tools/r7s_reader_wiring_test.lua
--
-- == 为什么要有这个测试 ==
--   这是**唯一一个会改上游文件**的步骤：reader.lua 坏了 = KOReader 起不来
--   = 设备只能靠回滚看门狗救（AGENTS.md §0.1）。⇒ 必须离线锁死：
--     ① 只在**唯一**的锚点上动手（上游 reader.lua 一改 ⇒ 明确报错，不写文件）
--     ② 幂等（已打过 ⇒ 跳过，文件不变）
--     ③ 打完的结果与**设备当前那份**字节一致（md5 `adc3e7c6`）⇒ 零行为变化
--     ④ 备份 `.r7sorig` 只做一次
--]]

local script = arg and arg[0] or "tools/r7s_reader_wiring_test.lua"
local root = script:match("^(.*)[/\\]tools[/\\][^/\\]+$") or "."
local WIRING = root .. "/build/r7s/koreader-port/r7s-reader-wiring.lua"
local DIST_READER = root .. "/build/r7s/dist/koreader/reader.lua"
local DEVICE_COPY = root .. "/artifacts/logs/r7s-reader-lua-device-20261104.lua"

local failures = 0
local function check(name, cond, extra)
    if cond then
        print(string.format("  ok   %s", name))
    else
        failures = failures + 1
        print(string.format("  FAIL %s%s", name, extra and ("  -- " .. tostring(extra)) or ""))
    end
end

local TMP = (os.getenv("TMPDIR") or "/tmp"):gsub("/$", "") .. "/r7s_wiring_test"
os.execute(string.format("rm -rf '%s' && mkdir -p '%s'", TMP, TMP))

local function read(p)
    local f = io.open(p, "r")
    if not f then return nil end
    local d = f:read("*a")
    f:close()
    return d
end

local function write(p, d)
    local f = io.open(p, "w")
    f:write(d)
    f:close()
end

-- 跑接线脚本（子进程）。返回 true = 退出码 0
-- ⚠️ LuaJIT/5.1 的 os.execute **直接返回退出码**（数字）；5.2+ 才返回 (ok,"exit",code)
local function run_wiring(path)
    local cmd = string.format("luajit '%s' '%s' >/dev/null 2>&1", WIRING, path)
    local a, b, c = os.execute(cmd)
    if type(a) == "number" then return a == 0 end
    if a == true then return (c == 0 or c == true) end
    return false
end

--------------------------------------------------------------------- 假官方 reader.lua

-- 只保留三个锚点 + 一点上下文
local FAKE_OFFICIAL = [[
local file
local directory
local Profiler = nil
local ARGV = arg
local argidx = 1
while argidx <= #ARGV do
    local arg = ARGV[argidx]
    argidx = argidx + 1
    if arg == "-h" then
        return showusage()
    end
end

-- Start app
if exit_code then
    os.exit(exit_code)
end
]]

print("[1] 基本行为")
local f1 = TMP .. "/reader.lua"
write(f1, FAKE_OFFICIAL)
local rc = run_wiring(f1)
local out1 = read(f1) or ""
check("退出码 0", rc)
check("打进了标记（--r7s-chooser）", out1:find("r7s_chooser_requested = true", 1, true) ~= nil)
check("声明也在", out1:find("local r7s_chooser_requested = false", 1, true) ~= nil)
check("调用也在", out1:find("chooser.run(Device)", 1, true) ~= nil)
check("**原来的锚点都还在**（没被吃掉）",
    out1:find("local Profiler = nil", 1, true) ~= nil
    and out1:find('if arg == "-h" then', 1, true) ~= nil
    and out1:find("-- Start app", 1, true) ~= nil)

print("[2] 幂等")
local before = out1
rc = run_wiring(f1)
local out2 = read(f1) or ""
check("第二次退出码 0", rc)
check("文件**逐字节不变**", out1 == out2)

print("[3] 备份")
local bak = read(f1 .. ".r7sorig")
check("生成了 .r7sorig", bak ~= nil)
check("备份的是**原始**内容", bak == FAKE_OFFICIAL)

print("[4] 锚点缺失 ⇒ 报错且**不写文件**")
local f4 = TMP .. "/reader-broken.lua"
local BROKEN = "local x = 1\n-- Start app\n"
write(f4, BROKEN)
rc = run_wiring(f4)
local out4 = read(f4) or ""
check("退出码非 0", not rc)
check("文件**没被改**", out4 == BROKEN)
check("没留下 .tmp 垃圾", io.open(f4 .. ".tmp") == nil)

print("[5] 锚点重复 ⇒ 报错且不写文件")
local f5 = TMP .. "/reader-dup.lua"
local DUP = "local Profiler = nil\nlocal Profiler = nil\n"
write(f5, DUP)
rc = run_wiring(f5)
check("退出码非 0", not rc)
check("文件没被改", (read(f5) or "") == DUP)

print("[6] 与**设备当前那份**字节一致（官方原版 → 打完）")
-- dist/ 不入库 ⇒ 没有官方原版时这一段跳过（不是失败）
local official = read(DIST_READER)
if official then
    local f6 = TMP .. "/reader-real.lua"
    write(f6, official)
    rc = run_wiring(f6)
    local out6 = read(f6) or ""
    local device = read(DEVICE_COPY)
    check("退出码 0", rc)
    if device then
        check("与设备上那份（md5 adc3e7c6）**逐字节一致**", out6 == device)
    else
        print("  skip 设备留证不在（artifacts/logs/…）—— 无法比对")
    end
    -- 再验一次幂等
    run_wiring(f6)
    check("真件上也是幂等的", (read(f6) or "") == out6)
else
    print("  skip 没有官方 reader.lua（build/r7s/dist/ 不入库）")
end

--------------------------------------------------------------------- 收尾

print("")
if failures == 0 then
    print("ALL PASS")
    os.exit(0)
else
    print(string.format("%d FAILED", failures))
    os.exit(1)
end
