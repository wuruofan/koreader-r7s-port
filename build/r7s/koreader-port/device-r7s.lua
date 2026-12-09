--[[--
R7s (国文 7.8" sunxi e-reader) device abstraction.

The panel is a sunxi disp2 + EINK stack (kernel 4.9.56 sun8i), architecturally
the same family as Kobo's sunxi boards, so we reuse KOReader's existing
ffi/framebuffer_sunxi + ffi/framebuffer_ion backends.

Hardware facts verified on-device:
  - /sys/class/graphics/fb0: 1872x1404 visible, 32bpp raw, double-buffered
  - touchscreen: /dev/input/event3 (goodix-ts, ABS multitouch)
  - power key  : /dev/input/event0 (pmu1736-powerkey)
  - gpio keys  : /dev/input/event2 (mygpio-keys)
--]]

local Generic = require("device/generic/device")
local logger = require("logger")

local ffi = require("ffi")
local C = ffi.C
require("ffi/linux_fb_h")

--[[-- Touch remap.

The digitizer is mounted with the panel: goodix-ts reports
ABS_MT_POSITION_X 0..1872 / ABS_MT_POSITION_Y 0..1404, i.e. in the panel's
landscape canvas coordinates. The UI's logical canvas is portrait 1404x1872,
and the buffer holds the page turned 90 deg CW, so a logical point (px, py)
sits at canvas (bx = 1871 - py, by = px). Taking the digitizer's axes as the
canvas axes gives

    px = raw_y
    py = 1871 - raw_x

The event hook runs before Input:handleTouchEv accumulates MT-A slots, so the
remap has to swap the *codes* rather than two x/y fields.

Side: the sign of the long axis is the one thing not measured yet (it needs one
physical tap); flip `1871 - raw_x` to `raw_x` if taps land vertically mirrored.

Landscape: the remap above is only the portrait case. The logical canvas turns
with the blitbuffer (ffi/framebuffer_sunxi.lua's setRotationMode), while the
digitizer always reports panel canvas coordinates -- so the hook has to follow
the *current bb rotation*, or a rotation leaves every tap off by 90 deg. The
four cases below are the same mapping expressed for each bb turn:
    bb 3 (portrait upright) px = 1403 - raw_y, py = raw_x
    bb 0 (landscape) px = raw_x,       py = raw_y
    bb 1 (portrait, 180 off) px = raw_y,       py = 1871 - raw_x
    bb 2 (landscape flipped) px = 1871 - raw_x, py = 1403 - raw_y

Which portrait turn is "upright" is settled by the vendor's shutdown picture,
not by convention: /home/close.bmp is drawn text-upright at 1404x1872, and the
UI has to agree with it. That is bb 3 here; bb 1 came out 180 deg off on the
panel (2026-10-19, both the direction and this bb 3 branch's taps verified).

NOTE: these are exact inverses of blitbuffer:getPhysicalCoordinates (verified
point by point for all four turns), i.e. this hook alone already delivers
logical UI coordinates. That is why Device:init overrides getTouchRotation --
otherwise GestureDetector:adjustGesCoordinate would rotate them a second time.
--]]
local ABS_MT_POSITION_X = 53
local ABS_MT_POSITION_Y = 54
local ABS_MT_TRACKING_ID = 57
local BTN_TOUCH = 330          -- EV_KEY; evtype 1
local EV_ABS = 3
local EV_KEY = 1
local KEY_POWER = 116        -- KEY_POWER (pmu1736-powerkey)
local EV_MSC = 4               -- void 分支（input.lua:1699），用作"吞掉事件"的改写目标
-- ⚠️ 触摸事件码（EV_SYN / SYN_MT_REPORT / ABS_MT_TOUCH_MAJOR …）与「伪双指过滤」
--    都在 `device/r7s/touch_filter` 里 ⇒ 别在这里再抄一份（两处会分叉）。

-- Panel canvas size; the digitizer reports inside this box regardless of the
-- UI rotation, so it is also the clamp used by the mirrored branches.
local CANVAS_W, CANVAS_H = 1872, 1404

-- Set in Device:init. The touch remap must read the live bb rotation, but the
-- hook is defined before the device table exists.
local r7s_screen

--[[-- Release is expressed as BTN_TOUCH=0; ABS_MT_TRACKING_ID is never used for it.

Two things had to be measured to get here, and both contradicted the obvious
reading of the source.

1) The event codes on this firmware are NOT the upstream Linux values. KOReader's
   ffi/linux_input_h.lua declares

       ABS_MT_TOUCH_MAJOR = 48   ABS_MT_WIDTH_MAJOR = 50
       ABS_MT_TRACKING_ID = 57   ABS_MT_PRESSURE   = 58

   while upstream linux/input-event-codes.h has TRACKING_ID = 48 and TOUCH_MAJOR
   = 49. So a capture "read by eye" is mislabelled by KOReader's own map: the
   `3 48 156` line is TOUCH_MAJOR, not a tracking id, and `3 57 0` is TRACKING_ID.
   (Confirmed by running KOReader with Dbg.is_on and comparing its own labels
   against the raw evdump capture of the same tap.)

2) TRACKING_ID here is *always 0* -- never allocated on press, never -1 on lift.
   So there is nothing for handleTouchEv (input.lua:1065) to notice, and every tap
   reads as "finger still down": taps degrade into long presses, which is exactly
   the link-selection the user saw.

The lift therefore has to be synthesised: on BTN_TOUCH=0, present an
ABS_MT_TRACKING_ID=-1. The event *type* must be rewritten too, not just code and
value -- Input:waitEvent reads event.type *after* the adjust hook
(input.lua:1684-1691) and routes on it, so a lift left as EV_KEY is handled by
handleKeyBoardEv and dropped as an unknown key. That was the first attempt here,
and it changed nothing on the panel despite looking correct.

⚠️ 这段「抬起合成」**现在住在 `device/r7s/touch_filter` 里**（和伪双指回写是同一件事：
把原始 MT 流整平成 KOReader 认得的单点流）。别在这里再写一遍 —— 两处会分叉，
而且**漏掉抬起合成 = 整块屏点不动**（框架永远收不到「手指离开」）。
--]]
--[[-- 伪双指过滤（2026-11-11 真机取证 ⇒ 必须有）
--
-- 这块屏是单点触控，但驱动偶尔会报出第二个触点（全日志 30 次按压里只中过 1 次，
-- 正是用户报「点了没反应」的那一次）。
--
-- ⚠️ 机理要写对：本机走的是 **`handleTouchEv`**（`input.lua:1040`），
-- **不是** `handleTouchEvSnow` —— `snow_protocol` 只有 kindle/kobo 会打开
-- （`input.lua:712` 那条分支因此**不生效**）。而 `handleTouchEv` 把**所有坐标写进
-- 同一个 slot** ⇒ 两个触点的坐标互相覆盖 ⇒ 位置每帧来回跳 1118 px
-- ⇒ 手势检测器判成 pan ⇒ **点击永远不生效**。
--
-- 过滤逻辑放在 `device/r7s/touch_filter` 里（**纯逻辑、零依赖**）：
-- 那样才能在装机前用真机抓到的真实事件流跑单测
-- （`tools/r7s_touch_filter_test.lua`）—— 写错这个过滤器的后果是「整块屏不可点」。
-- 完整背景（原始事件流、时序、为什么只在单点屏上出现）见那个模块的头注释。
--]]
local r7s_touch_filter = require("device/r7s/touch_filter")
local r7s_touch_state = r7s_touch_filter.new()

local function r7sTouchAdjust(_, ev)
    local verdict = r7s_touch_filter.filter(r7s_touch_state, ev)
    if verdict == "extra-slot" then
        logger.dbg("r7sTouchAdjust: dropped extra touch slot (single-touch panel)")
    end
    if ev.type ~= EV_ABS then return end
    local rot = r7s_screen and r7s_screen.bb:getRotation() or 1
    if rot == 1 then
        -- portrait: swap the axes and mirror the long one
        if ev.code == ABS_MT_POSITION_X then
            ev.code = ABS_MT_POSITION_Y
            ev.value = (CANVAS_W - 1) - ev.value
        elseif ev.code == ABS_MT_POSITION_Y then
            ev.code = ABS_MT_POSITION_X
        end
    elseif rot == 3 then
        -- portrait upside down
        if ev.code == ABS_MT_POSITION_X then
            ev.code = ABS_MT_POSITION_Y
        elseif ev.code == ABS_MT_POSITION_Y then
            ev.code = ABS_MT_POSITION_X
            ev.value = (CANVAS_H - 1) - ev.value
        end
    elseif rot == 2 then
        -- landscape, flipped against the panel
        if ev.code == ABS_MT_POSITION_X then
            ev.value = (CANVAS_W - 1) - ev.value
        elseif ev.code == ABS_MT_POSITION_Y then
            ev.value = (CANVAS_H - 1) - ev.value
        end
    end
    -- rot == 0: landscape as reported, nothing to remap
end

--[[ 活动戳（2026-11-02，为「拔电 + 空闲 ⇒ 自动休眠」提供"有人在用"的判据）

**为什么不能拿 ko-watch 的心跳当空闲判据**：`/tmp/r7s_ko_beat` 每轮主循环都推进
（≈2 s 一拍）⇒ 它只证明 **KOReader 还活着**，不区分「有人正在读」和「没人碰它」
⇒ 拿它当空闲判据，会把「读了半小时没翻页」误判成空闲 ⇒ **正在使用时被挂起**。

**判据从哪来**：**所有输入事件都过 `registerEventAdjustHook`**（触摸 / 侧键 / 电源键都在内）
⇒ 在这里盖一个「最近一次有人操作」的戳最省事。
⚠️ 而且这样**不需要额外打开任何 evdev 节点** ⇒ 不违反「输入节点不留读进程」那条硬规矩
（2026-10-29 踩过：残留读进程会抢走 event3）。

**写哪**：只写 `/tmp`（tmpfs）—— `/user` 是正在变坏的 SD 卡（dmesg 累计上百次
`sunxi-mmc sdc1 ... RTO`），一次 `io.open/write/close` 追加日志要 ≈1 s（卡在 RTO 重试）
且**同步阻塞 UI 线程** ⇒ 活动戳每 10 s 最多写一次、只写 tmpfs，绝不写卡。

**时钟**：写 `/proc/uptime` 的秒数（BOOTTIME，**含挂起期间**）⇒ 与守护脚本的判据同源；
若改用墙钟，跨挂起就会算出负的"空闲时长"。

**节流**：`ACTIVITY_THROTTLE_S` 秒内只写一次（连续滑动时每个事件都写没必要）。
]]

local ACTIVITY_FILE = "/tmp/r7s_last_activity"
-- 最近一次**非电源键**输入的时刻（单调时钟；见 r7sActivityStamp 里的说明）。
local r7s_last_input_at = 0

-- 运行时拿 UIManager 模块（端口里**没有**全局 UIManager，见 G14）。
-- 缓存住，避免每次输入都重新 require。
local r7s_uimgr_module = nil
local function r7s_uimanager()
    if not r7s_uimgr_module then
        local ok, m = pcall(require, "ui/uimanager")
        r7s_uimgr_module = ok and m or nil
    end
    return r7s_uimgr_module
end
-- ============================================================================
-- 「用户离开」信号（2026-11-03）
--
-- 设计：docs/06-koreader-port/2026-11-03-lockscreen-screensaver-and-user-away-signal-spec.md
--
-- **为什么需要它**：微信读书插件的 `read_report` 每 30 s 固定上报一次时长，
-- 「书开着没人看」也会计 ⇒ 2026-11-02 那天 3h14m 里真读只有 3m19s。
-- 插件**自带**一道闸门（`read_report.lua:377` 的 `on_suspend` → `suspended=true`），
-- 只要我们广播一次 `"Suspend"` 就会生效 ⇒ **不需要改插件一个字节**。
--
-- **为什么我们自己能广播**：框架的 `Event:new("Suspend")` ⇒ `handler="onSuspend"`
-- ⇒ `EventListener:handleEvent`（`eventlistener.lua:34`）按名字找方法 ⇒
-- 插件实例是 ReaderUI 的子 widget（`readerui.lua:94-104` 的 `registerModule`
-- 把它 `table.insert` 进 widget 树）⇒ 广播会被 `propagateEvent` 递到它。
--
-- ⚠️ **安全边界**（SPEC I1/I2/I3）：
--   · 我们**只广播事件**，绝不调 `Device:suspend()` / `_beforeSuspend()`
--     （那里面是 disableWifi + 真挂起 ⇒ 断 telnet）
--   · 广播 `"Suspend"` 不会关 wifi：`hasWifiManager = no` ⇒
--     `NetworkListener:onSuspend` 里的 `disableWifi()` 进不去
--   · 绝不改 `canSuspend`（改 true 会让 AutoSuspend 复活并引向真挂起）
-- ============================================================================

-- 用户是否在场（true=在场）。离开 ⇒ 已广播过 "Suspend"；在场 ⇒ 已广播过 "Resume"。
local r7s_user_present = true

-- ⭐ **「唤醒后输入隔离窗」已在 2026-11-22 撤掉**（原 5 s 时间窗）。
--
-- == 为什么撤（不是调短，是整个删掉）==
--   原窗口要防的是「恢复瞬间驱动补发的电源键**伪事件**」——
--   而 **2026-11-22 回查原始日志后，这个前提被证伪**：
--   * 11-21 10:01:12 那次 `code:116 value:1` → 36 ms 后 `value:0`
--     （端口日志记成 `松手（按住 0 ms）`）**确实存在**，
--     **但它的内核唤醒源是 `0x10000` DESCEND —— 真人按键的源**
--     ⇒ **它不是驱动补发，就是用户按的那一下**，只是被驱动恢复时压缩成 0 ms 按住时长。
--   ⇒ **原窗口吞掉的是用户的真实按键**：11-22 16:58 实测连按 6 下，
--     前 5 下全被窗口吞掉（第 6 下在唤醒后 6.08 s 才过窗）⇒ 体感「按好几下才解锁」。
--   ⇒ 而窗口真正要护的「**RTC 闹钟唤醒 = 仍锁着**」（SPEC 第 40 条）
--     **根本不产生任何按键事件** ⇒ 删掉窗口，那条不变量**照样成立**。
--
-- == 现在的语义（与原厂一致）==
--   * **人按电源键唤醒 ⇒ 一次即解锁**（原厂也是按一下）。
--   * **闹钟 / 幽灵唤醒（无任何输入事件）⇒ 醒来仍然锁着**（强制上锁照旧）。
--
-- == 为什么不能靠「调短窗口」==
--   用户的**唤醒那一下**与 resume **同一毫秒**到达（实测 16:58:19.04）⇒
--   **任何大于 0 的窗口都会吞掉它** ⇒ 要「按一下」就必须**不吞**。
--   （业内做法见 `docs/handoff/2026-11-22-self-wake-phantom-and-quarantine-window-swallow.md` §7：
--   Android/Windows 是「消费掉那一个事件」，Linux 输入栈按**事件时间戳**判陈旧，
--   **没有一处是「屏蔽一段时间内的所有输入」**。）
--
-- == 遗留风险（靠日志盯）==
--   ⚠ 厂商的 **24 h 闹钟唤醒在 KOReader 模式下从未被观测过** ⇒
--   若它也会发一个电源键事件，设备会自己解锁。
--   ⇒ 为此保留 `r7s_last_resume_at`：解锁时若紧跟在一次 resume 之后，
--   **打一条醒目的日志** ⇒ 下一轮 24 h 档跑完就能判定。
local r7s_last_resume_at = 0

-- 「深睡保持闸门」的撤销函数（**前置声明**）。
--   为什么前置：Lua 里 `local function` **不是**提前可见的 ——
--   而 `r7s_set_user_present`（下面）要用它，而它的实现放在文件后半段
--   （「深睡」那一节，和它的常量/兄弟函数放在一起才读得懂）。
--   语义：**用户真的回来了**（解锁 ⇒ present 翻成 true）⇒ 撤掉闸门
--   ⇒ guard 恢复自愈 ⇒ 网络回来（否则设备就一直处于「故意断网」状态）。
local r7s_deepsleep_hold_clear

-- 锁屏代次：解锁收尾用它与「再次上锁」互斥（SPEC I8）。
local r7s_lock_epoch = 0

-- 空闲阈值（秒）。0 = 不做空闲判定。
local R7S_IDLE_DEFAULT_SEC = 0
local R7S_IDLE_TICK_SEC = 60

-- 空闲阈值的来源文件（**普通文件** ⇒ KOReader 不会重写它 ⇒ 不会被 flushSettings 冲掉）。
-- ⚠️ **2026-11-05 从 `/tmp` 挪到 `/user`**（用户要「长期有效」）：
--    ① `/tmp` 是 tmpfs ⇒ **重启即清** ⇒ 「书开着没人看也计时长」这条目标不成立；
--    ② 也不用 KOReader 的 settings：`flushSettings` 会**整体重写**那个文件
--       ⇒ 运行中手改的那行会被冲掉 ⇒ 必须把值读进内存表（设计文档 I13）。
-- ⚠️ `/user` 是正在变坏的 SD 卡 ⇒ **每分钟读一次是白付 RTO 代价**
--    （端口自己的注释：一次 open 可能 ≈1 s）⇒ **只在第一次 tick 读一次**，
--    之后 tick 只用内存值；改值走菜单项（写文件 + 更新内存 ⇒ 立即生效）。
--    ⇒ 运行时对坏卡的 I/O：**零**（只有改阈值那一下）。
local R7S_IDLE_FILE = "/user/r7s_idle_seconds"

--- 阈值缓存。`nil` = 还没读过（第一次 tick 读一次 ⇒ 之后不再动那张坏卡）。
local r7s_idle_threshold = nil

--- 读持久阈值文件。缺/空/非法/超范围 ⇒ 0（= 关闭）。
local function r7s_idle_read_persistent()
    local ok, v = pcall(function()
        local f = io.open(R7S_IDLE_FILE, "r")
        if not f then return nil end
        local txt = f:read("*all") or ""
        f:close()
        return tonumber((txt:gsub("%s+", "")))
    end)
    if ok and v and v >= 0 and v <= 86400 then return math.floor(v) end
    return R7S_IDLE_DEFAULT_SEC
end

--- 广播一次「用户状态」事件，并立刻读回插件自己的状态标志当证据（SPEC §9.1）。
--- @treturn boolean ok
local function r7s_broadcast_user_state(ev_name)
    -- ⚠️ 用运行时 require 拿 UIManager（单例），**不用** `Device.r7s_uimgr`：
    --    本函数是模块级的，早于 `local Device = ...`（`:291`）⇒ 取不到 `Device`。
    local uimgr = r7s_uimanager()
    if not uimgr then
        logger.warn("r7s: 没有 uimgr，广播", ev_name, "跳过")
        return false
    end
    local ok, err = pcall(function()
        local Event = require("ui/event")
        uimgr:broadcastEvent(Event:new(ev_name))
    end)
    if not ok then
        logger.warn("r7s: 广播", ev_name, "失败：", tostring(err))
        return false
    end
    -- 读回插件自己的字段：**逐层判空 + 整体 pcall**（G3）
    -- （`ui.weread` 存在 ≠ `read_report` 存在；任何一层缺失都只是「读不到」）
    -- ⚠️ **只用 `package.loaded` 查，绝不 require**：
    --    `apps/filemanager/filemanager` 在**阅读态根本没被加载**
    --    ⇒ require 会把整个文件管理器（menu / booklist）现装一遍，
    --    而这正好落在「按电源键 → 锁屏」这条路径上。
    --    `apps/reader/readerui` 同理。
    local ok2, suspended, state = pcall(function()
        local ui = (package.loaded["apps/reader/readerui"] or {}).instance
                or (package.loaded["apps/filemanager/filemanager"] or {}).instance
        if not ui then return nil end
        local plugin = ui.weread              -- registerModule 挂在 ui[name]
        if not plugin then return nil end
        local rr = plugin.read_report
        if not rr then return nil end
        return rr.suspended, rr.state
    end)
    -- ⚠️ pcall 失败时 `suspended` 拿到的是**错误字符串** ⇒ 不加标记的话
    --    日志会打成「插件 suspended=<错误文本>」，V1 一眼看过去像「状态不对」。
    --    ⇒ 失败时补一个「（读回抛错）」标记。
    logger.info("r7s: 广播", ev_name, "⇒ 插件 suspended=",
        tostring(suspended), "state=", tostring(state),
        ok2 and "" or "（读回抛错）")
    -- ⚠️⚠️ **必须立刻 flush stdout**（2026-11-03 订正）：
    --    KOReader 的 logger 最后一行就是 `return io.write(...)`（`logger.lua:87`），
    --    **全仓没有任何 `io.stdout:flush()`** ⇒ stdout 重定向到 `/tmp/ko.out` 时
    --    是 4 KB **块缓冲** ⇒ 启动那批日志刷得出去，后面这一两行
    --    `r7s: 广播 …` 却**一直躺在缓冲里**
    --    ⇒ 按完电源键立刻 grep `/tmp/ko.out` **什么都没有**
    --    ⇒ 看起来像「广播没发生」（**假失败**）。
    --    只在状态翻转时执行 ⇒ 代价可忽略。
    pcall(function() io.stdout:flush() end)
    return true
end

--- 本端口的**唯一单调时钟源**：`/proc/uptime` 的整秒（CLOCK_BOOTTIME，含挂起时间）。
---
--- ⚠️⚠️ **2026-11-04 订正：绝不能用 `UIManager:getElapsedTimeSinceBoot()`** ——
---   它返回 `self._now`，而 `self._now = time.now()` = `time.monotonic_coarse()`
---   = **微秒定点数**（`tv_sec * 1e6`，`ui/time.lua:96,252-259`）⇒
---   **拿它跟「秒级阈值」比是量纲错 10⁶ 倍** ⇒ 空闲判定必然误触发。
---   而且 `_now` 是**UI 帧缓存值**（KOReader 自己的注释：「不保证新鲜、粒度=一帧」），
---   不是精确时钟。
---   **真机实录（2026-11-04）**：空闲判定报「空闲 **67876000** 秒 ⇒ 判为用户离开」——
---   那个数是**微秒** ⇒ 真实值 **67.9 秒**（67876000 ÷ 10⁶），**小于** 120 秒阈值
---   ⇒ 那次判定是**误触发**。
---   旁证：同一时刻 `/proc/uptime` 口径下，最后一次**任何**输入（活动戳
---   `/tmp/r7s_last_activity`）在 137.9 秒前；最后一次**非电源键**输入
---   （= 空闲判据的时间基准）在 ≈67.9 秒前 ⇒ 两个口径互相印证。
---   ⇒ 现在**空闲计时与活动戳统一走 `/proc/uptime`**：真单调、墙钟被拨也不受影响
---   （墙钟 2017→2026 那次拨动见 SPEC §10）。
---   ⚠️ 读不到时返回 nil ⇒ 调用方必须判空（不能拿 nil 做减法）。
local function r7s_activity_now()
    local f = io.open("/proc/uptime", "r")
    if not f then return nil end
    local v = f:read("*all") or ""
    f:close()
    local n = tonumber(v:match("^(%S+)"))
    if not n then return nil end
    return math.floor(n)
end

local ACTIVITY_THROTTLE_S = 10
local activity_written_at = -99999

--- 设置「用户在场」状态并广播（成对、幂等 —— SPEC I6）。
--- ⚠️ 这是**唯一**写 `r7s_user_present` 的地方。
--- @tparam boolean present true=在场（广播 "Resume"），false=离开（广播 "Suspend"）
local function r7s_set_user_present(present)
    present = present and true or false
    if present == r7s_user_present then return end   -- 幂等：不重复广播
    r7s_user_present = present
    -- ⚠️ 回到「在场」时**必须刷新空闲计时**：
    --    解锁走的是**电源键**，而电源键按 I9 **不算输入** ⇒ 不刷新
    --    `r7s_last_input_at` ⇒ 不在这里刷新的话，下一个 tick 会因为
    --    「距上次输入太久」**立刻又判「离开」** ⇒ 用户明明在读，时长闸门却关上了
    --    （而输入钩子那条路已经自己刷过 ⇒ 这里刷的是幂等的）。
    if present then
        local up = r7s_activity_now()
        if up then r7s_last_input_at = up end
        -- ★ 2026-11-18：用户真的回来了 ⇒ **撤掉深睡保持闸门** ⇒ guard 恢复自愈 ⇒ 网络回来。
        --   为什么放这里：`r7s_set_user_present(true)` 是「用户回来」的**唯一**入口
        --   （解锁走 `r7s_lock_screen_closed` ⇒ 这里；见本文件 I6 的说明）。
        --   ⇒ 睡眠期（以及兜底闹钟醒来后的续约窗口）网络是断的；
        --     一旦人解锁 ⇒ 闸门撤掉 ⇒ 20 s 内链路回来。
        --   ⚠ 必须 pcall：这是**输入/解锁路径**上的 ⇒ 未捕获的 Lua 错误 = KOReader 进程死。
        if r7s_deepsleep_hold_clear then
            pcall(function() r7s_deepsleep_hold_clear() end)
        end
    end
    r7s_broadcast_user_state(present and "Resume" or "Suspend")
end

--- 拿 Device 实例。
---
--- 钩子的第一个参数是 **Input 实例**（`registerEventAdjustHook` 的 `hook(this, ev, params)`，
--- input.lua:422-435）⇒ `inp.device` 才是 Device（`Input:new{device = self}`，
--- generic/device.lua:285）。拿不到时退回 KOReader 的 `device` 模块（缓存，避免每次 require）。
local r7s_device_cache = nil
local function r7s_device_instance(inp)
    local dev = inp and inp.device
    if dev then return dev end
    if r7s_device_cache == nil then
        local ok, m = pcall(require, "device")
        r7s_device_cache = (ok and m) or false
    end
    return r7s_device_cache or nil
end

--- 屏幕此刻是不是**锁着**（锁屏 widget 还在窗口栈上）？
---
--- ⚠️ **2026-11-05 真机实录（这个判据是为了修它才加的）**：
---   12:49:28 按电源键锁屏 ⇒ 12:49:29 广播 "Suspend"（插件**确实**停报了）
---   ⇒ **同一秒**来了一次触摸（用户锁屏时手指还在屏上）
---   ⇒ 输入钩子把它当成「用户回来了」⇒ 又广播 "Resume"
---   ⇒ **插件在锁屏期间重新开始上报** ⇒ 12:49:29 → 12:52:17（空闲判定生效）
---   之间多报 5 次（success_count 17 → 22）≈ **多计 2.5 分钟**。
---
--- ⇒ 规则：**锁屏期间落在屏上的触摸不算「用户回来」**。
---   解锁那条路**不依赖输入钩子**：`R7sScreenSaver:onCloseWidget`
---   （先清 `Device.r7s_lock`，再调 `Device:r7s_lock_screen_closed()`）
---   → 下一 tick 广播 "Resume" ⇒ 语义不变。
---
--- ⚠️⚠️ **2026-11-05 二次订正：`_window_stack` 里放的是「窗口记录」，不是 widget 本身**
---   （`uimanager.lua:167`：`local window = {x = x or 0, y = y or 0, widget = widget}`；
---   框架自己取的时候也是 `self._window_stack[i].widget`，`:233`）
---   ⇒ **第一次实现直接拿记录去比 widget ⇒ 永远不相等 ⇒ 守卫等于没写**
---   ⇒ 2026-11-05 13:40 真机复验时**又**触发了（Suspend 后同秒 Resume）。
---   ⇒ 现在比 `win.widget`（并兼容两种形状）。
local function r7s_lock_is_up(inp)
    local dev = r7s_device_instance(inp)
    if not dev then return false end
    local w = dev.r7s_lock
    if not w then return false end
    local uimgr = dev.r7s_uimgr
    -- ⚠️ 拿不到窗口栈 ⇒ **保守当「还锁着」**：宁可停报，也不要在锁屏时开报。
    -- （锁屏 widget 存在 ⇒ `r7s_uimgr` 必然在：lock_screen() 就是用它 show 的。）
    if not (uimgr and uimgr._window_stack) then return true end
    for _, win in ipairs(uimgr._window_stack) do
        -- ⚠️ 框架放的是**窗口记录** `{x=, y=, widget=}` ⇒ 必须取 `.widget`；
        --    `or win` 是兼容另一种形状的兜底。
        local wid = win and (win.widget or win)
        if wid == w then return true end
    end
    return false
end

-- ============================================================================
-- 持久小文件（普通文件 ⇒ KOReader 不会重写 ⇒ 跨重启保留）
-- ============================================================================
--
-- 两处用到：空闲停报阈值（`/user/r7s_idle_seconds`）与锁屏样式（`/user/r7s_lock_style`）。
-- ⚠️ `/user` 是正在变坏的 SD 卡（一次 open 可能 ≈1 s）⇒
--   **只读一次进内存**（下面两个模块级缓存），别在热路径上反复读。

--- 原子写：先写 `.tmp` 再 `os.rename` ⇒ 掉卡/断电不会留下半个数字
--- （读回来会是 0 = 关闭 / 默认值）。rename 不可用时退回直写。
--- @treturn boolean ok, string|number err
local function r7s_write_atomic(path, text)
    local ok, err = pcall(function()
        local tmp = path .. ".tmp"
        local f = io.open(tmp, "w")
        if not f then error("打不开 " .. tmp) end
        f:write(text)
        f:close()
        if os.rename(tmp, path) then return end
        os.remove(tmp)
        local f2 = io.open(path, "w")
        if not f2 then error("打不开 " .. path) end
        f2:write(text)
        f2:close()
    end)
    if not ok then return false, err end
    return true
end

-- ============================================================================
-- 锁屏样式（2026-11-05）：K 图案（我们的） vs 框架屏保（书封面等）
-- ============================================================================
--
-- ⚠ 为什么会有这个开关：用户看到菜单里的「空闲停报阈值」误以为是「多少秒自动锁定」，
--   于是问「K 锁屏能不能不要、换成框架的 screensaver（上次的设计）」。
--   ⇒ 两条路**并存**，用 `/user/r7s_lock_style` 选（"k" / "framework"），
--     **K 的代码一行不删** ⇒ 随时切回去对比。
--
-- 两条路的差别（每条都核过真机代码）：
--   |            | K 图案（device/r7s/lockscreen.lua） | 框架屏保（Screensaver:show()） |
--   | 刷新       | "partial"（1-bit）⇒ **零闪**          | "full" + `Screen:clear()` ⇒ **闪** |
--   | 画面       | K 图案**叠在书页上**（PARTIAL 擦不掉正文） | **干净封面页**                |
--   | 停报       | 我们自己广播 Suspend/Resume          | 一样（框架**不**广播 Suspend）  |
--   | 可配置     | 无                                  | 框架的「Sleep screen」菜单      |
-- ⇒ 想要「干净的锁屏画面」选 framework；想要「不闪」选 k。
local R7S_LOCK_STYLE_FILE = "/user/r7s_lock_style"
local R7S_LOCK_STYLE_K = "k"
local R7S_LOCK_STYLE_FRAMEWORK = "framework"

--- 锁屏样式缓存。`nil` = 还没读过（第一次用时读一次 ⇒ 之后不再动那张坏卡）。
local r7s_lock_style_cache = nil

--- 读锁屏样式。缺/空/非法 ⇒ **"framework"**（2026-11-15 用户拍板：
--- 「不要 K 锁屏，要默认按 KOReader 的锁屏处理」⇒ 框架屏保 = KOReader 原生那套）。
--- ⚠️ 框架那条路原本有两个坑（**用来上锁的那一下按键会把自己刚建的锁屏关掉** +
---    **关闭不重画 ⇒ 留残帧**）⇒ 已由 `r7s_rebind_framework_lock` 在 widget
---    实例上修好（关闭带 `"full"` + 上锁后有一段宽限期）。
local function r7s_lock_style_read()
    local ok, v = pcall(function()
        local f = io.open(R7S_LOCK_STYLE_FILE, "r")
        if not f then return nil end
        local txt = f:read("*all") or ""
        f:close()
        return (txt:gsub("%s+", ""))
    end)
    if ok and v == R7S_LOCK_STYLE_K then return R7S_LOCK_STYLE_K end
    return R7S_LOCK_STYLE_FRAMEWORK
end

--- 当前锁屏样式（"k" / "framework"）。第一次调用会读一次持久文件。
--- ⚠️ **模块级函数**（不是 `Device:` 方法）：这一段位于 `local Device = Generic:extend{`
---    **之前**（输入钩子在它前面）⇒ 在这里写 `Device:xxx` 拿到的是**全局** Device（nil）
---    ⇒ 端口自己的注释早就警告过这个坑（`r7s_set_user_present` 也是这么处理的）。
local function r7s_lock_style_get()
    if r7s_lock_style_cache == nil then
        r7s_lock_style_cache = r7s_lock_style_read()
    end
    return r7s_lock_style_cache
end

--- 设锁屏样式：写持久文件 + 更新缓存 ⇒ **下一个上锁就生效**（不用重启 KOReader）
--- @treturn boolean ok, string|number 错误信息 或 设定值
local function r7s_lock_style_set(style)
    local v = tostring(style or ""):gsub("%s+", "")
    if v ~= R7S_LOCK_STYLE_K and v ~= R7S_LOCK_STYLE_FRAMEWORK then
        return false, "锁屏样式只能是 k 或 framework"
    end
    local ok, err = r7s_write_atomic(R7S_LOCK_STYLE_FILE, v .. "\n")
    if not ok then
        logger.warn("r7s: 写锁屏样式失败：", tostring(err))
        return false, tostring(err)
    end
    r7s_lock_style_cache = v
    logger.info("r7s: 锁屏样式已设为", v, "（下一个上锁生效，跨重启保留）")
    return true, v
end

-- ============================================================================
-- 「离开时自动上锁」开关（2026-11-05，用户拍板：**加开关，默认关**）
-- ============================================================================
--
-- 空闲判定判「用户离开」时，**顺便**把屏幕锁上 ⇒ 屏上出现锁屏画面
-- （K 图案 / 框架书封面，按当前那个**锁屏样式**开关）。
--
-- ⚠️ **默认关**（文件缺失 = 关）⇒ 现有行为一点不变（只停报、不锁屏）。
-- ⚠️ **框架给不了这个功能**：`Screensaver:show()` 只在电源键 / poweroff / reboot
--    时被调 ⇒ KOReader **没有空闲定时器** ⇒ 「闲 N 分钟自动锁」只能我们自己接。
-- ⚠️ 走的是 `Device:lock_screen()` ⇒ 与电源键上锁**共用同一套逻辑**
--    （样式、前光、Suspend 广播、I14 守卫全都一致）。
local R7S_AUTO_LOCK_FILE = "/user/r7s_auto_lock"
local R7S_AUTO_LOCK_ON = "on"
local R7S_AUTO_LOCK_OFF = "off"

--- 缓存。`nil` = 还没读过（第一次用时读一次 ⇒ 之后不再动那张坏卡）。
local r7s_auto_lock_cache = nil

local function r7s_auto_lock_read()
    local ok, v = pcall(function()
        local f = io.open(R7S_AUTO_LOCK_FILE, "r")
        if not f then return nil end
        local txt = f:read("*all") or ""
        f:close()
        return (txt:gsub("%s+", ""))
    end)
    if ok and v == R7S_AUTO_LOCK_ON then return R7S_AUTO_LOCK_ON end
    return R7S_AUTO_LOCK_OFF
end

local function r7s_auto_lock_get()
    if r7s_auto_lock_cache == nil then
        r7s_auto_lock_cache = r7s_auto_lock_read()
    end
    return r7s_auto_lock_cache
end

local function r7s_auto_lock_set(v)
    local s = tostring(v or ""):gsub("%s+", "")
    if s ~= R7S_AUTO_LOCK_ON and s ~= R7S_AUTO_LOCK_OFF then
        return false, "只能是 on 或 off"
    end
    local ok, err = r7s_write_atomic(R7S_AUTO_LOCK_FILE, s .. "\n")
    if not ok then
        logger.warn("r7s: 写自动上锁开关失败：", tostring(err))
        return false, tostring(err)
    end
    r7s_auto_lock_cache = s
    logger.info("r7s: 离开时自动上锁 =", s, "（下一个空闲判定生效，跨重启保留）")
    return true, s
end

local function r7sActivityStamp(inp, ev)
    -- ⚠️ 必须整体 pcall：这段跑在输入路径里，而端口里任何未捕获的 Lua 错误都会
    -- 杀掉 KOReader（SPEC §10 第 25 条）⇒ 引导 wrapper 交还原厂 ⇒ Qtopia 起来 ⇒
    -- `wifidevicecontroller` 回台面可能拆链（AGENTS §0.1 的风险面）。
    -- ⇒ 这里的任何异常都只该"少盖一个戳"，绝不能升级成进程死亡。
    pcall(function()
        -- ⚠️ **只读一次** `/proc/uptime`（下面两处共用）：钩子在输入路径上，
        --   每个事件读一次文件没必要。
        local up = r7s_activity_now()
        if not up then return end
        -- 「用户离开」判据（2026-11-03）：记最近一次**非电源键**输入的时刻。
        -- ⚠️ 电源键**不算**「用户回来」（SPEC I9）：空闲态按电源键会连发
        --    Resume+Suspend（上报开着时 = start→stop 抖动）。
        -- ⚠️ 时钟必须单调且**单位是秒**：用 `r7s_activity_now()`（`/proc/uptime`），
        --   **不要**用 `UIManager:getElapsedTimeSinceBoot()` ——
        --   它是 **微秒定点数**（秒 × 10⁶）且是 UI 帧缓存值（2026-11-04 真机实录：
        --   报「空闲 67876000 秒」= 真实 **67.9 秒** < 120 秒阈值 ⇒ 误触发）。
        --   （KOReader 自己比秒级阈值时会用 `time.s()` 换算，见 autoturn/autodim；
        --   我们不跟它混用，直接用 `/proc/uptime` 的整秒。）
        --   **禁用 os.time()** —— 墙钟被拨过一次（SPEC §10）。
        if not (ev.type == EV_KEY and ev.code == KEY_POWER) then
            -- ⚠⚠️ **锁屏期间的输入：一律不刷活动戳、也不置「在场」**
            --    （2026-11-15 修「待挂起被误取消（用户回来了）」）。
            --
            --    **为什么**（2026-11-14 真机实录，见
            --    `docs/handoff/2026-11-14-suspend-only-45s-wifi-not-disconnected.md` 第七节）：
            --    自动上锁之后，「待挂起」的 **60 秒二次确认窗口**里屏幕正锁着
            --    ⇒ 屏上任何触摸（**幽灵触摸**、或被判成 pan 的手势）都会走到这里
            --    ⇒ 旧实现在这里**无条件**刷 `r7s_last_input_at`
            --    ⇒ `r7s_suspend_try` 的 `last_input_at > armed_at` 成立
            --    ⇒ **待挂起被取消**（实录：21:32 与 21:38 两次误取消，
            --      而那两段窗口用户明确不在设备前 ⇒ 21:39:07 才插充电器）
            --    ⇒ 「空闲自动挂起」时灵时不灵。
            --
            --    **判据与 I14 完全同一个**（`r7s_lock_is_up` = 锁屏 widget 还在窗口栈上）
            --    ⇒ 不会出现「不广播 Resume 却刷了活动戳」这种半拉子状态。
            --
            --    ★ **用户真的回来的证据 = 解锁**，不是「碰了一下屏」：
            --      解锁走 `R7sScreenSaver:onCloseWidget` → `Device:r7s_lock_screen_closed()`
            --      → `r7s_set_user_present(true)` ⇒ 那里**顺带刷新活动戳**
            --        （present 由 false 翻成 true 时刷新，见本文件 `r7s_set_user_present`）
            --      ⇒ 解锁后下一个 tick 不会因为「距上次输入太久」**立刻又判「离开」**
            --      ⇒ 所以这里锁着的时候**什么都不改**是安全的。
            --
            --    ⚠️ 代价（知情取舍）：**用户人在设备前、但只滑屏没点**时，
            --      锁屏 widget 不会关（K 是 modal，滑屏不解锁）⇒ 活动戳保持冻结
            --      ⇒ 60 秒后仍会挂起。唤醒源有触摸 ⇒ 醒来即可，不至于失联。
            local locked = r7s_lock_is_up(inp)
            if not locked then
                r7s_last_input_at = up
                -- ⚠️⚠️ **「用户回来了」** ⇒ 状态置回「在场」并广播 "Resume"。
                --    空闲判定**只会**「置为离开」，**没有第二条路能置回来**
                --    ⇒ 不在这里置回，插件就永远停在 suspended（I6 要防的正是这个：
                --    插件一旦停在 suspended 就再也回不来 ⇒ 时长闸门永远关着）。
                --    `r7s_set_user_present` 幂等 ⇒ 只有「离开后的第一次输入」会真广播。
                --    ⚠️ 电源键**不算**「用户回来」（I9）—— 上面的条件已经把它排除了。
                r7s_set_user_present(true)
            end
        end

        -- ⚠️ **框架屏保的「点屏解锁」我们看不见**（2026-11-05）：
        --    框架的 `ScreenSaverWidget:onTap → onClose` 会**自己**把 widget 关掉
        --    （只广播 `"OutOfScreenSaver"`，而这版 KOReader **没有** Device 级事件
        --    监听器 ⇒ 我们听不到）⇒ 电源键解锁走 `unlock_screen()`（那里我们自己做
        --    收尾），但**点屏解锁**不经过它 ⇒ 必须自己发现「锁屏 widget 离开了窗口栈」。
        --    ⚠️ 输入钩子跑在事件传播**之前** ⇒ 此刻 widget 还在栈上 ⇒ 必须延后复查。
        --    ⇒ 复查只排一次（`r7s_lock_check_scheduled` 守卫）⇒ 不会每个事件都排定时器。
        local dev = r7s_device_instance(inp)
        if dev and dev.r7s_screen_off
           and dev.r7s_lock_style_now == R7S_LOCK_STYLE_FRAMEWORK
           and not dev.r7s_lock_check_scheduled then
            dev.r7s_lock_check_scheduled = true
            local uimgr = dev.r7s_uimgr
            if uimgr then
                pcall(function()
                    uimgr:scheduleIn(0.5, function()
                        -- ⚠️ 定时回调**必须整体 pcall**（`UIManager:_checkTasks`
                        --    外面没有 pcall ⇒ 抛出去 = KOReader 直接死）。
                        pcall(function()
                            dev.r7s_lock_check_scheduled = false
                            if not dev.r7s_screen_off then return end   -- 已经解锁过了
                            if not dev.r7s_lock then return end          -- 没有锁 ⇒ 没事
                            -- 还在窗口栈上 ⇒ 框架还没关（可能只是又点了一下）
                            if r7s_lock_is_up({ device = dev }) then return end
                            -- 关掉了 ⇒ 收尾（与 K 路径**同时延**：下一 tick 开前光 + 广播 Resume）
                            --
                            -- ⚠️⚠️ **2026-11-10 补：`r7s_screen_off` 也必须一起清**。
                            --    这个标志的语义是「屏幕关着 / 设备锁着」，它**只**在
                            --    `lock_screen()` 里置 true、**只**在 `unlock_screen()`
                            --    （电源键那条路）里清 nil。
                            --    ⇒ 框架屏保被**点屏**解锁时（本函数这条唯一的路），
                            --      标志会一直卡在 true ⇒
                            --      ① 下一次按电源键会走**唤醒**分支而不是上锁分支；
                            --      ② 任何以「屏幕是关的」为前提的门控都会被永久挡住
                            --         （重力旋转的 `blocked()` 第一条就是它
                            --          ⇒ 自动转屏永远不触发，2026-11-10 真机实录）。
                            --    ⇒ 与 K 路径对齐：`r7s-screensaver.lua:191-193`
                            --      （`onCloseWidget` 里两个标志一起清）。
                            dev.r7s_lock = nil
                            dev.r7s_screen_off = nil
                            dev:r7s_lock_screen_closed()
                        end)
                    end)
                end)
            end
        end

        -- 活动戳（**任何**输入都算，包括电源键）⇒ 节流写文件。
        if (up - activity_written_at) < ACTIVITY_THROTTLE_S then return end
        activity_written_at = up
        local f = io.open(ACTIVITY_FILE, "w")
        if not f then return end
        f:write(string.format("%d\n", up))
        f:close()
    end)
    return ev
end

--[[- 侧键去抖（2026-10-28，第三版）

mygpio-keys 驱动没有去抖，会在一次真实按压的**前后**各插一个假脉冲，于是
KOReader 对每次 KeyPress 都翻一页 ⇒ 一次按压翻两页。同一驱动下原厂 Qtopia
不复现 ⇒ 它在上层（QWS event filter）吞掉了重复；这里给 KOReader 补等价的一层。

**判据只能是「脉宽」，不能是「间隔」。** 这是本条唯一的关键点，2026-10-28
连踩两次（down→down 锚点、up→down 锚点，都错了）。

真机 keytrace 实测（两次会话、两个 trace 共 15 个按压簇，原始件
`artifacts/logs/r7s-keytrace-2026-10-28.txt`）：每个物理按压 = 一个簇，
簇里**恰好一个长脉冲（真按压）+ 0~2 个短脉冲（抖动）**，短脉冲可以在长脉冲
**之前**也可以在**之后**：

    簇3: down 41.5ms | down 255.0ms(真) | down 5.0ms
    簇9: down 18.2ms | down 166.7ms(真)
    簇13: down 267.9ms(真) | down 52.2ms

  * 脉宽：真按压 124.5 .. 484.9 ms，抖动 5.0 .. 52.2 ms
    ⇒ 中间 **53 ~ 124 ms 是空的** ⇒ 阈值放 80 ms，两侧各留 1.5 倍余量。
  * 间隔（up→down）**分不开**：抖动在长脉冲之后的间隔是 0.3 ~ 23.3 ms，
    而「抖动在长脉冲之前」时真按压的间隔是 1.1 ~ 75.1 ms —— **两段区间重叠**，
    任何间隔阈值都会误伤真按压（第二版就是这么把 255 ms / 167 ms 的真按压
    吞掉的，用户表现为「按下没反应」）。

做法：**在松手沿按「脉宽」判定**（唯一无竞态的判据）：
  ① 按下沿不交给 KOReader，先扣住（记下按下时刻）；
  ② 松手沿算脉宽：< 80 ms ⇒ 抖动 ⇒ 整个脉冲丢掉（含这条 release）；
     ≥ 80 ms ⇒ 真按压 ⇒ **把这条 release 改写成「按下」交出去** ⇒ 翻页。

⚠️ 为什么不用「按下沿起算 + 定时器」：2026-10-28 实测过，定时器方案有**批次竞态** ——
e-ink 刷屏会把主循环堵住 ~0.4 s，于是「按下」和「松手」落进**同一个输入批次**，
松手沿在 80 ms 定时器回调**之前**就被处理 ⇒ 真按压被误判成抖动而丢失
（真机实测：163.6 ms 的按压没翻页）。定时器回调还有更坏的一种：它在
`_checkTasks()`（UIManager 循环的第一步）里跑，可能赶在那一批的松手沿被读之前
⇒ 把抖动当真按压交出去。**只有松手沿拿到的脉宽是确定的** ⇒ 判定必须放在那里。

代价：翻页发生在**松手时**（比按下晚 150~400 ms）。e-ink 一次刷屏 ~0.4 s，
多出来的这点延迟看不出来；换来的是「一次按压 = 一次翻页」，且故意快速连按两次
仍然翻两页（两次间隔 > 80 ms，第二次不会被误吞）。

被吞掉的抖动改写成 EV_MSC —— Input:waitEvent 按 event.type 路由
（input.lua:1684-1701），EV_MSC 走 handleMiscEv 的 void 分支，不产生任何
事件、不触碰 touch/SYN 结算。每次判定都打一条 dbg，便于在真机上对账。
--]]
local R7S_KEY_MIN_HOLD_SEC = 0.080
local r7s_key_down_at = {}   -- code -> 按下时刻

local function r7sKeyDebounce(_, ev)
    if ev.type ~= EV_KEY then return end
    if ev.code ~= 104 and ev.code ~= 109 then return end -- KEY_PAGEUP / KEY_PAGEDOWN
    local t = ev.time.sec + ev.time.usec / 1000000
    if ev.value == 1 then
        -- 按下沿：扣住 —— 真假要等松手沿的脉宽才知道
        r7s_key_down_at[ev.code] = t
        ev.type = EV_MSC
        return
    end
    if ev.value ~= 0 then return end                      -- repeat(2) 放行
    -- 松手沿：脉宽就是判据
    local down_at = r7s_key_down_at[ev.code]
    r7s_key_down_at[ev.code] = nil
    if not down_at then return end                        -- 孤儿 release：放行（无害）
    local held_ms = (t - down_at) * 1000
    if held_ms >= R7S_KEY_MIN_HOLD_SEC * 1000 then
        -- 真按压：把这条 release 改写成「按下」交出去 ⇒ 翻页
        ev.value = 1
        logger.dbg("r7sKeyDebounce: deliver", ev.code,
            string.format("held %.0f ms", held_ms))
    else
        -- 抖动：整个脉冲丢掉
        ev.type = EV_MSC
        logger.dbg("r7sKeyDebounce: drop bounce", ev.code,
            string.format("held %.0f ms", held_ms))
    end
end

local function yes() return true end
local function no() return false end

--[[-- Input tracing, off by default.

The release translation above has now survived two "obviously correct" rewrites
that each replayed cleanly offline and each changed nothing on the panel, so the
remaining uncertainty is inside the process: whether the hook is reached at all,
and what handleTouchEv/gesture_detector conclude. KOReader already logs every
event when Dbg.is_on is set (input.lua:1649-1683), which answers both without
another blind restart.

Set R7S_INPUT_TRACE=1 in the environment to get it.
--]]
local INPUT_TRACE = os.getenv("R7S_INPUT_TRACE") == "1"

local Device = Generic:extend{
    model = "Guowen R7s",
    isR7s = yes,
    isTouchDevice = yes,
    hasEinkScreen = yes,
    -- The frontlight is a real PWM channel of the display controller, driven
    -- through /dev/disp -- there is no /sys/class/backlight on this device
    -- (both class directories exist and are empty), so the generic
    -- sysfs_light route cannot work. The driver work is in
    -- frontend/device/r7s/powerd.lua; this flag is what makes KOReader show
    -- the brightness slider at all.
    hasFrontlight = yes,
    hasBattery = yes,
    canHWInvert = no,
    -- The board has a real accelerometer (bma250, i2c 0-0018, virtual input
    -- device input5). Upstream's GSensor framework exists (hasGSensor /
    -- isGSensorLocked / toggleGSensor / lockGSensor) and its MSC_GYRO path
    -- is what turns the screen -- but on this board the kernel never emits
    -- EV_MSC, so the framework alone would do nothing. We supply the
    -- missing piece ourselves in device/r7s/gsensor.lua (read the sensor
    -- over sysfs, work out the pose, hand it to upstream's own gyro
    -- handler). Setting this to yes is what makes that handler live AND
    -- what makes the "Rotation" menu show the accelerometer switches.
    --
    -- 2026-11-09: it was "no" until then, which was correct: without the
    -- module below, hasGSensor = yes would advertise a sensor that
    -- nothing reads.
    hasGSensor = yes,
    -- The board has two physical page-turn keys (mygpio-keys, event2, codes
    -- 104/109) and the kernel advertises them, so this must be yes.
    --
    -- It was "no" until 2026-10-20, and that was not cosmetic: the reader only
    -- registers its page-turn key bindings inside a hasKeys() guard
    -- (readerpaging.lua:69, readerrolling.lua:139). With hasKeys = no the
    -- GotoNextPage / GotoPrevPage bindings are never created at all, so the
    -- side keys did nothing no matter how the event map was written. The
    -- earlier note that "hasKeys = no breaks the invert-page-turn-keys
    -- feature" was true but understated: it breaks paging itself.
    hasKeys = yes,
    hasWifiToggle = yes,
    -- The radio is owned by /user/r7s_net_guard.sh; this port cannot switch it
    -- off, so it must not advertise that it can. Generic device sets this to
    -- yes, and manager.lua's _abortWifiConnection() calls turnOffWifi() when it
    -- is true -- i.e. a failed connection attempt would try to cut the only
    -- command channel on the device (AGENTS.md §0.1).
    hasSeamlessWifiToggle = no,
    canUseCBB = yes,

    display_dpi = 300,

    --[[ boot_rota feeds g2d_rota = (boot_rota - vinfo.rotate) & 3 * 90, and that
    -- value turned out to be inert on this firmware: submitting the same cue
    -- with g2d 0 and g2d 270 produced the same panel image, and an A/B trace of
    -- 839 disp/de/g2d/eink functions called the identical 89 functions under
    -- KO_ROTA=0 and =1. So rotation is *not* the driver's job here.

    -- What actually happens was measured on the panel (2026-10-17):
    --   * the driver's canvas is landscape 1872x1404, and it says so itself:
    --     [DISP] copy_8bpp_to_img, h=1404,w=1872, area(0,0)~(1407,1403)
    --   * handed a portrait 1404x1872 buffer it *transposes* it:
    --     physical_x = buffer_y, physical_y = 1872 - buffer_x
    --     (verified on two points: black left half -> 702 px band at the
    --     bottom, white notch at (351,936) -> panel (940,1513)), which also
    --     clips buffer rows 1404..1872 -- the 1872-1404 = 468 arithmetic that
    --     had been mistaken for a ghosting artifact.
    --   * handed a landscape 1872x1404 buffer it passes it through, so the page
    --     has to be pre-rotated 90 deg CW inside that buffer.

    -- The mechanism is therefore: landscape buffer + bb:setRotation(1), which
    -- keeps the UI's logical canvas at 1404x1872 while the pixels land turned.
    -- Verified offline before touching the panel: logical (10,20) lands on raw
    -- (1851,10), exactly the mapping the panel had already confirmed.
    -- boot_rota = CW makes g2d_rota 0; it is kept only as a lever in case the
    -- firmware ever starts honouring the field.
    --]]
    boot_rota = tonumber(os.getenv("KO_ROTA")) or C.FB_ROTATE_CW,

    touch_dev = "/dev/input/event3",
    power_dev = "/dev/input/event0",
    keys_dev  = "/dev/input/event2",
}

