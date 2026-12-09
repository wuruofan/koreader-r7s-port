--[[--
R7s 关机提示屏 —— 长按电源键时，在断电前刷一屏「正在关机」。

为什么需要它（2026-10-26）
------------------------
用户反馈：**在 KOReader 锁屏界面长按电源键关机，没有任何提示**，
屏幕仍然是 KOReader 的 K 锁屏画面 —— 看起来像「没关机」或「卡住了」。

根因（都是设备上的实测/可查事实，不是推理）
--------------------------------------------
1. 硬件长按 = **PMIC 硬切电**。设备树 `pmu_powkey_off_time=0x1770=6000 ms`、
   `pmu_powkey_off_func=0`（0 = 断电，不是复位）⇒ 断电全程**没有软件参与**
   ⇒ e-ink 是双稳态屏，断电保留最后一帧
   ⇒ 屏上就是按下电源键之前的那一帧（K 锁屏）。
2. 原厂本来有关机画面（`/home/close.bmp`，1404x1872 24bpp），但那条链是
   **qpe 画的**：
       udev: KERNEL=="zlspower" → /opt/script/power_button
           → power_button_eink_v2: POWERKEY=long → poweroffnotifier 1
           → poweroffnotifier_eink_v2 → msgnotifier "poweroff()"
           → **qpe 收到消息 → 显示 close.bmp**
   KOReader 模式下我们记住的选择是 koreader ⇒ **qpe 整场不启动**
   ⇒ `/tmp/serv_systemsock` 不存在 ⇒ 消息进黑洞 ⇒ 关机画面出不来。
   （证据：`/tmp/poweroffnotifier` 内容为 `1` ⇒ 厂商链确实被触发过，
     但 `qpe` 没在跑。）

所以：**画面只能自己画**（本文件），**断电时机不动**（仍是 PMIC 硬切电）。
不动断电机制是刻意的：改断电 = 改唯一生命通道所依赖的链路，
风险远大于收益，而且**没有必要** —— 我们只要在切电前把提示刷出来。

时间预算（为什么刷得出来）—— **2026-10-27 真机实测后订正**
----------------------------------------------------------
    t = 0        按下（EV_KEY press 事件到 KOReader）
    t ≈ 1540 ms 判为长按（驱动阈值 `pmu_powkey_long_time=0x5dc` = 1500 ms
                 + 监视器 100 ms 的采样粒度 ⇒ 实测 1544 ms）
    t ≈ 2040 ms 排「刷这一屏」的任务（判定后 +0.5 s）
    t ≈ 2050 ms `uimgr:show()` 返回
                 ⚠️ **`show()` 不刷屏**！它只把 widget 压栈 + 标记 dirty
                    （uimanager.lua:156~198）⇒ 真正上屏在**下一次 repaint**。
                 ⚠️ 这次 repaint 里包含本文件末尾的 **PNG 落盘**
                    （编码 0.35 s/张 ×2 + 一次卡写）⇒ **取证开关开着时 ≈1.7 s**。
    t ≈ 2300 ms 面板收到这一帧（关掉取证开关后的口径）
    t = 6000 ms  PMIC 硬切电（`pmu_powkey_off_time=0x1770`）
⇒ 断电后 e-ink 保留最后一帧 ⇒ 用户一眼看出「在关机」。

⚠️ **2026-10-27 那次真机长按的实测口径**（当时取证开关开着、电源日志还写 /user）：
   提示屏直到 **t ≈ 4780 ms** 才上屏（ko_submit.log 的 S#4 @ 06:28:37.339）
   ⇒ 「按两秒就该看到关机画面」这个体感**从来没在真机上成立过**。
   ⇒ 终态那一帧当时只剩 0.7 s 余量 ⇒ 必然来不及。
   ⇒ 两笔开销的归属见 `device-r7s.lua` 的 `POWER_LOG_FILE` 注释（**都是坏卡的写延迟**）。

「松手」= 取消
-------------
如果用户在断电前**松手**（例如按住 3 秒后松开）⇒ PMIC 取消断电
（2026-10-26 实测：长按 3102 ms 松手后设备没有断电，release 事件也到了）
⇒ 此时这一屏是**误导** ⇒ 由 device-r7s.lua 收到 release 事件时撤掉它、刷回原画面。
--
--★ **但提交点之后不再撤销**（2026-11-07 用户拍板，用户原话：
--  「出现『已关机』字样的那一刻就是提交点，此后松手不允许取消」）：
--    · 提交点 = 终态「已关机」帧上屏的那一刻（真机实测 press+4.31 s）；
--    · 提交点**之前**松手 ⇒ 取消（这一屏是误导 ⇒ 撤掉、刷回原画面）；
--    · 提交点**之后**松手 ⇒ **忽略**（不再撤屏、不再回正文界面）——
--      语义与**原厂**一致（原厂那条链上根本没有「取消」这一步）。
--    · 若 PMU 到底也没切电（用户在提交后那 1.69 s 里松了手）⇒ 安全网把
--      副标题改成「未断电 · 请再长按电源键」（标题保留「已关机」= 提交标记）。

★ **为什么没有「弹窗 + 点确定」**（用户 2026-10-27 提议过，这里记下为什么不做）
--------------------------------------------------------------------------
这台机器**没有软件关机能力**（三条实测：busybox `poweroff` rc=0 但设备不关；
`/sys/power/state` 只支持 freeze/standby/mem、没有 `off`；
`/proc/sys/pm/poweroff` 文件不存在）⇒ **唯一的断电途径是 PMIC 长按硬切电**。
⇒ 要弹窗就得松手去点 ⇒ 松手 = PMIC 取消切电 ⇒ 点了「确定」也没电可断。
⇒ 所以「**继续按住 = 确认**」本身就是这台机器上唯一能真关机的确认方式，
   这一屏的文案就按这个语义写。

坐标
----
逻辑竖屏 1404x1872（`Screen:getWidth()` / `getHeight()`），**面板**才是横屏
1872x1404 —— blitbuffer 在提交时替我们转置（见 device-r7s.lua 的
`bb:setRotation(3)` 与 SPEC §6.5）⇒ 这里只需要管逻辑坐标：x ∈ [0,1404)，y ∈ [0,1872)。

中文字
------
`/user/koreader/fonts/noto/NotoSansCJKsc-Regular.otf` 随包就有，
`Font:getFace()` 传**文件名**即可拿到（真机已验证：锁屏那行中文能显示出来）。
--]]

