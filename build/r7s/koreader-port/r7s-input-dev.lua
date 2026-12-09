--[[--
`/proc/bus/input/devices` 解析 + 输入节点反查（2026-11-12）

== 为什么要它 ==
  端口原来**写死** `/dev/input/event3`（触摸）、`event0`（电源键）、`event2`（侧键）。
  触摸驱动已经从 `gt9xx` 换成 `goodix-ts` —— **事件号只是碰巧没变**：
  驱动重载 / 换驱动之后，event3 就可能变成别的东西 ⇒
  端口打开的是错的节点 ⇒ **屏看起来没反应**（且没有任何报错）。

  实测依据：`docs/handoff/2026-10-29-input-dead-at-kernel-level.md` §6①。

== 规则 ==
  1. **按 `Name=` 反查**（主规则）：每个角色有一组**名字子串**候选
     （触摸 = goodix / gt9xx；电源键 = powerkey；侧键 = gpio-keys）。
  2. **能力兜底**：一个候选都匹配不上时，触摸角色退回「唯一带 `EV_ABS` 的设备」
     —— 触摸**能力**比名字更稳（换驱动时名字会变，能力不会）。
  3. **绝不静默失效**：任何降级都 `logger.warn` ⇒ 「碰巧还能用」和「已经坏了」
     在日志里能分开。
  4. **有别的同类设备就告警**（多候选）：例如同时存在两个触摸设备 ⇒
     选第一个 + 告警，而不是装作没看见。

== 纯逻辑、可离线测 ==
  `M.parse(text)` / `M.resolve(devices)` 都是纯函数（不碰设备）⇒
  `tools/r7s_input_dev_test.lua` 用**假 devices 文本**锁死行为。

  `M.detect()` 才去读真文件；`M.find_other_readers(path)` 扫 `/proc/*/fd`
  找**别的进程**是否也开着这个节点（2026-10-29 那次「残留 dd 进程抢 event3」）。
--]]

local bit = require("bit")

local M = {}

M.DEVICES_FILE = "/proc/bus/input/devices"

-- 角色 → 名字子串候选（**大小写不敏感**，按顺序取第一个命中的）
M.ROLE_NAMES = {
    touch = { "goodix", "gt9xx" },
    power = { "powerkey" },
    keys  = { "gpio-keys" },
}

-- ⚠️ **排除名单**（2026-11-13 真机实测加的）
--
-- 本机同时挂着两个 goodix 设备：
--     N: Name="goodix-ts"    Handlers=event3   ← **手指**触摸（我们要的）
--     N: Name="goodix-pen"   Handlers=event4   ← **笔**触摸
-- 「goodix」这个子串两个都命中 ⇒ 落到「取第一个 + 告警」的降级分支。
-- 那次结果是对的（event3 排在前面），但**那是运气**：驱动加载顺序一变，
-- 就会选中 goodix-pen ⇒ **笔设备不报手指事件 ⇒ 触摸整个失灵**。
--
-- ⇒ 手指触屏角色必须**排除笔/触控笔类设备**。
--   排除用 "-pen" / "-stylus" 这种**带分隔符**的子串，不用裸 "pen"
--   （裸 "pen" 会误伤 "open" 之类）。
M.ROLE_EXCLUDE = {
    touch = { "-pen", "-stylus" },
}

-- 兜底路径 = 今天的实况（反查全失败时用它，宁可过时也不要没有）
M.ROLE_FALLBACK = {
    touch = "/dev/input/event3",
    power = "/dev/input/event0",
    keys  = "/dev/input/event2",
}

local EV_ABS = 0x08 -- EV_ABS：绝对坐标轴（触摸屏）

--------------------------------------------------------------------- 解析

