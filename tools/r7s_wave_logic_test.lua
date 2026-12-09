-- v16「残影账 / 按需复位」的**离线逻辑测试**（纯 Mac 端，跑在 luajit 上）：
--   luajit tools/r7s_wave_logic_test.lua
--
-- 为什么要有这个：
--   「灰块底下有没有旧墨」这件事在真机上**没法一眼看清**（要人眼看药丸底下透没透出
--   旧墨、还要计时），但它的**判定逻辑是纯函数** ⇒ 可以在 Mac 上把三种提交
--   （1 阶局部 / CLEAR / GC16）的物理后果一条条断言掉。
--   真机那边只验两件事：**速度**（账本里 `G# gray=auto dirty=false` ⇒ 没走复位档）
--   与**残影**（人眼）。
--
-- 验什么：
--   1. 初值保守（刚开机 ⇒ 判「脏」⇒ 走复位档）；
--   2. GC16 复位之后 ⇒ 灰块底下干净 ⇒ 判「不脏」⇒ 走快档（只画 CLEAR）；
--   3. CLEAR 写灰**不复位** ⇒ 底下的旧墨还在账上 ⇒ 仍判「脏」（v13 的坑）；
--   4. 写白会清账（写白 = 完整复位脉冲）；
--   5. 抗锯齿灰边（游程 < `GRAY_RUN`）**不触发**复位
--      （否则正文页每翻一页都要整屏复位 ⇒ 白白慢 2.4 s）；
--   6. 实心灰块底下有黑 ⇒ 判「脏」；
--   7. 1 阶局部刷新只把「画成黑的像素」记成黑，其余不动；
--   8. 端到端·**文件管理器**：选中项移动 ⇒ 判「不脏」⇒ **快档**
--      （= 2026-11-24 用户投诉「点一下要等一下、闪黑一下」的那个场景）；
--   9. 端到端·**设置面板切 tab**：旧值「96中」正压在灰药丸底下 ⇒ 判「脏」⇒ 复位档
--      （= v13「96中」叠字那个场景）。
--  10. **v18 接线**（纯文本断言）：灰度路径必须是「单笔 GC16」，
--      旧的「等 2 秒 + 补画 CLEAR」只能留在回退档 `gray=gc16_clear` 里，
--      且**唤醒重画的 `wake:settle` 等待必须还在**（删了会冒竖条纹）。
--
-- ⚠️ **桩件只替模块，不替逻辑**：补丁本体（`fb_sunxi.device.lua`）原样加载。

local ffi = require("ffi")

-- ------------------------------------------------------------ 桩件：KOReader 模块
package.preload["ffi/util"] = function()
    return { writeToSysfs = function() end }
end
package.preload["ffi/posix_h"] = function()
    -- 补丁在**加载时**就 `ffi.new("struct timeval")` ⇒ 这里必须把结构体定义好。
    ffi.cdef[[
        struct timeval { long tv_sec; long tv_usec; };
    ]]
    return {}
end
package.preload["ffi/framebuffer_ion"] = function()
    -- `extend` 在 KOReader 里是**方法**（`mod:extend(framebuffer)`）⇒ 第一个参数是模块自身。
    return { extend = function(_, t) return t end }
end

-- 驱动常量（与设备上的 sunxi 驱动一致；面板账本 `mode=0x420` = GL16|PARTIAL 可反推
-- PARTIAL=0x400、`mode=0x80000088` = CLEAR ⇒ 0x88）。
ffi.cdef[[
    static const int EINK_DU_MODE = 2;
    static const int EINK_GC16_MODE = 4;
    static const int EINK_A2_MODE = 16;
    static const int EINK_GL16_MODE = 32;
    static const int EINK_GLR16_MODE = 64;
    static const int EINK_CLEAR_MODE = 136;
    static const int EINK_PARTIAL_MODE = 1024;
]]

local FB_FILE = "build/r7s/koreader-port/fb_sunxi.device.lua"
local fb_class = assert(loadfile(FB_FILE))()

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
local W, H = 200, 40
local GRAY = 136        -- KOReader 的 COLOR_GRAY
local WHITE = 255
local BLACK = 0

local function make_bb(w, h)
    local stride = w
    local buf = ffi.new("uint8_t[?]", stride * h)
    local bb = { w = w, h = h, stride = stride, data = buf }
    bb.__index = bb
    function bb:copy()
        local nb = ffi.new("uint8_t[?]", stride * h)
        ffi.copy(nb, self.data, stride * h)
        return { w = w, h = h, stride = stride, data = nb, free = function() end }
    end
    function bb:free() end
    return bb
end

local function fill(bb, x, y, w, h, v)
    for yy = y, y + h - 1 do
        for xx = x, x + w - 1 do
            bb.data[yy * bb.stride + xx] = v
        end
    end
end

-- 新实例（方法从补丁表继承）
local function new_fb()
    local f = setmetatable({}, { __index = fb_class })
    f.full_bb = make_bb(W, H)
    return f