require("ffi/loadlib")

local Widget = require("ui/widget/widget")
local TextBoxWidget = require("ui/widget/textboxwidget")
local Font = require("ui/font")
local BB = require("ffi/blitbuffer")
local Geom = require("ui/geometry")

local CJK_FONT = "NotoSansCJKsc-Regular.otf"

-- 取证开关：文件存在即开（与 `/user/r7s_debug_verbose` 同一套做法）。
-- 打开后，每刷一次就把当前缓冲存成 PNG ⇒ 拉回 Mac 上直接看**缓冲真值**，
-- 不用靠拍照片反推（照片有透视和拍摄时机的误差，结论不可靠）。
local DUMP_FLAG = "/user/r7s_dump_shutdown"
local function dump_enabled()
    local f = io.open(DUMP_FLAG, "r")
    if not f then return false end
    f:close()
    return true
end

-- 文案按「按住 = 确认」的语义写（这台机器没有软件关机能力，
-- 「弹窗 + 点确定」是做不到真关机的，理由见文件头）。
--
-- ⚠️ 标题选「正在关机…」而不是「确定关机？」：断电后 e-ink 会**保留这一帧**，
--   冻在屏上的字必须是**状态**（「正在关机…」）而不是问句（「确定关机？」）
--   —— 原厂那张 close.bmp 也是这个路子。
local TITLE_TEXT = "正在关机…"
-- 5 个字。0.060 * 1404 = 84 px ⇒ 约 420 px 宽，在 1404 宽的画布上居中不拥挤。
local TITLE_SIZE_RATIO = 0.060

