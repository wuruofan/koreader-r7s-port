-- 残影补丁的**离线逻辑测试**（纯 Mac 端，跑在 luajit 上）：
--   luajit tools/r7s_patch_logic_test.lua
--
-- 验什么（用桩件把 KOReader 的 UIManager / blitbuffer 替掉，补丁本身原样加载）：
--   1. show 时拍快照、close 时按 **widget.dimen** 把缓冲还原（黑块被抹掉）；
--   2. close 时请求的是**普通 "ui" 刷新**（不是 "flashui" ⇒ 不占面板 ⇒ 不卡）；
--   3. 刷新区域 = widget.dimen（UI 坐标）—— v7 起不再扫屏幕缓冲（那要 170 ms）；
--   4. 「闲下来再擦残墨」的 GC16 闪是**延后**且**只发一次**的；
--   5. 开关文件 `/user/r7s_noghost_flash` 存在时不发那次闪；
--   6. 画到 dimen 之外的像素**默认盖不住**（已知取舍），开 `/user/r7s_diff_verify`
--      走差分才盖得住 —— 这条要一直测着，别等它在真机上变成一条残影。
--
-- == v8 新增（2026-10-30 傍晚）==
--   7. **升格闸门**：用户正在操作时，KOReader 的「partial → full/flashui」升格
--      **不发生** ⇒ 不闪；闲下来后升格恢复。（用户报的「长按拖拽时闪得厉害」）
--   8. **polish 不丢区域**：用户还在操作时 polish **推迟**（不是丢掉），
--      推迟期间那块待擦区域**一直还在** ⇒ 残影最终会被擦掉。
--   9. **闲置整屏 GC16**：停手够久且屏幕动过 ⇒ 发一次整屏 GC16（清残影）。
--
-- == v9.3 新增（2026-10-30 晚 2nd 轮）==
--   10. **polish 改队列**：一次只擦一块、各擦各的 ⇒ **不再合并成整屏**
--       （真机账本：polish 请求 `1263x545`，实际刷出来是整屏 ⇒ 合并造成的）。
--   11. **单块超过屏面 80% ⇒ 放弃**（`polish_skipped note=too_big`）。
--   12. **show / close 也算「用户活动」** ⇒ 长按期间手不动（没有输入事件）时，
--       闸门**仍然关着** ⇒ 触摸菜单关闭那一瞬的整屏 GC16 照样被降级。
--
-- 为什么要有这个：v6~v9 改的是「什么时候刷、刷什么波形、要不要升格」——
-- 这类决策在真机上很难一眼看清，而这里能断言到「请求了什么、区域多大、刷了几次」。

local ffi = require("ffi")

local PATCH = "build/r7s/koreader-port/r7s-buffer-restore-patch.lua"

local failures = 0
local function check(name, cond, extra)
    if cond then
        print(string.format("  ok   %s", name))
    else
        failures = failures + 1
        print(string.format("  FAIL %s%s", name, extra and ("  -- " .. tostring(extra)) or ""))
    end
end

-- ------------------------------------------------------------ 桩件：blitbuffer
local function make_bb(w, h)
    local stride = w
    local buf = ffi.new("uint8_t[?]", stride * h)
    local bb = { w = w, h = h, stride = stride, data = buf }
    bb.__index = bb
    function bb:copy()
        local nb = ffi.new("uint8_t[?]", stride * h)
        ffi.copy(nb, self.data, stride * h)
        return {
            w = w, h = h, stride = stride, data = nb,
            free = function() end,
        }
    end
    function bb:free() end
    function bb:paintRect(x, y, rw, rh, color)
        for yy = y, y + rh - 1 do
            for xx = x, x + rw - 1 do
                self.data[yy * self.stride + xx] = color or 0
            end
        end
    end
    return setmetatable(bb, bb)
end

-- ------------------------------------------------------------ 桩件：几何 / 设备
local Geom = {}
Geom.__index = Geom
function Geom:new(o)
    o = o or {}
    setmetatable(o, self)
    return o
end

local fake_bb = make_bb(1872, 1404)
local Device = { screen = { bb = fake_bb } }