function Device:init()
    self.screen = require("ffi/framebuffer_sunxi"):new{
        device = self,
        debug = logger.dbg,
        boot_rota = self.boot_rota,
        is_always_portrait = true,
        mxcfb_bypass_wait_for = true,

        --[[-- Tell the gesture detector the touch is already in UI coordinates.
        --
        -- GestureDetector:adjustGesCoordinate (gesturedetector.lua:1436) applies a
        -- rotation of its own to every gesture, driven by getTouchRotation(), whose
        -- stock implementation (framebuffer.lua:122) returns cur_rotation_mode. In
        -- landscape (mode=1) that is DEVICE_ROTATED_CLOCKWISE, so it would run
        --     x, y = width - y, x        (translateCoordinates, gesturedetector.lua:1403)
        -- on top of what r7sTouchAdjust already did -- turning the coordinates a
        -- *second* time, 90 deg off. That is why portrait worked (mode 0 makes
        -- adjustGesCoordinate a no-op) while every landscape tap missed.
        --
        -- r7sTouchAdjust already carries the digitizer all the way from panel
        -- coordinates to logical UI coordinates for all four rotations, so the
        -- gesture detector has nothing left to do and must be told "upright".
        -- Same override PocketBook uses for its own mismatched touch frame.
        --]]
        getTouchRotation = function(fb)
            return fb.DEVICE_ROTATED_UPRIGHT
        end,
    }
    -- Landscape canvas + a rotated blitbuffer (see the boot_rota note above).
    -- reinit() takes the fixup's odd branch and rebuilds the ION buffer at
    -- 1872x1404; setRotation(3) then turns the pixel layout so the UI can keep
    -- drawing in plain portrait coordinates with the panel's own upright.
    -- (setRotationMode below carries the same 180 deg offset for every mode;
    -- this line is the no-R7S_BOOTMODE default and must match mode 0.)
    self.screen._vinfo.rotate = C.FB_ROTATE_CW
    self.screen:reinit()
    -- R7S_BOOTMODE=<0..3> starts the UI already rotated, so orientation can be
    -- verified without a single touch event (the panel digitizer is the only
    -- input, and it cannot be driven from outside the process).
    --
    -- It goes through our own setRotationMode on purpose: setting bb rotation
    -- directly here would leave screen_size untouched, and the mismatch is
    -- exactly the class of bug this is meant to catch.
    local boot_mode = tonumber(os.getenv("R7S_BOOTMODE"))
    if boot_mode and boot_mode >= 0 and boot_mode <= 3 then
        self.screen.cur_rotation_mode = nil
        self.screen:setRotationMode(boot_mode)
        logger.info("R7s boot rotation mode:", boot_mode)
    else
        self.screen.bb:setRotation(3)
    end
    -- reinit() measured screen_size from the unrotated buffer, so redo it now
    -- that getWidth()/getHeight() report the logical portrait canvas.
    self.screen.screen_size = self.screen:getRawSize()
    -- The touch hook needs the live bb rotation to pick its axis mapping.
    r7s_screen = self.screen
    logger.info(string.format("R7s screen: canvas %dx%d logical %dx%d rotate %d g2d %d",
        self.screen.bb:getWidth(), self.screen.bb:getHeight(),
        self.screen.screen_size.w, self.screen.screen_size.h,
        self.screen.fb_rota, self.screen.g2d_rota[0]))

    -- /sys/kernel/debug/dispdbg *does* exist here (name/command/param/start/
    -- info, with string commands such as command=enable), but it only drives
    -- lcd0 (enable/power/standby); it exposes no layer-state readback, so the
    -- Kobo EPDC wakeup helper below is still a no-op that would only spam
    -- failed sysfs writes. Drop it.
    self.screen.mech_poweron = nil
    -- Sunxi/HW inversion is not a thing here.
    self.canHWInvert = no

    self.input = require("device/input"):new{
        device = self,
        event_map = {
            [KEY_POWER] = "Power",
            -- The side page-turn buttons are plain gpio keys. Read out of
            -- /proc/bus/input/devices, mygpio-keys advertises exactly two key
            -- codes in its high bitmap word: 0x2100 over codes 96..127, i.e.
            -- KEY_PAGEUP (104) and KEY_PAGEDOWN (109). Unmapped codes fall
            -- through handleKeyBoardEv and look like a dead button.
            [104] = "LPgBack",    -- KEY_PAGEUP
            [109] = "RPgFwd",     -- KEY_PAGEDOWN
        },
    }
    --[[-- 输入节点**反查**（2026-11-12）：别再写死 `/dev/input/eventN` ----
    --
    -- 原来写死 event3（触摸）/ event0（电源键）/ event2（侧键）。
    -- 触摸驱动已经从 gt9xx 换成 goodix-ts —— **事件号只是碰巧没变**：
    -- 驱动重载 / 换驱动之后 event3 可能变成别的东西 ⇒ 端口打开的是错的节点
    -- ⇒ **屏看起来没反应，而且没有任何报错**。
    -- （原始要求见 `docs/handoff/2026-10-29-input-dead-at-kernel-level.md` §6①）
    --
    -- 现在的做法：读 `/proc/bus/input/devices`，按 `Name=` 反查
    -- （触摸 = goodix / gt9xx；电源键 = powerkey；侧键 = gpio-keys）；
    -- 名字不认识时按**能力**兜底（唯一带 EV_ABS 的设备 = 触摸屏）。
    -- **任何降级都告警** ⇒ 「碰巧还能用」和「已经坏了」在日志里能分开。
    -- 反查是纯函数，锁在 `tools/r7s_input_dev_test.lua` 里。
    --]]
    local inputdev = require("device/r7s/input_dev")
    local detected, warns = inputdev.detect()
    if detected then
        for _, w in ipairs(warns or {}) do
            logger.warn("R7s input: " .. w)
        end
        self.touch_dev = detected.touch or self.touch_dev
        self.power_dev = detected.power or self.power_dev
        self.keys_dev  = detected.keys  or self.keys_dev
        logger.info("R7s input: touch=" .. self.touch_dev
            .. " power=" .. self.power_dev
            .. " keys=" .. self.keys_dev)
        -- 「有别的 reader」告警（2026-10-29：残留 `dd if=/dev/input/event3` 抢走了事件流）。
        -- ⚠️ 必须在**自己打开之前**查 ⇒ 此时列出来的都是「别人的」。
        local others = inputdev.find_other_readers({
            self.touch_dev, self.power_dev, self.keys_dev,
        })
        for _, path in ipairs({ self.touch_dev, self.power_dev, self.keys_dev }) do
            local pids = others[path] or {}
            if #pids > 0 then
                logger.warn("R7s input: " .. path .. " 还有别的 reader 开着（pid "
                    .. table.concat(pids, ",") .. "）⇒ 事件可能被抢走")
            end
        end
    else
        logger.warn("R7s input: 反查失败 ⇒ 用写死的路径（"
            .. self.touch_dev .. " / " .. self.power_dev .. " / " .. self.keys_dev .. "）")
    end

    self.input:open(self.touch_dev)
    self.input:open(self.power_dev)
    self.input:open(self.keys_dev)
    --[[-- 虚拟触摸设备（**可选**，2026-10-30 为了无人值守复现长按拖拽）
    --
    -- 背景：本板只有 `goodix-ts`（event3）一个触摸源，而它**不是 uinput 设备**，
    --   ⇒ 没法从进程外注入触摸。要做「长按拖拽」的可重复实验，
    --   只能另建一个 uinput 虚拟触摸设备（`tools/r7s-touch-inject.lua` 的 daemon）。
    --
    -- ⚠️ **但 uinput 设备在创建时会拿到一个新的 event 号**（event6、event7…），
    --   而本端口是**写死路径**打开输入节点的 ⇒ 新设备 KOReader 根本不会打开。
    --   ⇒ 注入方把 `/dev/input/eventN` 做成软链接 `/dev/input/r7s-touch`，
    --     这里**额外**打开它。
    --
    -- ⚠️ **安全前提：软链接不存在 ⇒ 这段代码什么都不做**，
    --   端口行为与从前**逐字节一致** ⇒ 正常开机不受任何影响。
    --   （注入实验专用；设备重启后 /dev 是 devtmpfs，链接会消失 ⇒ 自动回到原状。）
    --]]
    local virt_touch = "/dev/input/r7s-touch"
    local vf = io.open(virt_touch, "r")
    if vf then
        vf:close()
        self.input:open(virt_touch)
        logger.info("R7s: virtual touch device opened:", virt_touch)
    end
    self.input:registerEventAdjustHook(r7sTouchAdjust)
    self.input:registerEventAdjustHook(r7sKeyDebounce)
    -- 活动戳（2026-11-02）：所有输入事件都过这里 ⇒ 自动休眠的"有人在用"判据。
    -- 必须在 r7sTouchAdjust 之后注册（顺序无关，但放一起便于读）。
    self.input:registerEventAdjustHook(r7sActivityStamp)
    if INPUT_TRACE then
        require("dbg"):turnOn()
        logger.info("R7s input tracing ON")
    end

    -- Our own PowerD, injected before Generic.init(): the generic device
    -- only creates a powerd when self.powerd is still nil
    -- (frontend/device/generic/device.lua:288), and the generic one knows
    -- nothing about /dev/disp, where this device's frontlight lives.
    -- The native scale is 0..100 (the UI slider reads powerd.fl_max as its
    -- maximum) and is mapped onto the driver's 0..255 range inside.
    self.powerd = require("device/r7s/powerd"):new{ device = self, fl_min = 0, fl_max = 100 }

    -- KOReader 的 logger 走 stdout（logger.lua:89 `io.write`）。stdout 重定向到
    -- 文件时 C 标准库默认是 4 KB 块缓冲 ⇒ 日志会卡在缓冲里看不到。
    -- ⇒ 这里强制行缓冲/无缓冲，入口脚本把 stdout 接到 /tmp/ko_ko.log 才有实时日志。
    pcall(function() io.stdout:setvbuf("no") end)

    Generic.init(self)

    -- The panel is driven out-of-band (an ION buffer + disp layer, not /dev/fb0),
    -- so at this point nothing has repainted it yet and whatever the previous
    -- owner left on screen (e.g. the Qtopia UI) stays visible until KOReader
    -- damages that exact region. Force one full repaint to clear the slate.
    self.screen:refreshFull(0, 0, self.screen:getWidth(), self.screen:getHeight())
