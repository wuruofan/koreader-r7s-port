--[[-- 单测：`build/r7s/koreader-port/r7s-input-dev.lua`（输入节点反查）
--
--     luajit tools/r7s_input_dev_test.lua
--
-- == 验什么 ==
--   1. **解析** `/proc/bus/input/devices`：Name / Handlers / EV（能力位）。
--   2. **按 Name= 反查**三个角色（触摸 / 电源键 / 侧键）。
--   3. **事件号变了也能对上**（核心：端口原来写死 event3/0/2，驱动重载后
--      号码会变 ⇒ 现在必须跟着 Name 走）。
--   4. **名字不认识 ⇒ 能力兜底**（触摸：唯一带 EV_ABS 的设备）+ 告警。
--   5. **有别的同类设备 ⇒ 告警**（不装作没看见）。
--   6. **反查不到 ⇒ 兜底路径 + 告警**（宁可过时也不要没有，且必须可见）。
--
-- 纯逻辑、不碰设备 ⇒ 喂**假的 devices 文本**。
--]]

local script = arg and arg[0] or "tools/r7s_input_dev_test.lua"
local root = script:match("^(.*)[/\\]tools[/\\][^/\\]+$") or "."
package.path = root .. "/build/r7s/koreader-port/?.lua;" .. package.path

local dev = require("r7s-input-dev")

local failures = 0
local function check(name, cond, extra)
    if cond then
        print(string.format("  ok   %s", name))
    else
        failures = failures + 1
        print(string.format("  FAIL %s%s", name, extra and ("  -- " .. tostring(extra)) or ""))
    end
end

--------------------------------------------------------------------- 样本

-- 真机形状（2026-11-12 设备实测的三个角色）
local REAL = [[
I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="pmu1736-powerkey"
P: Phys=
S: Sysfs=/devices/platform/soc@1c00000/pmu1736-powerkey
U: Uniq=
H: Handlers=event0
B: PROP=0
B: EV=3
B: KEY=40000000 1 0 0 0 0 0 0

I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="mygpio-keys"
P: Phys=78670000/00/keyboard0
S: Sysfs=/devices/platform/gpio-keys
U: Uniq=
H: Handlers=event2
B: PROP=0
B: EV=3
B: KEY=10000000 0 0 0 0 0 0 0

I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="goodix-ts"
P: Phys=
S: Sysfs=/devices/platform/soc@1c00000/goodix-ts
U: Uniq=
H: Handlers=event3
B: PROP=0
B: EV=1b
B: ABS=3 0 0 0 0 0 0 0
]]

-- 同一批设备，但**事件号全变了**（驱动重载后的典型形状）
local RENUMBERED = REAL:gsub("Handlers=event0", "Handlers=event5")
                        :gsub("Handlers=event2", "Handlers=event6")
                        :gsub("Handlers=event3", "Handlers=event7")

--------------------------------------------------------------------- 1 解析

