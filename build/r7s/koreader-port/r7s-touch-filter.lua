--[[-- R7s 触摸事件过滤器：把驱动的原始 MT 流整平成 KOReader 认得的**单点**流
--
-- 为什么要有它（2026-11-11 真机取证）
-- ------------------------------------
-- 这块屏只有 `goodix-ts` 一个触摸源，**是单点的**，但驱动偶尔会报出第二个触点。
-- 真机抓到的原始事件流（`/tmp/ko.out`，12:57:57 那次用户点击，全日志 30 次按压里
-- **只有这一回**是双触点）：
--
--     BTN_TOUCH=1
--     X=94   Y=1399 MAJOR=40 WIDTH=40 TRACKING_ID=0  SYN_MT_REPORT
--     X=1212 Y=1387 MAJOR=28 WIDTH=28 TRACKING_ID=1  SYN_MT_REPORT
--     SYN_REPORT
--
-- 三个事实决定了这个 bug 的机理：
--
-- ① **驱动把每个触点当独立一块**（每块自带一个 SYN_MT_REPORT），整帧以 SYN_REPORT 收尾；
-- ② **`ABS_MT_TRACKING_ID` 压在块尾**（坐标之后）；
-- ③ KOReader 在这台机器上走的是 **`handleTouchEv`**（`input.lua:1040`），
--    **不是** `handleTouchEvSnow` —— 因为 `snow_protocol` 只有 kindle/kobo 会打开，
--    我们的端口没开 ⇒ `input.lua:712` 那条「靠 BTN_TOUCH=0 收尾」的分支**不生效**。
--
-- ③ 是关键：`handleTouchEv` 把**所有坐标写进同一个 slot**（`cur_slot`，
-- 本机没有 ABS_MT_SLOT 事件 ⇒ 永远是 slot 0）。于是两个触点的坐标**互相覆盖**：
--
--     帧 k:   slot0 = (94,1399)   ← 触点 0 的坐标
--     帧 k+1: slot0 = (1212,1387) ← 触点 1 的坐标把上面那个盖掉了
--     帧 k+2: slot0 = (94,1399)   ← 又被盖回去
--     …
--
-- ⇒ 手势检测器看到的是「同一根手指在两个位置之间来回跳」（每次跳 1118 px）
-- ⇒ 判成 **pan**，永远不是 tap
-- ⇒ **点屏幕毫无反应**（真机实测：那一按 20 帧全程 `slot 0 in pan state...`，
-- 锁屏没被点开）。
--
-- 这个模块做什么
-- --------------
-- 1. **抬起要合成**：驱动**从不**发 `TRACKING_ID=-1`（全日志的 TRACKING_ID 取值只有
--    0 和 1），而 `snow_protocol` 又是关的 ⇒ 框架没有任何「手指离开」的信号
--    ⇒ 必须在 `BTN_TOUCH=0` 上合成一个 `EV_ABS / ABS_MT_TRACKING_ID / -1`
--    （事件**类型**也要改：input.lua 按 `ev.type` 路由，留在 EV_KEY 会被当按键丢掉）。
-- 2. **只跟一个触点**：按下后的**第一个** `TRACKING_ID` 就是我们跟的那个（`tracked_id`）。
-- 3. **多余的触点要抹掉，而且不能靠「先看 id 再决定」** —— id 压在块尾，
--    等我们看到它时，那个触点的 X/Y **已经交给框架了**，slot 已经被盖掉了。
--    ⇒ 办法是**回写**：把那个多余的 `TRACKING_ID` 事件改写成
--    `ABS_MT_POSITION_X = tracked_x`（把 X 拉回来），
--    再把它后面的 `SYN_MT_REPORT` 改写成 `ABS_MT_POSITION_Y = tracked_y`（把 Y 拉回来）。
--    ⇒ 帧结束时 slot 里又是**跟的那个触点**的坐标 ⇒ 位置不跳 ⇒ 判成 tap。
--    （`SYN_MT_REPORT` 可以随便改写：框架只认 `SYN_REPORT`。）
-- 4. **跟的那个触点要是自己消失了**（本例里 12:57 那次就是这样：前 10 帧是触点 0，
--    后 9 帧只剩触点 1）⇒ 继续**冻结**在最后已知的位置上。
--    这是一次**有意的取舍**：另一个触点到底是不是真手指，**在线上判不出来**
--    （只能靠「谁活到最后」这种事后 hindsight）。取舍是：
--    **宁可落在差 1118 px 的地方，也不能让整块屏不可点。**
--
-- 为什么单独一个文件
-- ------------------
-- 纯逻辑、零 KOReader 依赖 ⇒ 可以在 Mac 上用**真机抓到的真实事件流**跑单测
-- （`tools/r7s_touch_filter_test.lua`）。写错这个过滤器的后果是「整块屏完全不可点」
-- ⇒ 必须能在装机前证伪。
--]]