end

-- ============================================================================
-- 重力旋转（2026-11-09）
-- ============================================================================
--
-- 设备上有真的加速度计（bma250），但内核只报 EV_ABS X/Y/Z、**不报 EV_MSC**
-- ⇒ 上游的 `MSC_GYRO` 通路在这台机器上**永远不会自己触发**。
-- ⇒ 我们自己补上那一段：读 sysfs → 判姿态 → 喂给**上游自己的** gyro 处理器。
--
-- 采样模块在 `device/r7s/gsensor.lua`（本文件只做接线）：
--   - 启动点 = `Device:setEventHandlers(uimgr)`（**不是** `Device:init`）：
--     reader.lua:157 就 `require("device")`（⇒ Device:init 同步跑），
--     而 UIManager 要到 :187 才加载 ⇒ 在 Device:init 里 require uimanager
--     会把 UIManager 提前到 `Bidi.setup()`(:173) 与 late userpatch(:190)
--     之前，并触发 `Device:_UIManagerReady → setEventHandlers` **重入**。
--   - uimgr **由参数传入**，模块自己不 require("ui/uimanager")。
--   - 开关走**上游的语义**：覆写 `toggleGSensor`，让上游切
--     `input.handleGyroEv`（handleMiscGyroEv / voidEv），我们同时开关采样。
--   - 退出时把传感器写回 `enable=0`（复原设备原状）。
--
-- ⚠️ 任何失败都**不许**阻断 KOReader 启动（启动失败 ⇒ wrapper 交棒原厂
--    ⇒ 只能重启，AGENTS §3.4 规则 5）⇒ 全链路 pcall。

--- 开始采样。挂在 setEventHandlers 里（那时 UIManager 已就绪）。
function Device:r7s_gsensor_start(uimgr)
    local ok, err = pcall(function()
        local gs = require("device/r7s/gsensor")
        if not gs.available() then
            logger.info("r7s: 没有加速度计 ⇒ 不做重力旋转")
            return
        end
        -- 用户已经选「忽略加速度计旋转事件」⇒ **连 enable 都不写**
        -- （传感器空转是耗电；而且写了 enable 就没法「随时停」）。
        if G_reader_settings:isTrue("input_ignore_gsensor") then
            logger.info("r7s: 用户已忽略加速度计旋转事件 ⇒ 不启用传感器")
            return
        end
        local started, serr = gs.start(self, uimgr)
        if not started then
            logger.warn("r7s: 重力旋转启动失败：", tostring(serr))
        end
    end)
    if not ok then
        logger.warn("r7s: 重力旋转启动异常：", tostring(err))
    end
end

--- 方向不跨视图漂移（R7s 端口策略，2026-11-30）
---
--- 用户口径是两条：
---   · 自动旋转**开**：屏幕方向跟着设备转（含 180° 正倒），**书与架永远一致**；
---   · 自动旋转**关**：方向**冻结**在关掉那一刻（开书、回架都不许变）。
---
--- 这两条其实是同一件事 ⇒ 上游的 `lock_rotation`
--- （"Keep current rotation across views"）开着时正好都满足：
---   · 开书**不**套用书里存的 `copt_rotation_mode`（readerview.lua:968-974）
---   · 退出书**不**把当时方向写回书（readerview.lua:1219-1221）
---   · 书架**不**按 `fm_rotation_mode` 复位（filemanager.lua:63-67 / :1321）
---
--- ⚠️ **必须改内存里的设置对象，不能改 `settings.reader.lua` 文件**：
---   运行中的 KOReader 退出时会把内存里的设置整体写回文件
---   ⇒ 改文件会被覆盖（2026-11-30 实测：写进去的值原样退回）。
---   `makeTrue` 只动内存（`luasettings.lua:102` 的 saveSetting 不落盘），
---   真正的落盘由退出时的 flush 负责。
---
--- 端口策略：**每次启动都置真**。会话里用户可以自己改（上游菜单项），
--- 但下次启动会复位 —— 「书与架一致 / 冻结」是 R7s 自动旋转的**前提**，
--- 不是可选项（不锁 ⇒ 书架里存的方向会被书拽走、冻结期也会被书破功）。
function Device:r7s_lock_rotation_across_views()
    local ok, err = pcall(function()
        if not G_reader_settings then return end
        if not G_reader_settings:isTrue("lock_rotation") then
            G_reader_settings:makeTrue("lock_rotation")
            logger.info("r7s: lock_rotation 置真（书与架方向一致 / 冻结）")
        end
    end)
    if not ok then
        logger.warn("r7s: 设置 lock_rotation 失败：", tostring(err))
    end
end

--- 上游的开关（设置 ⇒ 屏幕 ⇒ Rotation ⇒「忽略加速度计旋转事件」）。
--- `toggle` 可能是 true / false / nil（nil = 切换，generic/device.lua:601）。
---
--- 语义（**别弄反**）：`toggle == true` ⇔ **自动旋转开**（上游把
--- `handleGyroEv` 接回 `handleMiscGyroEv`）；`toggle == false` ⇔ 自动旋转**关**
--- （上游换成 `voidEv` ⇒ 我们的姿态事件被丢弃 ⇒ 屏幕方向**冻结**）。
---
--- `nil`（上游的"切换"）必须在调用 Generic **之前**算：上游的规则是
--- "当前是 handleMiscGyroEv ⇒ 变成 voidEv，否则变成 handleMiscGyroEv"
--- （input.lua:1369-1376）。
function Device:toggleGSensor(toggle)
    local on
    if toggle == nil then
        local inp = self.input
        on = not (inp and inp.handleGyroEv == inp.handleMiscGyroEv)
    else
        on = toggle and true or false
    end
    Generic.toggleGSensor(self, toggle)
    pcall(function()
        -- 把 device/uimgr 一起传进去：开机时若自动旋转是关的，采样模块
        -- 压根没启动过（st.device/st.uimgr 还是 nil）⇒ 只靠模块内部的
        -- 状态，运行时打开会失败（设备/uimgr 拿不到）。
        require("device/r7s/gsensor").set_enabled(on, self, self.r7s_uimgr)
    end)
end

--- 退出时把传感器关回去（别让它在没人读的时候继续跑）。
function Device:exit()
    pcall(function() require("device/r7s/gsensor").stop() end)
    Generic.exit(self)
end

--- ⚠️ **2026-11-05 改成 true**（用户：「K 锁屏先留一下，我想看框架屏保的效果」）：
---
--- **收益**：框架的「Sleep screen」配置菜单会出现（阅读器 + 文件管理器各一份）
---   ⇒ 能选**书封面 / 自定义图 / 文件夹随机图 / 阅读进度 / 书籍状态 / 消息**，
---   外加消息透明度、背景填充；截图后的「设为壁纸」也可用。
---   ⇒ 这就是「框架屏保」这条路的**真正价值**（K 图案给不了这些）。
---
--- **代价（都已核过代码）**：
---   ① 框架的屏保类型会被用在 **poweroff/reboot** 画面上
---      （`uimanager.lua:77-79` / `:95-97` 调 `Screensaver:setup("poweroff", …)+show()`，
---      **这条不看 `supportsScreensaver`**）⇒ 关机画面会变成「封面 + Powered off 叠加字」。
---      可接受（KOReader 上游本来就这样）。
---   ② **电源键路径不受影响**：我们的 `onPowerEvent` 把 `"Power"` **整个接管**了
---      （不交 generic）⇒ 框架的 `Screensaver:show()` 不会被电源键触发
---      ⇒ 不会出现「两套锁屏打架」。
---   ③ 我们用**自己的** powerd（`device/r7s/powerd`）⇒ **Kindle 的 WakeupMgr 分支**
---      （`kindle/powerd.lua:282` 那个 `supportsScreensaver` 闸门）**命不中**。
---   ④ ⛔ **绝不改 `canSuspend`**（仍是 no）⇒ AutoSuspend 不会复活、不会引向真挂起。
---
--- ⚠️ **K 图案那条路原样保留**（`device/r7s/lockscreen.lua` + `device/r7s/screensaver.lua`），
---    由 `/user/r7s_lock_style` 选（"k" / "framework"）⇒ 两种画面随时对比。
function Device:supportsScreensaver() return true end

-- ============================================================================
-- 电源键（2026-10-25）
--
-- **为什么「按电源键完全没反应」**（三处证据，全部在设备上核对过）：
--   1. `frontend/device/input.lua:832`：keycode `"Power"` 会被翻译成
--      **`"PowerPress"`**（KEY_PRESS）/ `"PowerRelease"`（KEY_RELEASE）。
--   2. `frontend/ui/uimanager.lua` 的 `event_handlers` 里**只有 `Power`**，
--      **没有 `PowerPress`** ⇒ 通用路径上 `PowerPress` 掉进 `__default__`
--      → 广播给 widget → **没有任何人处理** ⇒ 毫无反应。
--   3. 只有 Kindle / Kobo / Cervantes / Sony / Remarkable 自己注册了
--      `UIManager.event_handlers.PowerPress`（kobo/device.lua:1664 等），
--      **我们的端口漏了这一步** —— 这就是「电源键没用」的真正原因。
--
-- **为什么不能直接用通用实现**（`frontend/device/generic/device.lua:412`
-- 的 `Device:onPowerEvent`）：
--   - 它 `Screensaver:setup()/show()`：screensaver 在 portrait 模式下会
--     **切屏幕旋转**（`modeExpectsPortrait`）—— 我们是 1872x1404 横屏画布 +
--     `bb:setRotation(1)`，portrait 那套逻辑会直接翻车；
--   - 它 **`network_manager:disableWifi()`** ⇒ **WiFi 断 ⇒ telnet 断**
--     ⇒ 违反 AGENTS §0.1「生命通道铁律」；
--   - 它 `rescheduleSuspend()` → 厂商挂起脚本 ⇒ 真挂起 ⇒ 同上。
--
-- **v1 行为（2026-10-25 与用户定）**：电源键 = **息屏 / 唤醒**，
--   **WiFi 绝不碰** ⇒ 设备保持在线、telnet 不受影响；再按一次回 KOReader。
--   「WiFi 也跟着休眠」是下一阶段（v2），届时用 `/user/r7s_power_mode`
--   这个 debug 开关切过去，不用改代码。
--
-- **debug 开关**（设备端文件，**每次按键现读**，不用重启 KOReader）：
--   /user/r7s_power_mode = `screen`  （默认）息屏/唤醒
--                       | `off`     不响应电源键
--                       | `suspend` （v2 预留）息屏 + 整机挂起 ⇒ **WiFi 会断**
-- ============================================================================

local POWER_MODE_FILE = "/user/r7s_power_mode"

-- 电源日志写哪（2026-10-27 改）
--
-- ⚠️ **主写点必须是 tmpfs，不是 SD 卡**：
--    `/user` = `/dev/mmcblk0p1` = **正在变坏的卡**（dmesg 累计上百次
--    `sunxi-mmc sdc1 ... RTO`）。2026-10-27 06:28 那次长按实测：
--    一次 `io.open/write/close` 追加日志要 **≈1 s**（卡在 RTO 重试），
--    而它**同步阻塞 UI 线程** ⇒ 光是关机序列里的 4 行日志就能吃掉 4 s，
--    直接把「提示屏/终态上屏」的预算吃光。
--
-- ⇒ 主写点改 `/tmp`（tmpfs，写入不碰卡）⇒ 关键路径上零卡延迟。
-- ⇒ 持久化靠**开机时镜像**：见 `r7s_power_log_mirror()`（在 `Device:init()` 里调）。
--    ⇒ 跨重启的历史不丢（上一轮的 /tmp 日志在下次开机时并进 /user）。
--
-- ⚠️ **断电那次会丢最后几行**（/tmp 随断电消失）⇒ 关机那一刻的**硬证据**
--    在 `/user/ko_submit.log`（面板每次提交都记，那是另一个文件，见 SPEC §9c）。
local POWER_LOG_FILE = "/tmp/ko_r7s.log"
-- 持久副本（慢，只在开机镜像时写）
local POWER_LOG_ARCHIVE = "/user/ko_r7s.log"

--- 把上一轮的 `/tmp` 电源日志**并进** `/user` 的持久副本，然后把 `/tmp` 那份清空。
---
--- 为什么（2026-10-27）：主写点改成了 `/tmp`（tmpfs）——
--- **关键路径上不能碰坏卡**（一次追加 ≈1 s，且同步阻塞 UI 线程）。
--- 代价是断电会丢最后几行 ⇒ 在**开机**时把 `/tmp` 那份并回 `/user`，
--- 跨重启的历史不丢（关机那一刻的硬证据另有 `/user/ko_submit.log`）。
---
--- ⚠️ 归档失败**绝不**清空 `/tmp`（宁可重复，也不要丢）。
local function r7s_power_log_mirror()
    local src = io.open(POWER_LOG_FILE, "rb")
    if not src then return end
    local data = src:read("*all")
    src:close()
    if not data or #data == 0 then return end
    local dst = io.open(POWER_LOG_ARCHIVE, "ab")
    if not dst then return end          -- 卡写不动 ⇒ /tmp 那份原样保留
    dst:write(data)
    dst:close()
    local trunc = io.open(POWER_LOG_FILE, "wb")   -- 只有归档成功了才清空
    if trunc then trunc:close() end
end

-- ============================================================================
-- 长按 vs 短按（2026-10-26）
--
-- **问题**：用户报告「KOReader 里长按电源键也会触发锁屏」。
--   长按本应是**硬件断电手势**（PMIC 6 s 切电），不该先白刷一屏 K 图案。
--
-- **根因（全部是设备上的实测证据，不是推理）**：
--   1. 驱动（`pmu1736-powerkey`）**自己**区分长短：
--      dmesg 打印 `pmu_report_key input0 POWERKEY=short`（长按时是 `long`）。
--      设备树 `pmu_powkey_long_time=0x5dc=1500 ms`、
--      `pmu_powkey_off_time=0x1770=6000 ms`、`pmu_powkey_off_func=0`（断电）。
--   2. **时间线对不上**：用户短按时 KOReader 在 `up=370.70` 就锁屏了，
--      而驱动打印 `short` 是在 `up=371.278` —— **晚了 0.58 s**。
--      第二次按键同样差 0.53 s ⇒ **EV_KEY press 事件在「按下瞬间」就到了
--      KOReader**，驱动的短/长判定发生在**松手**那一刻。
--      ⇒ 收到 press 事件时，**根本还不知道这是短按还是长按**。
--   3. KOReader 的 `input.lua:832` 把 keycode `"Power"` 翻译成
--      `"PowerPress"`（value=1）/ `"PowerRelease"`（value=0），
--      字符串事件走 `uimanager.lua:1541 → handleInputEvent → event_handlers[ev]`
--      ⇒ 注册 `PowerRelease` 是可行的（与 `PowerPress` 同一张表）。
--
-- **判据：按住时长**。驱动自己的长按阈值是 `pmu_powkey_long_time` = 1500 ms，
--   我们**沿用同一个阈值**（不另发明数字）：
--     · 按住 < 1500 ms ⇒ 短按 ⇒ 执行锁屏/解锁
--     · 按住 ≥ 1500 ms ⇒ 长按 ⇒ **刷一屏「正在关机」**（PMIC 会自己在 6 s 断电）
--
-- **怎么测出「按住时长」**：
--   判据 = **press 与 release 之间的时间差**。
--   ★ **release 事件确实存在**（2026-10-26 真机实测，`tools/r7s_evcap.lua` 抓的原始事件流）：
--       up=6583.19 EV_KEY code=116(KEY_POWER) value=1 (PRESS)
--       up=6583.25 EV_KEY code=116(KEY_POWER) value=0 (RELEASE)
--     （同一次按键，KOReader 侧 `ko_r7s.log` 记 `up=6583.23 电源键 => 锁屏`
--       ⇒ 两个独立读取端看到同一份事件流，证据闭合。）
--     ⇒ 短按**零延迟**响应。
--
--   ⚠️ **别被 dmesg 骗了**：驱动打印 `pmu_report_key input0 POWERKEY=short`
--      是在 `up=6583.748` —— 比 release 事件**晚了 0.5 s**。
--      ⇒ 那行日志是驱动**自己延迟做的分类**，与事件流无关，
--        **不能**拿它当「松手时刻」。拿它当判据会把按住时长算长 0.5 s。
--
--   ⚠️ **但 release 事件对「关机提示」不够用**（2026-10-26 追加）：
--      长按要显示「正在关机」，而**松手 ⇒ PMIC 取消断电 ⇒ 设备还活着**
--      ⇒ 提示必须在他**还按着**的时候刷 ⇒ 「松手才知道」这个判据太晚。
--      ⇒ 追加一条**独立**判据：**EVIOCGKEY** 问内核「此刻 KEY_POWER 按着没有」
--        （见下面「电源键状态查询」与 `r7s_power_monitor_tick`）。
--      ⇒ 这也是为什么 `device/r7s/powerkey` 从「诊断工具」变成了硬依赖。
--
-- **为什么阈值取 1500 ms**：沿用驱动自己的长按阈值
--   `pmu_powkey_long_time`（设备树 `0x5dc` = 1500 ms），不另发明数字。
--   ⇒ 按住 < 1500 ms = 短按（驱动也判 short）；
--     按住 ≥ 1500 ms = 长按（驱动判 long ⇒ PMIC 6 s 断电）⇒ 刷关机提示。
--
-- **兜底**：万一某次 release 事件丢了（驱动异常），
--   则该次按键**既不执行也不误触发**（最坏是「这次没反应」），
--   下一次按键照常工作 —— 不会把长按误判成短按去白刷一屏。
--
-- **边界情况**：
--   · 时钟取不到（`ui/time` 不可用）⇒ 一律按短按处理
--     （保持旧行为，不让电源键整个失灵）。
--   · `EVIOCGKEY` 查不到 ⇒ 长按提示刷不出来（短按不受影响）。
-- ============================================================================

-- 与驱动 `pmu_powkey_long_time`（设备树 0x5dc = 1500 ms）一致
local POWER_LONG_PRESS_MS = 1500

-- PMIC 的硬切电延时（设备树 `pmu_powkey_off_time=0x1770` = 6000 ms，
-- `pmu_powkey_off_func=0` = 断电不是复位）。**只用于日志文案**，
-- 断电本身是 PMIC 的硬件行为，我们不参与、也不改动它。
local POWER_OFF_MS = 6000

-- 长按监视器的采样间隔（秒）。它只活在「按下 → 判定出长短」这 1.5 秒窗口里，
-- 判定完立刻停 —— **不是常驻轮询**（常驻轮询会一直占着 SD 卡 IO 和 CPU）。
local POWER_MONITOR_INTERVAL_S = 0.1

-- 「判定长按」之后，**再等这么久**才刷关机提示屏 + 点亮前光（秒）。
--
-- 为什么是 0.5 而不是 0：用户 2026-10-27 定的体感是「**按两秒就该看到关机画面**」。
-- 长按判定实测在 **press+1.54 s**（驱动阈值 1500 ms + 监视器 100 ms 的采样粒度）
-- ⇒ +0.5 s = **press+2.04 s** 开始画这一屏。
--
-- ⚠️⚠️ **「开始画」≠「屏上看得见」**（2026-10-27 真机实测订正）：
--    `uimgr:show()` **不刷屏**！它只把 widget 压栈 + 标记 dirty
--    （uimanager.lua:156~198）⇒ 真正上屏在**下一次 repaint**：
--        press+2.04  任务到期 → show() 返回（+2.05）
--        press+2.06  下一次 repaint：画 + flush
--        press+2.30  **面板收到这一帧**（实测口径：23:18 那次 repaint 只花 **11 ms**）
--    ⚠️ 但 2026-10-27 06:28 那次实测是 **press+4.78 s** 才上屏 ——
--    **不是**这里的设计问题，是**坏卡的写延迟**：
--      · 判定那行日志写 `/user`（坏卡，RTO 重试）⇒ **阻塞 UI 线程 1.04 s**
--        ⇒ 任务被**晚挂上**（armed 在 press+2.58 而不是 2.04）
--      · repaint 里的两次 PNG 落盘（编码 0.35 s/张 + 一次卡写）⇒ **1.70 s**
--    ⇒ 这两笔已分别由「电源日志改写 /tmp」和「取证 PNG 开关」处理（见 POWER_LOG_FILE）。
local SHUTDOWN_NOTICE_DELAY_S = 0.5