-- 副标题（阶段1）—— **单行**。
--
-- ⚠️ 2026-10-27 订正（用户真机反馈驱动）：
--   原话「按下电源键大概 4 秒的时候会展示已关机，但是此时松手又会展示到
--   koreader 界面，我再次长按等了会儿才关机」⇒ 用户以为
--   **「看到『已关机』= 已经切电了」** ⇒ 提前松手 ⇒ PMIC 取消切电 ⇒ 画面弹回。
--   ⇒ 副标题必须把**判据**和**后果**都写出来。
--
-- ⚠️⚠️ **2026-10-27 晚再订正（用户：「太长了」）**：
--   两行 21 字（「请继续按住 · 屏幕熄灭即关机」/「松开则取消关机」）**太长** ⇒
--   压成**一行 10 字**：「按住至熄屏 · 松开取消」
--   （判据=熄屏、后果=松手取消，两条都在，字数减半）。
local HINT_TEXT = "按住至熄屏 · 松开取消"
-- 10 个字。0.026 * 1404 = 36 px ⇒ 约 360 px 宽，在 1404 宽的画布上不拥挤。
local HINT_SIZE_RATIO = 0.026

-- 终态标题（断电前换上）。
--
-- 为什么要有终态：e-ink 是**双稳态**屏，**断电后保留最后一帧**
-- ⇒ 不换字的话，断电后屏上冻住的就是「正在关机…」——
--    一件**已经结束**的事还在说「正在」，很奇怪（用户 2026-10-27 反馈）。
-- 原厂那张 close.bmp 写的也是「已关机」，而且当时背光还亮着。
local FINAL_TEXT = "已关机"

-- 终态副标题 —— **保留**，不是撤掉。
--
-- 为什么（2026-10-27 订正）：终态帧出现的那一刻 **PMIC 还没切电**
-- （切电 ≈ 按下后 7.5 s，终态 ≈ 按下后 4.1 s）⇒ 这中间还有 ~3 s，
-- 用户在这段时间里**任何一次松手都会取消切电** ⇒ 屏上的「已关机」被撤掉、
-- 画面弹回 KOReader（用户反馈里最困惑的那一下）。
-- ⇒ 终态帧恰恰是**最容易让人松手**的一帧（它写着「已关机」）
-- ⇒ 所以这一帧必须**继续说「别松手」**。
local FINAL_HINT_TEXT = "即将断电 · 请勿松手"

-- 「已提交、但没断电」时的副标题（2026-11-07 新增）。
--
-- 什么时候会走到这个状态：提交点（终态「已关机」上屏）之后，PMU 的 6 s 计时器
-- 到点**没有**切电 ⇒ 用户在「提交点 → press+6.00 s」那 1.69 s 里松了手
-- ⇒ **设备还活着**。
--
-- ⇒ 提交**不可撤销**（用户拍板，语义同原厂）⇒ 标题仍然是「已关机」；
--   但副标题必须把**真相**说出来，并给出**下一步**（怎么才能真的断电）。
--   （否则屏上一直写着「即将断电」，而设备明明还亮着 ⇒ 更让人困惑。）
local SURVIVED_HINT_TEXT = "未断电 · 请再长按电源键"
-- 11 个字。0.026 * 1404 = 36 px ⇒ 约 400 px 宽，在 1404 宽的画布上不拥挤。

-- ---------------------------------------------------------------------------
-- 字体缓存 + 预热（2026-10-27 真机实测加的）
-- ---------------------------------------------------------------------------
--
-- **为什么必须预热**：标题是中文 ⇒ 用 Noto CJK（**16 MB**）。
-- `Font:getFace` 第一次要真的把这个文件读进 Freetype（font.lua:307
-- `Freetype.newFaceSize`）。
--
-- ⚠️ **实测数字（2026-10-27 探针，别再夸大）**：
--    冷取一次 84px 的脸 **0.100 s**、缓存命中 **0.000 s**、
--    整个 `ShutdownScreen:new{}`（两张脸 + 两次 TextBox 排版）**0.010 s**。
--    ⇒ **字体本身不是关键路径的大头**（06:28 那次的 1.05 s 是坏卡的写延迟）。
--    ⇒ 预热是**保险**：冷读 16 MB 落在**正在变坏的卡**上最坏能到 ~1 s
--    （实测整读 16 MB 就要 0.30 s，卡在报错时更慢）
--    ⇒ 而关机屏的 widget 是在**长按判定之后**才 new 的
--    ⇒ 这笔开销会落在「提示屏要在 PMIC 6.0 s 切电前刷出来」的**关键路径**上。
--    ⇒ 在 KOReader 启动时（不赶时间）把两张脸做好并缓存起来。
--
-- 顺带：`Font:getFace` 每次还要做 `isRealBoldFont` 等查表，
-- 一并缓存掉 ⇒ 关键路径上只剩「取缓存」。
local face_cache = {}