local M = {}

local EV_KEY, EV_ABS, EV_SYN = 1, 3, 0
local BTN_TOUCH = 330
local ABS_MT_POSITION_X, ABS_MT_POSITION_Y = 53, 54
local ABS_MT_TRACKING_ID = 57
local SYN_MT_REPORT, SYN_REPORT = 2, 0

--- 新建一份过滤器状态。
function M.new()
    return {
        tracked_id = nil,   -- 我们跟的那个触点的 TRACKING_ID
        tx = nil,           -- 它的最后已知 X（面板坐标）
        ty = nil,           -- 它的最后已知 Y
        pend_x = nil,       -- 当前块还没拿到 id 的 X
        pend_y = nil,       -- 当前块还没拿到 id 的 Y
        restore_y = false,  -- 下一个事件若是 SYN_MT_REPORT，就把它改写成 Y 回写
        logged = false,     -- 本次按压是否已经报过一次「多余触点」
    }
end

--- 过滤一个输入事件。**就地**改写 ev。
--- @param state table  M.new() 的返回值
--- @param ev table     输入事件（type/code/value）
--- @return string|nil  nil = 放行；其它 = 本次改写的性质（供日志用）
function M.filter(state, ev)
    -- ① 按下 / 抬起 -------------------------------------------------------
    if ev.type == EV_KEY and ev.code == BTN_TOUCH then
        -- 新的按压 = 重置跟踪状态（driver 有可能复用 tracking id）
        state.tracked_id = nil
        state.tx, state.ty = nil, nil
        state.pend_x, state.pend_y = nil, nil
        state.restore_y = false
        state.logged = false
        if ev.value == 0 then
            -- 抬起：合成框架认得的 lift（驱动从不发 TRACKING_ID=-1）
            ev.type = EV_ABS
            ev.code = ABS_MT_TRACKING_ID
            ev.value = -1
            return "lift"
        end
        return nil
    end

    -- ② 上一步欠下的 Y 回写 ----------------------------------------------
    if state.restore_y then
        state.restore_y = false
        if ev.type == EV_SYN and ev.code == SYN_MT_REPORT then
            -- 把 Y 拉回跟的那个触点（框架不认 SYN_MT_REPORT ⇒ 可以随便征用）
            ev.type = EV_ABS
            ev.code = ABS_MT_POSITION_Y
            ev.value = state.ty
            return "restored"
        end
        -- 不是 SYN_MT_REPORT ⇒ 不能动它（宁可 Y 差几个像素，也不能毁掉事件流）
    end

    -- ③ 帧边界 -----------------------------------------------------------
    if ev.type == EV_SYN then
        if ev.code == SYN_REPORT then
            state.pend_x, state.pend_y = nil, nil
        end
        return nil
    end

    if ev.type ~= EV_ABS then return nil end

    -- ④ 坐标：原样放行，但要记住（id 压在块尾，回头才知道这块是谁的） ----
    if ev.code == ABS_MT_POSITION_X then
        state.pend_x = ev.value
        return nil
    end
    if ev.code == ABS_MT_POSITION_Y then
        state.pend_y = ev.value
        return nil
    end

    -- ⑤ TRACKING_ID：块的身份在这里才揭晓 --------------------------------
    if ev.code == ABS_MT_TRACKING_ID then
        if ev.value == -1 then
            -- 驱动自己发的抬起（本机没有，但真出现了就原样放行）
            return nil
        end
        if state.tracked_id == nil then
            -- 本次按压的第一个触点 = 我们跟的那个
            state.tracked_id = ev.value
            if state.pend_x and state.pend_y then
                state.tx, state.ty = state.pend_x, state.pend_y
            end
            return nil
        end
        if ev.value == state.tracked_id then
            -- 跟的那个触点又出现了 ⇒ 坐标是对的，记下最新位置
            if state.pend_x and state.pend_y then
                state.tx, state.ty = state.pend_x, state.pend_y
            end
            return nil
        end
        -- 多余的触点：它的 X/Y 已经交出去了，slot 已经被盖掉了 ⇒ 回写
        if state.tx and state.ty then
            ev.type = EV_ABS
            ev.code = ABS_MT_POSITION_X
            ev.value = state.tx
            state.restore_y = true
            if not state.logged then
                state.logged = true
                return "extra-slot"
            end
            return "restored"
        end
        -- 连跟的那个触点的位置都还不知道 ⇒ 这个 id 直接吞掉
        ev.type = EV_MSC
        return "dropped"
    end

    return nil
end

return M