-- 终态延迟（秒，从 **`show()` 返回**算起）：把标题换成「已关机」。
--
-- 为什么要有终态：e-ink **断电保留最后一帧** ⇒ 不换字的话，断电后屏上冻住的
-- 就是「正在关机…」—— 一件**已经结束**的事还在说「正在」，很奇怪
-- （用户 2026-10-27 反馈）。原厂那张 close.bmp 写的也是「已关机」。
--
-- **为什么是 2.0**（2026-10-27 晚，取代 1.0；用户真机反馈驱动）：
--    用户原话：「按下电源键大概 4 秒的时候会展示已关机，但是此时松手又会
--    展示到 koreader 界面，我再次长按等了会儿才关机」
--    ⇒ 「已关机」出现得**太早**（PMIC 那时还没切电）⇒ 用户以为已经关了 ⇒ 提前松手。
--    ⇒ 把终态**往后挪**，让它贴近真正的切电时刻 ⇒ 中间那段「已关机但还活着」的
--      窗口从 ~4.2 s 缩到 ~3.2 s（同时屏上补一句「请勿松手」，见 r7s-shutdown.lua）。
--
--    时间预算（按下为 0，**电源日志已改写 /tmp + 取证 PNG 开关已关**的口径）：
--        判定长按         +1.54 s
--        提示任务到期     +2.04 s
--        阶段1 提交上屏   +2.30 s   （`show()` 不刷屏 ⇒ 下一次 repaint 才提交）
--        终态任务到期     +4.04 s   （= +2.04 + 2.0）
--        终态提交上屏     +4.10 s   （`forceRePaint` 同步提交）
--        e-ink 波形跑完   +4.56 s   （~0.46 s，**估**自原厂路径的实测）
--        PMIC 硬切电      +7.50 s   （**推算**，见下）
--    ⇒ 余量 **2.94 s** ✓
--
--    ⚠️ **切电时刻仍是推算**：DT 里 `pmu_powkey_off_time=0x1770`（6000 ms）
--       到底从「按下」起算还是从「长按判定」起算，只有两种可能：
--         A. 从按下起算     ⇒ 切电 ≈ +6.0 s ⇒ 本配置余量 **1.44 s**（仍够）
--         B. 从长按判定起算 ⇒ 切电 ≈ +7.5 s ⇒ 本配置余量 **2.94 s**
--       ⇒ 取 2.0 这个**保守值**：两种可能都还剩 ≥1.4 s。
--       ⇒ `tools/r7s_cut_watch.py` 就是为了**实测**这个数（Mac 侧探 2323 端口
--          消失的时刻 + 设备 `/proc/uptime` 对齐）⇒ 实测之后可以再收紧。
--
--    ⚠️ 前提有两个：**电源日志不写卡**（已改 /tmp）+ **取证 PNG 开关关掉**。
--       任何一个变回去，这里都要重算。
local SHUTDOWN_FINAL_STATE_DELAY_S = 2.0

-- 安全网（秒，从判定长按算起）：到点我们**还活着** ⇒ 判定切电没发生
-- （用户提前松手，而 release 事件我们恰好没收到）⇒ 把提示撤掉、前光恢复，
-- 别在屏上留一句「正在关机」。
--
-- ⚠️⚠️ **2026-10-27 订正：这个值原来太小，把终态帧擦掉了**
--   原来 = 5.0 s ⇒ 绝对 **6.54 s**（判定在按下后 1.54 s）。
--   但实测：用户在 6.54 s 时**还看到屏上回到 KOReader 界面** ⇒
--   **PMIC 那一刻还没切电** ⇒ 原来那个值**抢在切电之前**触发了安全网
--   ⇒ 把终态「已关机」擦成原界面 ⇒ 屏上最后留的不是「已关机」。
--
--   ⇒ **PMIC 的 `pmu_powkey_off_time=0x1770`（6000 ms）是从「长按判定」起算的，
--     不是从按下起算**（长按判定本身在按下后 1.5 s）⇒ 实际切电点 ≈ **按下后 7.5 s**。
--   ⇒ 安全网必须**晚于**它 ⇒ 判定后 **7.0 s**（绝对 8.54 s，余量 ~1.0 s）。
--   ⇒ 若那时我们还活着 ⇒ 切电真的没发生 ⇒ 这才是安全网该出手的时刻。
local SHUTDOWN_ALIVE_CHECK_S = 7.0

-- ============================================================================
-- 关机语义：**提交点**（commit point）—— 2026-11-07 用户拍板
-- ============================================================================
--
-- 用户原话：
--   「出现『已关机』字样的那一刻就是提交点，此后松手不允许取消」
--   「我甚至觉得 koa 的长按到一定时间长度之后也不应该取消」
--
-- ★ **参照的是原厂的行为**。原厂为什么**没有**「取消」这一步
--   （2026-11-07 现场逐条查证）：
--   原厂关机链 = udev(`ACTION=="change", KERNEL=="zlspower"`)
--              → `/opt/script/power_button` → `poweroffnotifier 1`
--              → `msgnotifier "poweroff()"` → qpe 画 `/home/close.bmp`
--              → `/opt/script/poweroff` → 裸 `poweroff`（busybox）。
--   而这台板子上这条链**两头都是断的**：
--     · **头**：udev 规则等的是一个叫 `zlspower` 的设备 ⇒ 本机 `/sys` 里没有、
--       `find /sys -name '*zlspower*'` 空、dmesg 里 0 命中
--       ⇒ **规则永不触发**（电源键真正的输入设备叫 `pmu1736-powerkey`，
--         在 event0 上，见 `/proc/bus/input/devices`）。
--     · **尾**：busybox `poweroff` 走 `reboot(RB_POWER_OFF)`，而内核没有接线
--       ⇒ 2026-10-26 实测 **rc=0 但设备没关**；`/sys/power/state` 只有
--         `freeze standby mem`；`/proc/sys/pm/poweroff` 不存在。
--   ⇒ **原厂也没有取消路径**：画面一旦画出来就不退回 ⇒ 我们照抄这个语义。
--     （顺带：内核里确实有 `pmu1736_power_off` 这个函数，但 `pm_power_off`
--       这个函数指针没接上它 —— 详见 SPEC §10.3 补记（十二）。）
--
-- ⚠️ **提交 ≠ 断电**（硬件硬约束）：唯一的断电途径是 **PMU（pmu1736）硬件**
--    的 6 s 长按计时器（`pmu_powkey_off_time=0x1770` = 6000 ms，
--    `pmu_powkey_off_func=0` = 断电不是复位）⇒ **必须连续按住 6 s**，
--    中途松手 ⇒ PMU 取消 ⇒ 设备还活着。
--    真机实测时间线（2026-11-06 22:23 那次**真断电**，`/user/ko_r7s.log`）：
--        press+1.52 s  判为长按
--        press+2.20 s  「正在关机…」上屏（整屏 CLEAR）
--        press+4.21 s  终态「已关机」准备上屏
--        press+4.31 s  终态已上屏              ← ★ **提交点**
--        press+6.00 s  PMU 硬切电
--    ⇒ 提交点与真正断电之间还有 **1.69 s**：
--        · 一直按着 ⇒ press+6.00 s 切电 ⇒ 屏上冻住「已关机」✓
--        · 这 1.69 s 里松手 ⇒ PMU 取消 ⇒ 设备还活着；但**提交不可撤销**
--          ⇒ 屏上保留「已关机」（原厂同款），安全网到点把副标题改成
--            「未断电 · 请再长按电源键」（把真相说出来 + 给出下一步）。
--
-- ★ **为什么终态帧的时刻不动**（不为了缩小那 1.69 s 去赌面板波形）：
--    终态那一笔是**整屏 CLEAR**（0x88），物理波形约 0.46 s
--    ⇒ 帧必须在切电前 ~0.6 s 发出才留得住完整画面。
--    实测终态从 forceRePaint 到「已上屏」只花 0.1 s（up=889.52 → 889.62），
--    但**波形跑完**还要 ~0.46 s ⇒ 再往后挪就可能**切电时波形还没跑完**
--    ⇒ 半张画面冻在屏上（比「撒谎窗口」更难看）。
--    ⇒ 终态时刻保持 press+4.3 s（面板余量 1.7 s），**用提交语义而不是
--      挪时刻**来解决「松手就弹回正文界面」。

-- 惰性 require：避免在端口模块加载期引入依赖顺序问题
local r7s_time = nil
local function r7s_now()
    if not r7s_time then
        local ok, mod = pcall(require, "ui/time")
        if not ok then return nil end
        r7s_time = mod
    end
    return r7s_time.now()
end

-- 端口自己的日志。KOReader 的 logger 走 stdout（logger.lua:89 `io.write`），
-- 而入口脚本是**前台无重定向**跑的 ⇒ stdout 全丢 ⇒ 什么日志都看不到。
-- 这里写自己的文件（append + 每次 close ⇒ 立即落盘），只在电源键这种
-- 低频事件上写，不给 SD 卡添写放大。
--
-- ⚠️ **每行都带 `up=`**（`/proc/uptime` 的秒数）：这是**挂起时钟**
--    （含挂起期间流逝的时间），而 `os.date()` 是墙钟。
--    ⇒ 设备被整机挂起时，日志会出现**墙钟没跳、up 跳了一大截**的时间空洞
--    ⇒ 「这次是挂起还是重启」一眼可见，不必再去翻 dmesg。
local function r7s_uptime()
    local f = io.open("/proc/uptime", "r")
    if not f then return "?" end
    local v = f:read("*all") or ""
    f:close()
    return (v:match("^(%S+)")) or "?"
end