--- 解析 `/proc/bus/input/devices` 的文本
-- @param text string 文件内容
-- @return table[] 每项 { name=string, handler=string|nil, ev=number|nil, has_abs=bool }
function M.parse(text)
    local devices = {}
    local cur = nil
    for line in (text or ""):gmatch("[^\n]+") do
        local name = line:match("^N:%s*Name=%s*\"(.+)\"%s*$")
        if name then
            cur = { name = name, handler = nil, ev = nil, has_abs = false }
            devices[#devices + 1] = cur
        else
            if cur then
                local handler = line:match("^H:%s*Handlers=%s*(%S+)")
                if handler then
                    -- Handlers 可能是 "event3" 或 "event3 js0" ⇒ 只取第一个
                    cur.handler = handler:match("^(event%d+)") or handler
                end
                local ev = line:match("^B:%s*EV=%x+")
                if ev then
                    local hex = line:match("^B:%s*EV=(%x+)")
                    cur.ev = tonumber(hex, 16) or 0
                    if bit.band(cur.ev, EV_ABS) ~= 0 then
                        cur.has_abs = true
                    end
                end
            end
        end
    end
    return devices
end

local function lower(s)
    return (s or ""):lower()
end

--- 从已解析的设备表里反查三个角色的节点路径
-- @param devices table[] M.parse 的结果
-- @param opts table|nil { names = {...}, fallback = {...} }
-- @return table paths, table[] warnings
function M.resolve(devices, opts)
    opts = opts or {}
    local names = opts.names or M.ROLE_NAMES
    local fallback = opts.fallback or M.ROLE_FALLBACK
    local exclude_all = opts.exclude or M.ROLE_EXCLUDE
    local paths = {}
    local warnings = {}

    -- 一个设备是否该被这个角色排除掉（笔 vs 手指，见 M.ROLE_EXCLUDE）
    local function excluded(role, d)
        local list = exclude_all[role]
        if not list then return false end
        local dn = lower(d.name)
        for _, ex in ipairs(list) do
            if dn:find(lower(ex), 1, true) then return true end
        end
        return false
    end

    for role, candidates in pairs(names) do
        local hits = {}
        for _, d in ipairs(devices) do
            if not excluded(role, d) then
                local dn = lower(d.name)
                for _, cand in ipairs(candidates) do
                    if dn:find(lower(cand), 1, true) then
                        hits[#hits + 1] = d
                        break
                    end
                end
            end
        end

        if #hits == 1 then
            paths[role] = "/dev/input/" .. (hits[1].handler or "?")
        elseif #hits > 1 then
            -- 有别的同类设备 ⇒ 选第一个，但必须告警（不能装作没看见）
            paths[role] = "/dev/input/" .. (hits[1].handler or "?")
            local list = {}
            for _, h in ipairs(hits) do
                list[#list + 1] = (h.name or "?") .. "(" .. (h.handler or "?") .. ")"
            end
            warnings[#warnings + 1] = string.format(
                "%s: 有 %d 个同类设备（%s）⇒ 取第一个",
                role, #hits, table.concat(list, ", "))
        else
            -- 一个都没匹配上
            if role == "touch" then
                -- 能力兜底：唯一带 EV_ABS 的设备就是触摸屏
                -- ⚠ 兜底也要排除笔类：goodix-pen 同样带 EV_ABS
                local abs = {}
                for _, d in ipairs(devices) do
                    if d.has_abs and not excluded(role, d) then
                        abs[#abs + 1] = d
                    end
                end
                if #abs == 1 then
                    paths[role] = "/dev/input/" .. (abs[1].handler or "?")
                    warnings[#warnings + 1] = string.format(
                        "%s: 名字不认识（候选 %s）⇒ 按能力取唯一的 EV_ABS 设备（%s）",
                        role, table.concat(candidates, "/"), abs[1].name or "?")
                else
                    paths[role] = fallback[role]
                    warnings[#warnings + 1] = string.format(
                        "%s: 反查不到（候选 %s，EV_ABS 设备 %d 个）⇒ 用兜底路径 %s",
                        role, table.concat(candidates, "/"), #abs, fallback[role])
                end
            else
                paths[role] = fallback[role]
                warnings[#warnings + 1] = string.format(
                    "%s: 反查不到（候选 %s）⇒ 用兜底路径 %s",
                    role, table.concat(candidates, "/"), fallback[role])
            end
        end
    end

    return paths, warnings
end

--------------------------------------------------------------------- 真机侧

--- 读真文件并反查
-- @param opts table|nil { file = string, names = ..., fallback = ... }
-- @return table|nil paths, table[] warnings, string|nil error
function M.detect(opts)
    opts = opts or {}
    local file = opts.file or M.DEVICES_FILE
    local fh = io.open(file, "r")
    if not fh then
        return nil, {}, "打不开 " .. file
    end
    local text = fh:read("*a")
    fh:close()
    local devices = M.parse(text)
    local paths, warnings = M.resolve(devices, opts)
    return paths, warnings, nil
end

--- 找**别的进程**是否也开着这些 evdev 节点
-- 2026-10-29 的事故：残留的 `dd if=/dev/input/event3` 进程抢走了事件流。
-- ⚠️ 只在**打开之前**调用才有意义（那时自己还没开 ⇒ 找到的都是「别的 reader」）。
-- ⚠️ **绝不能 `io.open` 那个节点去读**：evdev 的 read() 会**阻塞**（等事件）⇒
--   必须用 `readlink` 看符号链接指向。
--   用一条 `ls -l /proc/*/fd/*` 批量取（shell 展开 glob，不逐个 fork）⇒ 快。
-- @param paths string|string[] 节点路径（如 /dev/input/event3）
-- @param self_pid number|nil 排除自己
-- @return table<string, string[]> 每个节点 → 别的 reader 的 pid 列表
function M.find_other_readers(paths, self_pid)
    if type(paths) == "string" then paths = { paths } end
    local result = {}
    local wanted = {}
    for _, p in ipairs(paths) do
        result[p] = {}
        wanted[p:match("([^/]+)$") or p] = p
    end
    local ok, iter = pcall(io.popen, "ls -l /proc/[0-9]*/fd/* 2>/dev/null")
    if not ok or not iter then return result end
    for line in iter:lines() do
        -- 形如：lrwx------ 1 0 0 64 ... /proc/1234/fd/5 -> /dev/input/event3
        local pid = line:match("/proc/(%d+)/fd/")
        local target = line:match("%->%s*(/dev/input/%S+)")
        if pid and target and pid ~= tostring(self_pid) then
            local path = wanted[target:match("([^/]+)$") or target]
            if path then
                result[path][pid] = true
            end
        end
    end
    iter:close()
    local out = {}
    for path, set in pairs(result) do
        local list = {}
        for pid in pairs(set) do list[#list + 1] = pid end
        table.sort(list)
        out[path] = list
    end
    return out
end

return M