--- 取（并缓存）一张字形脸。
--- @int size 字号（未做 DPI 缩放，和 `Font:getFace` 的入参一致 ⇒ 缓存键相同）
local function get_face(size)
    local face = face_cache[size]
    if not face then
        face = Font:getFace(CJK_FONT, size)
        face_cache[size] = face
    end
    return face
end

-- ---------------------------------------------------------------------------
-- 画图的基础件
-- ---------------------------------------------------------------------------

--- 电源符号：一个**缺口朝上**的圆环 + 一根穿出缺口的竖线。
--- 缺口朝上 = 经典的「⏻」符号 = 一眼就知道是「关机」。
local function paint_power_icon(canvas, cx, cy, r, thick, color)
    local inner = r - thick
    -- 缺口半角（弧度）。正上方的角度是 -pi/2（画布 y 向下增长）。
    local gap = 0.42
    local up = -math.pi / 2
    for dy = -r, r, 2 do
        for dx = -r, r, 2 do
            local d2 = dx * dx + dy * dy
            if d2 <= r * r and d2 >= inner * inner then
                local a = math.atan2(dy, dx) - up
                -- 归一化到 [-pi, pi]
                while a > math.pi do a = a - 2 * math.pi end
                while a < -math.pi do a = a + 2 * math.pi end
                if math.abs(a) > gap then
                    -- 步长 2 ⇒ 用 2x2 的方块填，保证相邻采样点连成实线
                    canvas:paintRect(cx + dx, cy + dy, 2, 2, color)
                end
            end
        end
    end
    -- 竖线：从圆心往上，穿出缺口
    local stem = math.floor(r * 0.62)
    canvas:paintRect(cx - math.floor(thick / 2), cy - stem,
        math.max(2, thick), stem + math.floor(thick / 2), color)
end

-- ---------------------------------------------------------------------------
-- 关机提示 widget
-- ---------------------------------------------------------------------------

local R7sShutdownScreen = Widget:extend{
    --- 盖满整屏 ⇒ repaint 时它下面的 widget 一律不画（uimanager.lua:1225 的
    --- start_idx 逻辑）。撤掉之后由调用方 `setDirty("all")` 强制全量重画。
    covers_fullscreen = true,
    -- ⚠️⚠️ **`modal = true` 是必需的，不是锦上添花**（2026-11-06 17:15 真机实测）：
    --   上游 `UIManager:show()`（uimanager.lua:167~186）靠 `modal` 决定**压栈位置**：
    --     · `modal` 的新窗口 ⇒ 压到**栈顶**；
    --     · 非 modal 的新窗口 ⇒ 会被插到**已开着的 modal 窗口下面**。
    --   而锁屏 widget（`r7s-screensaver.lua`）**就是 modal**（它必须 modal：
    --   否则会被插到已开着的对话框下面 ⇒ 锁屏画在菜单背后）。
    --   ⇒ **非 modal 的关机屏，在「已锁屏」这个最常见的状态下，会被压到栈底**
    --      ⇒ `_repaint` 找「最上面的 `covers_fullscreen` widget」时找到的是**屏保**
    --      （uimanager.lua:1225 的 start_idx 逻辑）⇒ **关机屏压根不会被画**
    --      ⇒ 屏上一直是锁屏。
    --   实录（2026-11-06 17:15:37，设备处于锁屏态）：
    --     `P#10 ... stack=3`（关机屏确实进了栈），
    --     但面板提交的是锁屏封面 ⇒ 白刷两次 CLEAR，屏上还是锁屏。
    --   ⇒ 加了 `modal = true` 之后：关机屏压到栈顶 ⇒ `_repaint` 找到的是它
    --      ⇒ 屏保被跳过 ⇒ **关机屏真的画出来**。
    --   ⚠️ 这条 bug 只在**已锁屏**时发作（2026-11-06 17:04 未锁屏的那次长按，
    --      关机屏是画出来的 ⇒ 用户才第一次看到「正在关机…」）。
    modal = true,
}