-- v9.6：端口的「补一帧」入口（`refresh*Imp` 收的是 **UI 坐标**，不是内存坐标）。
-- 这里把调用记下来，供离线测试断言「补了几帧、补的是哪一块、用的什么波形」。
-- ⚠️ 2026-10-31 踩过：端口 `disp_update` 内部自己做 `getBoundedRect` +
--   `getPhysicalRect`（`fb_sunxi.device.lua:212-213`）⇒ 传内存坐标会**换算两次**
--   ⇒ 帧刷到错区域 ⇒ 真机自测白跑。
local screen_calls = {}
function Device.screen:getWidth() return 1404 end
function Device.screen:getHeight() return 1872 end
function Device.screen:refreshA2Imp(x, y, w, h)
    screen_calls[#screen_calls + 1] = { kind = "a2", x = x, y = y, w = w, h = h }
end
function Device.screen:refreshFullImp(x, y, w, h)
    screen_calls[#screen_calls + 1] = { kind = "gc16", x = x, y = y, w = w, h = h }
end
function Device.screen:refreshUIImp(x, y, w, h)
    screen_calls[#screen_calls + 1] = { kind = "ui", x = x, y = y, w = w, h = h }
end
-- 探针用：能精确控制 NO_MERGE / is_flashing 的原始提交入口
function Device.screen:mech_refresh(no_merge, is_flashing, wfm, x, y, w, h)
    screen_calls[#screen_calls + 1] = { kind = "mech", no_merge = no_merge,
        is_flashing = is_flashing, wfm = wfm, x = x, y = y, w = w, h = h }
end

-- 探针要用的波形常量（照抄设备上 `ffi/sunxi_kobo_h.lua` 的 enum）
ffi.cdef[[
enum eink_update_mode {
  EINK_DU_MODE = 0x02,
  EINK_GC16_MODE = 0x04,
  EINK_A2_MODE = 0x10,
  EINK_GL16_MODE = 0x20
};
]]
package.loaded["ffi/sunxi_kobo_h"] = true

-- ------------------------------------------------------------ 桩件：UIManager
--
-- ⚠️ `_refresh` **照抄 KOReader 的真逻辑**（uimanager.lua:1121-1174）：
--   * `currently_scrolling` ⇒ 一切降级成 "fast"
--   * `mode == "partial"` 且 `FULL_REFRESH_COUNT > 0` ⇒ 计数器 +1，
--     计数到 `FULL_REFRESH_COUNT - 1` 就**升格**（有 region ⇒ "flashui"，
--     无 region ⇒ "full"）—— 这就是真机上 96 帧全屏黑白闪的来源。
--   桩件不照抄的话，**升格闸门根本测不出来**。
local UIManager = {
    _window_stack = {}, _refresh_func_stack = {}, _dirty = {}, tasks = {},
    _refresh_stack = {}, refresh_count = 0, refresh_counted = false,
    FULL_REFRESH_COUNT = 6, currently_scrolling = false,
}
UIManager.__index = UIManager

function UIManager:show(widget, ...)
    local before = #self._window_stack
    self._window_stack[before + 1] = { widget = widget }
    self._dirty[widget] = "all"
    return before + 1
end

function UIManager:close(widget, ...)
    for i = #self._window_stack, 1, -1 do
        if self._window_stack[i].widget == widget then
            table.remove(self._window_stack, i)
            break
        end
    end
    self._dirty[widget] = nil
    for _, w in ipairs(self._window_stack) do self._dirty[w.widget] = "all" end
    return true
end

-- 照抄 KOReader 真逻辑（uimanager.lua:581-640）：
--   * `widget == "all"` ⇒ 把窗口栈里**所有** widget 标脏
--   * `refreshtype` 是**函数** ⇒ 进 `_refresh_func_stack`（在 `_repaint` 末尾执行）
--   * `refreshtype` 是**字符串** ⇒ 直接 `_refresh(...)`（立即入队）
function UIManager:setDirty(widget, refreshtype, refreshregion, refreshdither)
    if widget then
        if widget == "all" then
            for _, window in ipairs(self._window_stack) do
                self._dirty[window.widget] = true
            end
        end
    end
    if type(refreshtype) == "function" then
        table.insert(self._refresh_func_stack, refreshtype)
    elseif refreshtype then
        self:_refresh(refreshtype, refreshregion, refreshdither)
    end
end

function UIManager:scheduleIn(delay, fn, ...)
    table.insert(self.tasks, { delay = delay, fn = fn, args = { ... } })
end

-- KOReader 真逻辑的等价实现（见文件头说明）
function UIManager:_refresh(mode, region, dither)
    if not mode then return end
    if self.currently_scrolling then mode = "fast" end
    if not region and mode == "full" then self.refresh_count = 0 end
    if mode == "partial" and self.FULL_REFRESH_COUNT > 0 and not self.refresh_counted then
        self.refresh_count = (self.refresh_count + 1) % self.FULL_REFRESH_COUNT
        if self.refresh_count == self.FULL_REFRESH_COUNT - 1 then
            if region then mode = "flashui" else mode = "full" end
        end
        self.refresh_counted = true
    end
    region = region or Geom:new{ x = 0, y = 0, w = 1404, h = 1872 }
    table.insert(self._refresh_stack, { mode = mode, region = region, dither = dither })
end

-- 每个输入事件都会走这里（uimanager.lua:1541）⇒ 补丁拿它当「用户在操作」的信号
function UIManager:handleInputEvent(input_event)
    self._input_events = (self._input_events or 0) + 1
end

-- 取出并清空刷新栈（模拟 _repaint 消费 _refresh_func_stack）
--
-- ⚠️ v9.3：这里**必须真的走一遍 `self:_refresh(mode, region)`** ——
--    KOReader 的 `setDirty(nil, 函数)` 只是在 `_repaint` 末尾把函数调掉，
--    拿到的 mode/region 再交给 `_refresh`。
--    不走这一步 ⇒ 补丁的「交互期降级」与「polish 认帧」都测不到。
function UIManager:drain_refreshes()
    local out = {}
    for _, f in ipairs(self._refresh_func_stack) do
        local mode, region = f()
        self:_refresh(mode, region)
        local st = self._refresh_stack
        local e = st[#st]
        out[#out + 1] = { mode = (e and e.mode) or mode,
                           region = (e and e.region) or region }
        self._refresh_stack = {}     -- 消费掉（模拟 _repaint 把栈清空）
    end
    self._refresh_func_stack = {}
    return out
end

-- 取出并清空**已入队**的刷新（模拟 _repaint 消费 _refresh_stack）
function UIManager:drain_stack()
    local out = self._refresh_stack
    self._refresh_stack = {}
    return out
end

-- v9.6：补丁 hook 了 `_repaint`（在 KOReader 那一帧之后**补一帧清墨**）
-- ⇒ 桩件必须真的提供 `_repaint`，否则那半条路径测不到。
--
-- 照 KOReader 真逻辑（uimanager.lua:1220-1326）的顺序：
--   ① 先消费 `_refresh_func_stack`（setDirty 传函数时进这里）
--   ② 再消费 `_refresh_stack`（真正入队的刷新）
function UIManager:_repaint()
    -- KOReader 里 widget 往往是在**被画的时候**才把自己的尺寸算出来
    -- （真机账本：触摸菜单 show 的那一刻 `dimen=?`，画完第一帧才有 `1263x545`）。
    -- ⇒ 桩件在这里补上这一步：`mock_dimen` 是「画的时候才算出来的 dimen」。
    for _, win in ipairs(self._window_stack) do
        local w = win.widget
        if w and not w.dimen and w.mock_dimen then
            w.dimen = Geom:new{ x = w.mock_dimen.x, y = w.mock_dimen.y,
                                w = w.mock_dimen.w, h = w.mock_dimen.h }
        end
    end
    local out = {}
    for _, f in ipairs(self._refresh_func_stack) do
        local mode, region = f()
        if mode then out[#out + 1] = { mode = mode, region = region } end
    end
    self._refresh_func_stack = {}
    for _, e in ipairs(self._refresh_stack) do
        out[#out + 1] = { mode = e.mode, region = e.region }
    end
    self._refresh_stack = {}
    return out
end

-- ------------------------------------------------------------ 桩件：几何 / 设备
local Geom2 = nil   -- （Geom 已在上方定义；这里只是留个标记）

package.loaded["ui/uimanager"] = UIManager
package.loaded["ui/geometry"] = Geom
package.loaded["device"] = Device
-- 设备上 `struct timeval` 由 KOReader 的 ffi/posix_h 声明；Mac 上没有 ⇒ 补一个
pcall(function()
    ffi.cdef[[ struct timeval { long tv_sec; long tv_usec; }; ]]
end)
package.loaded["ffi/posix_h"] = true
package.loaded["ffi/loadlib"] = true

-- ------------------------------------------------------------ 加载补丁
--
-- ⚠️ 补丁把日志写在 `/user/...`（设备上的路径），Mac 上写不进去 ⇒
--   加载失败时**看不到原因**（补丁把错误吞进日志文件了）。
-- ⇒ 这里把源码里的 `/user/` 全换成临时目录：既能看错误，
--   也能顺手断言账本里写了什么。
--
-- ⚠️ `/proc/uptime` 也换成临时文件：补丁的「交互期」判据靠它，
--   而 Mac 上没有 /proc ⇒ 不换的话**永远测不到「忙 ⇒ 推迟」那条**。
local TMP = os.getenv("TMPDIR") or "/tmp"
TMP = TMP:gsub("/$", "") .. "/r7s_patch_test"
os.execute("rm -rf '" .. TMP .. "' && mkdir -p '" .. TMP .. "'")

-- 假的开机秒数（单调时钟）：测试里可以精确推进
local fake_uptime = 1000.0
local function write_uptime(t)
    local f = io.open(TMP .. "/uptime", "w")
    if f then f:write(string.format("%.2f %.2f\n", t, t * 3.0)); f:close() end
end
local function advance(dt)
    fake_uptime = fake_uptime + dt
    write_uptime(fake_uptime)
end
write_uptime(fake_uptime)

local src = io.open(PATCH, "r"):read("*a")
src = src:gsub("/user/", TMP .. "/")
src = src:gsub("/proc/uptime", TMP .. "/uptime")
local chunk, lerr = load(src, "@patch")
if not chunk then
    print("补丁加载失败（语法/编译）: " .. tostring(lerr))
    os.exit(1)
end
local ok, err = pcall(chunk)
if not ok then
    print("补丁运行失败: " .. tostring(err))
    os.exit(1)
end
-- 补丁自己吞掉了加载错误（写在日志里）⇒ 检查一下
local errlog = io.open(TMP .. "/r7s_fs_refresh.log", "r")
if errlog then
    local content = errlog:read("*a")
    errlog:close()
    if content and content:match("install error") then
        print("补丁内部报错:\n" .. content)
        os.exit(1)
    end
end
print("补丁加载 OK（日志目录 " .. TMP .. "）")

-- ==================================================================== v10 场景
--
-- == 分层原则（2026-11-01 用户定的）==
--   * **补丁层**：只做「快照 / 还原 / 探针 / 仪表」，**不再碰刷新路径**。
--   * **端口层**：唯一决定「用哪个物理波形」
--     （配方在 `tools/r7s_port_logic_test.lua` 里测）。
--
-- == 下面每一条断言，都是「v9.x 把上游刷新逻辑改坏了」的反面 ==
--   v9.x 做过、v10 全部撤销的事：
--     ① 把上游显式请求的 `flashui`/`full` **降级**成不闪的 `ui`；
--     ② 把 `FULL_REFRESH_COUNT` **置 0**（掐断上游自己的防鬼影升格）；
--     ③ **缩区域 / 拆块 / 抑制帧**（改的是上游「刷什么」）；
--     ④ **自己插帧**（polish / 清墨帧）；
--     ⑤ **降级成不闪的局部刷新** ⇒ 局部刷不掉黑 ⇒ 残影的根源。

print("\n[1] 上游显式请求的 flashui / full ⇒ **原样转发**（v9.x 会降级成 ui）")
UIManager._refresh_stack = {}
UIManager:_refresh("flashui", Geom:new{ x = 0, y = 0, w = 1404, h = 1438 })
local e = UIManager._refresh_stack[#UIManager._refresh_stack]
check("flashui 没被降级", e and e.mode == "flashui", e and e.mode or "none")
UIManager._refresh_stack = {}
UIManager:_refresh("full")
e = UIManager._refresh_stack[#UIManager._refresh_stack]
check("full 没被降级", e and e.mode == "full", e and e.mode or "none")

print("\n[2] `FULL_REFRESH_COUNT` **不被置 0** ⇒ 上游自己的升格机制保持有效")
check("FULL_REFRESH_COUNT 仍是 6", UIManager.FULL_REFRESH_COUNT == 6,
    tostring(UIManager.FULL_REFRESH_COUNT))
UIManager._refresh_stack = {}
UIManager.refresh_count = 0
local promoted = nil
for _ = 1, 6 do
    UIManager.refresh_counted = false          -- 桩件里这个标志只生效一次
    UIManager:_refresh("partial", Geom:new{ x = 0, y = 0, w = 100, h = 100 })
    local last = UIManager._refresh_stack[#UIManager._refresh_stack]
    if last and (last.mode == "flashui" or last.mode == "full") then
        promoted = last.mode
    end
end
check("上游的「每 N 次 partial 升格整屏」**仍然发生**", promoted ~= nil,
    tostring(promoted))

print("\n[3] 补丁**不抑制帧**：上游请求几笔就入队几笔")
UIManager._refresh_stack = {}
for _ = 1, 3 do
    UIManager:_refresh("partial", Geom:new{ x = 0, y = 0, w = 100, h = 100 })
end
check("3 次请求 ⇒ 3 笔入队", #UIManager._refresh_stack == 3, #UIManager._refresh_stack)

print("\n[4] show ⇒ 拍快照（账本里出现 snapshot）")
for i = 0, fake_bb.stride * fake_bb.h - 1 do fake_bb.data[i] = 255 end
local UI_X, UI_Y, UI_W, UI_H = 100, 100, 640, 160
local widget = { name = "TestWidget", dimen = Geom:new{ x = UI_X, y = UI_Y, w = UI_W, h = UI_H } }
UIManager:show(widget)
local function readable_log()
    local f = io.open(TMP .. "/r7s_fs_refresh.log", "r")
    if not f then return "" end
    local s = f:read("*a")
    f:close()
    return s or ""
end
check("账本里有 snapshot 记录", readable_log():match("action=snapshot") ~= nil)

print("\n[5] close ⇒ 缓冲被还原 + 请求**一次**普通刷新（区域 = widget.dimen）")
-- 缓冲是带旋转的（rotation 3）⇒ 画到缓冲里的位置要按转置换算：
--     memory = (UI_y, 1404 − (UI_x + UI_w), UI_h, UI_w)
local MEM_X = UI_Y
local MEM_Y = 1404 - (UI_X + UI_W)
fake_bb:paintRect(MEM_X, MEM_Y, UI_H, UI_W, 0)
UIManager:close(widget)
local black = 0
for yy = MEM_Y, MEM_Y + UI_W - 1 do
    for xx = MEM_X, MEM_X + UI_H - 1 do
        if fake_bb.data[yy * fake_bb.stride + xx] ~= 255 then black = black + 1 end
    end
end
check("缓冲里黑块已被还原", black == 0, "残留 " .. black .. " 字节")
local rs = UIManager:drain_refreshes()
check("close 后有刷新请求", #rs >= 1, "#" .. #rs)
local req = rs[#rs]
check("刷新模式是普通 ui（不是 flashui）", req.mode == "ui", tostring(req.mode))
check("刷新区域 = widget.dimen (100,100,640,160)",
    req.region and req.region.x == UI_X and req.region.y == UI_Y and
    req.region.w == UI_W and req.region.h == UI_H,
    req.region and string.format("%d,%d,%d,%d", req.region.x, req.region.y,
        req.region.w, req.region.h) or "nil")

print("\n[6] 补丁**不自己插帧**（不调用 refresh*Imp；那是端口层的事）")
-- 上面这一轮 show/close 里，补丁只发了一次 `setDirty`（进 _refresh_func_stack），
-- 没有直接碰屏幕 ⇒ screen_calls 里不该出现任何 refresh*Imp 调用。
local direct = 0
for _, c in ipairs(screen_calls) do
    if c.kind == "a2" or c.kind == "gc16" or c.kind == "ui" then direct = direct + 1 end
end
check("补丁没有直接调用 refresh*Imp", direct == 0, "direct=" .. direct)

print("\n[7] 探针命令在补丁里存在且**不炸**（probe / probeend）")
local cmd_file = TMP .. "/r7s_dbg_cmd"
-- 找补丁排的轮询任务（它负责读命令文件）
local poll = nil
for _, t in ipairs(UIManager.tasks) do
    -- 补丁用 `scheduleIn(1.0, poll_dbg, UIManager)` 排命令轮询
    if t.fn and t.delay == 1.0 then poll = t end
end
check("补丁排了命令轮询任务", poll ~= nil)
if poll then
    local f = io.open(cmd_file, "w")
    if f then f:write("probe\n"); f:close() end
    poll.fn(unpack(poll.args))
    local lg = readable_log()
    check("probe 执行完成", lg:match("probe done") ~= nil,
        lg:match("probe[^ ]*") or "no log")
    check("probe 摆出了 4 条带", lg:match("probe done: 4 bands") ~= nil)
    local f2 = io.open(cmd_file, "w")
    if f2 then f2:write("probeend\n"); f2:close() end
    poll.fn(unpack(poll.args))
    check("probeend 还原成功", readable_log():match("probe restored") ~= nil)
end

print("")
if failures == 0 then
    print("ALL OK")
    os.exit(0)
else
    print(string.format("%d 项失败", failures))
    os.exit(1)
end
