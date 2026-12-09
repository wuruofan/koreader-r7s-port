--[[--
`r7s-chooser.lua` 的离线测试（2026-11-13 真机崩溃的复现）

== 为什么有这个文件 ==
  2026-11-13 真机实测：选择器**正常弹出、正常被点中**（`chooser: chose koreader`），
  紧接着就崩了：

      chooser: ERROR frontend/ui/uimanager.lua:451: assertion failed!

  ⇒ `UIManager:unschedule(nil)`。根因是 KOReader 的
  `UIManager:scheduleIn()` **没有 return**（uimanager.lua:333），而 `unschedule()`
  是按 `task_queue[i].action == action` 匹配的 ⇒ 必须传**回调函数本身**。
  旧代码写的是 `local timer = UIManager:scheduleIn(...)` ⇒ `timer` 恒为 nil。

  这个 bug 之前没被发现，是因为 D1=A 的离线验证只做了「字节复现」
  （接线文本与设备现状一致），**没有跑过运行时**。

== 这里的桩做的是什么 ==
  忠实复刻设备上 KOReader 的三个关键行为：
    1. `scheduleIn()` **不返回值**；
    2. `unschedule(action)` 有 `assert(action ~= nil)`（uimanager.lua:451）
       并按 action 匹配移除；
    3. `runOnce()` 走**真主循环**：队列里还有 task 就继续跑
       ⇒ 用户点完之后如果 timeout 任务没被取消，就会一直等到它超时
       （真机上的症状就是「白屏等了好久」）。

  ⇒ 这三条合起来，旧代码必然崩；新代码必须「点完立刻返回」且「不崩」。
--]]

local PORT_DIR = "build/r7s/koreader-port"

local failures = 0
local function check(name, ok, detail)
    if ok then
        print("  ok   " .. name)
    else
        failures = failures + 1
        print("  FAIL " .. name .. (detail and ("  -- " .. tostring(detail)) or ""))
    end
end

--------------------------------------------------------------------- 桩