local function r7s_log(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    local line = os.date("%Y-%m-%d %H:%M:%S") .. " up=" .. r7s_uptime() ..
        " " .. (ok and msg or "fmt-error") .. "\n"
    local f = io.open(POWER_LOG_FILE, "a")
    if f then
        f:write(line)
        f:close()
    end
end

--- 详细日志（**只在 Debug 开关打开时**才写）。
--- 开关 = `/user/r7s_debug_verbose` 存在（由 KOReader 设置里的「R7s 调试模式」写）。
--- 每次调用现读 ⇒ 改开关不用重启 KOReader。
--- ⚠️ 这类日志写的是 **/user（SD 卡）**，所以只在低频事件上用，
---    绝不做定时轮询（会把 sdc1 的 I/O 再压上一层）。
local function r7s_log_verbose(fmt, ...)
    local ok, dbg = pcall(function()
        return require("device/r7s/debug")
    end)
    if not ok or not dbg or not dbg.verbose() then return end
    local ok2, msg = pcall(string.format, fmt, ...)
    local line = os.date("%Y-%m-%d %H:%M:%S") .. " up=" .. r7s_uptime() ..
        " [V] " .. (ok2 and msg or "fmt-error") .. "\n"
    local f = io.open(POWER_LOG_FILE, "a")
    if f then
        f:write(line)
        f:close()
    end
end

--- 采一份「链路快照」写进详细日志 —— 用来证明「电源键全程没碰 WiFi」。
--- 只读 /sys 与 /proc，不做任何网络操作。
local function r7s_net_snapshot()
    local function rd(p)
        local f = io.open(p, "r")
        if not f then return "?" end
        local v = f:read("*all") or ""
        f:close()
        return (v:gsub("%s+", " "))
    end
    local carrier = rd("/sys/class/net/wlan0/carrier")
    local oper = rd("/sys/class/net/wlan0/operstate")
    local ip = "?"
    local f = io.open("/proc/net/fib_trie", "r")
    if f then
        local content = f:read("*all") or ""
        f:close()
        -- 只取第一个 192.168/10.x 网段的本地地址那一行（够用即可）
        ip = content:match("(%d+%.%d+%.%d+%.%d+)/%d+") or "?"
    end
    return ("carrier=%s oper=%s ip=%s"):format(carrier, oper, ip)
end

local function r7s_power_mode()
    local f = io.open(POWER_MODE_FILE, "r")
    if not f then return "screen" end
    local v = f:read("*all") or ""
    f:close()
    v = v:gsub("%s+", "")
    if v == "off" or v == "suspend" or v == "screen" then return v end
    r7s_log("r7s_power_mode 内容不认识（%q），按 screen 处理", v)
    return "screen"
end

-- ============================================================================
-- 电源键状态查询（EVIOCGKEY）
--
-- `device/r7s/powerkey` 用 `EVIOCGKEY` 直接问内核
-- 「此刻 KEY_POWER 按着没有」（ioctl `0x80604518`，本机实测 rc=96，
-- 编码推导见该模块的注释）。
--
-- ★ **它现在是「长按关机提示」的硬依赖**（2026-10-26）：
--   「松手」才知道按住多久，可是**关机提示必须在他还按着的时候刷** ——
--   松手 ⇒ PMIC 取消断电 ⇒ 设备其实还活着 ⇒ 那时刷「正在关机」是误导。
--   ⇒ 只能靠它回答「此刻还按着没有」。
--   拿不到它（require 失败 / ioctl 异常）⇒ 长按提示刷不出来，
--   但**短按功能完全不受影响**（短按只依赖 press/release 事件流）。
--
-- require 失败也不致命（返回 nil ⇒ 上层按「查不到」处理）。
-- ============================================================================
local r7s_powerkey = nil
do
    local ok, mod = pcall(require, "device/r7s/powerkey")
    if ok then r7s_powerkey = mod end
end

--- 返回 true=已松开 / false=还按着 / nil=查不到（不知道）
local function r7s_powerkey_released_now()
    if not r7s_powerkey then return nil end
    local ok, res = pcall(r7s_powerkey.released)
    if not ok then return nil end
    return res
end

-- 注册 PowerPress 处理器（通用路径缺这一步 ⇒ 电源键没人接）。
-- setEventHandlers 是设备级钩子：Generic.init → _setEventHandlers →
-- setEventHandlers（generic/device.lua:1017 / 1079）。
--
-- ⚠️ **只能用传进来的 `uimgr`，不能碰全局 `UIManager`**（2026-10-25 实测踩到）：
--   - `reader.lua:196` 是 `local UIManager = require("ui/uimanager")`
--     ⇒ **全局根本没有 `UIManager`**；
--   - `generic/device.lua:1005` 的 `UIManager = uimgr` 赋的是**它自己模块的
--     local**，别的模块看不见。
--   ⇒ 之前写 `UIManager.event_handlers.PowerPress = ...` 直接让 KOReader
--     起不来：`attempt to index global 'UIManager' (a nil value)`。
--   ⇒ 这段代码是在 `UIManager:init()` **内部**被调用的
--     （uimanager.lua:114 → generic/device.lua:1018 _UIManagerReady →
--     _setEventHandlers），所以也**不能**在这里 `require("ui/uimanager")`
--     （循环 require）。
--   ⇒ 正确做法：用参数 `uimgr`，并把它存下来供运行时用。
function Device:setEventHandlers(uimgr)
    Generic.setEventHandlers(self, uimgr)
    self.r7s_uimgr = uimgr
    -- 方向不跨视图漂移（2026-11-30）：**必须在 FileManager 建起来之前**置真
    -- ⇒ 放这里（setEventHandlers 早于 FileManager:showFiles）。
    self:r7s_lock_rotation_across_views()
    -- 重力旋转采样（2026-11-09）：**必须**挂在这里，不能挂 Device:init
    -- （见上面「重力旋转」整节的说明：UIManager 加载顺序 + setEventHandlers 重入）。
    self:r7s_gsensor_start(uimgr)
    -- 「用户离开」空闲判定（2026-11-03）：默认关（阈值 0），只广播信号不锁屏。
    self:r7s_idle_watch_start()

    -- ── 电源键：只认短按（2026-10-26，见上面「长按 vs 短按」整节）────────
    -- `PowerPress` = **按下瞬间**就到的事件 ⇒ 直接在这里动作 ⇒ 长按必然先刷锁屏。
    -- 改成：按下只「起表」，由 `PowerRelease`（= 松手）来拍板。
    uimgr.event_handlers.PowerPress = function()
        self:r7s_on_power_press()
    end
    uimgr.event_handlers.PowerRelease = function()
        self:r7s_on_power_release()
    end
    -- 开机镜像：把上一轮的 /tmp 电源日志并进 /user 的持久副本。
    -- ⚠️ 延后 20 s：镜像是一次卡写（慢），别挡 KOReader 启动。
    uimgr:scheduleIn(20, r7s_power_log_mirror)

    -- 预热关机屏要用的**中文字体**（2026-10-27 真机实测加的）。
    --
    -- Noto CJK 有 **16 MB**，第一次 `Font:getFace` 要把它整个读进 Freetype。
    -- ⚠️ **实测数字（别再夸大）**：探针实测冷取一次 84px 的脸 **0.100 s**、
    --    缓存命中 **0.000 s**、整个 `ShutdownScreen:new{}` 只要 **0.010 s**
    --    ⇒ 字体本身不是大头，但**冷读 16 MB 落在正在变坏的卡上**时最坏能到 ~1 s
    --    ⇒ 而关机屏的 widget 是**长按判定之后**才 new 的
    --    ⇒ 这笔开销会落在「提示屏要在 6.0 s 切电前刷出来」的**关键路径**上。
    -- ⇒ 在这里（启动后 5 s，不赶时间）先付掉。
    --
    -- ⚠️⚠️ **必须延后，不能在 `Device:init()` 里 require**（2026-10-27 实测踩到）：
    --    `device/r7s/shutdown` → `ui/widget/textboxwidget` → … → 有模块
    --    在**加载期** require `device` ⇒ 而 `Device:init()` 正处在
    --    `require("device")` 之中 ⇒ **循环 require** ⇒
    --    `loop or previous error loading module 'ui/widget/infomessage'`
    --    ⇒ **KOReader 整个起不来**（2026-10-27 15:2x 实测）。
    -- ⇒ 延到 5 s 后再 require，那时 `device` 已经加载完。
    -- ⚠️ 再用 pcall 包一层：字体预热失败**绝不能**让 KOReader 起不来。
    uimgr:scheduleIn(5, function()
        pcall(function()
            local ok_mod, ShutdownScreen = pcall(require, "device/r7s/shutdown")
            if ok_mod and ShutdownScreen and ShutdownScreen.prewarm then
                ShutdownScreen.prewarm(self.screen:getWidth(), self.screen:getHeight())
            end
        end)
    end)
    -- 启动摘要（详细日志模式才有）。放在这里而不是 Device:init()，是因为
    -- r7s_log_verbose 定义在本文件靠后 —— init() 早于它，词法上取不到。
    local stack = uimgr and uimgr._window_stack
    r7s_log_verbose("KOReader 启动：屏幕 %dx%d；窗口栈 %d 个；链路 %s",
        self.screen and self.screen:getWidth() or 0,
        self.screen and self.screen:getHeight() or 0,
        stack and #stack or 0,
        r7s_net_snapshot())
end

--- 电源键**按下**：记下时刻 + 起一个**短命**的监视器。
---
--- 为什么除了「记时刻」还要监视器（2026-10-26，见下面「关机提示」整节）：
---   「松手」才知道按住多久，可是**关机提示必须在他还按着的时候刷** ——
---   松手 ⇒ PMIC 取消断电 ⇒ 设备其实还活着 ⇒ 那时刷「正在关机」是误导。
---   ⇒ 需要一个能在「还按着」时独立成立的判据：**EVIOCGKEY** 问内核
---   「此刻 KEY_POWER 按着没有」。
function Device:r7s_on_power_press()
    -- ⚠️ **吞掉「PMIC 取消断电」后补发的那一次按下**（2026-11-06 真机实录）：
    --    用户长按到判为长按 → 又松手 ⇒ PMIC 取消断电 ⇒ 驱动随后补发一对
    --    press/release（held=**0 ms**）：14:04:26.02 取消断电 → 14:04:26.66 补发
    --    （间隔 0.64 s）⇒ 以前那一对被当成**真短按** ⇒ **触发锁屏**
    --    ⇒ 用户看到「长按关机反而把屏幕锁了」（面板账本 14:04:27 那两帧
    --    `cls=ScreenSaver` 就是这么来的）。
    --    ⇒ 这里立一个**时间窗**：取消断电后 1.2 s 内来的按下直接忽略。
    --      为什么是时间窗、不是永久标志：设备没断电 ⇒ 同一个 KOReader 实例还活着
    --      ⇒ 永久标志会把用户**之后**的正常按键也吞掉。
    local up_now = r7s_activity_now()
    if up_now and self.r7s_power_swallow_until and up_now < self.r7s_power_swallow_until then
        self.r7s_power_swallow_until = nil
        self.r7s_power_done = true      -- 这一轮**什么都不做**（随后的 release 也一并吞掉）
        self.r7s_power_long = false
        r7s_log("电源键：忽略「PMIC 取消断电」后补发的那一次按下（不锁屏）")
        return
    end
    -- ★★ **已提交状态下又按下 = 重来一次**（2026-11-07）：
    --   「提交不可撤销」约束的是**这一轮长按的松手**，不是「用户再也碰不了电源键」。
    --   现实是：如果用户在「提交点 → press+6.00 s」那 1.69 s 里松了手，
    --   PMU 取消切电 ⇒ **设备还活着**、屏上停在「已关机」⇒ 用户需要一条出路。
    --   ⇒ 再按一次电源键 ⇒ 撤掉这屏、回到原界面，并**重新起一轮监视器**
    --     （再连续按住 6 s 就会真的断电 —— PMU 的计时器随新的一次按下重新开始）。
    if self.r7s_power_committed then
        r7s_log("电源键：已提交态下再次按下 ⇒ 撤掉「已关机」屏、重新开始一轮")
        self.r7s_power_committed = false
        self:r7s_cancel_shutdown_screen("提交后再次按下 ⇒ 重来一次")
    end
    self.r7s_power_press_time = r7s_now()
    self.r7s_power_released = false
    self.r7s_power_done = false
    self.r7s_power_long = false
    -- ⚠️ **按压序号**：每一轮按下 +1。
    --   三个定时任务（提示屏 / 终态 / 安全网）都排在这一轮上，但它们的到期时间
    --   可能**落在下一轮长按之后**（用户连按、或上一轮提前松手又按）⇒ 每个回调
    --   都要用这个序号核对「我还是这一轮吗」，否则**上一轮的任务会弄坏下一轮**。
    --   2026-10-27 00:58 实测的坑：上一轮排的安全网在下一轮按下后 3.75 s 就把
    --   下一轮的提示屏撤了 ⇒ 用户**还按着**，屏上却已经弹回原界面。
    self.r7s_power_seq = (self.r7s_power_seq or 0) + 1
    -- 监视器轨迹：一次按压的采样摘要，按压结束时写进日志。
    -- ⚠️ **无条件**记录（不依赖 debug 开关）：电源键是低频事件，一次按压
    --    最多十几行 SD 卡，换来「下次不用再瞎猜」——2026-10-26 这次就是
    --    因为 verbose 开关从没拨过，出了「长按无提示」完全看不到内部状态。
    self.r7s_mon_trace = {}
    self:r7s_power_monitor_start()
    r7s_log("电源键：按下（起监视器）")
end

--- 把这一轮监视器的采样摘要写进日志（一行）。
function Device:r7s_power_trace_dump(why)
    local t = self.r7s_mon_trace
    self.r7s_mon_trace = nil
    if not t or #t == 0 then return end
    r7s_log("电源键监视器轨迹（%s）：%s", tostring(why), table.concat(t, " "))
end

--- 长按监视器：每 100 ms 问一次内核「还按着没有」。
---
--- 它只活在「按下 → 判定出长短」这 1.5 秒窗口里：
---   · 到 1500 ms 且**还按着** ⇒ 判长按 ⇒ 刷关机提示 ⇒ 停
---     （后面交给 release 事件：用户中途松手 ⇒ 撤掉提示）
---   · 到 1500 ms 且**已松开** ⇒ 这不是长按 ⇒ 走短按路径
---   · 查不到（EVIOCGKEY 异常）⇒ 保守：再等一轮，最坏由 release 事件兜底
function Device:r7s_power_monitor_start()
    self:r7s_power_monitor_stop()
    local uimgr = self.r7s_uimgr
    if not uimgr then return end
    -- ⚠️ `UIManager:scheduleIn` **不返回任何东西**（uimanager.lua:335 没有
    --   return），而 `UIManager:unschedule(action)` 是按**函数引用**匹配的
    --   （uimanager.lua:440：遍历 task_queue 找 `action == fn`）。
    --   ⇒ 必须自己把那个函数存下来，否则**永远取消不掉**这一轮监视。
    local fn = function()
        self.r7s_power_timer = nil
        self:r7s_power_monitor_tick()
    end
    self.r7s_power_timer = fn
    uimgr:scheduleIn(POWER_MONITOR_INTERVAL_S, fn)
end

function Device:r7s_power_monitor_stop()
    local uimgr = self.r7s_uimgr
    if uimgr and self.r7s_power_timer then
        pcall(function() uimgr:unschedule(self.r7s_power_timer) end)
    end
    self.r7s_power_timer = nil
end

function Device:r7s_power_monitor_tick()
    if self.r7s_power_done then return end
    local tr = self.r7s_mon_trace
    local held = self:r7s_power_held_ms()
    if not held then
        if tr then tr[#tr + 1] = "held=?clock" end
        self:r7s_power_trace_dump("放弃：拿不到时钟")
        return
    end
    if held < POWER_LONG_PRESS_MS then
        if tr then tr[#tr + 1] = ("held=%d"):format(held) end
        self:r7s_power_monitor_start()   -- 还没到阈值 ⇒ 继续等
        return
    end
    -- true=已松开 / false=还按着 / nil=查不到
    local released = r7s_powerkey_released_now()
    if tr then
        tr[#tr + 1] = ("held=%d released=%s"):format(held, tostring(released))
    end
    if released == nil then
        -- 查不到 ⇒ 保守：再等一轮（别把长按误判成短按去锁屏）
        self:r7s_power_monitor_start()
        return
    end
    if released then
        -- 已经松开了 ⇒ 不是长按（或用户长按后提前松手）
        -- ⇒ 走 release 路径。幂等：真正的 release 事件到了也不会重复执行。
        self:r7s_on_power_release()
        return
    end
    -- 还按着 ⇒ **长按确认** ⇒ 刷关机提示
    -- （PMIC 会在 %d ms 时硬切电 ⇒ e-ink 保留这一帧 ⇒ 用户看出「在关机」）
    self.r7s_power_done = true
    self.r7s_power_long = true
    self:r7s_power_monitor_stop()
    self:r7s_power_trace_dump("长按确认")
    r7s_log("电源键：按住 %d ms 且**仍按着** ⇒ 判为长按 ⇒ 准备关机序列（PMIC 将在 %d ms 时硬切电）",
        held, POWER_OFF_MS)
    self:r7s_begin_shutdown_sequence()
end

--- 电源键**松手**：按「按住时长」判定短按/长按。
function Device:r7s_on_power_release()
    self.r7s_power_released = true
    self:r7s_power_monitor_stop()
    -- ★★ **提交点之后：关机不可撤销**（2026-11-07 用户拍板）
    --   「出现『已关机』字样的那一刻就是提交点，此后松手不允许取消」
    --   ⇒ 这一次的松手**只记日志**，**不撤屏、不回正文界面**。
    --     （原厂同款：原厂那条链上根本没有「取消」这一步，见上面那段注释。）
    --   ⇒ 设备会不会真的断电，取决于 **PMU 的 6 s 计时器**：
    --     · 用户一直按着 ⇒ press+6.00 s 硬切电 ⇒ 屏上冻住「已关机」✓
    --     · 用户提前松手 ⇒ PMU 取消 ⇒ 设备还活着（安全网会来说明这件事）。
    if self.r7s_power_committed then
        r7s_log("电源键：**已提交**（终态「已关机」已上屏）⇒ 忽略这次松手，不再撤销关机")
        -- ⚠️ **仍然要吞掉 PMIC 补发的那一次按下**（held=0 ms）：
        --    松手同样会取消 PMU 的切电计时 ⇒ 驱动照样会补发一对 press/release
        --    ⇒ 那一对会被当成**真短按** ⇒ **触发锁屏**（bug A 的同一根因）。
        local up_now = r7s_activity_now()
        if up_now then
            self.r7s_power_swallow_until = up_now + 1.2
        end
        return
    end
    if self.r7s_power_done then
        -- 已经有结论了。若结论是「长按 ⇒ 已刷关机提示」，
        -- 这次 release 说明用户**中途松手** ⇒ PMIC 取消断电
        --（2026-10-26 实测：长按 3102 ms 松手后设备并没有断电）
        -- ⇒ 必须把关机提示撤掉，否则屏上会一直写着「正在关机」。
        if self.r7s_power_long then
            r7s_log("电源键：长按后松手 ⇒ PMIC 取消断电 ⇒ 撤掉关机提示")
            self:r7s_cancel_shutdown_screen()
            -- 取消就取消干净：置 false ⇒ 后面那个「PMIC 该切电了」的安全网不再动作
            self.r7s_power_long = false
            -- ⚠️ 立一个**时间窗**：吞掉紧随其后的补发按下（held=0 ms），
            --    否则那一对会被当成真短按 ⇒ **触发锁屏**（2026-11-06 真机实录，
            --    14:04:26 取消断电 → 14:04:26.66 补发 → 14:04:27 锁屏上屏）。
            --    窗口 1.2 s：实测间隔 0.64 s，留一倍余量；
            --    又不至于把用户**之后**的正常按键也吞掉。
            local up_now = r7s_activity_now()
            if up_now then
                self.r7s_power_swallow_until = up_now + 1.2
            end
        end
        return
    end
    self.r7s_power_done = true
    local held_ms = self:r7s_power_held_ms()
    self:r7s_power_trace_dump("松手")
    if held_ms and held_ms >= POWER_LONG_PRESS_MS then
        r7s_log("电源键：松手，但按住 %d ms（≥%d）⇒ 判为长按，忽略（PMIC 会自己断电）",
            held_ms, POWER_LONG_PRESS_MS)
        return
    end
    r7s_log("电源键：松手（按住 %s ms）⇒ 短按，执行动作",
        held_ms and tostring(held_ms) or "?")
    self:onPowerEvent("Power")
end

--- 按住的时长（ms）。拿不到时钟就返回 nil。
function Device:r7s_power_held_ms()
    local t0 = self.r7s_power_press_time
    if not t0 then return nil end
    local now = r7s_now()
    if not now then return nil end
    local ok, time = pcall(require, "ui/time")
    if not ok then return nil end
    return time.to_ms(now - t0)
end

function Device:onPowerEvent(ev)
    -- 只接管 "Power"；Suspend/Resume 之类交给通用实现
    if ev ~= "Power" then
        return Generic.onPowerEvent(self, ev)
    end

    local mode = r7s_power_mode()
    r7s_log_verbose("电源键事件：ev=%s mode=%s", tostring(ev), mode)
    if mode == "off" then
        r7s_log("电源键：被 r7s_power_mode=off 忽略")
        return
    end
    if mode == "suspend" then
        -- v2 预留档位，**故意还没实现**：真挂起 ⇒ WiFi 断 ⇒ telnet 断。
        r7s_log("电源键：r7s_power_mode=suspend 还没实现（挂起会断 WiFi），按 screen 处理")
        mode = "screen"
    end

    if self.r7s_screen_off then
        -- ---------------- 唤醒 ----------------
        r7s_log_verbose("电源键 => 唤醒分支；链路 %s", r7s_net_snapshot())
        -- ⚠ 2026-11-22：**恢复后隔离窗已撤掉**（原因见上面 `r7s_last_resume_at` 那段大注释）。
        --   ⇒ 现在**一次按键即解锁**（与原厂一致：原厂也是按一下）。
        --   ⇒ 「闹钟唤醒 = 仍锁着」那条不变量**不受影响**
        --     （闹钟/幽灵唤醒根本不产生按键事件 ⇒ 走不到这里）。
        -- ⚠ 遗留风险的观测点：若这次解锁紧跟在一次 resume 之后，
        --   打一条醒目日志 ⇒ 用来判定「厂商闹钟唤醒会不会也发按键事件」。
        local up_now = r7s_activity_now()
        if up_now and r7s_last_resume_at > 0 and (up_now - r7s_last_resume_at) <= 15 then
            r7s_log("⚠ 电源键：自整机挂起恢复后 %d 秒内到达 ⇒ 解锁（若是闹钟唤醒则说明闹钟也发了按键事件）",
                tostring(up_now - r7s_last_resume_at))
        end
        self:unlock_screen()
    else
        -- ---------------- 息屏 = 显示锁屏 ----------------
        r7s_log_verbose("电源键 => 锁屏分支；链路 %s", r7s_net_snapshot())
        -- ⚠️ `key_lock = true` ⇒ 上锁后有一段**宽限期**（2026-11-15）：
        --    框架屏保会被**任何按键**关掉，而框架上锁要整屏刷一次（≈1 s，堵住输入线程）
        --    ⇒ 这个键会把自己刚建的锁屏关掉 ⇒ 宽限期内忽略按键/点屏。
        self:lock_screen({ key_lock = true, from = "电源键" })
    end
end

-- ============================================================================
-- 锁屏（2026-10-26 初版；2026-11-03 改成**框架 screensaver 栈**）
--
-- 初版：端口自己造一个 widget、`uimgr:show()`，解锁时再
-- `setDirty("all","full")` + `forceRePaint()`。
-- 现在改成**挂框架的 screensaver 栈**（`frontend/device/r7s/screensaver.lua`
-- = `ScreenSaverWidget` 的子类，内容还是我们自己画的 K 图案）：
--   - 关闭语义交给框架（`onClose` → `UIManager:close(self, "full")`）
--     ⇒ **不再**需要手动 `setDirty`/`forceRePaint`（"full" 这一刷就是全刷）；
--   - 关闭后的收尾（开前光 + 广播 "Resume"）由
--     `R7sScreenSaver:onCloseWidget` → `Device:r7s_lock_screen_closed()` 做。
--
-- 为什么**默认**不走 KOReader 自带的 `Screensaver:show()`（那是**策略层**）：
--   - 我们要的是自己的图案，不是上游那套图片/文字样式；
--   - 上游 `ui/screensaver` 的**模块作用域**有 25 个 require ⇒ 首次加载要读
--     几百 KB Lua 源码（这张卡的 RTO ≈1 s）⇒ 锁屏会迟到几秒。
--     ⇒ K 那条路只借它的**容器**（`ScreenSaverWidget`），不加载 `ui/screensaver` 自己。
--   - ⚠️ 「上游 screensaver 在 portrait 下会切屏幕旋转」这个理由**已被证伪**
--     （`screensaver.lua:330` 的 `modeExpectsPortrait()` 只对图片类模式为真，
--     而我们的 `getRotationMode()` 返回 UPRIGHT ⇒ 那个分支不会进），
--     别再拿它当依据 —— 见 `r7s-lockscreen.lua` 的文件头。
--
-- ⚠️ **2026-11-05：框架那条路改成「可选」**（用户：「K 锁屏先留一下，我想看框架屏保
--   的效果」）⇒ `supportsScreensaver()` 已改成 **true**，`/user/r7s_lock_style`
--   选 "framework" 时就走 `Screensaver:setup()+show()`（书封面等，**会闪一下**）。
--   ⇒ 上面的「只借容器」是 **K 那条路**的做法；框架那条路是**用户选的**。
--
-- 设计依据：`docs/06-koreader-port/2026-11-03-lockscreen-screensaver-and-user-away-signal-spec.md`
-- ============================================================================

-- ============================================================================
-- 框架屏保 widget 的重绑（2026-11-15）
-- ============================================================================
--
-- 框架那条路（`Screensaver:setup()+show()`）有两个坑，**都在 widget 实例上修，
-- 不改框架源码**：
--
--   ① **关闭时不重画** ⇒ 残影
--      框架的 `ScreenSaverWidget:onClose` → `UIManager:close(self)` ——
--      **不带刷新参数** ⇒ `_refresh(nil)` ⇒ **一个像素都不重画**
--      ⇒ e-ink 保留最后一帧 ⇒「屏幕看着像锁着、其实 KOReader 已解锁」
--      （2026-11-15 19:13 真机实录：19:13:10 锁屏被关、屏上还是锁屏那一帧）。
--
--   ② **用来上锁的那一下按键，会把它自己刚建的锁屏关掉**
--      框架基类是**赋值**绑定：`ScreenSaverWidget.onAnyKeyPressed = ScreenSaverWidget.onClose`
--      ⇒ 任何按键都关它；而框架上锁要**整屏 GC16 刷新**（墨水屏刷灰度图躲不掉，
--      ≈1 s 的 SD I/O）⇒ **输入线程被阻塞** ⇒ 电源键事件的「派发给顶层 widget」
--      那一段，等锁屏建好之后才跑 ⇒ **它关掉了自己的锁屏**
--      （实录：19:13:08 按键 ⇒ 19:13:09 show ⇒ 19:13:10 close）。
--
-- ⇒ 修法：
--   a. 关闭重绑成**带 `"full"`** ⇒ 关掉会重画 ⇒ **不留残帧**；
--   b. **「用电源键上锁」之后有一段宽限期**：忽略按键与点屏
--      ⇒ ① 上锁那一下按键碰不到它；② 锁屏瞬间手指还在屏上的同一笔触摸
--      （2026-11-05 那个 bug 的同一类）也不会立刻把它解开。
--      ⚠️ **只给「电源键上锁」加宽限期**：自动上锁是定时器触发的、没有按键在途，
--      ⇒ 用户随后点一下应该能马上解锁（不能连这个也吞掉）。
--
-- ⚠️ 宽限期时长 4 s 的依据：框架 `Screensaver:show()` 的整屏刷新实测 ≈1–2 s
--    （2026-11-15 19:13:08.04 按键 → 19:13:10 才派发到 widget）⇒ 4 s 留够余量
--    （那张 SD 卡在变坏，慢的时候可能更久）。残余风险：刷新超过 4 s 时旧毛病会复现。
local R7S_LOCK_GRACE_SEC = 4

--- 还在宽限期里吗？（只有「电源键上锁」才置 `locked_at`）
--- ⚠️ 时钟用 `/proc/uptime` 的整秒（单调、单位是秒）—— 见 `r7s_activity_now` 的说明。
local function r7s_lock_in_grace(locked_at)
    if not locked_at then return false end
    local now = r7s_activity_now()
    if not now then return false end
    return (now - locked_at) < R7S_LOCK_GRACE_SEC
end

--- 把框架屏保 widget 的关闭语义重绑成我们要的那样。
--- @param uimgr table UIManager
--- @param w table 框架的 screensaver widget（内容那个；手势锁那个见 `skip_tap`）
--- @param locked_at number|nil 上锁时刻（uptime 秒）；非 nil ⇒ 启用宽限期
--- @param skip_tap boolean true ⇒ **不要**改 `onTap`（手势锁 widget 的点屏是解锁手势）
local function r7s_rebind_framework_lock(uimgr, w, locked_at, skip_tap)
    if not (uimgr and w) then return end
    w.onClose = function(_, arg)
        -- ⚠️ `keep_screensaver` 是框架给 poweroff/reboot 留画面的约定 ⇒ 必须放行。
        if arg and arg.keep_screensaver then return true end
        -- 框架基类的 `onClose` 还会撤掉「延迟关闭」的定时器 ⇒ 照做（无害）。
        pcall(function()
            local Screensaver = package.loaded["ui/screensaver"]
            if Screensaver and Screensaver.delayed_close then
                uimgr:unschedule(Screensaver.close_widget)
            end
        end)
        -- ⚠️ **宽限期**：上锁那一下按键 / 同一笔触摸 ⇒ 吞掉，不让它把锁解开。
        if r7s_lock_in_grace(locked_at) then return true end
        -- ⚠️ 必须带 `"full"`：无参 close ⇒ `_refresh(nil)` 直接 return（什么都不刷）
        --    ⇒ 残影（这正是框架那条路的老毛病）。
        uimgr:close(w, "full")
        return true
    end
    -- ⚠️ 这三个是框架基类的**赋值**绑定 ⇒ 改**实例**字段就能遮住它们
    --    （框架派发时走的是实例 ⇒ `widget.onAnyKeyPressed` 取到我们的版本）。
    w.onAnyKeyPressed   = function() return w.onClose(w) end
    w.onExitScreensaver = function() return w.onClose(w) end
    if not skip_tap then
        -- ⚠️ `onTap` 同理：框架的 `onTap = onClose`（无参 close）⇒ 点屏解锁会留残帧
        --    ⇒ 换成带 "full" 的关闭 ⇒ **点屏解锁也会重画**。
        w.onTap = function() return w.onClose(w) end
    end
end

function Device:lock_screen(opts)
    local uimgr = self.r7s_uimgr
    -- ⚠️ **不复用旧 widget**：被 `UIManager:close` 关掉的 widget 不能再次 show
    --    （SPEC G15）⇒ 只看状态。
    if self.r7s_lock then
        -- ⚠⚠ **措辞必须带「来源」（2026-11-22 深夜订正）**：
        --   这行早退日志**曾经只写「电源键 => 已在锁屏，忽略」** ⇒
        --   但 `lock_screen()` 有**三个**调用方：
        --     ① `onPowerEvent` 的锁屏分支（**真·电源键**，传 `key_lock = true`）
        --     ② `r7s_suspend_resumed_lock`（**从整机挂起恢复后的强制上锁**）
        --     ③ 空闲 tick 的**自动上锁**
        --   而 ② 走进来时**设备本来就锁着** ⇒ 必然走这个早退分支 ⇒
        --   ⇒ **恢复路径也会打出「电源键」三个字** ⇒ 曾被误读成「有按键事件」，
        --      进而把「设备自己醒」误判成「人按的」（SPEC 第 71 条已按此订正）。
        --   ⇒ **判别法（可复用）**：**真按键会打「电源键：按下 → 电源键：松手」成对轨迹**；
        --      **只有恢复/自动路径才只有这一行孤零零的「已在锁屏，忽略」**。
        --   ⇒ 这里把来源写进日志 ⇒ 以后一眼可分，不用再靠推理。
        local src = (opts and opts.from) or "未知来源"
        r7s_log("已在锁屏，忽略本次上锁请求（来源：%s）", tostring(src))
        return
    end
    self.r7s_screen_off = true

    -- ⚠️ **宽限期只给「电源键上锁」**（2026-11-15）：自动上锁是定时器触发的、
    --    没有按键在途 ⇒ 用户随后点一下应该能**马上**解锁（不能连这个也吞掉）。
    --    `opts.key_lock` 由 `Device:onPowerEvent` 传进来。
    local locked_at = nil
    if opts and opts.key_lock then locked_at = r7s_activity_now() end

    -- ⚠️ **锁屏样式（2026-11-05）**：K 图案 vs 框架屏保（书封面等）。
    --    样式用**缓存**（不读盘）；`self.r7s_lock_style_now` 记下这次用的是哪条
    --    ⇒ 解锁时才知道该走哪条收尾（框架那条我们听不到它的关闭事件）。
    local style = self:r7s_lock_style()
    self.r7s_lock_style_now = style

    local shown = false
    if style == R7S_LOCK_STYLE_FRAMEWORK then
        -- 框架策略层：`Screensaver:setup()`（读 `screensaver_type`、备内容）
        --            + `Screensaver:show()`（自己上屏 ⇒ **"full"** ⇒ 会闪一下）
        --
        -- ⚠️ **不要顶层 require("ui/screensaver")**：它的模块作用域有 25 个 require
        --    ⇒ 第一次上锁会迟到几秒（那张坏卡的 RTO ≈1 s）。
        --    ⇒ 在**函数内** require ⇒ 只有选这条路的用户吃这个代价。
        local ok, sv = pcall(function()
            local Screensaver = require("ui/screensaver")
            -- ⚠️ `screensaver_type` 停在 "disable" ⇒ `Screensaver:show()` **直接 return**
            --    （`screensaver.lua:462-464`：type=disable 且无消息、无手势锁 ⇒ 没东西可画）
            --    ⇒ 锁屏看起来「完全没反应」⇒ 兜底写成 "cover"（书封面）。
            --    用户 afterwards 可以在框架的「Sleep screen」菜单里改（我们已开
            --    `supportsScreensaver` ⇒ 那个菜单会出现）。
            if type(G_reader_settings) == "table" then
                local okr, rs = pcall(function()
                    local t = G_reader_settings:readSetting("screensaver_type")
                    if not t or t == "disable" then
                        G_reader_settings:saveSetting("screensaver_type", "cover")
                    end
                end)
                if not okr then logger.warn("r7s: 读 screensaver_type 失败：", tostring(rs)) end
            end
            Screensaver:setup()
            Screensaver:show()
            return Screensaver
        end)
        if ok and sv then
            -- ⚠️ 记住「上了锁的那个 widget」：**I14 守卫**（锁屏时触摸不算「回来」）
            --    靠它判断「锁屏还在不在窗口栈上」⇒ 这里错了就会重现 11-05 那个 bug
            --    （Suspend 后同秒 Resume ⇒ 多计 2.5 分钟）。
            --    框架可能有两个 widget：手势锁那个在上面、内容那个在下面 ⇒ 取上面的。
            self.r7s_lock = sv.screensaver_lock_widget or sv.screensaver_widget
            if self.r7s_lock then
                -- ⚠️ **重绑框架 widget 的关闭语义**（2026-11-15）：框架那条路
                --    ① 关闭不重画（留残帧）② 用来上锁的那一下按键会把自己刚建的
                --    锁屏关掉 ⇒ 在**实例**上修（不改框架源码），详见上面的说明。
                --    ⚠️ 手势锁 widget 的 `onTap` 是解锁手势 ⇒ 不能改（skip_tap）。
                local is_lock_widget = (sv.screensaver_lock_widget ~= nil)
                r7s_rebind_framework_lock(uimgr, self.r7s_lock, locked_at, is_lock_widget)
                shown = true
            else
                logger.warn("r7s: 框架屏保没建出 widget ⇒ 算「没画面」")
                self.r7s_lock = nil
            end
        else
            logger.warn("r7s: 框架屏保显示失败：", tostring(sv))
            self.r7s_lock = nil
        end
    elseif uimgr then
        local ok, ss = pcall(function()
            local R7sScreenSaver = require("device/r7s/screensaver")
            return R7sScreenSaver:new{}
        end)
        if ok and ss then
            self.r7s_lock = ss
            -- ⚠️ **show 与 setIgnoreTouchInput 必须分开两个 pcall**（2026-11-03 订正）：
            --    原来两者在一个 pcall 里 ⇒ 后者一抛（哪怕几乎不可能）就会变成
            --    `shown = false; self.r7s_lock = nil`，**可 widget 已经在栈上了**
            --    ⇒ 之后按电源键走 unlock 分支（had_widget=false）**却不关那个 widget**
            --    ⇒ K 留在屏上，再按又叠一层。
            -- ⚠️ **2026-11-04 订正：`"partial"` 而不是 `"full"`** ——
            --   框架 `Screensaver:show()` 用 `"full"`，那是从「刷得全」的角度想的；
            --   但在本机端口上 `"full"` = **升格**（`fb_sunxi.device.lua`：
            --   `refreshFullImp` 写 `_r7s_req="full"` ⇒ 端口判定 `is_escalation`
            --   ⇒ 走 GC16 整屏波形）⇒ **锁屏时黑闪一下再白一下**
            --   （用户实测：「展示 K 之后闪白两次，体验很差」）。
            --
            --   `"partial"`（**不带 region**）⇒ `uimanager.lua` 的 `_refresh` 会把
            --   region 补成**整屏**（`region = region or Geom{0,0,W,H}`）
            --   ⇒ 锁屏照样**画全** ⇒ 设计文档里「局部刷新会画不全」那条**不成立**；
            --   但端口走的是 `refreshPartialImp` ⇒ **PARTIAL（只加黑、不闪）**。
            --
            --   ⚠️ **代价（物理限制，两全不了）**：e-ink 上「写白」＝「别碰黑颗粒」
            --   ⇒ PARTIAL **盖不掉**正文 ⇒ 锁屏时屏上是「**书页 + K + 提示字**」，
            --   不是干净的白底页。要干净白底**必须** GC16 ⇒ **必然闪**。
            --   ⇒ 我们选「不闪」；解锁那侧仍用 `"full"`（GC16）把 K 的黑像素擦掉、
            --   正文画干净 —— 那是**必须**的（PARTIAL 擦不掉黑 ⇒ K 会永久残留）。
            --
            --   ⚠️ **连带影响**：端口的「面板基线」在锁屏后是**不准**的
            --   （基线按缓冲合并 ⇒ 记成「白底 + K」，而面板上其实是「书页 + K」）。
            --   ⇒ 解锁那次 GC16 由 K 的黑像素触发（基线黑 → 缓冲白）⇒ **照样擦**
            --   ⇒ 擦完基线与面板重新一致（`S#53 GC16` + `S#54 GL16` 的实录）。
            local ok2 = pcall(function() uimgr:show(ss, "partial") end)
            if ok2 then
                shown = true
                -- 复刻 Screensaver:show() 的第 4 项（手势复原）。
                -- ⚠️ **框架其实白送**：`UIManager:show` 的尾部已经会做
                --    （`uimanager.lua:193-196`：手势被禁用过就复原，并打
                --    `_restored_input_gestures`，close 时再复原回去 —— `:278-281`）
                --    ⇒ 漏了它**也不会**点屏解不了锁（原 SPEC 的因果写错了，已订正）。
                -- ⚠️ **顺序不能换**：必须在 show **之后**调。
                --    若在 show 之前调 ⇒ `_input_gestures_disabled` 已被清掉
                --    ⇒ show 的复原分支不会跑 ⇒ `_restored_input_gestures` 不置位
                --    ⇒ close 不会把手势禁回去 ⇒ **悄悄改了框架语义**。
                pcall(function() uimgr:setIgnoreTouchInput(false) end)
                -- ⚠️ **先出画面，再广播 Suspend**（2026-11-03 订正）：
                --    `uimgr:show()` 只是**标脏**，真正的 paint 在本轮末尾的 `_repaint`
                --    ⇒ 而广播 Suspend 会**同步**跑 `ReaderStatistics:onSuspend`
                --    → `insertDB()`（一次 SQLite 事务）⇒ **一次** SD I/O 夹在
                --    「按电源键」与「K 出现」之间（这张卡的 RTO ≈1 s 就是端口
                --    注释里记过的那个数）。
                --    ⚠️ 这里的 SD 落盘**只有那一次**：`r7s_log` 写的是
                --    `/tmp/ko_r7s.log`（tmpfs，`POWER_LOG_FILE`），**不写 `/user`**。
                --    ⇒ 这里先 `forceRePaint()` 把锁屏画出来
                --    （`uimanager.lua:1326` = `_repaint()`；它画完就 `self._dirty[widget] = nil`
                --    ⇒ 本轮末尾**不会二次刷新**），让用户先看到 K，SD I/O 排在后面。
                --    ⚠️ **绝不能改成 scheduleIn 延后广播**：那会出现
                --    「Suspend 晚于下一次输入的 Resume」的倒序
                --    （此时 r7s_user_present 还是 true ⇒ 钩子里的 Resume 被幂等吞掉
                --    ⇒ 人明明回来了却停在 suspended）。**广播必须同步**。
                pcall(function() uimgr:forceRePaint() end)
            else
                logger.warn("r7s: 显示锁屏失败")
                -- show 抛了 ⇒ widget 可能已经半上栈 ⇒ 关掉它，别留残骸
                -- ⚠️ 上面那句 close 会**同步**触发 `onCloseWidget`
                --    （`UIManager:close` 先发 CloseWidget 再摘栈，uimanager.lua:225）
                --    ⇒ 它已经安排了「开前光 + 广播 Resume」的收尾（下一 tick）。
                --    而我们这一轮紧接着要广播 Suspend ⇒ 若不管，那个收尾会在
                --    下一 tick 把状态翻回「在场」⇒ **Suspend 紧接着 Resume**
                --    ⇒ 白忙一场（插件立刻恢复上报），前光还会被点亮。
                --    ⇒ ① epoch++ 让那个收尾对不上（作废它）
                --      ② 把「已息屏」补回来 —— 否则下一次按电源键会走**上锁**
                --        分支而不是解锁（SPEC §4.3 的降级态要求 `r7s_screen_off`
                --        仍为 true ⇒ 电源键仍能解锁）。
                pcall(function() uimgr:close(ss, "full") end)
                self.r7s_lock = nil
                r7s_lock_epoch = r7s_lock_epoch + 1
                self.r7s_screen_off = true
            end
        else
            logger.warn("r7s: 构造锁屏失败：", tostring(ss))
            self.r7s_lock = nil
        end
    end
    if not shown then
        -- 降级：没有画面 ⇒ **解锁只剩电源键**（点屏无效）。
        -- 必须记日志，否则用户以为设备死了（SPEC §7）。
        logger.warn("r7s: 锁屏画面不可用 ⇒ 只广播离开信号，解锁只能按电源键")
    end

    pcall(function() self.powerd:turnOffFrontlight() end)
    -- 「用户离开」⇒ 广播 "Suspend"（成对、幂等）
    r7s_set_user_present(false)

    -- ⚠️ **这里不能写「电源键」**（2026-11-06 实测后改的）：本函数**两条路都会进** ——
    --    ① 电源键上锁；② 「离开时自动上锁」（空闲 tick 调的就是它）。
    --    旧文案在**自动上锁**那次也写着「电源键 => 锁屏」⇒ 把人误导过一轮
    --    （看日志会以为有人按了电源键）。⇒ 触发原因由各自的调用方写。
    r7s_log("上锁（框架 screensaver 栈；WiFi 全程未动）")
    local stack = uimgr and uimgr._window_stack
    r7s_log_verbose("锁屏完成：窗口栈 %d 个；链路 %s",
        stack and #stack or 0, r7s_net_snapshot())
end

function Device:unlock_screen()
    self.r7s_screen_off = nil
    local uimgr = self.r7s_uimgr
    local had_widget = (self.r7s_lock ~= nil)
    if uimgr and self.r7s_lock then
        local w = self.r7s_lock
        -- ⚠️ **不在这里清 `self.r7s_lock`**：单一写入口在
        --    `R7sScreenSaver:onCloseWidget`（那里同时覆盖了**点屏解锁**这条路，
        --    而点屏根本不走本函数）。两处各写一半 ⇒ 状态机卡死（SPEC P0-2）。
        -- ⚠️ 必须传 "full"：无参 close ⇒ `_refresh(nil)` 直接 return（什么都不刷）
        --    ⇒ 残影（SPEC §4.3 / I8）
        pcall(function() uimgr:close(w, "full") end)
    end
    -- ⚠️ **框架屏保路径（2026-11-05）**：框架的 `ScreenSaverWidget:onCloseWidget`
    --    只广播 `"OutOfScreenSaver"`（`screensaverwidget.lua:74`），而这版 KOReader
    --    **没有 Device 级事件监听器**（`generic/device.lua` 里没有 `addListener`）
    --    ⇒ 我们听不到「它被关掉」⇒ **收尾必须我们自己来**：
    --    先清 `self.r7s_lock`（`r7s_lock_screen_closed` 的守卫会检查它），
    --    再调它 ⇒ 与 K 路径**同一时延**（下一 tick 开前光 + 广播 Resume）。
    if self.r7s_lock_style_now == R7S_LOCK_STYLE_FRAMEWORK and had_widget then
        self.r7s_lock = nil
        self:r7s_lock_screen_closed()
    end
    if not had_widget then
        -- 降级路径：没有画面可关 ⇒ 收尾只能在这里做（开前光 + 广播 Resume）
        pcall(function() self.powerd:turnOnFrontlight() end)
        r7s_set_user_present(true)
    end
    -- ⚠️ 有画面的路径**不在这里**开前光/广播 Resume：
    --    锁屏此刻还在窗口栈上（I8）⇒ 收尾由 R7sScreenSaver:onCloseWidget
    --    → r7s_lock_screen_closed() 在下一 tick 做。
    r7s_log("解锁（WiFi 全程未动）")
    local stack = uimgr and uimgr._window_stack
    r7s_log_verbose("解锁完成：窗口栈 %d 个；链路 %s",
        stack and #stack or 0, r7s_net_snapshot())
end

--- 设置「用户在场」状态并广播（成对、幂等 —— SPEC I6）。
--- ⚠️ 只是模块级状态机的**薄包装**：真正的实现在 `r7s_set_user_present`，
---    定义在 `r7sActivityStamp` **之前**（输入钩子要回调它）。
---    端口内部一律直接调模块级函数，这个方法只作对外接口（SPEC §4.3）。
--- @tparam boolean present true=在场（广播 "Resume"），false=离开（广播 "Suspend"）
function Device:r7s_set_user_present(present)
    r7s_set_user_present(present)
end

--- 当前锁屏样式（"k" / "framework"）。菜单要用。
--- ⚠️ 实现是**模块级**的 `r7s_lock_style_get`（见它的注释：那段代码在 `Device`
---    声明之前）⇒ 这里只是薄包装。
function Device:r7s_lock_style()
    return r7s_lock_style_get()
end

--- 设锁屏样式（"k" / "framework"）。菜单要用。
function Device:r7s_set_lock_style(style)
    return r7s_lock_style_set(style)
end

--- 「离开时自动上锁」开关（"on" / "off"）。菜单要用。
--- ⚠️ **默认关**（文件缺失 = off）⇒ 现有行为一点不变。
function Device:r7s_auto_lock()
    return r7s_auto_lock_get()
end

--- 设「离开时自动上锁」开关（"on" / "off"）。菜单要用。
function Device:r7s_set_auto_lock(v)
    return r7s_auto_lock_set(v)
end

-- ============================================================================
-- 「空闲自动挂起」（2026-11-13，方案 A）
-- ============================================================================
--
-- **为什么现在做这件事**：11-02 方案把「拔电 + 空闲 ⇒ 自动挂起」做成了**框架外**的
--   守护 `r7s_sleep_watch.sh`：另起一个阈值文件（`/user/r7s_autosuspend`）、
--   另起一个开关、而且**不在开机链**（重启就没了；2026-11-13 实测：压根没在跑）。
--   ⇒ 设备上「用户空闲」这件事有**两个互不相干的计时器**，而**没有一个负责真挂起**：
--     · 框架内（本文件）：空闲 tick → 广播 "Suspend" 给微信读书插件（只停报，不睡）
--     · 框架外（守护）：另起一套判据 + 另起一个开关，今天不工作
--   ⇒ 方案 A：**把真挂起接到框架内已有的空闲信号上** ⇒ 一个判据、一个开关。
--
-- **触发链（六条全满足才睡）**：
--   ① 开关 `/user/r7s_suspend` = "on"（**默认关** ⇒ 装机后行为零变化）
--   ② 空闲 tick 已判「用户离开」（阈值 = `/user/r7s_idle_seconds`，**复用现有旋钮**）
--   ③ 确认窗口（60 s）内用户**没回来**（活动戳没变）
--   ④ 闸门 `/tmp/ignorepowerbutton` **不在** ⇒ 保活档位允许睡（拔电 + 非 debug）
--   ⑤ 三源合一确认**没有外接供电**（ac/online、usb/online、battery/status）
--   ⑥ 原厂 qpe **不在**前台（KOReader 模式；原厂模式交给原厂自己管）
-- ⇒ 执行 `/opt/script/gotosleep`（厂商链：先拆 WiFi → 再 `alarm_suspend` 挂起）
--
-- ⚠⚠ **为什么走厂商链、而不是框架的 `Device:suspend()`**：
--   框架那条是 `rescheduleSuspend()` → 厂商脚本 ⇒ 里面先 `disableWifi()`
--   ⇒ 断链、guard 同步停摆 ⇒ 醒来前完全失联（AGENTS §0.1 铁律）。
--   厂商链 `/opt/script/gotosleep` → `gotosleep_suspend` 的**唤醒路径已在 10-25 真机验过**
--   （`PM: suspend entry/exit` + `gpio_keys_resume @@@ PL11`，睡 34 分 30 秒后被电源键正常唤醒）。
--   ⚠ 但厂商链**也会**拆 WiFi（`disconnect_wifi` / `disablewifi`）⇒
--   **醒来后必须靠 guard 重建链路**（P3 验收点：60 s 内恢复）。
--
-- ⚠ **默认关**：文件缺失 = 关 ⇒ 装上它，设备的行为与今天一模一样。

local R7S_SUSPEND_FILE = "/user/r7s_suspend"
local R7S_SUSPEND_ON = "on"
local R7S_SUSPEND_OFF = "off"
-- 二次确认窗口（秒）：判「离开」之后至少等这么久才真的睡 ⇒ 给一次反悔的机会。
--
-- ⚠ **产品上不再暴露这个数字**（2026-11-15 用户拍板）：菜单里只留**一个**
--   数字「空闲多久后睡下去」；两个数字并排看着是同一件事说了两遍。
--   ⇒ 这个窗口退回**内部常量**，只有两个用途：
--   ① **给锁屏壁纸的整屏刷新留时间** —— 上锁那一下是 e-ink 全屏 GC16 刷新
--      （实测 ≈1–2 s，而那张 SD 卡在变坏可能更久）⇒ 同一刻就挂起会把刷新
--      冻在半路 ⇒ 屏上留半张壁纸。10 s 足够画完。
--   ② 让「离开」到「睡下去」之间有个**极短的缝**，人就在跟前时可以点一下屏
--      解锁（= 你回来了 ⇒ 不睡）。锁屏期间的**幽灵触摸**不会取消它
--      （2026-11-15 的修复：锁屏期间不刷活动戳）。
-- ⚠ **文件 `/user/r7s_suspend_confirm` 可覆盖它**（武装那一刻读一次）
--   ⇒ 那是**测试/高级用的钩子**（P8 验收要用 300 秒的宽窗口），
--   菜单里不暴露，别把它当产品设置。
local R7S_SUSPEND_CONFIRM_SEC = 10
-- ⚠ **窗口长度做成可配**（2026-11-15）：固定 60 s 在真机上没法验收 ——
--    用户不可能掐着秒表在锁屏上划一下（2026-11-15 连续两轮都错过了窗口，
--    两轮都变成「窗口内零输入」⇒ 修复始终没被检验到）。
--    ⇒ 文件 `/user/r7s_suspend_confirm` 里写秒数即可（缺/非法 ⇒ 默认 60）。
--    ★ **在「武装」那一刻读一次**（不是每个 tick 都读）⇒
--      ① 改完**不用重启**，下一次武装就生效；
--      ② 对那张坏卡的 I/O 仍然只有「每轮一次」。
local R7S_SUSPEND_CONFIRM_FILE = "/user/r7s_suspend_confirm"
local R7S_SUSPEND_CONFIRM_MIN = 10
local R7S_SUSPEND_CONFIRM_MAX = 3600
-- 厂商挂起链与它的闸门（闸门由 guard 的 keepawake() 维护）。
local R7S_GOTOSLEEP = "/opt/script/gotosleep"
local R7S_VENDOR_GATE = "/tmp/ignorepowerbutton"

-- 待挂起状态：nil = 没待着；数字 = 判「离开」那一刻的 uptime（秒）。
local r7s_suspend_pending_at = nil
-- 本轮「待挂起」的确认窗口长度（秒）：**武装那一刻**读出来 ⇒ 二次核对用它。
local r7s_suspend_confirm_sec = nil
-- 「暂缓」的原因（闸门在 / 还有外接供电 / 原厂 qpe 在前台）。
-- ⚠ 只用于**日志去重**：这三个都是**持续性**条件（不是「取消武装」）⇒
--   解除之前设备不该睡、解除之后必须能自动续上（2026-11-16 真机实录修的 bug）。
local r7s_suspend_block_reason = nil

--- 记一条「暂缓」日志（同一个原因只记一次 ⇒ 不刷屏）。
local function r7s_suspend_blocked(reason)
    if r7s_suspend_block_reason ~= reason then
        r7s_suspend_block_reason = reason
        logger.info("r7s: 待挂起暂缓（", reason, "）⇒ 条件恢复后自动续上")
    end
end

--- 读「二次确认窗口」秒数。缺/空/非法/超范围 ⇒ 默认 60 秒。
--- ⚠ 读不到 / 读坏 = 用默认值（**不猜**：既不自作主张延长，也不擅自缩短窗口）。
--- @return number 秒
local function r7s_suspend_confirm_read()
    local ok, v = pcall(function()
        local f = io.open(R7S_SUSPEND_CONFIRM_FILE, "r")
        if not f then return nil end
        local txt = f:read("*all") or ""
        f:close()
        return tonumber((txt:gsub("%s+", "")))
    end)
    if ok and v and v >= R7S_SUSPEND_CONFIRM_MIN and v <= R7S_SUSPEND_CONFIRM_MAX then
        return math.floor(v)
    end
    return R7S_SUSPEND_CONFIRM_SEC
end

--- 读开关。**不缓存** ⇒ 手工 `echo on > /user/r7s_suspend` 也能立刻生效
--- （P3 验收就是这么切的；`auto_lock` 之所以缓存，是因为它每分钟都要看）。
--- ⚠ 读不到 / 读坏 = 关（fail-safe：宁可醒着，不误睡）。
local function r7s_suspend_get()
    local ok, v = pcall(function()
        local f = io.open(R7S_SUSPEND_FILE, "r")
        if not f then return nil end
        local txt = f:read("*all") or ""
        f:close()
        return (txt:gsub("%s+", ""))
    end)
    if ok and v == R7S_SUSPEND_ON then return R7S_SUSPEND_ON end
    return R7S_SUSPEND_OFF
end

--- 写开关（"on" / "off"）。菜单要用。
local function r7s_suspend_set(v)
    local s = tostring(v or ""):gsub("%s+", "")
    if s ~= R7S_SUSPEND_ON and s ~= R7S_SUSPEND_OFF then
        return false, "只能是 on 或 off"
    end
    local ok, err = r7s_write_atomic(R7S_SUSPEND_FILE, s .. "\n")
    if not ok then
        logger.warn("r7s: 写自动挂起开关失败：", tostring(err))
        return false, tostring(err)
    end
    logger.info("r7s: 空闲自动挂起 =", s, "（下一个空闲判定生效，跨重启保留）")
    return true, s
end

--- 文件在不在（不读内容）。
local function r7s_file_exists(path)
    local ok, v = pcall(function()
        local f = io.open(path, "r")
        if not f then return false end
        f:close()
        return true
    end)
    return ok and v == true
end

-- ============================================================================
-- 深睡：断网 + 睡到「人按电源键」才醒（2026-11-15）
--
-- **为什么要它（2026-11-15 真机实测）**：
--   复用厂商链 `/opt/script/gotosleep` 时，挂起请求的是 **900 秒**（厂商配置
--   `/home/Settings/autolockkey.conf` 的 length=15），但设备只睡 **44~47 秒**
--   就自己醒。根因：**KOReader 模式下 WiFi 断不掉** ——
--   `gotosleep_suspend` 靠 `/opt/script/disconnect_wifi`（Qtopia 的
--   wifi_device_controller IPC）断网，qpe 不在 ⇒ 那个 IPC 没有服务端 ⇒ 返回 254；
--   脚本里的兜底 `direct_disable()` 又被注释掉 ⇒ **WiFi 全程保持关联** ⇒
--   挂起期间 WiFi 芯片的 SDIO 中断把系统叫醒（`/sys/power/pm_wakeup_irq=30`
--   = `bcmsdh_sdmmc`）。
--   ⇒ 对照组：同一台机器在 Qtopia 模式下 `disablewifi` 真正执行，睡满 902 s / 2076 s。
--   ⇒ 2026-11-15 实测：手动断网后，设备睡了 **844 秒**（≈请求的 900 秒），
--      醒来后 uptime 跳变 +288 s 的那一轮，**是被电源键叫醒的**（RTC 闹钟在
--      +10800 s，根本不在窗口内）⇒ **「人按电源键能醒」验成**。
--
-- **深睡 = 三件事**（缺一件就不是我们要的形态）：
--   ① 挂起前**真的断网**（否则 45 秒就被叫醒）
--   ② 时长**够长**（厂商默认 15 分钟 ⇒ 会自己醒；改成 48 小时 ⇒ 只等人按键）
--   ③ 醒来后**强制上锁**（不管唤醒源是电源键还是 RTC 闹钟）
--
-- **默认关**：`/user/r7s_deepsleep` 不存在 = 关 ⇒ 装上它，设备行为与今天一模一样。
-- ============================================================================

local R7S_DEEPSLEEP_FILE = "/user/r7s_deepsleep"
local R7S_DEEPSLEEP_ON = "on"
local R7S_DEEPSLEEP_OFF = "off"
-- 深睡时长（分钟）⇒ 写进厂商配置里**队列第 0 档**的 length。
-- ⚠ **2026-11-15 用户拍板：深睡就是「断网 + 睡到人按键/触摸醒」**。
--   原值 2880（48 小时）的真实语义是**厂商 RTC 闹钟的兜底**：闹钟响 ⇒ 设备自己醒
--   ⇒ guard 把网络装回来 ⇒ **人不在的时候它每 48 小时自己醒一次、白耗电**
--   （用户原话：「超过 48 小时网络又恢复了？不符合逻辑吧」）。
--   ⇒ 改成 **30 天（43200 分钟）**：兜底还在（万一按键/触摸都唤不醒），
--     但正常情况下**它一直睡到你按键/触摸**，网络也就一直断着。
--
-- ⚠⚠ **2026-11-18 订正：30 天这个默认值不能用 ⇒ 改成 24 小时（1440 分钟）**
--   理由（真机 + 源码级）：RTC 闹钟**跨月时日期被驱动算错**
--   （30 天那次 RTC 里被写成「明天同一时刻」，差 29 天 ⇒ 等于没有闹钟）；
--   而 48 h 档（厂商 `autopoweroff.conf` 的 `length=2880`）分毫不差
--   ⇒ **坏的是「跨月」这一档，不是「长时程」**。
--   ⇒ 24 h 是当前**失败模式最安全**的兜底：万一跨月丢了日期，
--     最坏是「睡过头」（不会提前醒、不会白耗电），而人按键随时能叫醒。
--   ⇒ 用户 2026-11-18 拍板：「24 小时（1440 分钟）」。
local R7S_DEEPSLEEP_MINUTES = 1440
-- ⚠ **文件钩子**（2026-11-16）：`/user/r7s_deepsleep_minutes` 里的分钟数可覆盖上面的默认值。
--   为什么要有：① 用户想改「睡多久自动醒一次」时**不该为了改个数字重启设备**；
--   ② 验「厂商 RTC 闹钟到底能不能把设备叫醒」需要把时长压到**几分钟**，
--      走常量的话每次都要改代码 + 装 + 重启 ⇒ 验一次代价太大。
--   语义：缺/非法/越界 ⇒ 用默认 1440（24 h）。菜单**不暴露**（这是高级/测试钩子）。
local R7S_DEEPSLEEP_MINUTES_FILE = "/user/r7s_deepsleep_minutes"

--- 读「深睡时长」分钟数。缺/非法/越界 ⇒ nil（调用方用默认）。
--- ⚠ 只在**准备深睡那一刻**读一次（不是每 tick）⇒ 那张坏卡的 I/O 成本不变。
--- @return number|nil 分钟
local function r7s_deepsleep_minutes_read()
    local ok, v = pcall(function()
        local f = io.open(R7S_DEEPSLEEP_MINUTES_FILE, "r")
        if not f then return nil end
        local t = f:read("*a") or ""
        f:close()
        local n = tonumber((t:gsub("%s+", "")))
        if not n then return nil end
        n = math.floor(n)
        -- 1 分钟 … 1 年（525600 分钟）：越界的一律当「没写」⇒ 用默认。
        if n < 1 or n > 525600 then return nil end
        return n
    end)
    if not ok then return nil end
    return v
end

-- ============================================================================
-- 深睡与厂商之间的两份「外部契约」（2026-11-18 新增）
--
-- ① 厂商 alarm_suspend 的**阶梯**（源码 /opt/script/alarm_suspend.cpp，已入库
--    artifacts/vendor-src/）：
--    `TMP_STEP_FN = "/tmp/alarm_suspend_step"`（L34）⇒ 阶梯状态存在那儿（tmpfs）。
--    厂商的队列有两档（`load_screensaver_queue()`，L361）：
--      第 0 档 = `/home/Settings/autolockkey.conf`（锁键盘）← **我们把深睡时长写在这里**
--      第 1 档 = `/home/Settings/autopoweroff.conf`（关机，`length=2880` = 48 h）
--    取哪一档由 step 决定（`suspend()`，L542）。
--    而「这次是不是闹钟叫醒的」由 `variation = |dur − 该档 minutes×60|` 判定，
--    `MAX_INACCURACY = 5`（L36）⇒ **只要闹钟准点叫醒，就把 step 前进一档**（L567）。
--    ⇒ **一次成功的闹钟唤醒，会把下一次深睡换成 48 h，而那一档醒来调的是
--       `poweroff()`（L101）= 自动关机** ⇒ 我们的「强制上锁」根本轮不到执行。
--    ⇒ 修法：每次触发挂起**之前**把阶梯复位到第 0 档。
--    ⚠ 顺序：厂商是在 `alarm_suspend` 启动时才读 step，而厂商链启动到真正挂起
--      之间还有 ~5 s 的前置动作 ⇒ 我们（在调 gotosleep **之前**）先写、厂商后读
--      ⇒ 顺序确定。
local R7S_ALARM_STEP_FILE = "/tmp/alarm_suspend_step"

--- 把厂商的「阶梯」复位到第 0 档（= 我们写进 autolockkey.conf 的那一档）。
--- @return boolean ok, string err_or_value
local function r7s_alarm_step_reset()
    local ok, res = pcall(function()
        local f = io.open(R7S_ALARM_STEP_FILE, "w")
        if not f then return nil, "打不开 " .. R7S_ALARM_STEP_FILE end
        f:write("0")
        f:close()
        return "0", nil
    end)
    if not ok then return false, tostring(res) end
    local val, err = res
    if not val then return false, tostring(err) end
    return true, val
end

-- ② 深睡保持闸门：让 guard 在睡眠期**不重建链路** ⇒ 网络全程断着
--    （用户 2026-11-15 明确要求：「超过 48 小时网络又恢复了？不符合逻辑吧」）。
--    文件内容 = 「保持到哪个 uptime 整秒」（BOOTTIME，**含挂起** ⇒ 睡多久都算得到）。
--    guard 侧判据：`build/r7s/r7s_net_guard.sh` 的 `deepsleep_hold_active()`。
--    ⚠ **必须有有效期**：端口崩了就没人来删 ⇒ guard 到期后自动恢复自愈
--      ⇒ 最坏是「网络晚 ≤20 分钟才回来」，而不是永久失联（AGENTS §0.1 的铁律）。
local R7S_DEEPSLEEP_HOLD = "/tmp/r7s_deepsleep_hold"
-- 准备深睡时的闸门有效期（秒）：覆盖「断网 → 厂商链启动 → 真挂起」这 ~10 s，
--   多出来的 20 分钟纯粹是给「端口在这儿崩掉」留的兜底上限。
local R7S_HOLD_PREPARE_SEC = 1200
-- 醒来后的闸门有效期（秒）：覆盖「空闲 tick（≤60 s）+ 10 秒二次核对窗口」，
--   也就是「兜底闹钟醒了一次、没人碰、端口又睡回去」这一段。
local R7S_HOLD_RESUME_SEC = 900

--- 写深睡保持闸门（内容 = 到期 uptime 整秒）。
--- @return boolean ok, number|string until_or_err
local function r7s_deepsleep_hold_write(sec)
    local now = r7s_activity_now()
    if not now then return false, "读不到 /proc/uptime" end
    local until_ = now + sec
    local ok, res = pcall(function()
        local f = io.open(R7S_DEEPSLEEP_HOLD, "w")
        if not f then return nil, "打不开 " .. R7S_DEEPSLEEP_HOLD end
        f:write(tostring(until_))
        f:close()
        return tostring(until_)
    end)
    if not ok then return false, tostring(res) end
    local val, err = res
    if not val then return false, tostring(err) end
    return true, until_
end

--- 撤掉深睡保持闸门 ⇒ guard 恢复自愈 ⇒ 网络回来。
--- ⚠ **前置声明**在文件上方 `r7s_user_present` 旁边 —— 那里的
---   `r7s_set_user_present`（用户真的回来 ⇒ 解锁）会调它。
r7s_deepsleep_hold_clear = function()
    os.remove(R7S_DEEPSLEEP_HOLD)
end

-- 厂商配置：`alarm_suspend` 读它决定队列第 0 档（锁键盘档）的分钟数。
-- `get_enabled()` 取文件里**最后一个** `length=` ⇒ 改的时候要改对那一个。
local R7S_LOCKKEY_CONF = "/home/Settings/autolockkey.conf"
local R7S_LOCKKEY_CONF_ORIG = "/home/Settings/autolockkey.conf.r7sorig"
-- 断网用厂商脚本；`/user/r7s_wifi_hold` 是我们 2026-10-18 给它加的闸门
-- （guard 持有链路时拒绝执行 disablewifi）⇒ 深睡要临时解除它。
local R7S_WIFI_HOLD = "/user/r7s_wifi_hold"
local R7S_DISABLE_WIFI = "/opt/script/disablewifi"

--- 读深睡开关。**不缓存** ⇒ 手工 `echo on > /user/r7s_deepsleep` 立刻生效。
--- ⚠ 读不到 / 读坏 = 关（fail-safe：宁可只睡 45 秒，不擅自断网）。
local function r7s_deepsleep_get()
    local ok, v = pcall(function()
        local f = io.open(R7S_DEEPSLEEP_FILE, "r")
        if not f then return nil end
        local txt = f:read("*all") or ""
        f:close()
        return (txt:gsub("%s+", ""))
    end)
    if ok and v == R7S_DEEPSLEEP_ON then return R7S_DEEPSLEEP_ON end
    return R7S_DEEPSLEEP_OFF
end

--- 写深睡开关（"on" / "off"）。菜单要用。
local function r7s_deepsleep_set(v)
    local s = tostring(v or ""):gsub("%s+", "")
    if s ~= R7S_DEEPSLEEP_ON and s ~= R7S_DEEPSLEEP_OFF then
        return false, "只能是 on 或 off"
    end
    local ok, err = r7s_write_atomic(R7S_DEEPSLEEP_FILE, s .. "\n")
    if not ok then
        logger.warn("r7s: 写深睡开关失败：", tostring(err))
        return false, tostring(err)
    end
    logger.info("r7s: 深睡（断网睡到按键醒） =", s)
    return true, s
end

--- 把厂商配置里**最后一个** `length=` 改成 mins（`get_enabled()` 取最后一个）。
--- @return boolean ok, string err
local function r7s_lockkey_set_minutes(mins)
    local f = io.open(R7S_LOCKKEY_CONF, "r")
    if not f then return false, "打不开 " .. R7S_LOCKKEY_CONF end
    local txt = f:read("*all") or ""
    f:close()
    -- 备份一次原件（恢复时用）
    if not r7s_file_exists(R7S_LOCKKEY_CONF_ORIG) then
        r7s_write_atomic(R7S_LOCKKEY_CONF_ORIG, txt)
    end
    local lines = {}
    for line in (txt .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = line end
    local idx
    for i = #lines, 1, -1 do
        if lines[i]:match("length%s*=") then idx = i break end
    end
    if not idx then return false, "配置里没有 length=" end
    lines[idx] = "length=" .. tostring(mins)
    local ok, err = r7s_write_atomic(R7S_LOCKKEY_CONF, table.concat(lines, "\n"))
    if not ok then return false, tostring(err) end
    return true, "length=" .. tostring(mins)
end

--- 还原厂商配置（用备份原件）。
local function r7s_lockkey_restore()
    if not r7s_file_exists(R7S_LOCKKEY_CONF_ORIG) then return false, "没有备份" end
    local f = io.open(R7S_LOCKKEY_CONF_ORIG, "r")
    if not f then return false, "打不开备份" end
    local txt = f:read("*all") or ""
    f:close()
    local ok, err = r7s_write_atomic(R7S_LOCKKEY_CONF, txt)
    if not ok then return false, tostring(err) end
    return true
end

--- 断网：临时解除 guard 的闸门 → 跑厂商 `disablewifi` → 立刻把闸门恢复。
---
--- ⚠⚠ **这一步会切断唯一命令通道**（telnet 走 wlan0）⇒ 必须满足：
---   ① 有人知情同意且**人在设备旁边**（AGENTS §0.1）；
---   ② guard 在跑（它负责醒来后把网卡装回来 —— 2026-11-15 实测走通了
---      `no wlan0 → ins_wifi_mod + bring up link` 这条路）；
---   ③ 醒来后由 guard 自愈，不需要人工干预。
--- ⇒ **代价**：设备睡着期间完全不可达；唤醒只靠电源键（已真机验过）。
local function r7s_deepsleep_disconnect()
    local had_hold = r7s_file_exists(R7S_WIFI_HOLD)
    if had_hold then os.remove(R7S_WIFI_HOLD) end
    local ok, err = pcall(function() return os.execute(R7S_DISABLE_WIFI) end)
    -- 闸门立刻恢复（qpe 不在 ⇒ 这段时间没人会调 disablewifi）
    if had_hold then r7s_write_atomic(R7S_WIFI_HOLD, "") end
    return ok, tostring(err)
end

--- 深睡准备：改时长 + 断网。
--- ⚠ **顺序很重要**：断网之后必须**立刻**进挂起 —— guard 的重建路径每几秒
--- 轮询一次，再晚会把网卡装回来 ⇒ WiFi 又会开始产生 SDIO 中断 ⇒ 45 秒被叫醒。
local function r7s_deepsleep_prepare()
    -- ★ 时长：默认 30 天，文件 `/user/r7s_deepsleep_minutes` 可覆盖（测试/高级钩子）。
    --   在**准备深睡这一刻**读一次 ⇒ 改文件后**下一次深睡**就生效，不用重启。
    local mins = r7s_deepsleep_minutes_read() or R7S_DEEPSLEEP_MINUTES
    -- ★ 先写「深睡保持闸门」**再**断网（2026-11-18）：
    --   断网之后 guard 的主循环会看到 wlan0 不在 ⇒ 它会**重建链路**
    --   ⇒ WiFi 芯片重新带电 ⇒ 挂起期间 SDIO 中断把系统叫醒（11-15 实录的「45 秒」）。
    --   ⇒ 闸门让 guard 在这个 ~10 s 窗口里**不重建** ⇒ WiFi 芯片整程保持断电。
    --   ⚠ 有效期只有 20 分钟：端口若在这里崩掉，闸门自己过期 ⇒ guard 恢复自愈
    --     ⇒ **这个闸门不会把设备变成砖**。
    local okh, holdinfo = r7s_deepsleep_hold_write(R7S_HOLD_PREPARE_SEC)
    if not okh then logger.warn("r7s: 写深睡保持闸门失败：", tostring(holdinfo)) end
    local ok1, err1 = r7s_lockkey_set_minutes(mins)
    local ok2, err2 = r7s_deepsleep_disconnect()
    logger.info("r7s: 深睡准备：RTC 兜底时长 =", tostring(mins), "分钟（保持闸门到期：",
        tostring(holdinfo), "）")
    return (ok1 and ok2), "时长:" .. tostring(err1) .. " 断网:" .. tostring(err2)
end

--- 深睡收尾：还原厂商配置的时长。
local function r7s_deepsleep_restore()
    local ok, err = r7s_lockkey_restore()
    if not ok then logger.warn("r7s: 还原厂商 autolockkey 配置失败：", tostring(err)) end
end

--- 从整机挂起恢复 ⇒ **强制上锁**。
---
--- ⚠ **为什么必须补这条（2026-11-15 用户提问引出）**：
---   电源键是**开关式**语义（`onPowerEvent`：屏锁着 = 解锁，屏开着 = 上锁）。
---   ⇒ 唤醒源若是 **RTC 闹钟**（而不是电源键），设备会**以「已解锁」状态回来**，
---      屏幕上就是文件管理器 —— 任何人伸手就能翻书。
---   ⇒ 唤醒源若是**电源键**且挂起前屏是**开**的，那次按键会落在「上锁」分支
---      （实测 P5：12:29:07 走的就是锁屏分支）⇒ 锁屏只是按键的副作用，不是机制。
---
--- 判据：**uptime 跳变**。`/proc/uptime` 是 BOOTTIME（含挂起），而 `sleep` 是
---   MONOTONIC（不含挂起）⇒ 挂起期间 `/proc/uptime` 会跳（idle 观察器同口径）。
---   跳 > 8 秒 ⇒ 确实挂起过 ⇒ 强制上锁。
local function r7s_suspend_resumed_lock(up_before)
    local up_after = r7s_activity_now()
    if not (up_before and up_after) then return false end
    local jumped = up_after - up_before
    if jumped <= 8 then return false end
    logger.warn("r7s: 从整机挂起恢复（uptime 跳了 ", jumped, " 秒）⇒ 强制上锁")
    -- ⚠️ **同一件事也写进 `/tmp/ko_r7s.log`**（2026-11-25 补）：
    --   `logger.warn` 走 KOReader 的 stdout（`/tmp/ko.out`），**不**进 ko_r7s.log
    --   ⇒ 只看 ko_r7s.log 会以为「恢复路径从没触发过」（11-25 深夜的误判就是这个）。
    --   ⇒ 端口自己的日志也记一行 ⇒ 以后一眼能分「恢复路径有没有走」。
    --   ⚠️ `/tmp` 是 tmpfs ⇒ **扛得住挂起**（扛不住重启）⇒ 睡醒那一轮一定还在。
    r7s_log("r7s: 从整机挂起恢复（uptime 跳了 %s 秒）⇒ 强制上锁", tostring(jumped))
    local dev = r7s_device_instance(nil)
    if not dev then return false end
    -- ★ v17（2026-11-25）：**睡醒第一眼发灰** ⇒ 恢复后强制一次整屏 16 阶重画。
    --   e-ink 保持久了黑颗粒会退灰（面板 1h51m 没写过一笔 ⇒ 照片上的封面深色区发灰）。
    --   ⇒ 把当前缓冲整屏重写一遍（写黑 = 全黑脉冲 ⇒ 复黑）。
    --   ⚠️ 阈值与开关在 fb 层（`/user/r7s_wave_policy` 的 `wake_repaint*`）⇒ 运行时可切。
    --   ⚠️ 这一笔走的是 **fb 层的专用强制路径**，不是 `refreshFull`：
    --   后者会按「基线 == 缓冲」判定「不用擦」⇒ 褪色的像素根本不会被重新驱动。
    local okrep = false
    pcall(function() okrep = dev:r7s_wake_repaint(jumped) end)
    r7s_log("r7s: 唤醒后强制整屏重画 %s（睡了 %s 秒）", tostring(okrep), tostring(jumped))
    pcall(function() dev:lock_screen({ from = "整机挂起恢复后强制上锁" }) end)
    -- ⚠ 2026-11-22：**不再开「唤醒后输入隔离窗」**（原 5 s 时间窗已撤掉，理由见
    --   上面 `r7s_last_resume_at` 那段大注释：窗口要防的「伪事件」经回查证伪，
    --   它其实**就是用户按的那一下** ⇒ 窗口吞的是真实按键；
    --   而闹钟唤醒**根本不产生按键事件** ⇒ 不用窗口也守得住「没人来 ⇒ 仍锁着」）。
    --   ⇒ 只**记下恢复时刻**，供解锁时打观测日志（判定闹钟唤醒会不会也发按键事件）。
    local up_now = r7s_activity_now()
    if up_now then
        r7s_last_resume_at = up_now
    end
    return true
end

--- 外接供电三源合一（与 guard 的 `ext_power()` 同口径）。
--- ⚠ 本机 `ac/online` 恒 0、插线时是 `usb/online` 变 1 ⇒ 只读 ac 会把「插着」判成「离电」。
local function r7s_ext_power()
    local function rd(p)
        local ok, v = pcall(function()
            local f = io.open(p, "r")
            if not f then return "" end
            local t = f:read("*all") or ""
            f:close()
            return (t:gsub("%s+", ""))
        end)
        if not ok then return "" end
        return v
    end
    if rd("/sys/class/power_supply/ac/online") == "1" then return true end
    if rd("/sys/class/power_supply/usb/online") == "1" then return true end
    local st = rd("/sys/class/power_supply/battery/status")
    return st == "Charging" or st == "Full"
end

--- 原厂 qpe 在不在前台？⇒ 在 = 原厂模式，睡眠归原厂管 ⇒ 我们不插手。
local function r7s_factory_alive()
    local ok, out = pcall(function()
        local p = io.popen("pidof qpe 2>/dev/null")
        if not p then return "" end
        local t = p:read("*a") or ""
        p:close()
        return t
    end)
    if not ok then return false end
    return (out:gsub("%s+", "")) ~= ""
end

--- 判「用户离开」那一刻：置「待挂起」。开关关 ⇒ 什么都不做（不置状态、不刷日志）。
local function r7s_suspend_arm(now)
    if r7s_suspend_get() ~= R7S_SUSPEND_ON then return false end
    r7s_suspend_pending_at = now
    -- ★ 窗口长度在**武装这一刻**读一次 ⇒ 改 `/user/r7s_suspend_confirm`
    --   不用重启，下一轮就生效（见常量处的注释：为什么不是每个 tick 都读）。
    r7s_suspend_confirm_sec = r7s_suspend_confirm_read()
    logger.info("r7s: 已判用户离开 ⇒ 待挂起（", tostring(r7s_suspend_confirm_sec),
        "秒后二次核对；期间有输入就取消）")
    return true
end

--- 二次核对 + 真的挂起。
--- @param now number 当前 uptime（秒）
--- @return boolean triggered
local function r7s_suspend_try(now)
    if not r7s_suspend_pending_at then return false end
    local armed_at = r7s_suspend_pending_at
    -- ⚠ 用**武装那一刻**读到的窗口长度（不是常量）⇒ 菜单改完不用重启。
    local confirm = r7s_suspend_confirm_sec or R7S_SUSPEND_CONFIRM_SEC
    if (now - armed_at) < confirm then return false end

    -- ① 用户回来了？（活动戳变了 / 在场状态变了）⇒ **放弃武装**。
    --    ⚠️ **两条原因分开记**（2026-11-15）：验收时必须能一眼看出
    --    「被取消」是**解锁**（正常：人真的回来了）还是**活动戳变了**
    --    （锁屏期间已不该再有 ⇒ 若还出现，说明刷戳路径没堵干净）。
    if r7s_user_present then
        logger.info("r7s: 待挂起已取消（用户回来了：已解锁 ⇒ 在场状态变回 true）")
        r7s_suspend_pending_at = nil
        r7s_suspend_block_reason = nil
        return false
    end
    if r7s_last_input_at and r7s_last_input_at > armed_at then
        logger.info("r7s: 待挂起已取消（用户回来了：活动戳变了 ", tostring(r7s_last_input_at),
            " > 武装时刻 ", tostring(armed_at), "）")
        r7s_suspend_pending_at = nil
        r7s_suspend_block_reason = nil
        return false
    end
    -- ② 开关关了？⇒ 放弃（运行时可关）。
    if r7s_suspend_get() ~= R7S_SUSPEND_ON then
        logger.info("r7s: 待挂起已取消（开关关）")
        r7s_suspend_pending_at = nil
        r7s_suspend_block_reason = nil
        return false
    end

    -- ⚠⚠⚠ **下面三条是「暂缓」，不是「取消」**（2026-11-16 真机实录修的 bug）：
    --   闸门在 / 还有外接供电 / 原厂 qpe 在前台 —— 三者都是**持续性**条件：
    --   条件在 ⇒ 设备不该睡；条件一解除 ⇒ **必须能自动续上**。
    --   旧实现在这里就把 pending 清了 ⇒ 条件解除后**再也没人重新武装**
    --   ⇒ **设备永远醒着**（实录：11-15 夜里插着电 ⇒ 待挂起被闸门取消；
    --     07:19 拔电后 **8 h 46 min 零挂起**，电量反而充到 91% —— 这条产品路径是坏的）。
    --   ⇒ 这里**保留武装**，下一轮 tick 继续核对；条件一解除就挂起。
    -- ③ 闸门还在？⇒ 保活档位不允许睡（插电中 / 一直保活）⇒ 暂缓。
    if r7s_file_exists(R7S_VENDOR_GATE) then
        r7s_suspend_blocked("闸门在 ⇒ 保活档位不允许睡")
        return false
    end
    -- ④ 还有外接供电？⇒ 暂缓。
    if r7s_ext_power() then
        r7s_suspend_blocked("仍有外接供电")
        return false
    end
    -- ⑤ 原厂 qpe 在？⇒ 原厂模式，原厂自己管 ⇒ 暂缓。
    if r7s_factory_alive() then
        r7s_suspend_blocked("原厂 qpe 在前台")
        return false
    end

    -- 全部满足 ⇒ **清 pending**：万一下面任何一步失败、或 gotosleep 立刻返回（没挂上），
    --   也不能下一轮再来一遍（会变成每分钟重试一次）。
    r7s_suspend_pending_at = nil
    r7s_suspend_block_reason = nil

    -- ⇒ 真挂起。
    logger.warn("r7s: 触发整机挂起（厂商链 ", R7S_GOTOSLEEP, "）up=", tostring(now))
    -- ⚠ 留面包屑：挂起会冻结一切，醒来后才知道发生过什么。
    --   主写点用 tmpfs（/user 是正在变坏的 SD 卡，一次 append ≈1 s）。
    pcall(function()
        local f = io.open(POWER_LOG_FILE, "a")
        if f then
            f:write(string.format("[%s] up=%ss 触发整机挂起（厂商链）\n", os.date("%F %T"), now))
            f:close()
        end
    end)
    -- ⚠ 走到这里说明 gotosleep **立刻返回了**（真挂上的话系统早冻住了，
    --   这行要等唤醒后才执行）⇒ 记一笔，方便判断「挂起到底有没有发生」。
    -- ★ 深睡模式（2026-11-15）：**先断网 + 改时长**，再进挂起。
    --   不这么做 ⇒ WiFi 芯片的 SDIO 中断会在 ~45 秒后把系统叫醒（真机实测）。
    --   ⚠ 断网后必须**立刻**进挂起 ⇒ 顺序不能换。
    local deep = r7s_deepsleep_get() == R7S_DEEPSLEEP_ON
    local up_before = r7s_activity_now()
    if deep then
        local okp, errp = r7s_deepsleep_prepare()
        logger.warn("r7s: 深睡准备 ", tostring(okp), " ", tostring(errp))
    end
    -- ★ 复位厂商的「阶梯」到第 0 档（2026-11-18）：
    --   一次成功的闹钟唤醒会把 step 推到 1 ⇒ 下一次深睡改用 48 h 那一档
    --   （而且那一档醒来是**自动关机**）⇒ 必须每次都复位。
    --   ⚠ 必须写在调 gotosleep **之前**：厂商读 step 的时刻在它启动之后，
    --     而厂商链启动到真正挂起之间有 ~5 s 前置动作 ⇒ 我们先写、厂商后读。
    local oks, stepinfo = r7s_alarm_step_reset()
    if not oks then logger.warn("r7s: 复位厂商阶梯失败：", tostring(stepinfo)) end
    local ok, err = pcall(function() return os.execute(R7S_GOTOSLEEP) end)
    logger.warn("r7s: gotosleep 已返回 rc=", tostring(ok), " ", tostring(err))
    -- 还原厂商配置的时长（下一轮再由 prepare 改）
    if deep then r7s_deepsleep_restore() end
    -- ★ 从挂起恢复 ⇒ **强制上锁**。
    --   不补这条的话，唤醒源是 RTC 闹钟时设备会「解锁着」回来（文件管理器裸露）。
    local resumed = r7s_suspend_resumed_lock(up_before)
    -- ★ 2026-11-18：**真的睡过**才续闸门（否则挂起失败 = 设备醒着却没网 = 失联）。
    --   续的是「醒来后的宽限期」（15 分钟）⇒ 覆盖「空闲 tick + 10 秒二次核对」
    --   ⇒ 期间没人碰 ⇒ 端口自动再睡（**分段续约**）⇒ 网络整程断着；
    --     人来了 ⇒ 解锁 ⇒ `r7s_set_user_present(true)` ⇒ 闸门撤销 ⇒ 网络回来。
    if deep then
        if resumed then
            local okr, holdinfo = r7s_deepsleep_hold_write(R7S_HOLD_RESUME_SEC)
            logger.info("r7s: 深睡续约闸门（醒来后，到期：", tostring(holdinfo), "）")
        else
            -- ⚠ 挂起**没成功**（gotosleep 立刻返回）⇒ 撤掉闸门 ⇒ guard 把网络装回来。
            --   这是新闸门带来的新风险（设备醒着却没网 ⇒ 失联）⇒ 必须堵。
            pcall(function() r7s_deepsleep_hold_clear() end)
            logger.warn("r7s: 挂起未成功 ⇒ 撤掉深睡闸门，让 guard 把网络装回来")
        end
    end
    return true
end

--- 「空闲自动挂起」开关（"on" / "off"）。菜单要用。
function Device:r7s_suspend_enabled()
    return r7s_suspend_get()
end

--- 设「空闲自动挂起」开关（"on" / "off"）。菜单要用。
function Device:r7s_set_suspend_enabled(v)
    return r7s_suspend_set(v)
end

--- 「离开后多久真的睡下去」的二次确认窗口（秒）。菜单要用。
--- ⚠ 语义：**自动上锁之后**给你留这么多时间反悔（点一下屏解锁 = 你回来了 ⇒ 不睡）。
---    窗口走完 ⇒ 整机挂起（深睡模式还会断网 48 小时）。
--- ⚠ 这个值是**武装那一刻**才读进内存的 ⇒ 改它**不用重启**，下一轮就生效。
function Device:r7s_suspend_confirm()
    return r7s_suspend_confirm_sec or r7s_suspend_confirm_read()
end

--- 设二次确认窗口（秒）。写 `/user/r7s_suspend_confirm` ⇒ 跨重启有效。
--- @return boolean ok, string|number 错误信息 或 设定的秒数
function Device:r7s_set_suspend_confirm(sec)
    local v = tonumber(sec)
    if not v or v < R7S_SUSPEND_CONFIRM_MIN or v > R7S_SUSPEND_CONFIRM_MAX then
        return false, "取值要在 " .. tostring(R7S_SUSPEND_CONFIRM_MIN) .. "–"
            .. tostring(R7S_SUSPEND_CONFIRM_MAX) .. " 秒之间"
    end
    v = math.floor(v)
    local ok, err = r7s_write_atomic(R7S_SUSPEND_CONFIRM_FILE, tostring(v) .. "\n")
    if not ok then return false, err end
    -- ⚠ **已在挂起的那一轮仍按它当初武装时的窗口走**（不追溯改）⇒ 下一轮才用新值。
    if not r7s_suspend_pending_at then r7s_suspend_confirm_sec = v end
    return true, v
end

--- 「深睡（断网睡到人按键醒）」开关状态。菜单要用。
function Device:r7s_deepsleep_enabled()
    return r7s_deepsleep_get()
end

--- 设「深睡」开关（"on" / "off"）。菜单要用。
function Device:r7s_set_deepsleep_enabled(v)
    return r7s_deepsleep_set(v)
end

--- 锁屏 widget 已经离开窗口栈之后的收尾（由 R7sScreenSaver:onCloseWidget 调用）。
--- ⚠️ 收尾必须与「再次上锁」互斥（SPEC I8）：解锁后立刻再按电源键上锁的间隙里，
---    这个回调会去开前光并广播 "Resume"，而屏幕其实锁着。
function Device:r7s_lock_screen_closed()
    r7s_lock_epoch = r7s_lock_epoch + 1
    local epoch = r7s_lock_epoch
    local uimgr = self.r7s_uimgr
    if not uimgr then return end
    uimgr:scheduleIn(0, function()
        -- ⚠️ **整个回调必须整体 pcall**：`UIManager:_checkTasks`（uimanager.lua:1019）
        --    直接 `task.action(...)`，**外面没有 pcall**（`UIManager:run()` 的主循环
        --    也是裸调）⇒ 这里抛出去 = 未捕获的 Lua 错误 = **KOReader 直接死**
        --    ⇒ 引导 wrapper 交还原厂 ⇒ Qtopia 起来可能拆掉 WiFi 链
        --    （AGENTS §0.1 的风险面）。⇒ 异常只能降级成「这次没做收尾」。
        local ok, err = pcall(function()
            if self.r7s_lock then return end          -- 又上锁了 ⇒ 不收尾
            if epoch ~= r7s_lock_epoch then return end -- 已被更新的收尾取代
            pcall(function() self.powerd:turnOnFrontlight() end)
            r7s_set_user_present(true)
        end)
        if not ok then
            logger.warn("r7s: 解锁收尾出错：", tostring(err))
        end
    end)
end

--- 空闲判定：「多久没有任何输入 ⇒ 算用户离开」。
--- ⚠️ 只广播信号、**不锁屏**（与 KOReader 的 AutoSuspend 行为一致；
---    用户 2026-11-03 拍板）。
--- 阈值 = **普通文件** `/user/r7s_idle_seconds` 的内容（秒）；缺/空 = 关闭（默认关）。
--- ⚠️ **2026-11-05 从 `/tmp` 挪到 `/user`**：`/tmp` 是 tmpfs ⇒ 重启即清 ⇒ 阈值一丢
---    空闲判定静默失效（用户要「书开着没人看也计时长」这条防护**跨重启有效**）。
---    代价（那张是正在变坏的 SD 卡）⇒ 端口**只读一次**进内存，之后每分钟不再动盘。
function Device:r7s_idle_watch_start()
    local uimgr = self.r7s_uimgr
    -- ⚠️ `UIManager:scheduleIn` **没有返回值**（uimanager.lua:335-340）
    --    ⇒ 不能拿它的返回值当「已在跑」的守卫 ⇒ 用布尔量。
    if not uimgr or self.r7s_idle_started then return end
    self.r7s_idle_started = true
    local function tick()
        -- ⚠️ **整个 tick 必须整体 pcall**（理由同 `r7s_lock_screen_closed`）：
        --    `UIManager:_checkTasks`（uimanager.lua:1019）直接 `task.action(...)`，
        --    外面**没有** pcall ⇒ 这里抛出去 = KOReader 直接死 ⇒ 引导 wrapper
        --    交还原厂 ⇒ Qtopia 起来可能拆掉 WiFi 链（AGENTS §0.1 的风险面）。
        local pok, perr = pcall(function()
            -- ⚠️ 阈值**只读一次**（第一次 tick）⇒ 之后每分钟不再动那张坏卡。
            --    持久值在 `/user/r7s_idle_seconds`（普通文件，跨重启有效）；
            --    菜单项改它 ⇒ 写文件 + 更新内存 ⇒ 下一个 tick 就生效。
            if r7s_idle_threshold == nil then
                r7s_idle_threshold = r7s_idle_read_persistent()
                logger.info("r7s: 空闲停报阈值 =", tostring(r7s_idle_threshold),
                    "秒（来源", R7S_IDLE_FILE, "）")
                -- ★ 顺带报一次「自动挂起」的武装状态 ⇒ 装机后一眼能看出
                --   「机制在、但没武装」（而不是「什么都没装」）。
                local sstate = r7s_suspend_get()
                logger.info("r7s: 空闲自动挂起 =", sstate,
                    sstate == R7S_SUSPEND_ON
                        and "（已武装：拔电 + 空闲到点会真挂起）"
                        or "（未武装：开关 " .. R7S_SUSPEND_FILE .. " 不存在 ⇒ 不会挂起）")
            end
            local threshold = r7s_idle_threshold
            -- ⚠️ **不再拿 `r7s_user_present` 当整块的门**（2026-11-16 真机实录修的 bug）：
            --   `lock_screen()` 末尾会 `r7s_set_user_present(false)` ⇒ **上锁就把「在场」置 false**
            --   ⇒ 旧写法里「判为用户离开」那整块**一旦上锁就永久进不去**
            --   ⇒ 「插电时取消过一次待挂起」的设备**再也醒不过来**（整夜 8 h 46 min 零挂起）。
            --   ⇒ 现在分成两段：**首次判离开**（要求 present=true）+ **重新武装**（不要求）。
            if threshold > 0 then
                -- ⚠️ 时钟用 `/proc/uptime`（秒），**不用** `getElapsedTimeSinceBoot()`
                --   （fts 定点数 ⇒ 量纲错 10⁶ 倍 ⇒ 必然误触发；2026-11-04 真机实录）。
                local now = r7s_activity_now()
                if now then
                    -- ⚠️ 第一次 tick 时 `r7s_last_input_at` 还是 0
                    --    ⇒ `now - 0` 可能直接超过阈值 ⇒ 开机 60 s 就报「离开」。
                    --    ⇒ 第一次先把它对齐到现在。
                    if r7s_last_input_at == 0 then r7s_last_input_at = now end
                    local idle = now - r7s_last_input_at
                    if idle > threshold then
                        if r7s_user_present then
                            -- ⚠️ **自动上锁开关**（2026-11-05，默认关）：
                            --    `/user/r7s_auto_lock` = "on" ⇒ 判「离开」的**同时**上锁。
                            --    走 `Device:lock_screen()` ⇒ 与电源键上锁共用同一套逻辑
                            --    （锁屏样式、前光、Suspend 广播、I14 守卫全都一致）。
                            local auto = (r7s_auto_lock_get() == R7S_AUTO_LOCK_ON)
                            logger.info("r7s: 空闲", tostring(math.floor(idle)),
                                "秒 ⇒ 判为用户离开",
                                auto and "⇒ 并自动上锁" or "（不锁屏）")
                            r7s_set_user_present(false)
                            -- ⚠️ 必须整体 pcall：上锁失败最多是「这次没锁上」，
                            --    **绝不许**把 KOReader 带走（未捕获的 Lua 错误 = 进程死）。
                            if auto then
                                pcall(function() self:lock_screen({ from = "空闲自动上锁" }) end)
                            end
                            -- ★ 置「待挂起」（2026-11-13 方案 A）：
                            --    开关 /user/r7s_suspend 关 ⇒ 这里什么都不做
                            --    ⇒ 装机后行为与今天完全一样。
                            r7s_suspend_arm(now)
                        elseif not r7s_suspend_pending_at
                            and r7s_suspend_get() == R7S_SUSPEND_ON then
                            -- ★★ 2026-11-16 真机实录修的 bug 兜底：
                            --   已经判过「离开」（present=false —— 上锁会把它置 false），
                            --   但待挂起**没成立**（被开关/闸门/供电取消过）
                            --   ⇒ 这里**重新武装**，否则设备会永远醒着。
                            --   ⚠ 开关关着时**不**武装（否则每 tick 武装一次 = 刷屏）。
                            r7s_suspend_arm(now)
                        end
                    end
                end
            end
            -- ★ 待挂起的二次核对（2026-11-13 方案 A）——
            --   必须放在上面那个 if 之外：判「离开」之后
            --   r7s_user_present 已经是 false ⇒ 上面那块整块不再进
            --   ⇒ 核对若塞在里面就永远不会执行。
            local now2 = r7s_activity_now()
            if now2 then
                r7s_suspend_try(now2)
            end
        end)
        if not pok then
            logger.warn("r7s: 空闲判定出错：", tostring(perr))
        end
        -- ⚠️ **续排也要 pcall**：它抛了最坏是「空闲判定停掉」（功能静默失效），
        --    比「KOReader 死掉」好得多。
        --    放在**最后** ⇒ 上面那一轮就算抛了，这里照样把下一轮排上（不停摆）。
        local rok, rerr = pcall(function()
            uimgr:scheduleIn(R7S_IDLE_TICK_SEC, tick)
        end)
        if not rok then
            logger.warn("r7s: 空闲判定无法续排：", tostring(rerr))
        end
    end
    uimgr:scheduleIn(R7S_IDLE_TICK_SEC, tick)
end

--- 读当前空闲停报阈值（秒）。0 = 关闭。
--- ⚠️ 第一次调用会读一次持久文件（`/user/r7s_idle_seconds`）⇒ **之后不再读**
---    （那张是正在变坏的 SD 卡 ⇒ 每分钟读一次是白付 RTO 代价）。
function Device:r7s_idle_threshold()
    if r7s_idle_threshold == nil then
        r7s_idle_threshold = r7s_idle_read_persistent()
    end
    return r7s_idle_threshold
end

--- 设空闲停报阈值（秒）：写持久文件 + 更新内存
--- ⇒ **下一个 tick 就生效**（不用重启 KOReader），且**跨重启保留**。
--- @return boolean ok, string|number 错误信息 或 设定值
function Device:r7s_set_idle_threshold(sec)
    local v = tonumber(sec)
    if not v or v < 0 or v > 86400 then
        return false, "阈值必须是非负数字（0=关闭，最大 86400 秒）"
    end
    v = math.floor(v)
    local ok, err = pcall(function()
        -- 先写 .tmp 再 rename ⇒ 掉卡/断电不会留下半个数字（读回来会是 0 = 关闭）。
        local tmp = R7S_IDLE_FILE .. ".tmp"
        local f = io.open(tmp, "w")
        if not f then error("打不开 " .. tmp) end
        f:write(string.format("%d\n", v))
        f:close()
        if os.rename(tmp, R7S_IDLE_FILE) then return end
        os.remove(tmp)
        -- rename 不可用时的兜底：直接写。
        local f2 = io.open(R7S_IDLE_FILE, "w")
        if not f2 then error("打不开 " .. R7S_IDLE_FILE) end
        f2:write(string.format("%d\n", v))
        f2:close()
    end)
    if not ok then
        logger.warn("r7s: 写空闲阈值失败：", tostring(err))
        return false, tostring(err)
    end
    r7s_idle_threshold = v
    logger.info("r7s: 空闲停报阈值已设为", tostring(v), "秒（立即生效，跨重启保留）")
    return true, v
end

-- ============================================================================
-- 关机提示（2026-10-26）
--
-- 用户反馈：**在 KOReader 锁屏界面长按电源键关机时，没有任何提示**，
-- 屏幕仍然是 K 锁屏画面 —— 看起来像「没关机」或「卡住了」。
--
-- **为什么屏上会停在锁屏**：
--   硬件长按 = **PMIC 硬切电**（`pmu_powkey_off_time=6000ms`、
--   `pmu_powkey_off_func=0`）⇒ 断电全程没有软件参与
--   ⇒ e-ink 是双稳态屏，断电**保留最后一帧**
--   ⇒ 最后一帧就是按下电源键之前的那一帧（K 锁屏）。
--
-- **为什么不走厂商的关机画面**（`/home/close.bmp`，1404x1872 24bpp）：
--   厂商画面是 **qpe 画的**：udev（`KERNEL=="zlspower"`）→ `power_button`
--   → `power_button_eink_v2`（`POWERKEY=long`）→ `poweroffnotifier 1`
--   → `poweroffnotifier_eink_v2` → `msgnotifier "poweroff()"`
--   → **qpe 收到消息 → 显示 close.bmp**。
--   而 KOReader 模式下我们记住的选择是 koreader ⇒ **qpe 整场不启动**
--   ⇒ `/tmp/serv_systemsock` 不存在 ⇒ 消息进黑洞 ⇒ 画面出不来。
--   （旁证：`/tmp/poweroffnotifier` 内容是 `1` ⇒ 厂商链确实被触发过，
--     但那时 `qpe` 没在跑。）
--   ⇒ 自己画（`device/r7s/shutdown`）。
--
-- **为什么不改断电机制**（对比「方案 B：KOReader 接管关机 + 软件 poweroff」）：
--   断电时机是 PMIC 的硬件行为。我们只在它之前**多刷一屏**，
--   断电路径一行没动 ⇒ 失败模式没有增加。
--   方案 B 会把断电换成软件 `poweroff`（`/opt/script/poweroff` ⇒
--   `killall bookreader` + `poweroff`），那是一条**全新**的失败路径，
--   而收益只是「换个画面」⇒ 不值。
--
-- **时间线**（为什么刷得出来）：
--     t = 0       按下
--     t = 1500 ms 驱动的长按阈值 ⇒ 我们也在这里判定（沿用同一个数）
--                 ⇒ 刷这一屏
--     t = 6000 ms PMIC 硬切电 ⇒ e-ink 保留这一帧
--   ⇒ 中间 4.5 秒够刷一屏（e-ink 全刷约 1 s）。
--
-- **松手 = 取消**：用户在断电前松手 ⇒ PMIC 取消断电（实测：长按 3102 ms
-- 松手后设备没断电）⇒ 此时这一屏是误导 ⇒ 由 `r7s_on_power_release`
-- 撤掉它、刷回原来的画面。
-- ============================================================================

--- 给**接下来提交给面板**的帧打一个标记（写进 `/user/ko_submit.log` 的 `tag=` 字段）。
---
--- 为什么需要它（2026-10-27）：关机序列里有**两次全屏闪刷** —— 阶段1「正在关机…」
--- 提示屏、终态「已关机」。在提交日志里它们**长得一模一样**（同样
--- xywh=0,0,1872,1404 / flash=true / nomerge=true）⇒ 光看 ko_submit.log
--- **分不出哪一笔是终态**；而断电会把 /tmp 的电源日志一起带走 ⇒ 断电后
--- 唯一的硬证据就是 ko_submit.log ⇒ 必须让它自带标记。
---
--- ⚠️ 这是**显示层自己的 trace 字段**（fb_sunxi.device.lua 的 `setTraceTag`），
---    不是另写一个文件 ⇒ **零额外卡写**（trace 本来每次提交都写）。
---
--- @param tag string|nil 传 nil = 清除标记
--- @treturn boolean 是否打上（显示层没这套接口时返回 false，不影响其它逻辑）
function Device:r7s_set_trace_tag(tag)
    local scr = self.screen
    if not scr or not scr.setTraceTag then return false end
    return pcall(function() scr:setTraceTag(tag) end)
end

--- 让**接下来**这一笔整屏刷新**必然带擦除**。
---
--- 端口层（`fb_sunxi.device.lua` 的 `disp_update`）判「这块要不要擦」时有一条
--- **无条件**分支：`not fb._r7s_base_ready and is_full` ⇒ 擦。
--- `_r7s_base_ready` 的含义是「面板基线可信」（= 面板上到底有什么，我们知道）。
--- 把它打成 false = **主动声明「我不知道面板上有什么」**
--- ⇒ 下一笔整屏刷新必然走擦除配方（默认 `clear` = `EINK_CLEAR_MODE` 0x88）
--- ⇒ 旧墨/旧图被真正清掉，而不是「写白」
---    （**GL16 在这块面板上写白是空动作**：只写黑、不碰黑颗粒 ⇒ 看着白了、墨还在）。
---
--- ⚠️ **为什么关机提示屏必须显式要求擦**（2026-11-06 16:30:57 真机账本
---    `/user/ko_submit.log` 逐笔对齐）：
---   * 自动判（`_r7s_needs_erase`）的判据是「**基线非白 → 缓冲变白**」。
---     关机提示屏的底是**白**、盖在锁屏封面上 ⇒ 确实该擦…… **但基线会骗人**：
---     上一帧提交的是 GL16（只写黑、**不写白**）⇒ 面板上其实**还是封面**
---     （实录 `S#5 ... wfmname=GL16`，用户看到的是「闪黑一下、封面还在」），
---     可 `_r7s_base_merge` 已经把**缓冲**（白底+字）并进基线
---     ⇒ 基线说「那儿是白的」⇒ `_r7s_needs_erase` 返回 false
---     ⇒ 这一笔只提交 GL16 ⇒ **白底没落屏、封面留着**。
---   * ⇒ **必须显式要求擦**，不能指望自动判。
---
--- @treturn boolean 是否成功（拿不到 fb 时返回 false，不影响其它逻辑）
function Device:r7s_force_erase_next_refresh()
    local fb = self.screen
    if not fb then return false end
    return pcall(function() fb._r7s_base_ready = false end)
end

--- **挂起恢复后强制一次整屏 16 阶重画**（治「睡醒第一眼发灰」）。
---
--- == 为什么需要 ==
---   e-ink 面板是**保持型**器件：画面靠颗粒停在原位保持；
---   但保持久了黑颗粒会**退灰**（图像保持衰减）⇒ 深睡几小时后醒来，
---   屏上那一帧（锁屏封面）看着「发灰」—— 不是画错了，是颗粒褪色了。
---   ⇒ 治法只有一个：**把这一帧重新写一遍**（写黑 = 全黑脉冲 ⇒ 复黑）。
---
--- == 为什么必须走 fb 层的专用方法（不能只调 `refreshFull`）==
---   端口判「要不要擦」用的是**基线**（面板此刻长什么样）
---   ⇒ 恢复时缓冲 == 基线 ⇒ `_r7s_needs_erase` 返回 false ⇒ **不擦**
---   ⇒ 褪色的像素**根本不会被重新驱动** ⇒ 白刷一次。
---   ⇒ 必须有**绕过基线比较**的强制路径（`fb_sunxi.device.lua` 的
---     `r7sForceFullRepaint`）。
---
--- == 阈值/开关在哪 ==
---   fb 层的 `/user/r7s_wave_policy`：`wake_repaint=on|off`、
---   `wake_repaint_min=<秒>`（默认 600）⇒ 约 1 秒生效、**不用重启**。
---
--- @param suspend_seconds number|nil 本次挂起持续了多久（< 阈值 ⇒ 不画）
--- @treturn boolean 是否真的画了
function Device:r7s_wake_repaint(suspend_seconds)
    local scr = self.screen
    if not scr or not scr.r7sForceFullRepaint then return false end
    local ok, res = pcall(function() return scr:r7sForceFullRepaint(suspend_seconds) end)
    if not ok then
        logger.warn("r7s: 唤醒后强制重画失败：", tostring(res))
        return false
    end
    return res == true
end

--- 把关机提示屏**挂上去**（叠在当前界面之上）。
---
--- ⚠️ **注意：`uimgr:show()` 不刷屏！** 它只做两件事（uimanager.lua:156~198）：
---    ① 把 widget 压进窗口栈；② `setDirty`（**标记 dirty**）。
---    真正画+刷发生在**下一次 repaint**（uimanager.lua:1220 `_repaint`）。
---    ⇒ 所以光 `show()` 之后，**屏上还没有那一屏** ⇒ 本函数末尾**强制 forceRePaint**。
function Device:r7s_show_shutdown_screen()
    local uimgr = self.r7s_uimgr
    if not uimgr then return end
    if not self.r7s_shutdown then
        local ok_mod, ShutdownScreen = pcall(require, "device/r7s/shutdown")
        if not ok_mod or not ShutdownScreen then
            r7s_log("关机提示屏模块加载失败：%s", tostring(ShutdownScreen))
            return
        end
        self.r7s_shutdown = ShutdownScreen:new{}
    end
    -- 阶段1 那一笔全屏闪刷打标记（配合 fb 的 trace tag）：
    -- 后面终态那一笔会覆盖成 `shutdown_final` ⇒ 两笔在日志里可分辨。
    self:r7s_set_trace_tag("shutdown_notice")
    local ok, err = pcall(function()
        uimgr:show(self.r7s_shutdown, "full")
    end)
    if not ok then
        r7s_log("挂关机提示失败：%s", tostring(err))
        self:r7s_set_trace_tag(nil)
        return
    end
    -- ⚠️⚠️ **必须 forceRePaint**（和终态同一个理由）：
    --    `show()` 只**压栈 + 标记 dirty**，**不画不刷**（uimanager.lua:156~198）
    --    ⇒ 真正上屏在**下一次 repaint**（uimanager.lua:1220 `_repaint`）。
    --    不强制刷 ⇒ 这一屏什么时候上屏**不可控**：
    --      · UI 空闲时可能一直没有自然 repaint ⇒ 用户长按却**看不到任何提示**
    --        （这正是 2026-10-26 用户反馈「没有任何提示」的那个现象）；
    --      · 2026-10-27 06:28 那次实测拖到了 t≈4.78 s。
    --    ⇒ 强制同步刷 ⇒ 阶段1 在判定后 +0.5 s 就上屏，时序才可预测。
    --
    -- ⚠️⚠️⚠️ **必须在 forceRePaint 之前显式要求「擦」**
    --    （`r7s_force_erase_next_refresh` 的注释里有完整推导）：
    --    · 这一笔走的是**上游整屏路径**（`show(widget,"full")` ⇒ 内部转
    --      `setDirty(widget,"full")` ⇒ `_refresh` 的 region =
    --      `Screen:getWidth()×getHeight()` = 1404×1872
    --      ⇒ 变换后正好是**物理全屏 1872×1404**
    --      ⇒ 端口的 `full_only` 护栏**放行** ⇒ 擦除配方保持 `clear`（0x88）
    --      ⇒ 提交的是**整屏 CLEAR**（不是 A2）。
    --    · 但「要不要擦」这一关是端口按**基线**判的，而基线在 GL16 之后会说谎
    --      ⇒ 显式把 `_r7s_base_ready` 打成 false，这一笔就**必然擦**。
    --    ⇒ 屏上从此只剩「白底 + 电源图标 + 正在关机…」，**旧封面被真正擦掉**。
    --
    -- ⚠️ **不要再手工调 `fb:refreshFullImp()`**（2026-11-06 那一版就是这么错的）：
    --    `refreshFullImp(x,y,w,h)` 的入参是**逻辑坐标**（上游 `Screen:refreshFull()`
    --    给的是 `Screen:getWidth()×getHeight()`），
    --    而 `bb.stride/bb.h` 是**物理/内存**尺寸（1872×1404）⇒ 传进去会被
    --    `bb:getBoundedRect()` 夹成 1404×1404（逻辑上限 1404 宽）
    --    ⇒ `full_only` 护栏判「非整屏」⇒ **擦除配方退回 `a2`**
    --    ⇒ A2 在这块面板上**擦不掉黑**（只剩一次闪黑）
    --    ⇒ 实录 `S#6 ... xywh=0,0,1404,1404 wfmname=A2`（用户：「闪黑了下」）。
    --    ⇒ 整屏必须**让上游去构造**，不能自己拼坐标。
    self:r7s_force_erase_next_refresh()
    pcall(function() uimgr:forceRePaint() end)
    r7s_log("关机提示屏「正在关机…」已 forceRePaint 上屏（整屏擦除，PMIC 将在 %d ms 时硬切电）",
        POWER_OFF_MS)
end

-- ============================================================================
-- 关机序列（2026-10-26 改成**只有一条路**）
--
-- 原厂（Qtopia 模式）的关机是**两段式**，用户亲眼见过：
--     长按几秒 ⇒ 屏幕显示「已关机」画面，**背光还亮着**
--              ⇒ 约两秒后背光关闭 = 真正关机
--
-- ⚠️ **原厂那套是「软件关机」（qpe 画画面 → `poweroff` 命令 → 内核关机）。
--    这台机器的内核根本没有软件关机能力**（2026-10-27 三条实测）：
--      · busybox `poweroff` ⇒ rc=0、无 stderr，但**设备没关**（没有 poweroff handler）
--      · `echo off > /sys/power/state` ⇒ rc=1（该内核只支持 freeze/standby/mem）
--      · `/proc/sys/pm/poweroff` ⇒ 文件不存在
--    ⇒ 我们自己发 poweroff 只会得到「屏黑着、但设备还活着」——**比不做更糟**。
--
-- ⇒ **唯一的关机途径 = PMIC 长按硬切电**（`pmu_powkey_off_time` = 6000 ms，从按下算）。
--    我们只负责把它**没做的那部分观感**补上（**2026-10-27 按真机实测订正**）：
--         绝对 1.54 s  判为长按（驱动阈值 1500 ms + 监视器采样粒度 100 ms）
--         绝对 2.04 s  挂上关机提示屏 + 点亮前光（= 原厂「背光还亮着」）
--         绝对 2.07 s  面板收到这一帧 ⇒ 屏幕上看得见「正在关机…」
--                      （**同步 forceRePaint** ⇒ 时点确定；否则要等「下一次自然
--                        repaint」，UI 空闲时可能一直没有 ⇒ 用户长按却看不到提示）
--         绝对 3.04 s  终态「已关机」上屏（**必须 forceRePaint**，见下）
--         绝对 6.00 s  PMIC 硬切电 ⇒ 前光随电消失 ⇒「熄灯 = 真关机」
--    （这些数字的前提：**电源日志不写卡**（已改 /tmp）+ **取证开关已关**，
--      见 SHUTDOWN_NOTICE_DELAY_S 的注释；
--      2026-10-27 06:28 那次实测因为两个前提都不在，提示屏拖到 4.78 s。）
--
-- ★ **怎么证明「终态真的上过屏」**（2026-10-27 加的机器判据）：
--   断电后 /tmp 的电源日志会没 ⇒ 唯一活下来的硬证据是 `/user/ko_submit.log`。
--   而「阶段1 提示屏」和「终态」在提交日志里**长得一模一样**（同样全屏闪刷）
--   ⇒ 靠「数次数」「看时序」都判不了 ⇒ 给终态那一笔打上 `tag=shutdown_final`
--   （显示层 trace 的字段，见 fb_sunxi.device.lua 的 setTraceTag）
--   ⇒ 断电后一次 grep 就能判定：`grep shutdown_final /user/ko_submit.log`。
--
-- 松手 = 取消（比原厂更宽松）：用户在切电前松手 ⇒ PMIC 取消断电 ⇒
--   我们撤掉提示、前光恢复。（2026-10-27 真机三连测：按住 2.6 / 4.0 / 4.8 秒
--   都收到了 release 事件并成功取消。）
--
-- ⚠️ **不要在这里用 `os.execute` 跑关机脚本**：2026-10-27 实测它的
--    `system()` 会等管道的 EOF，而后台的 `sync` 持有那个管道
--    ⇒ **KOReader 主线程被卡死**（SD 卡当时正刷 `cmd 52, RTO`）
--    ⇒ release 事件没人处理、兜底定时器也没跑 ⇒ 表现成「松手没反应、屏黑着」。
-- ============================================================================

--- 开始关机序列：排「刷提示 + 点前光」与「安全网」两个任务。
function Device:r7s_begin_shutdown_sequence()
    local uimgr = self.r7s_uimgr
    if not uimgr then return end

    -- ⚠️ **按压序号**（见 `r7s_on_power_press` 的注释）：这一轮长按的「身份证」。
    --   下面三个定时任务都排在本轮上，但到期时刻可能落在**下一轮**长按之后
    --   ⇒ 每个回调第一件事就是核对序号，不是这一轮的直接丢弃。
    local seq = self.r7s_power_seq

    -- 刷提示屏 + 点亮前光（= 原厂观感：画面出来时背光还亮着）
    uimgr:scheduleIn(SHUTDOWN_NOTICE_DELAY_S, function()
        if self.r7s_power_seq ~= seq then return end   -- ← 上一轮排的任务
        if not self.r7s_power_long then return end      -- 已经被取消了
        -- 前光：记住**原状态**，撤除时恢复（锁屏时前光是关的 ⇒ 我们点亮它；
        -- 在正文界面时前光本来就亮 ⇒ 不动它）。
        self.r7s_fl_was_on = self.powerd:isFrontlightOnHW() and true or false
        if not self.r7s_fl_was_on then
            self.powerd:turnOnFrontlight()
        end
        self:r7s_show_shutdown_screen()
        -- 终态：断电前把标题换成「已关机」——
        -- e-ink 断电保留最后一帧 ⇒ 冻在屏上的那帧必须是**已完成**的状态。
        --
        -- ⚠️⚠️ **必须 `forceRePaint()`，不能只 `setDirty`**（2026-10-27 真机实测的教训）：
        --    · `setDirty` 只是「**标记 dirty**」（uimanager.lua:581），
        --      真正上屏要等**下一次 repaint**（uimanager.lua:1220 `_repaint`）。
        --    · 而 `UIManager:handleInput()` 的顺序是
        --          输入事件派发（uimanager.lua:1530~1543）
        --            → `_checkTasks()`（1003，跑到期任务）
        --            → `_repaint()`（1485，真正画+刷）
        --      ⇒ **松手事件会比到期任务先被处理**！
        --    · 2026-10-27 真机实测：终态任务到期于 t=+5.09 s，
        --      松手在 t=+5.58 s ⇒ 松手先跑 ⇒ `r7s_power_long` 已是 false
        --      ⇒ 终态回调**早退**（`if not self.r7s_power_long then return end`）
        --      ⇒ 终态帧从未上过面板（`ko_submit.log` 里没有第四条提交，
        --        `ko_r7s.log` 里也没有终态那一行 ⇒ 回调确实一次都没跑）。
        --    · ⇒ 照抄 KOReader 自己的写法（`UIManager:onRotation`，uimanager.lua:1560）：
        --      **setDirty + forceRePaint** ⇒ 任务一执行就上屏，不再和松手赛跑。
        uimgr:scheduleIn(SHUTDOWN_FINAL_STATE_DELAY_S, function()
            if self.r7s_power_seq ~= seq then return end
            if not self.r7s_power_long then return end
            if not self.r7s_shutdown then return end
            self.r7s_shutdown:setFinalState()
            -- ⚠️⚠️ **必须显式要求「擦」**（和阶段1 同一个理由，见
            --    `r7s_force_erase_next_refresh` 的注释）：
            --    · 终态要把标题从「正在关机…」换成「已关机」——**旧标题的墨还在屏上**
            --      ⇒ 不擦的话两个标题叠在一起。
            --    · 阶段1 那笔 CLEAR 之后，基线已经是「白底+旧标题」
            --      ⇒ 自动判（`_r7s_needs_erase`）只会看到「旧标题黑 → 新底白」
            --      这一个需要擦的点，**能不能擦全看那一处** ⇒ 不可靠。
            --    · 显式要求 ⇒ 这一笔也是**整屏 CLEAR**（0x88）
            --      ⇒ 屏上干干净净只剩「已关机」。
            --    ⚠️ 2026-11-06 那一版之所以看着是对的，**是蹭了手工
            --    `refreshFullImp` 的副作用**（它区域不是全屏 ⇒ 没把基线复位
            --    ⇒ 端口「基线不可信 ⇒ 无条件擦」分支被触发）⇒ 手工调用删掉后
            --    这里必须自己显式要求，否则终态会退回 GL16（标题叠字）。
            self:r7s_force_erase_next_refresh()
            uimgr:setDirty(self.r7s_shutdown, "full")
            -- ★ 终态那一笔打标记（写进 `/user/ko_submit.log` 的 `tag=` 字段）：
            --   断电后 /tmp 的电源日志已失 ⇒ ko_submit.log 是**唯一**硬证据；
            --   而「阶段1 提示屏」和「终态」在日志里长得一样 ⇒ 必须靠这个标记
            --   才能机器判定「终态真的上过面板」。
            self:r7s_set_trace_tag("shutdown_final")
            r7s_log("关机提示已切成终态「已关机」（准备 forceRePaint 上屏）")
            -- ★★ **提交点**（2026-11-07 用户拍板）：
            --   「出现『已关机』字样的那一刻就是提交点，此后松手不允许取消」
            --   ⇒ 这一帧**刷成功之后**立刻把提交标记立起来：
            --     屏上出现「已关机」= 提交；之后来的 release 一律忽略。
            --   ⚠️ 为什么立在 forceRePaint **之后**（而不是之前）：
            --     · 语义要严格是「**屏上出现『已关机』= 提交**」⇒ 刷屏失败就不算提交
            --       （否则会出现「屏上还是『正在关机…』，松手却不被允许撤销」）；
            --     · 而「同一 tick 里到达的 release 先被处理」这件事与本行的位置**无关**：
            --       `UIManager:handleInput()` 是「**先派发输入事件、后跑到期任务**」
            --       （uimanager.lua:1530~1543）⇒ 同 tick 的 release 在本任务**之前**
            --       就被处理掉了 ⇒ 那时还没提交 ⇒ 松手**取消**（正确：屏上确实还没有
            --       「已关机」）。
            -- ⚠️ 必须 pcall：刷屏失败**绝不能**让 UI 线程崩掉（崩了就没人管松手了）。
            pcall(function() uimgr:forceRePaint() end)
            -- 帧已经交出去了 ⇒ 提交（不可撤销）。
            self.r7s_power_committed = true
            -- 标记只覆盖这一笔 ⇒ 之后的帧（如果还有）不再带 tag。
            self:r7s_set_trace_tag(nil)
            -- 这一行的 up= 应该 ≈ `ko_submit.log` 里终态那一笔的提交时刻
            -- ⇒ 两者对得上，就证明「终态真的上屏了」。
            r7s_log("终态已 forceRePaint 上屏（断电后屏上保留这一帧）")

            -- ★★ 2026-10-27：**断电前把证据刷到介质上**（这一步不做，硬判据必丢）
            --
            -- 现象：`/user/ko_submit.log` 里出现 NUL 空洞，**把关键帧吃掉了**
            --   （2026-10-27 两次长按的终态那一行都落在空洞里）。
            -- 根因（已用证据闭合，**不是坏卡**）：
            --   · `/user` = `/dev/mmcblk0p1`，ext4 挂载参数 `rw,relatime,data=ordered`
            --     ⇒ **没有 noauto_da_alloc** ⇒ 延迟分配开着
            --     ⇒ 刚写的块可能**还在内存里**；
            --   · 掉电 ⇒ 没落盘的块读出来是 **NUL**；
            --   · 下次开机继续往文件尾追加 ⇒ 空洞**夹在中间**。
            --   ⇒ 实测：日志里 10 个空洞**全部**落在
            --      「某会话最后一笔」与「下次开机 S#1」之间 = 每次掉电的边界 ✓
            --   ⇒ 而 `/user` 所在介质（mmcblk0）**零错误**；
            --     dmesg 里那些 `sunxi-mmc sdc1 ... RTO` 是**另一个 host**
            --     （sdc1 = mmc2 = WiFi 的 SDIO 芯片，SDIO 不产生 block 设备）
            --     ⇒ 与 `/user` 无关，**不是坏卡**。
            --
            -- ⇒ 所以这里必须 `sync`：**终态那一行 trace 是唯一能证明「终态上过面板」的
            --   东西**，它若随断电一起丢了，这次验收就白做。
            --   预算：终态在 press+3.1 s，PMIC 切电 ≈ press+7.5 s ⇒ 余量 ~4 s；
            --   实测 `sync` 耗时 **0.020 s**（设备实测）⇒ 绰绰有余。
            pcall(function() os.execute("sync") end)
            -- 顺带把 `/tmp` 的电源日志并进 `/user`（断电会带走 tmpfs）
            -- ⇒ 这一轮的「为什么」也留下来（按下/长按判定/上屏/松手）。
            pcall(r7s_power_log_mirror)
            pcall(function() os.execute("sync") end)
        end)
    end)

    -- 安全网：PMIC 该切电了；若我们**还活着** ⇒ 切电没发生 ⇒ 把提示撤掉、前光恢复，
    -- 绝不在屏上留一句「正在关机」而设备其实还开着。
    uimgr:scheduleIn(SHUTDOWN_ALIVE_CHECK_S, function()
        if self.r7s_power_seq ~= seq then return end   -- ← 上一轮排的安全网
        if not self.r7s_power_long then return end
        if not self.r7s_shutdown then return end        -- 提示早撤了 ⇒ 不用管
        -- ★★ **提交之后：不撤屏**（2026-11-07 用户拍板：提交不可撤销）
        --   走到这里说明：**提交了**，但 PMU 到点**没有**切电
        --   ⇒ 用户在「提交点 → press+6.00 s」那 1.69 s 里松了手。
        --   ⇒ 原厂同款：画面**不退**；只做两件有用的事：
        --     ① 把副标题改成实话（「未断电 · 请再长按电源键」）
        --        —— 标题保留「已关机」= 提交标记（用户定义的语义，不许撤）；
        --     ② 前光恢复（设备还活着 ⇒ 别一直亮着耗电）。
        if self.r7s_power_committed then
            r7s_log("PMIC 到点没有切电（已提交、但设备还活着）⇒ 保留「已关机」屏，"
                .. "副标题改成「未断电 · 请再长按电源键」")
            if self.r7s_shutdown.setSurvivedState then
                pcall(function() self.r7s_shutdown:setSurvivedState() end)
                -- ⚠️ 换字必须**显式要求擦**（旧副标题的墨还在屏上 ⇒ 会叠字）
                self:r7s_force_erase_next_refresh()
                pcall(function() uimgr:setDirty(self.r7s_shutdown, "full") end)
                pcall(function() uimgr:forceRePaint() end)
            end
            if self.r7s_fl_was_on == false then
                self.powerd:turnOffFrontlight()
            end
            self.r7s_fl_was_on = nil
            return
        end
        r7s_log("PMIC 应已切电，但我们还活着 ⇒ 撤掉关机提示、恢复前光")
        self:r7s_cancel_shutdown_screen()
    end)
end

--- 撤掉关机提示屏（用户中途松手 ⇒ PMIC 取消断电 ⇒ 设备还活着）。
---
--- @tparam string|nil reason 撤除原因（只进日志；默认写「用户中途松手」）
function Device:r7s_cancel_shutdown_screen(reason)
    local uimgr = self.r7s_uimgr
    if not uimgr or not self.r7s_shutdown then return end
    local w = self.r7s_shutdown
    self.r7s_shutdown = nil
    -- ⚠️ **顺序要紧**：先 `setDirty`，再 `close`。
    --    `UIManager:close(widget, refreshtype)` 内部是**同步**刷新的
    --    （uimanager.lua:261 直接调 `self:_refresh(...)`）⇒ 如果 close 之后
    --    再 `forceRePaint()`，就是**连续两次全屏刷新**：e-ink 上会闪一下，
    --    而且「旧画面 → 新画面」的中间态被拉长（用户很容易在中间态拍照，
    --    看起来就像"只画了一半"）。
    --    先把全部 widget 标脏，再 close，那一次刷新就把锁屏完整画出来。
    --    撤除这一帧**不带** shutdown tag（它不是终态）⇒ 先把标记清掉。
    self:r7s_set_trace_tag(nil)
    pcall(function() uimgr:setDirty("all", "full") end)
    pcall(function() uimgr:close(w, "full") end)
    -- 取证：把「撤除之后」的缓冲存成 PNG（开关 = /user/r7s_dump_shutdown）。
    -- 对照 /tmp/ko_shutdown.png（提示画面）就能一眼看出撤除到底画成了什么，
    -- 不用靠拍照片反推。
    --
    -- ⚠️ **必须延后到重绘之后**：`UIManager:close` 只是**排队**一次刷新
    --   （真正画进 bb 是下一次 UI tick），所以紧跟着 close 就 dump，
    --   拿到的仍然是「关机提示」那一帧 ⇒ 两张图一模一样，等于没取证。
    --   ⇒ 排一个 1 秒后的任务，等 e-ink 刷完再 dump。
    local f = io.open("/user/r7s_dump_shutdown", "r")
    if f then
        f:close()
        pcall(function()
            uimgr:scheduleIn(1.0, function()
                local bb = self.screen and self.screen.bb
                if bb then
                    pcall(function() bb:writePNG("/tmp/ko_after_cancel.png") end)
                    pcall(function() bb:writePNG("/user/ko_after_cancel_dump.png") end)
                end
            end)
        end)
    end
    r7s_log("关机提示已撤掉（%s）", reason or "用户中途松手 ⇒ PMIC 取消断电")
    -- 撤掉 ⇒ 一定没有「已关机」上过屏 ⇒ 提交状态一并清掉。
    self.r7s_power_committed = false
    -- 前光恢复到**原状态**（software 模式下是我们点亮的；锁屏时原本是关的）。
    -- ⚠️ hardware 模式下 `r7s_fl_was_on` 是 nil ⇒ 什么都不动 ✓
    if self.r7s_fl_was_on == false then
        self.powerd:turnOffFrontlight()
    end
    self.r7s_fl_was_on = nil
end

-- The network backend (spec docs/07-hardware/SPEC-network-single-owner.md
-- §4.4.3).  This is upstream's own injection point: manager.lua's init()
-- calls Device:initNetworkManager(self) before it reads the interface name
-- and before it queries the link state, so everything the backend provides is
-- in place by the time upstream touches it.
--
-- The backend never executes a network action: it reads the device's own
-- configuration file and writes one-line intents for the guard
-- (/user/r7s_net_guard.sh), which is the single owner of the link.
function Device:initNetworkManager(NetworkMgr)
    require("device/r7s/network").attach(NetworkMgr)
end

-- "Show network info" (dispatcher.lua: show_network_info).  Upstream's generic
-- implementation reads the interface list through ffi getifaddrs and pings the
-- gateway; both are unreliable here (the guard, not the kernel, is what knows
-- the link's identity, and a ping says nothing about this device -- see
-- AGENTS.md §0.2 rule 5).  Our version reports what we can actually see and
-- says "unknown" when we cannot see it.
function Device:retrieveNetworkInfo()
    return require("device/r7s/network").info_text()
end

return Device
