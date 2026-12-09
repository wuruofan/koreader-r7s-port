--[[-- 单测：build/r7s/koreader-port/r7s-touch-filter.lua
--
-- 为什么必须单测
-- --------------
-- 这个过滤器一旦写错，**整块屏完全不可点**（而不是「点偏一点」）。
-- 而且它的错误在真机上很难一眼看出：屏还是亮的，只是点不动 ⇒ 很容易被误判成
-- 「映射错了」「屏保没退」⇒ 排查方向整个跑偏（2026-11-11 就绕了一圈）。
--
-- ⇒ 所以：**装机前**用**真机抓到的真实事件流**把它证伪。
--
-- 判据数据
-- --------
-- 全部来自设备 `/tmp/ko.out`（2026-11-11），格式 `type code value`：
--   · RAW_MULTI  = 12:57:57 那一次按压（184 条事件）—— 全日志 30 次按压里
--                  **唯一**一次双触点，也就是用户报「点了没反应」的那一次。
--                  触点 0 = (94,1399) 持续 10 帧后消失；触点 1 = (1212,1387) 出现并活到抬手。
--   · RAW_NORMAL = 一次普通单点按压（23 条事件）—— 用来证明**过滤器对正常按压是恒等变换**。
--
-- 用法（在仓库根目录）：
--     luajit tools/r7s_touch_filter_test.lua
--
-- 依赖：只需要 luajit/lua（不碰 KOReader）。]]

local script = arg and arg[0] or "tools/r7s_touch_filter_test.lua"
local root = script:match("^(.*)[/\\]tools[/\\][^/\\]+$") or "."
package.path = root .. "/build/r7s/koreader-port/?.lua;" .. package.path

local filter = require("r7s-touch-filter")

local EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
local ABS_MT_POSITION_X, ABS_MT_POSITION_Y, ABS_MT_TRACKING_ID = 53, 54, 57
local BTN_TOUCH = 330
local SYN_MT_REPORT, SYN_REPORT = 2, 0

local RAW_MULTI = [[
1 330 1
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
3 53 1212
3 54 1387
3 48 28
3 50 28
3 57 1
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
3 53 1212
3 54 1387
3 48 28
3 50 28
3 57 1
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
3 53 1212
3 54 1387
3 48 28
3 50 28
3 57 1
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
3 53 1212
3 54 1387
3 48 28
3 50 28
3 57 1
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
3 53 1212
3 54 1387
3 48 36
3 50 36
3 57 1
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
3 53 1212
3 54 1387
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 94
3 54 1399
3 48 40
3 50 40
3 57 0
0 2 0
3 53 1212
3 54 1387
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1211
3 54 1387
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1208
3 54 1386
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1206
3 54 1386
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1206
3 54 1386
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1206
3 54 1386
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1206
3 54 1386
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1205
3 54 1386
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1205
3 54 1388
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
3 53 1205
3 54 1389
3 48 48
3 50 48
3 57 1
0 2 0
0 0 0
1 330 0
]]

local RAW_NORMAL = [[
1 330 1
3 53 424
3 54 789
3 48 156
3 50 156
3 57 0
0 2 0
0 0 0
3 53 424
3 54 789
3 48 156
3 50 156
3 57 0
0 2 0
0 0 0
3 53 424
3 54 789
3 48 156
3 50 156
3 57 0
0 2 0
0 0 0
1 330 0
]]

-- ---------------------------------------------------------------- helpers

local failures = 0
local function check(ok, msg)
    if ok then
        print("  ok   " .. msg)
    else
        failures = failures + 1
        print("  FAIL " .. msg)
    end
end