function R7sShutdownScreen:init()
    local Device = require("device")
    local Screen = Device.screen
    local w, h = Screen:getWidth(), Screen:getHeight()
    self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
    self.w, self.h = w, h

    local s = math.min(w, h)

    -- 图标几何（先算好，paintTo 与离线 dump 共用）
    self.icon_r = math.floor(s * 0.10)
    self.icon_thick = math.max(6, math.floor(self.icon_r * 0.16))
    self.icon_cx = math.floor(w / 2)

    -- 文字（face 存下来，终态换标题时要用同一张脸重建）
    -- ⚠️ 走 `get_face`（模块级缓存）而不是直接 `Font:getFace` ——
    --    第一次取脸要读 16 MB 的 Noto CJK（1.0~1.5 s），
    --    预热过之后这里就是纯查表。
    self.title = nil
    self.hint = nil
    self.title_face = get_face(math.floor(s * TITLE_SIZE_RATIO))
    self.hint_face = get_face(math.floor(s * HINT_SIZE_RATIO))
    self:build_title(TITLE_TEXT)
    self:build_hint(HINT_TEXT)

    self:relayout()
end

--- 用同一张脸重建副标题 widget（阶段1 → 终态换文案用）。
---
--- ⚠️ 为什么单独抽一个函数：阶段1 与终态**共用同一张脸**（`hint_face`）、
---    只换文字 ⇒ 换文案时**不能**重新 `getFace`
---    （那会冷读 16 MB 的 Noto CJK，正好落在关机关键路径上）。
function R7sShutdownScreen:build_hint(text)
    if not self.hint_face then return end
    self.hint = TextBoxWidget:new{
        text = text,
        face = self.hint_face,
        width = self.w,
        alignment = "center",
    }
    self.hint:getSize()    -- 触发排版，把字形先算出来
end

--- 用同一张脸重建标题 widget（终态换字用）。
function R7sShutdownScreen:build_title(text)
    if not self.title_face then return end
    self.title = TextBoxWidget:new{
        text = text,
        face = self.title_face,
        width = self.w,
        alignment = "center",
    }
    self.title:getSize()    -- 触发排版，把字形先算出来
end

--- ---- 布局：把「图标 + 标题 + 副标题」当作**一整块**垂直居中 ----
--
-- 2026-10-26 真机反馈：这一屏的内容**整体偏上**，下面空出一大截，
-- 看上去像「只画了上半部分」。
-- ⇒ 不再按固定比例摆三个元素（那样每一块的偏移都会累积），
--   而是先量出每一块的实际高度，再把整块居中。
function R7sShutdownScreen:relayout()
    local w, h = self.w, self.h
    local s = math.min(w, h)
    local icon_h = self.icon_r * 2
    local title_h = self.title and self.title:getSize().h or 0
    local hint_h = self.hint and self.hint:getSize().h or 0
    local gap_icon_title = math.floor(s * 0.045)   -- 图标 ↔ 标题
    local gap_title_hint = math.floor(s * 0.035)   -- 标题 ↔ 副标题

    local block_h = icon_h + gap_icon_title + title_h
    if hint_h > 0 then block_h = block_h + gap_title_hint + hint_h end
    local top = math.floor((h - block_h) / 2)

    self.icon_cy = top + self.icon_r
    self.title_y = top + icon_h + gap_icon_title
    self.hint_y = self.title_y + title_h + gap_title_hint
end

--- 切到**终态**：标题换成「已关机」，副标题撤掉。
---
--- 为什么要这一步：e-ink **断电保留最后一帧** ⇒ 不换字的话，断电后屏上冻住的就是
--- 「正在关机…」，一件已经结束的事还在说「正在」（用户 2026-10-27 反馈）。
--- 原厂的 close.bmp 写的也是「已关机」。
function R7sShutdownScreen:setFinalState()
    if self.final then return end
    self.final = true
    self:build_title(FINAL_TEXT)
    -- ⚠️⚠️ **副标题不撤**（2026-10-27 订正）：
    --    终态帧出现时 **PMIC 还没切电**（切电 ≈ 按下后 7.5 s，终态 ≈ 按下后 4.1 s）
    --    ⇒ 这一帧是最容易让人松手的一帧（它写着「已关机」）
    --    ⇒ 必须**继续说「别松手」**，否则松手后画面弹回，用户更懵。
    self:build_hint(FINAL_HINT_TEXT)
    self:relayout()