-- 一个 KOReader 风格的 UIManager（只保留选择器用到的部分）
local function make_uimanager(opts)
    opts = opts or {}
    local S = {
        task_queue = {},
        window_stack = {},
        unscheduled = {},
        timeout_fired = false,
        tapped = false,
    }

    function S:show(widget)
        self.window_stack[#self.window_stack + 1] = { widget = widget }
    end

    function S:close(widget)
        for i = #self.window_stack, 1, -1 do
            if self.window_stack[i].widget == widget then
                table.remove(self.window_stack, i)
            end
        end
    end

    function S:scheduleIn(seconds, action, ...)
        -- ⚠️ 真机上的 scheduleIn **没有 return**（uimanager.lua:333）。
        --     这里必须同样不返回，否则测不出 unschedule(nil) 的崩溃。
        self.scheduled_action = action
        self.task_queue[#self.task_queue + 1] = {
            action = action, args = { ... }, is_timeout = true,
        }
    end

    function S:unschedule(action)
        -- ⚠️ 真机上的 unschedule 有 assert(action ~= nil)（uimanager.lua:451）
        assert(action ~= nil, "unschedule(nil): KOReader would assert here")
        self.unscheduled[#self.unscheduled + 1] = action
        for i = #self.task_queue, 1, -1 do
            if self.task_queue[i].action == action then
                table.remove(self.task_queue, i)
            end
        end
    end

    -- 真主循环：先处理输入，再跑 task；没 task 且窗口栈空 ⇒ 退出
    function S:runOnce()
        while true do
            if opts.tap and not self.tapped and #self.window_stack > 0 then
                opts.tap(self.window_stack[#self.window_stack].widget)
                self.tapped = true
            end
            if #self.task_queue > 0 then
                local t = table.remove(self.task_queue, 1)
                if t.is_timeout then self.timeout_fired = true end
                t.action(unpack(t.args))
            elseif #self.window_stack == 0 then
                break
            else
                break
            end
        end
    end

    return S
end

-- 点第一个带 callback 的子控件（= 屏幕上的「KOReader」按钮）
local function tap_first_button(root)
    for i = 1, #root do
        local c = root[i].callback
        if c then
            c()
            return true
        end
    end
    return false
end

local function install_stubs(uimanager)
    package.loaded["gettext"] = nil
    package.loaded["ui/uimanager"] = nil
    package.loaded["ui/widget/button"] = nil
    package.loaded["ui/widget/container/widgetcontainer"] = nil
    package.loaded["ffi/blitbuffer"] = nil
    package.loaded["ui/geometry"] = nil

    package.preload["gettext"] = function()
        return function(s) return s end
    end
    package.preload["ui/uimanager"] = function()
        return uimanager
    end
    package.preload["ui/widget/button"] = function()
        local B = {}
        function B:new(o)
            local n = setmetatable({}, { __index = B })
            for k, v in pairs(o or {}) do n[k] = v end
            return n
        end
        return B
    end
    package.preload["ui/widget/container/widgetcontainer"] = function()
        local W = {}
        function W:extend(t)
            local C = t or {}
            C.__index = C
            function C:new(o)
                local n = setmetatable({}, C)
                for k, v in pairs(o or {}) do n[k] = v end
                return n
            end
            return C
        end
        return W
    end
    package.preload["ffi/blitbuffer"] = function()
        return { COLOR_WHITE = 0xFF }
    end
    package.preload["ui/geometry"] = function()
        local G = {}
        function G:new(o)
            local n = setmetatable({}, { __index = G })
            for k, v in pairs(o or {}) do n[k] = v end
            return n
        end
        return G
    end
end

local function make_device()
    return {
        screen = {
            getWidth = function() return 1404 end,
            getHeight = function() return 1872 end,
        },
    }
end

--------------------------------------------------------------------- 用例

print("[1] 用户点「KOReader」⇒ 必须立刻返回，且不崩")
do
    local ui = make_uimanager({ tap = tap_first_button })
    install_stubs(ui)
    local chooser = dofile(PORT_DIR .. "/r7s-chooser.lua")
    local ok, choice, timedout = pcall(chooser.show, make_device())
    check("没崩（旧代码在这里就炸 unschedule(nil)）", ok, ok and nil or choice)
    if ok then
        check("选的是 koreader", choice == "koreader", choice)
        check("不是超时", timedout == false, timedout)
        check("**点完立刻返回**（timeout 任务没被执行 ⇒ 真机上不会白屏等 20 s）",
            ui.timeout_fired == false, "timeout fired")
        -- unschedule 必须拿到**回调函数本身**（unschedule 按 action 匹配），
        -- 而且必须至少取消过一次（否则 runOnce 会一直等到超时）。
        local cancelled = false
        for _, a in ipairs(ui.unscheduled) do
            if a == ui.scheduled_action then cancelled = true end
        end
        check("timeout 任务被 unschedule 取消了，而且传的是回调函数本身",
            cancelled, #ui.unscheduled)
    end
end

print("[2] 没人碰 ⇒ 超时 ⇒ factory")
do
    local ui = make_uimanager({})          -- 没有 tap ⇒ 模拟无人操作
    install_stubs(ui)
    local chooser = dofile(PORT_DIR .. "/r7s-chooser.lua")
    local ok, choice, timedout = pcall(chooser.show, make_device())
    check("没崩", ok, ok and nil or choice)
    if ok then
        check("超时 ⇒ factory", choice == "factory", choice)
        check("标记为超时", timedout == true, timedout)
        check("timeout 任务确实跑过了", ui.timeout_fired == true)
    end
end

print("[3] 源码契约：unschedule 的参数不能是 scheduleIn 的返回值")
do
    local src = io.open(PORT_DIR .. "/r7s-chooser.lua", "r")
    local text = src:read("*a")
    src:close()
    -- `UIManager:scheduleIn()` 不返回值 ⇒ 把它的返回值存进变量就是 nil
    check("没有 `local x = UIManager:scheduleIn(...)` 这种写法",
        not text:find("local%s+[%w_]+%s*=%s*UIManager:scheduleIn"),
        "scheduleIn 的返回值被当成了 action")
    check("unschedule 拿到的是一个已知的变量名",
        text:find("UIManager:unschedule%(%s*%a[%w_]*%s*%)") ~= nil,
        "unschedule 的参数不是简单变量")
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