local function parse(str)
    local evs = {}
    for line in str:gmatch("[^\n]+") do
        local t, c, v = line:match("^(%d+)%s+(%d+)%s+(-?%d+)%s*$")
        if t then
            evs[#evs + 1] = { type = tonumber(t), code = tonumber(c), value = tonumber(v) }
        end
    end
    return evs
end

--- 框架侧的最小复刻：`frontend/device/input.lua` 的 `handleTouchEv`（+ `initMtSlot`）
--  - 没有 ABS_MT_SLOT 事件 ⇒ `cur_slot` 永远是 0（`main_finger_slot`）
--  - 坐标 / TRACKING_ID 都写进**同一个** slot
--  - 只有出现过坐标事件的 slot 才会进本帧的 MTSlots（`setCurrentMtSlotChecked` → `addSlot`）
--  - `initMtSlot` **不清零**旧值 ⇒ slot 的 x/y/id 跨帧留存
local function newInput()
    return {
        cur_slot = 0,
        slots = { [0] = { slot = 0 } },
        active = {},
        mt = {},
        frames = {},
    }
end

local function feed(inp, ev)
    if ev.type == EV_ABS then
        if ev.code == ABS_MT_POSITION_X or ev.code == ABS_MT_POSITION_Y
            or ev.code == ABS_MT_TRACKING_ID then
            if not inp.active[inp.cur_slot] then
                inp.active[inp.cur_slot] = true
                inp.mt[#inp.mt + 1] = inp.slots[inp.cur_slot]
            end
            local s = inp.slots[inp.cur_slot]
            if ev.code == ABS_MT_POSITION_X then
                s.x = ev.value
            elseif ev.code == ABS_MT_POSITION_Y then
                s.y = ev.value
            else
                s.id = ev.value
            end
        end
    elseif ev.type == EV_SYN and ev.code == SYN_REPORT then
        local frame = {}
        for _, s in ipairs(inp.mt) do
            frame[#frame + 1] = { slot = s.slot, x = s.x, y = s.y, id = s.id }
        end
        inp.frames[#inp.frames + 1] = frame
        inp.mt = {}
        inp.active = {}
    end
end

--- 跑一遍事件流：先过过滤器，再进框架复刻。
--- @return table 框架看到的东西
local function run(raw)
    local state = filter.new()
    local inp = newInput()
    local out = {}
    local ids_seen = {}
    for i, ev in ipairs(raw) do
        local copy = { type = ev.type, code = ev.code, value = ev.value }
        filter.filter(state, copy)
        out[i] = copy
        if copy.type == EV_ABS and copy.code == ABS_MT_TRACKING_ID then
            ids_seen[#ids_seen + 1] = copy.value
        end
        feed(inp, copy)
    end
    return { out = out, input = inp, ids = ids_seen }
end

--- 框架看到的所有位置（去重）
local function positions(inp)
    local seen = {}
    local order = {}
    for _, frame in ipairs(inp.frames) do
        for _, s in ipairs(frame) do
            if s.x ~= nil then
                local k = tostring(s.x) .. "," .. tostring(s.y)
                if not seen[k] then
                    seen[k] = true
                    order[#order + 1] = k
                end
            end
        end
    end
    return order
end

-- ------------------------------------------------------------------ tests

--- T1：正常单点按压 ⇒ 过滤器必须是**恒等变换**（只改抬起那一条）
local function test_normal_is_identity()
    print("T1 正常单点按压：除抬起外必须逐条原样放行")
    local raw = parse(RAW_NORMAL)
    local r = run(raw)
    local changed = {}
    for i, ev in ipairs(raw) do
        local o = r.out[i]
        local is_lift = (ev.type == EV_KEY and ev.code == BTN_TOUCH and ev.value == 0)
        if is_lift then
            check(o.type == EV_ABS and o.code == ABS_MT_TRACKING_ID and o.value == -1,
                "抬起被合成成 EV_ABS/TRACKING_ID=-1")
        elseif o.type ~= ev.type or o.code ~= ev.code or o.value ~= ev.value then
            changed[#changed + 1] = string.format("#%d (%d,%d,%d)->(%d,%d,%d)",
                i, ev.type, ev.code, ev.value, o.type, o.code, o.value)
        end
    end
    check(#changed == 0, "其余事件零改动（改了 " .. #changed .. " 条）")
    for _, c in ipairs(changed) do print("       " .. c) end
    local pos = positions(r.input)
    check(#pos == 1, "框架只看到一个位置：" .. table.concat(pos, " | "))
end

--- T2：伪双指按压 ⇒ 位置**不许跳**（跳了就是 pan ⇒ 点不动）
local function test_multi_no_jump()
    print("T2 伪双指按压：框架看到的位置必须恒定")
    local raw = parse(RAW_MULTI)
    local r = run(raw)
    local pos = positions(r.input)
    check(#pos == 1, "全程只有一个位置（实际 " .. #pos .. " 个：" .. table.concat(pos, " | ") .. "）")
    check(pos[1] == "94,1399", "位置就是触点 0 的 (94,1399)，不是来回跳")
end

--- T3：多余的触点不许进框架（框架只认 id=0 与最终的 -1）
local function test_no_phantom_id()
    print("T3 多余触点的 id 不许到框架")
    local raw = parse(RAW_MULTI)
    local r = run(raw)
    local bad = 0
    for _, id in ipairs(r.ids) do
        if id ~= 0 and id ~= -1 then bad = bad + 1 end
    end
    check(bad == 0, "框架只见到 id=0 与最后的 -1（混进了 " .. bad .. " 个别的 id）")
    local lifts = 0
    for _, id in ipairs(r.ids) do if id == -1 then lifts = lifts + 1 end end
    check(lifts == 1, "抬起恰好一次（实际 " .. lifts .. " 次）")
end

--- T4：跟的那个触点自己消失时，位置要**冻结**（不许跳到另一个触点去）
local function test_vanishing_tracked_contact()
    print("T4 被跟的触点消失：位置冻结，不许改投另一个触点")
    local raw = parse(RAW_MULTI)
    local r = run(raw)
    -- 框架每一帧结束时 slot 里的位置
    local frame_pos = {}
    for _, f in ipairs(r.input.frames) do
        if #f > 0 and f[1].x ~= nil then
            frame_pos[#frame_pos + 1] = tostring(f[1].x) .. "," .. tostring(f[1].y)
        end
    end
    check(#frame_pos > 0, "取得到帧位置（" .. #frame_pos .. " 帧）")
    -- 多余触点的位置 (1212,1387) **一次都不许**成为 slot 的位置
    local leaked = 0
    for _, p in ipairs(frame_pos) do
        if p == "1212,1387" then leaked = leaked + 1 end
    end
    check(leaked == 0, "多余触点的位置 (1212,1387) 从来没有成为 slot 的位置（漏了 " .. leaked .. " 帧）")
end

--- T5：手写的双触点帧 ⇒ 位置不许跳（不依赖真机数据也能测）
local function test_synthetic_two_contacts()
    print("T5 合成用例：一帧两个触点")
    local raw = parse([[
1 330 1
3 53 10
3 54 20
3 57 0
0 2 0
0 0 0
3 53 300
3 54 400
3 57 1
0 2 0
0 0 0
1 330 0
]])
    local r = run(raw)
    local pos = positions(r.input)
    check(#pos == 1, "两个触点也只看到一个位置（实际 " .. #pos .. " 个：" .. table.concat(pos, " | ") .. "）")
    check(pos[1] == "10,20", "位置是被跟的那个触点的 (10,20)")
end

--- T6：顺序反了也要对（被跟的触点排在第二个）
local function test_synthetic_swapped_order()
    print("T6 合成用例：被跟的触点排在第二个")
    local raw = parse([[
1 330 1
3 53 10
3 54 20
3 57 0
0 2 0
0 0 0
3 53 300
3 54 400
3 57 1
0 2 0
0 0 0
3 53 300
3 54 400
3 57 1
0 2 0
3 53 10
3 54 20
3 57 0
0 2 0
0 0 0
1 330 0
]])
    local r = run(raw)
    local pos = positions(r.input)
    check(#pos == 1, "顺序反了也只看到一个位置（实际 " .. #pos .. " 个：" .. table.concat(pos, " | ") .. "）")
    check(pos[1] == "10,20", "位置仍是被跟的那个触点的 (10,20)")
end

--- T7：正常拖动不许被"冻结"逻辑吃掉（单触点移动必须跟得上）
local function test_drag_follows()
    print("T7 正常拖动：位置必须跟得上")
    local raw = parse([[
1 330 1
3 53 10
3 54 20
3 57 0
0 2 0
0 0 0
3 53 110
3 54 120
3 57 0
0 2 0
0 0 0
3 53 210
3 54 220
3 57 0
0 2 0
0 0 0
1 330 0
]])
    local r = run(raw)
    local pos = positions(r.input)
    check(#pos == 3, "三个位置都在（实际 " .. #pos .. "：" .. table.concat(pos, " | ") .. "）")
end

--- T8：事件流结构不许被破坏（帧分隔符必须活着）
local function test_no_invented_events()
    print("T8 事件流结构不许被破坏")
    local raw = parse(RAW_MULTI)
    local r = run(raw)
    local syn_broken = 0
    local key_invented = 0
    local frames_raw = 0
    for i, ev in ipairs(raw) do
        local o = r.out[i]
        if ev.type == EV_SYN and ev.code == SYN_REPORT then
            frames_raw = frames_raw + 1
            if o.type ~= EV_SYN or o.code ~= SYN_REPORT then syn_broken = syn_broken + 1 end
        end
        if ev.type ~= EV_KEY and o.type == EV_KEY then key_invented = key_invented + 1 end
    end
    check(syn_broken == 0, "SYN_REPORT（帧分隔符）一个都没被改写（改了 " .. syn_broken .. " 个）")
    check(key_invented == 0, "没有凭空造出按键事件（造了 " .. key_invented .. " 个）")
    local frames_seen = #r.input.frames
    check(frames_seen == frames_raw,
        "帧数一致（原始 " .. frames_raw .. " / 框架看到 " .. frames_seen .. "）")
end

-- ------------------------------------------------------------------- main

print("== r7s touch filter 单测 ==")
test_normal_is_identity()
test_multi_no_jump()
test_no_phantom_id()
test_vanishing_tracked_contact()
test_synthetic_two_contacts()
test_synthetic_swapped_order()
test_drag_follows()
test_no_invented_events()

if failures == 0 then
    print("ALL PASS")
    os.exit(0)
else
    print(failures .. " FAILURE(S)")
    os.exit(1)
end