end

--- 切到「**已提交、但没断电**」的状态：**只换副标题**。
---
--- 为什么标题还是「已关机」（2026-11-07 用户拍板）：
---   「出现『已关机』字样的那一刻就是提交点，此后松手不允许取消」
---   ⇒ 标题是**提交标记**，不许被撤掉 ⇒ 保持「已关机」。
---   真相由副标题承担：「未断电 · 请再长按电源键」。
function R7sShutdownScreen:setSurvivedState()
    if self.survived then return end
    self.survived = true
    -- ⚠️ 复用同一张脸（`hint_face`）—— 换文案**不能**重新 `getFace`
    --    （那要冷读 16 MB 的 Noto CJK；虽然这一刻不在切电关键路径上，
    --      但设备此刻可能是刚从一次失败的关机里活过来的，卡正在报错）。
    self:build_hint(SURVIVED_HINT_TEXT)
    self:relayout()
end

function R7sShutdownScreen:paintTo(canvas)
    canvas:fill(BB.COLOR_WHITE)
    paint_power_icon(canvas, self.icon_cx, self.icon_cy,
        self.icon_r, self.icon_thick, BB.COLOR_BLACK)
    if self.title then
        self.title:paintTo(canvas, 0, self.title_y)
    end
    if self.hint then
        self.hint:paintTo(canvas, 0, self.hint_y)
    end

    -- 取证：面板读不回来（fb0 恒零），所以把刚画好的缓冲存成 PNG，
    -- 拉回 Mac 上直接看。开关 = `/user/r7s_dump_shutdown` 存在。
    --
    -- ⚠️ **同时写两份**：
    --   /tmp/…  临时（tmpfs，快，没有 SD 卡 I/O 风险）
    --   /user/… 持久（SD 卡）—— **断电后 /tmp 会被清空、/user 不会**，
    --   只有 /user 那份能活过「长按到真关机」那一次断电。
    --
    -- ⚠️⚠️ **代价（2026-10-27 真机实测）**：这张 dump 落在**刷屏的关键路径**上
    --    （就在 `paintTo` 里）：
    --      · PNG **编码** 0.350 s/张 × 2 张（/tmp + /user 各一张）= **0.69 s**
    --      · 再加**写 /user 那张**的卡延迟（坏卡 RTO 重试时 ≈1 s）
    --    ⇒ 实测 2026-10-27 那次长按：提示屏因此从 t≈2.3 s 拖到 **t≈4.78 s**
    --      才上屏 ⇒ 终态只剩 0.7 s ⇒ **必然来不及**。
    --    ⇒ **做时序验收前必须关掉这个开关**（`rm /user/r7s_dump_shutdown`）。
    --      （要留证据就事后单独跑离线探针 `tools/r7s_shutdown_probe.lua`。）
    if dump_enabled() then
        pcall(function() canvas:writePNG("/tmp/ko_shutdown.png") end)
        pcall(function() canvas:writePNG("/user/ko_shutdown_dump.png") end)
    end
end

--- 关机过程中**吞掉**所有点击。
--- ⚠️ 必须吞：否则点击会穿透到下面的锁屏 widget（它的 onTap 是「解锁」），
---    在关机过程中解锁毫无意义，还会让屏上画面错乱。
function R7sShutdownScreen:onTap(xy)
    return true
end

--- **预热**：提前把关机屏要用的两张脸做好，避开长按关键路径上的 1.0~1.5 s。
---
--- ⚠️ **不要在模块加载时自动调用** —— 那时 `device` 模块可能正在加载
---    （`require("device")` 会重入，KOReader 启动早期会炸）。
---    由调用方（`device.lua` 的 `Device:init()`）显式调用，并把屏幕尺寸传进来。
---
--- @int width 逻辑屏宽
--- @int height 逻辑屏高
--- @treturn boolean 是否成功
function R7sShutdownScreen.prewarm(width, height)
    if not width or not height then return false end
    local s = math.min(width, height)
    get_face(math.floor(s * TITLE_SIZE_RATIO))
    get_face(math.floor(s * HINT_SIZE_RATIO))
    return true
end

return R7sShutdownScreen