print("[1] 解析 /proc/bus/input/devices")
local d = dev.parse(REAL)
check("三个设备都解析到", #d == 3, #d)
check("Name 对得上", d[1] and d[1].name == "pmu1736-powerkey"
    and d[2] and d[2].name == "mygpio-keys"
    and d[3] and d[3].name == "goodix-ts")
check("Handlers 对得上", d[1] and d[1].handler == "event0"
    and d[2] and d[2].handler == "event2"
    and d[3] and d[3].handler == "event3")
check("EV_ABS 只有触摸屏有", d[3] and d[3].has_abs == true
    and d[1] and d[1].has_abs == false and d[2] and d[2].has_abs == false)
check("空文本 ⇒ 空表", #dev.parse("") == 0)

--------------------------------------------------------------------- 2 反查

print("[2] 按 Name= 反查")
local paths, warns = dev.resolve(dev.parse(REAL))
check("触摸 ⇒ event3", paths.touch == "/dev/input/event3", paths.touch)
check("电源键 ⇒ event0", paths.power == "/dev/input/event0", paths.power)
check("侧键 ⇒ event2", paths.keys == "/dev/input/event2", paths.keys)
check("正常形状不告警", #warns == 0, table.concat(warns, " | "))

print("[3] 事件号变了也能对上（**这是本次改动的核心**）")
paths, warns = dev.resolve(dev.parse(RENUMBERED))
check("触摸 ⇒ event7", paths.touch == "/dev/input/event7", paths.touch)
check("电源键 ⇒ event5", paths.power == "/dev/input/event5", paths.power)
check("侧键 ⇒ event6", paths.keys == "/dev/input/event6", paths.keys)
check("不告警（名字没变，只是号变了）", #warns == 0, table.concat(warns, " | "))

print("[4] 名字不认识 ⇒ 能力兜底（触摸）+ 告警")
local RENAMED = RENUMBERED:gsub('Name="goodix%-ts"', 'Name="mystery_ts"')
paths, warns = dev.resolve(dev.parse(RENAMED))
check("触摸仍按 EV_ABS 能力找到 event7", paths.touch == "/dev/input/event7", paths.touch)
check("**必须告警**（名字不认识了）", #warns >= 1 and warns[1]:find("能力"), table.concat(warns, " | "))

print("[5] 有别的同类设备 ⇒ 告警")
local TWO_TOUCH = RENUMBERED .. [[
I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="goodix-ts-2"
P: Phys=
S: Sysfs=/devices/platform/soc@1c00000/goodix-ts-2
U: Uniq=
H: Handlers=event9
B: PROP=0
B: EV=1b
B: ABS=3 0 0 0 0 0 0 0
]]
paths, warns = dev.resolve(dev.parse(TWO_TOUCH))
check("取第一个（event7）", paths.touch == "/dev/input/event7", paths.touch)
check("**必须告警**（有 2 个同类）", #warns >= 1 and warns[1]:find("同类设备"), table.concat(warns, " | "))

print("[6] 笔触摸设备（goodix-pen）不算手指触屏（2026-11-13 真机）")
-- 真机同时挂着 goodix-ts（手指, event3）和 goodix-pen（**笔**, event4）：
-- 「goodix」子串两个都命中 ⇒ 旧逻辑落到「取第一个 + 告警」的降级分支。
-- 那是运气：event3 排在前面。顺序一变就会选中 goodix-pen ⇒
-- **笔设备不报手指事件 ⇒ 触摸整个失灵**。
local WITH_PEN = RENUMBERED .. [[
I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="goodix-pen"
P: Phys=
S: Sysfs=/devices/platform/soc@1c00000/goodix-pen
U: Uniq=
H: Handlers=event9
B: PROP=0
B: EV=1b
B: ABS=3 0 0 0 0 0 0 0
]]
paths, warns = dev.resolve(dev.parse(WITH_PEN))
check("触摸 ⇒ 手指那个（event7），不是笔（event9）",
    paths.touch == "/dev/input/event7", paths.touch)
check("**不告警**（笔被排除，不是「同类设备」）", #warns == 0, table.concat(warns, " | "))

print("[6b] 只有笔 ⇒ 笔不算触屏 ⇒ 走能力兜底也不该选它")
local ONLY_PEN = [[
I: Bus=0018 Vendor=0000 Product=0000 Version=0000
N: Name="goodix-pen"
P: Phys=
S: Sysfs=/devices/platform/soc@1c00000/goodix-pen
U: Uniq=
H: Handlers=event9
B: PROP=0
B: EV=1b
B: ABS=3 0 0 0 0 0 0 0
]]
paths, warns = dev.resolve(dev.parse(ONLY_PEN))
check("不能把笔当触屏（笔也被排除 ⇒ 能力兜底无候选 ⇒ 兜底路径 + 告警）",
    paths.touch == "/dev/input/event3" and #warns >= 1,
    paths.touch .. " / " .. table.concat(warns, " | "))

print("[7] 反查不到 ⇒ 兜底路径 + 告警")
paths, warns = dev.resolve(dev.parse(""))
check("触摸 ⇒ 兜底 event3", paths.touch == "/dev/input/event3", paths.touch)
check("电源键 ⇒ 兜底 event0", paths.power == "/dev/input/event0", paths.power)
check("侧键 ⇒ 兜底 event2", paths.keys == "/dev/input/event2", paths.keys)
check("三个角色都告警", #warns == 3, #warns)

print("[8] EV 位算术（EV_ABS = 0x08）")
check("EV=1b ⇒ 有 ABS", dev.parse([[
N: Name="x"
H: Handlers=event0
B: EV=1b
]])[1].has_abs == true)
check("EV=3 ⇒ 无 ABS", dev.parse([[
N: Name="x"
H: Handlers=event0
B: EV=3
]])[1].has_abs == false)

--------------------------------------------------------------------- 收尾

print("")
if failures == 0 then
    print("ALL PASS")
    os.exit(0)
else
    print(string.format("%d FAILED", failures))
    os.exit(1)
end