end

-- 残影账里某点的值（0 = 底下有黑；255 = 干净）
local function stuck_at(f, x, y)
    local s = f._r7s_stuck_buf
    if not s then return nil end
    return s.data[y * s.stride + x]
end

-- 一次提交（partial = 1 阶局部；mode = 波形）
local function submit(f, partial, mode)
    f:_r7s_stuck_merge(0, 0, W, H, partial, mode)
end

local C = ffi.C

print("== v16 残影账 / 按需复位：离线逻辑 ==")

-- 1. 初值保守 ---------------------------------------------------------------
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 10, 10, 60, 10, GRAY)          -- 实心灰块
    check("1 初值判脏（刚开机不知道面板 ⇒ 保守走复位档）",
          f:_r7s_gray_dirty(0, 0, W, H) == true)
end

-- 2. GC16 复位之后干净 ------------------------------------------------------
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 10, 10, 60, 10, GRAY)
    submit(f, false, C.EINK_GC16_MODE)              -- 复位笔
    check("2 GC16 复位后判干净（⇒ 走快档：只画 CLEAR 一笔）",
          f:_r7s_gray_dirty(0, 0, W, H) == false)
    check("2b GC16 后灰块底下记成 255（干净）",
          stuck_at(f, 20, 12) == 255, stuck_at(f, 20, 12))
end

-- 3. CLEAR 写灰不复位 ⇒ 仍脏（v13 的坑）-------------------------------------
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 20, 12, 4, 4, BLACK)            -- 底下先有黑
    submit(f, true, C.EINK_GL16_MODE)               -- 1 阶画黑 ⇒ 账记 0
    check("3a 1 阶画黑 ⇒ 账记 0（底下有墨）", stuck_at(f, 21, 13) == 0)
    fill(f.full_bb, 20, 12, 40, 4, GRAY)            -- 现在缓冲那里是**实心**灰块
    submit(f, false, C.EINK_CLEAR_MODE)             -- CLEAR 写灰 ⇒ **不复位**
    check("3b CLEAR 写灰后账上仍是 0（旧墨没被复位掉）",
          stuck_at(f, 21, 13) == 0, stuck_at(f, 21, 13))
    check("3c CLEAR 写灰后仍判脏（⇒ 必须先 GC16 复位）",
          f:_r7s_gray_dirty(0, 0, W, H) == true)
end

-- 4. 写白会清账（写白 = 完整复位脉冲）----------------------------------------
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 20, 12, 4, 4, BLACK)
    submit(f, true, C.EINK_GL16_MODE)
    fill(f.full_bb, 20, 12, 4, 4, WHITE)            -- 现在那里是白
    submit(f, false, C.EINK_CLEAR_MODE)             -- 写白 = 复位脉冲
    check("4 写白后账清（255）", stuck_at(f, 21, 13) == 255, stuck_at(f, 21, 13))
end

-- 5. 抗锯齿灰边（游程 < GRAY_RUN）不触发 ------------------------------------
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 20, 12, 3, 4, BLACK)            -- 底下有黑
    submit(f, true, C.EINK_GL16_MODE)
    fill(f.full_bb, 20, 12, 3, 4, 200)              -- 现在是灰边（游程 3）
    submit(f, false, C.EINK_CLEAR_MODE)
    check("5 抗锯齿灰边不触发复位（游程 3 < GRAY_RUN）",
          f:_r7s_gray_dirty(0, 0, W, H) == false)
end

-- 6. 实心灰块底下有黑 ⇒ 脏 ---------------------------------------------------
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 20, 12, 3, 4, BLACK)
    submit(f, true, C.EINK_GL16_MODE)
    fill(f.full_bb, 20, 12, 60, 4, GRAY)            -- 扩成实心灰块（游程 60）
    submit(f, false, C.EINK_CLEAR_MODE)
    check("6 实心灰块底下有黑 ⇒ 判脏", f:_r7s_gray_dirty(0, 0, W, H) == true)
end

-- 7. 1 阶局部刷新只把「画成黑的像素」记成黑 ----------------------------------
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    submit(f, false, C.EINK_GC16_MODE)              -- 先复位（干净）
    fill(f.full_bb, 50, 20, 2, 2, BLACK)
    submit(f, true, C.EINK_GL16_MODE)               -- 1 阶画黑
    check("7a 1 阶画黑 ⇒ 该点记 0", stuck_at(f, 50, 20) == 0)
    check("7b 1 阶其它像素不动（仍 255）", stuck_at(f, 60, 20) == 255)
end

-- 8. 端到端·文件管理器：选中项移动 ⇒ 快档 -----------------------------------
--   场景：第 0 行被选中（灰药丸铺满该行 + 黑文件名），用户点第 1 行
--   ⇒ 药丸从第 0 行挪到第 1 行 ⇒ 药丸底下原本是**白底**，干净 ⇒ 不该复位。
do
    local f = new_fb()
    -- frame1：第 0 行 = 选中（灰药丸铺满 + 名字是黑字）
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 0, 0, W, 1, GRAY)
    fill(f.full_bb, 2, 0, 8, 1, BLACK)
    submit(f, false, C.EINK_GC16_MODE)              -- 第一次交互走了复位档
    -- frame2：选中项挪到第 1 行（第 0 行恢复白底）
    fill(f.full_bb, 0, 0, W, 1, WHITE)
    fill(f.full_bb, 2, 0, 8, 1, BLACK)
    fill(f.full_bb, 0, 1, W, 1, GRAY)
    fill(f.full_bb, 2, 1, 8, 1, BLACK)
    submit(f, true, C.EINK_GL16_MODE)               -- 1 阶局部刷新
    check("8 文件管理器挪选中项 ⇒ 判不脏（⇒ 快档：~63 ms、不黑闪）",
          f:_r7s_gray_dirty(0, 0, W, H) == false)
end

-- 9. 端到端·设置面板切 tab：旧值压在药丸底下 ⇒ 复位档 -----------------------
--   场景：旧 tab 的值列有黑字「96中」；新 tab 在**同一处**是灰药丸
--   ⇒ 灰底下有黑 ⇒ 会透 ⇒ 必须先 GC16 复位（= v13「96中」叠字那个坑）。
do
    local f = new_fb()
    fill(f.full_bb, 0, 0, W, H, WHITE)
    fill(f.full_bb, 100, 0, 6, 1, BLACK)            -- 旧 tab 的「96中」
    submit(f, true, C.EINK_GL16_MODE)               -- 1 阶画上去
    fill(f.full_bb, 100, 0, 40, 1, GRAY)            -- 新 tab 的灰药丸压在同一处
    submit(f, false, C.EINK_CLEAR_MODE)             -- CLEAR 写灰（不复位）
    check("9 旧值压着灰药丸 ⇒ 判脏（⇒ 复位档，保住 v13 的修复）",
          f:_r7s_gray_dirty(0, 0, W, H) == true)
end

-- 10. 接线不许被改掉（策略档名 + 调用点）-------------------------------------
do
    local src = assert(io.open(FB_FILE, "r")):read("*a")
    check("10a 策略支持 gray=auto", src:find("gray=auto", 1, true) ~= nil)
    check("10b 灰度路径调用 _r7s_gray_dirty", src:find("_r7s_gray_dirty(x, y, w, h)", 1, true) ~= nil)
    check("10c 提交后同步残影账", src:find("_r7s_stuck_merge(x, y, w, h, was_partial, waveform_mode)", 1, true) ~= nil)
end

--- 11. v18（2026-11-26）：灰度路径必须是「单笔 GC16」--------------------------------
---   真机证据（2026-11-26 晚，两段 A/B）：
---   E2 ⇒ `disp_submit` 内部的 `mech_wait_update_complete` **真的在等面板做完**
---        （账本 `R#`→`W#` 稳定 537–563 ms，dmesg 面板做完只要 476 ms）
---        ⇒ v14 的 2 秒定长等待是**重复等待**（实测关掉后每次灰度更新省 1.97 s）。
---   E1 ⇒ GC16 **自己就画 16 阶灰**（诊断档只复位不补画 ⇒ 灰还在、字清楚）
---        ⇒ 补画那笔 CLEAR 是冗余。
---   ⇒ v18：灰度路径 = **单笔 GC16**；旧的「等 + 补画」降级为回退档 `gray=gc16_clear`。
do
    local src = assert(io.open(FB_FILE, "r")):read("*a")
    -- 取出 need_reset 分支（到下一个 `local rec = (pol.gray == "gl16")` 之前）
    local i = src:find("if need_reset then", 1, true)
    local j = src:find('local rec = (pol.gray == "gl16")', 1, true)
    check("11a need_reset 分支找得到", i ~= nil and j ~= nil and j > i)
    local seg = src:sub(i or 0, j or 0)
    local nclear = 0
    for _ in seg:gmatch("waveform_clear") do nclear = nclear + 1 end
    check("11b 分支里只剩回退档那一处 waveform_clear（默认=单笔 GC16）", nclear == 1)
    check("11c 回退档 gray=gc16_clear 仍在（可 A/B 回退）",
          seg:find('pol.gray == "gc16_clear"', 1, true) ~= nil)
    local nwait = 0
    for _ in seg:gmatch("gray:gc16%-%>clear") do nwait = nwait + 1 end
    check("11d 2 秒等待只留在回退档里（默认路径不再等）", nwait == 1)
    check("11e 唤醒重画仍保留 wake:settle 等待（防竖条纹，不能删）",
          src:find('r7s_wait_epdc(pol, "wake:settle")', 1, true) ~= nil)
end

print(string.format("== %s ==", failures == 0 and "ALL OK" or (failures .. " FAILED")))
os.exit(failures == 0 and 0 or 1)
