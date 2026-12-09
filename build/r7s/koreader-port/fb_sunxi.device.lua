local bit = require("bit")
local ffi = require("ffi")
local ffiUtil = require("ffi/util")
local C = ffi.C

require("ffi/posix_h")

local band = bit.band
local bor = bit.bor
local bnot = bit.bnot

-- ==== R7S submit trace (diagnostic) =====================================
-- Each DISP_EINK_UPDATE2 submission is logged *before* the ioctl. If the ioctl
-- never returns, the last "S#" line is the submission that wedged the driver,
-- and the last "R#" line is the frame whose completion never cleared the
-- driver's in-flight flag. Appended to /user/ko_submit.log. ASCII only.
--
-- 📌 **为什么留在 /user 而不是 /tmp**（2026-10-25 23:3x 订正）：
--    今晚一度把这里改成 /tmp，理由是「/user 在 sdc1 上，而 sdc1 在刷 RTO 风暴」。
--    **那个理由是错的**：RTO 风暴不是我们写 SD 卡写出来的，而是**整机挂起期间
--    MMC 主机打不通卡**的副作用 —— 风暴行就紧挨在 `PM: suspend entry` 之前，
--    并贯穿整个挂起期（设备 22:47:10 挂起、23:21:40 被按键唤醒）。
--    ⇒ 正常运行时这张卡是好的，trace 写在 /user 没有代价。
--    ⇒ 而 `/tmp` 会被原厂 `clearqpe` 的 `rm -rf /tmp/*` 清掉
--    （见 r7s-stock-entry-patch.sh 的注释）⇒ **取证日志必须放 /user**。
local TRACE_LOG = "/user/ko_submit.log"
local trace_seq = 0

-- v15（2026-11-09）：**上一笔提交**的痕迹 ⇒ 用来判断「整屏笔会不会落进 EPDC 忙窗」。
--   `last_submit_up`      = 上一笔 ioctl 提交**返回**的时刻（`r7s_uptime()`，秒）
--   `last_submit_partial` = 那一笔**是不是 PARTIAL**（局部笔也要占住 EPDC ~0.6 s）
--   ⚠️ 用 `r7s_uptime()`（/proc/uptime，CLOCK_BOOTTIME）而不是 `trace_ms()`：
--      后者是 gettimeofday（**墙钟**）⇒ 设备墙钟跳变时会把间隔算错。
local last_submit_up = nil
local last_submit_partial = false

-- 帧标记（2026-10-27 关机终态验收）：
--   关机序列里有两次**全屏闪刷** —— 阶段1「正在关机」提示屏、终态「已关机」。
--   在 ko_submit.log 里它们**长得一模一样**（同样 xywh=0,0,1872,1404 / flash=true），
--   而断电会把 /tmp 的电源日志一起带走 ⇒ 机器判不了「终态到底上过屏没有」。
--   ⇒ 上层（device-r7s.lua 的终态回调）在 forceRePaint 前后调 `setTraceTag`，
--     那几笔提交的 S#/R# 行就自带 `tag=shutdown_final` ⇒ 一次 grep 就能判定。
--   ⚠️ **零额外卡写**：trace 本来每次提交都写，这里只是多一个字段。
local trace_tag = nil

-- This libc does not export clock_gettime (Luajit: undefined symbol), but it
-- does export gettimeofday, and ffi/posix_h already declares struct timeval
-- with 32-bit time_t on armel -- so use that type directly instead of a raw
-- buffer (a uint8_t* would be a type mismatch and the pcall would silently
-- fall back to the 1-second os.time() clock).
local trace_tv = ffi.new("struct timeval")

local function trace_ms()
    if pcall(function() C.gettimeofday(trace_tv, nil) end) then
        return tonumber(trace_tv.tv_sec) * 1000 + tonumber(trace_tv.tv_usec) / 1000
    end
    return os.time() * 1000
end

local function trace_write(fmt, ...)
    local f = io.open(TRACE_LOG, "a")
    if not f then return end
    local ok, msg = pcall(string.format, fmt, ...)
    f:write(string.format("%10.1f ", trace_ms()), ok and msg or "fmt-error", "\n")
    f:close()
end

local framebuffer = {
    -- pass device object here for proper model detection:
    device = nil,

    mech_poweron = nil,
    mech_wait_update_complete = nil,
    mech_wait_update_submission = nil,
    waveform_a2 = nil,
    waveform_fast = nil,
    waveform_ui = nil,
    waveform_partial = nil,
    waveform_flashui = nil,
    waveform_full = nil,
    waveform_reagl = nil,
    waveform_night = nil,
    waveform_flashnight = nil,
    mech_refresh = nil,
    -- used to avoid waiting twice on the same marker
    dont_wait_for_marker = nil,

    -- We recycle ffi cdata
    marker_data = nil,
    g2d_rota = nil,
    area = nil,
    update = nil,
    ioc_cmd = nil,
}

-- ==================================================================== R7S v10
-- 「面板基线 + 擦除判定 + 波形选择」—— **唯一**决定「用哪个物理波形」的地方。
--
-- == 为什么放在这一层（而不是补丁层）==
--   上游 KOReader 的刷新契约是明确的（`frontend/ui/uimanager.lua:490-520`）：
--     * UI element 显示在文字之上时：onShow 用 `"ui"`、onCloseWidget 用 `"partial"`；
--     * `"partial"` 刷新每 `FULL_REFRESH_COUNT`(=6) 次会被**升格**成整屏刷新；
--     * `"flashui"` = 「请整屏闪一下，避免鬼影」（`touchmenu.lua:964` 注释原文）。
--   ⇒ **我们不该替 KOReader 决定它刷什么**。v9.x 那套「降级 flashui / 掐断升格 /
--     缩区域 / 拆块 / 抑制帧 / 自己插 A2」= 改坏了上游逻辑 ⇒ **残影的根源**。
--   ⇒ 但「用哪个物理波形」本来就是**适配层**的事 —— 这台面板的波形语义和
--     Kindle/Kobo 不一样，只有我们知道。
--
-- == 这块面板的波形语义（真机实测，handoff §4.9/§4.12）==
--   * `GL16`（局部，带 PARTIAL）= **只加黑、擦不掉黑** ⇒ 局部刷新会把旧墨留在屏上。
--   * `A2` = **能擦**（清成白）但会**闪白**。
--   * `GC16` = **一次到位**（擦 + 16 级灰度）但**黑白闪**。
--   ⇒ **「不闪」与「能擦」在这块面板上互斥** ⇒ 能做的只有
--     **「只在真的需要擦的时候擦，而且只擦那一块」**。
--
-- == 本层的四件事 ==
--   1. 维护「面板基线」= 最后一次交给面板的像素；
--   2. 收到刷新请求 ⇒ 先按**上游语义**判断这一笔值不值得闪（`erase_on`）：
--        上游 `full`（升格 = 每 N 页一次）⇒ 值得；`partial`/`flashui` ⇒ 不值得；
--      再比对「基线 vs 缓冲」⇒ 没东西要擦的也不闪（闪它只是白闪一场）；
--   3. 要擦 ⇒ 用能擦的波形**一笔做掉**（擦 + 画是同一笔）；不要擦 ⇒ 直接画（**不闪**）；
--   4. 提交完 ⇒ 把这块并回基线。
--
-- ⇒ 结果：**闪的次数 = 上游自己要求的整刷次数**（N 在 KOReader 设置里，本机 =6）。
--   翻页 / 菜单 / 对话框 ⇒ GL16 + PARTIAL ⇒ **不闪**；
--   每 N 页那一笔 `full` ⇒ 擦一次 ⇒ **一次白闪，换 N 页干净**（这就是 KOReader 原设计）。
--   ⚠️ v10.1 的判据是「区域内任一点变白就擦」⇒ 翻页是整屏 partial ⇒ 整屏扫描
--     必然命中 ⇒ **每页都闪**（2026-11-01 用户投诉「翻页/开关对话框都闪白」即此）。
--
-- 📌 **实时可调**（不用重装补丁、不用重启）：`/user/r7s_wave_policy`
--     enabled = 1|0              总开关（0 = 完全退回上游行为，出事时秒退）
--     erase   = a2|gc16|gl16|none 「需要擦的时候」用哪种波形擦
--         a2    = A2 整屏波形（**白闪**；v10.1 实测在这块面板上**擦不掉黑**）
--         gc16  = GC16（**黑白闪**；上游整屏刷新的波形 ⇒ 能消残影）
--         gl16  = GL16 不带 PARTIAL（整屏波形 ⇒ 白闪）
--         none  = 只加黑不擦 ⇒ 会留残影，只作对照
--     erase_on = full|all|none    「什么请求才值得擦一次」
--         full  = 只有上游升格那一笔（每 N 页；**默认**，干净且可预期）
--         all   = 任何「有旧墨变白」的请求（v10.1 老行为，会每页都闪）
--         none  = 从不擦（对照用；会留残影）
--     gray    = auto|gc16|gc16only|clear|gl16|none
--         auto     = **v16（2026-11-24 晚）：按需复位**——灰块底下**真有会透出来的
--                    旧墨**才走「GC16 复位 + 等 EPDC + 16 阶 CLEAR 画」
--                    （≈2.4 s、黑白闪）；否则**只画 CLEAR 一笔**
--                    （16 阶、~63 ms、**不黑闪**）。
--                    判据 = 残影账（`_r7s_stuck`）+ 实心灰块（游程 ≥ `GRAY_RUN`）。
--                    ⭐ 这一档是「快」与「干净」的分水岭：**2026-11-24 用户投诉
--                    「点击反应很慢，等一下、闪黑一下才刷新」= 每次都走了贵的那条**。
--         gc16     = **无条件** GC16 复位 + 16 阶 CLEAR 画（v13+；旧默认档）
--         gc16only = 只做 GC16 复位、**不补画**（**诊断档**：用来判定
--                    「GC16 能不能画 16 阶灰」—— 若灰药丸仍是白的 ⇒ GC16 是二阶）
--         clear    = CLEAR 一笔（16 阶；灰能出来，但**不复位** ⇒ 旧内容会透出）
--         gl16     = GL16 不带 PARTIAL（16 阶；慢 ~1155 ms；也不复位）
--         none     = 不做灰度升级（回到 v10 行为）
--     epdcwait = <毫秒>  **两笔整屏波形之间的等待**（v14，**默认 2000**）
--         驱动会把「EPDC 忙时提交」的更新**丢掉/合并** ⇒ 复位笔与 16 阶画笔
--         必须**隔开**（详见下面 `r7s_wait_epdc` 的证据链）。0 = 不等。
--     ⚠️ 改完**约 1 秒内生效**（read_policy 的 TTL 缓存；2026-11-01 修了
--        `r7s_uptime()` 恒 0 的 bug —— 修之前这个开关**只生效一次**）。
local POLICY_FILE = "/user/r7s_wave_policy"
local WHITE_THRESH = 250           -- Y8：>= 这个值算「白」

-- ==== 灰度感知（v11，2026-11-07）====
--   这块面板的**局部刷新是 1 阶的** ⇒ 中灰（> ~128）在局部刷新里会被抹成白。
--   判据用的三个数（真机缓冲实测标定，见 `_r7s_has_gray_block` 的注释）：
--     GRAY_LO/GRAY_HI = 「算灰」的像素值区间（129~254：排除纯黑 0 与纯白 255）
--     GRAY_RUN        = 「实心灰块」的最小水平游程（32；正文纯文字实测 0 条）
local GRAY_LO  = 129
local GRAY_HI  = 254
local GRAY_RUN = 32

-- ==== v12（2026-11-08）：面板基线的**物理语义** ====
--
-- == 为什么必须改基线（这是「切换 tab 后底部叠块」的第一现场）==
--   这块面板的**局部刷新是 1 阶**的：它**只把新的黑打上去**，
--   **原来黑的地方不会被擦成白**，中灰（>~128）直接被抹成白。
--   ⇒ 面板的像素状态**只能变黑、不能变白**。
--   ⇒ 而 v10 之前 `_r7s_base_merge` 每次提交都**拷贝缓冲**当基线
--      ⇒ 对 1 阶局部提交来说这是**撒谎**：面板明明还留着旧墨，
--         基线却写成了「缓冲的样子（干净的）」。
--   ⇒ 于是 `_r7s_needs_erase` 永远看不到残留墨 ⇒ **永远不会擦**。
--
-- == v12 的基线语义（按物理事实建模）==
--   * **非局部提交**（整屏/非 PARTIAL 波形）⇒ 面板 == 缓冲 ⇒ 基线 = 拷贝。
--   * **局部提交**（带 PARTIAL 的 1 阶）⇒ 面板只可能**多出黑**：
--       - 缓冲里 `< INK_THRESH` 的像素 ⇒ 面板上是**黑** ⇒ 基线记 0；
--       - 其余像素（白/中灰）⇒ 局部刷新**什么也做不了** ⇒ 基线**保持原值**。
--   ⇒ 基线从此**如实反映面板上还有没有墨** ⇒ `needs_erase` 才看得见残留。
local INK_THRESH = 128   -- 1 阶的「黑/白」分界：>= 128 的值在局部刷新里画不出来
local ERASE_TOL  = 8     -- 允许的抖动容差（1 阶噪声 / 抗锯齿边缘）

-- ==== v16（2026-11-24 晚）：残影账（stuck map）——「灰块底下有没有旧墨」可判定 ====
--
-- == 为什么需要它（v13「旧内容从灰底里透出来」的可判定版本）==
--   物理事实（2026-11-08 真机实证，2026-11-24 复核）：
--     * 16 阶写入：**写白 = 完整复位脉冲**（旧结构被清干净），
--                   **写灰 = 局部脉冲**（只把粒子拨到中间态）⇒ 底下那层旧结构还在
--                   ⇒ **旧墨会从灰底里透出来**。
--     * GC16（黑闪 → 白闪 → 落内容）= **先复位** ⇒ 灰画在干净结构上 ⇒ 干净。
--   ⇒ 「要画灰」于是有两种代价：
--       * 底下**干净** ⇒ 只画 CLEAR 一笔（~63 ms，**不黑闪**）；
--       * 底下**有旧墨** ⇒ 必须 GC16 复位 + 等 EPDC 空闲 + 再画 CLEAR
--         （≈2.4 s，**黑白闪**）。
--   ⭐ **2026-11-24 用户投诉「点击反应很慢，等一下、闪黑一下才刷新」= 每次都走了贵的那条**
--     （面板账本实测：每次交互 = GC16 + 固定等 2000 ms + CLEAR ≈ 2.4~3 s）。
--   ⇒ v16 的目标：**该贵的才贵**。
--
-- == 为什么不能直接看「基线」（v12 那张表）==
--   基线的语义是「面板现在长什么样」；**16 阶写完基线就照抄缓冲**
--   ⇒ 灰药丸那块的基线记成灰（136）⇒ **底下的黑墨就此丢失**
--   ⇒ 再判「底下有没有旧墨」只会看到「一片灰」⇒ 永远判成干净 ⇒ 残影回来。
--   ⇒ 所以**另记一张「残影账」**：它记的不是「面板长什么样」，
--      而是「**面板底下还粘着多深的墨**」。
--
-- == 残影账的物理规则（每笔提交后更新）==
--   * **写白**（≥ `WHITE_THRESH`）⇒ 完整复位脉冲 ⇒ 底下干净 ⇒ 记 255。
--   * **写黑**（< `INK_THRESH`）⇒ 全黑 ⇒ 记 0。
--   * **写灰** ⇒ 局部脉冲 ⇒ 底下那层旧结构**原封不动** ⇒ 记 min(旧值, 灰值)。
--   * **1 阶局部刷新**（PARTIAL；实测 GL16/A2 不带 PARTIAL 也是这个语义）
--     ⇒ 只加黑、不复位 ⇒ 只有画成黑的像素记 0，其余不动。
--   * **GC16**（复位波形）⇒ 整块结构干净 ⇒ 记 255（画成黑的像素记 0）。
--
-- == 初值 = 0（=「底下有黑」）==
--   开机后我们**不知道**面板上有什么 ⇒ 记成「有黑」⇒ 第一次画灰一定走复位档
--   ⇒ **保守方向**（宁可慢一次，不可残影）。
--
-- == `STUCK_DELTA` 为什么是 32 ==
--   判据要能区分「旧内容透出来」（刺眼、必须复位）和「抗锯齿边的轻微残留」
--   （几乎看不见）。灰药丸的灰是 136 ⇒ 底下的黑（0）与灰差 136 ⇒ 任何
--   `STUCK_DELTA < 136` 都能抓到；取 32 ⇒ 差 32 以内的残留**不触发**复位
--   （否则正文抗锯齿边每次重绘都要整屏复位 ⇒ 白白慢 2.4 s）。
local STUCK_DELTA = 32

--- 擦除配方表。**「这一笔能不能把缓冲画上去」是这里唯一要区分的属性。**
---
--- 背景（2026-11-01 真机账本）：关一次菜单，端口提交了**两笔内容完全相同**的帧
---   ```
---   S#38 mode=0x80000020 GL16  xywh=313,71,1210,1263   ← 擦（440 ms 整屏波形）
---   S#39 mode=0x420      GL16  xywh=313,71,1210,1263   ← 又画一遍（648 ms）
---   ```
---   两笔之间缓冲一个字节都没变 ⇒ 第二笔纯粹是把同一块内容再刷一次
---   ⇒ 用户观感正是「内容已经出来了，又闪白一下」。
---
--- 为什么会有这个两笔配方：v10.0 的擦除波形是 `A2`，而 A2 **只动墨、不写灰度**
---   ⇒ 擦完必须补一笔 GL16 才看得见新内容。v10.1 把擦除波形换成 `GL16` 之后，
---   **擦的那一笔读的就是当前缓冲**（驱动拿 `y8_fd` 里的像素做波形）
---   ⇒ 它本身就已经是一次完整重绘 ⇒ 再补画一次是重复劳动。
---
--- 各档的属性：
---   * `paints = true`  ⇒ 这一笔 = 擦 + 画，**结束后直接返回，不许补第二笔**。
---   * `paints = false` ⇒ 这一笔只改「墨」，看不见新内容 ⇒ 必须补一笔 GL16。
---   * `flashing`       ⇒ 不只是标志位，还决定 `disp_submit` 是否**同步等这一帧落屏**。
local ERASE_RECIPE = {
    -- A2：探针实测**擦不掉黑**（v10.1 整屏 A2 之后菜单淡字仍在），留作对照档。
    a2   = { wfm = "waveform_a2",      flashing = false, paints = false },
    -- GC16：整屏能清鬼影（v9.5 人眼确认），区域更新探针显示不写白 ⇒ 不乱猜，仍补画。
    --       代价是**黑白闪**（先黑后白再落内容）—— 用户观感「屏幕黑了一下」。
    --       ⚠️ **2026-11-04 订正：这一档才是本机唯一真能清鬼影的配方**。
    --          当时（v10）默认推 `gl16`，理由是「一笔到位、不黑白闪」；
    --          但真机 2026-11-04 证伪：**gl16 不带 PARTIAL 在这块面板上根本擦不掉
    --          旧墨** —— 硬件账本实录：升格那一笔提交的是
    --          `mode=0x80000020 wfm=32(GL16) flash=true nomerge=true`，
    --          整屏、不带 PARTIAL，**用户既没看到闪、旧字也没被清掉**。
    --          ⇒ 「写白」在 e-ink 上是「别碰那些黑颗粒」⇒ 看着白了、墨还在。
    --          ⇒ **只有 GC16（黑白闪）真能复位像素** ⇒ 现在默认 `erase=gc16`。
    --          （策略在 `/user/r7s_wave_policy`，1 秒内生效，不用重装。）
    gc16 = { wfm = "waveform_flashui", flashing = true,  paints = false },
    -- GL16 不带 PARTIAL：**能画灰度、但擦不掉旧墨**（见上）⇒ 保留作对照档，
    --   **不要再拿它当默认**（它会让「每 N 页清一次残影」变成空动作）。
    gl16 = { wfm = "waveform_ui",      flashing = true,  paints = true  },
    -- CLEAR（`EINK_CLEAR_MODE` = 0x88）：**2026-11-04 真机验证通过，现为默认档**。
    --   * 它**清得掉旧墨**（用户确认：残影清了）—— 与 GC16 同效。
    --   * 它**自己就把目标图像画上屏**（用户观感：「像 PPT 换页的溶解特效」）
    --     ⇒ `paints = true` ⇒ **不需要补画那笔 GL16** ⇒ 少一次提交、少一次闪。
    --   * GC16 是三段（黑 → 白 → 目标）⇒ 用户看到「黑一下 + 迅速白两下」；
    --     CLEAR 少了黑段 ⇒ 只剩「白一下」。
    --   * 账本实录（erase=clear + paint_after_erase=0）：
    --     `S#37 mode=0x80000088 wfm=136 info=0xffffffff80000000 flash=true wfmname=CLEAR`
    --     `R#37 ret=0 dt=53 errno=0`（驱动接受，没卡）。
    --   ⚠️ `full_only = true`：CLEAR 大概率**忽略区域参数**（整块清白），
    --   而它又不再补画 ⇒ 区域请求会**把整屏清成空白**。
    --   ⇒ 端口对非整屏请求自动退回 `a2`（见下面 `full_only` 的守卫）。
    clear = { wfm = "waveform_clear",   flashing = true,  paints = true, full_only = true },
}

local policy_cache = { at = -1, v = nil }

-- 设备墙钟会跳 ⇒ 用 /proc/uptime 当时间源。
--
-- ⚠️ **必须取第一段**：`/proc/uptime` 的内容是 `"<uptime> <idle>"`（两个数），
--   `tonumber(整行)` = nil ⇒ 返回 0。
--   ⇒ 2026-11-01 踩过：`r7s_uptime()` 恒返回 0 ⇒ `read_policy()` 的
--     「1 秒 TTL」判断恒真（`0 - 0 < 1`）⇒ **策略文件只被读一次**，
--     `/user/r7s_wave_policy` 改了也不生效（注释里写的「实时可调」是假的）。
--   （补丁层的 `uptime()` 一直是对的，只有端口这一份写错了。）
local function r7s_uptime()
    local f = io.open("/proc/uptime", "r")
    if not f then return 0 end
    local s = f:read("*l")
    f:close()
    return tonumber((s or ""):match("^(%S+)")) or 0
end

local function read_policy()
    local up = r7s_uptime()
    if policy_cache.v and (up - policy_cache.at) < 1.0 then
        return policy_cache.v
    end
    policy_cache.at = up
    -- ⚠️ **兜底默认必须是 `gc16`**（2026-11-04 订正）：
    --   策略文件缺失（重装 / 清卡 / 首次装机）时用这一行。
    --   它**曾经是 `gl16`** ⇒ 兜底值会让「每 N 页清一次残影」变成**空动作**
    --   （`gl16` 在这块面板上只是「写白」＝ 别碰黑颗粒 ⇒ 墨还在，见 ERASE_RECIPE）。
    --   ⇒ 兜底值与设备上的策略文件（`erase=gc16`）保持一致。
    -- ⚠️ **兜底默认是 `clear`**（2026-11-04 真机验证后改的）：
    --   策略文件缺失（重装 / 清卡 / 首次装机）时用这一行。
    --   * 它**清得掉旧墨**（与 GC16 同效，用户确认残影清了）；
    --   * 它**自己就把内容画上屏** ⇒ 不需要补画那笔 ⇒ 少一次提交、少一次闪；
    --   * 它比 GC16 少一个黑段 ⇒ 用户只看到「白一下」，不是「黑一下 + 迅速白两下」。
    --   ⇒ 与设备上的策略文件（`erase=clear`）保持一致。
    -- ⚠️ **`gray`**（2026-11-07 新增，2026-11-24 晚加 `auto`）：局部刷新画不出中灰 ⇒ 命中「实心灰块」的
    --   局部区块改用**非局部（16 阶）整屏波形**重刷。取值：
    --     auto  = **v18（2026-11-26 晚，默认）**：**按需复位** —— 灰块底下**真有会透出来的旧墨**
    --             （残影账判据）⇒ **单笔 GC16**
    --             （GC16 = 复位 + 16 阶画，一步到位：真机 2026-11-26 证实
    --             「只复位不补画 ⇒ 灰还在、字清楚」⇒ 补画那笔是冗余）
    --             ⇒ **~0.55 s**（一次面板事务）；
    --             否则**只画 CLEAR 一笔**（≈63 ms、**不黑闪**）。
    --             ⭐ 兜底默认用它：残影账不可用时判定为「脏」⇒ 退化成 `gc16`（安全）。
    --     gc16  = **无条件**单笔 GC16（不判脏）。
    --     gc16_clear = **旧行为（回退档）**：GC16 + 等 EPDC + **再补一笔 16 阶 CLEAR**
    --             （v13–v17 的配方，≈2.5–3.2 s）。留着做 A/B：万一将来发现 GC16 的灰
    --             在某处不对，改一行策略即可回退。
    --     clear = CLEAR（0x88）：整屏 + 自己画 ⇒ 灰能出来；实测 63 ms +「白一下」
    --             ⚠️ **它不复位** ⇒ 灰底下会透出旧内容（v13 之前的默认档）。
    --     gl16  = GL16 不带 PARTIAL：整屏 + 16 阶灰；**慢**（~1155 ms）+ 不黑白闪
    --     gc16only = **已并入 `gc16`**（v18 起 GC16 自己就画 16 阶灰 ⇒ 无需「只复位」档）
    --     none  = 关（回到 v10 行为：灰在局部刷新里看不见）
    --   ⇒ 改完**约 1 秒内生效**（与其它档同一套 TTL 缓存）。
    --
    -- ⚠️ **`epdcwait`**（v14 新增）：两笔整屏波形之间的等待（毫秒，默认 2000）。
    --   驱动会把「EPDC 忙时提交」的更新**丢掉/合并** ⇒ 复位笔与 16 阶画笔必须隔开。
    --   证据与标定见下面 `r7s_wait_epdc`。0 = 不等（会复现「灰变浅」）。
    --   ⚠️ **v18（2026-11-26）**：灰度路径**已经不用它了**（单笔 GC16，没有第二笔要隔开）
    --   ⇒ 它现在只管两处：**擦除路径的 `erase:gc16->gl16`** 与 **唤醒重画的 `wake:settle`**。
    --   唤醒那处**必须留着**（唤醒后第一笔可能落进 EPDC 的启动忙窗 ⇒ 半张更新 = 竖条纹）。
    --
    -- ⚠️ **`epdcwait_local`**（v15 新增，2026-11-09）：**整屏笔提交前**的「让路等待」
    --   （毫秒，默认 700）。
    --   v14 的 `epdcwait` 只管「端口自己两笔整屏之间」，**管不到「别人刚发过一笔」**
    --   ⇒ 根因就在这里：切设置面板 tab 时 KOReader **先**单独发一笔 DU 局部刷新
    --   （画 tab 栏高亮），**50 ms 后**端口才发整屏笔；而 DU 自己占住 EPDC ~0.6 s
    --   ⇒ 整屏笔落进忙窗 ⇒ **被驱动吞掉** ⇒ 面板停在上一帧 ⇒ 灰药丸时有时无。
    --   ⇒ 这一档让整屏笔**等前一笔局部笔的事务结束**再提交。0 = 不等（会复现丢帧）。
    -- ⚠️ **`wake_repaint`**（v17 新增，2026-11-25）：**挂起恢复后强制整屏 16 阶重画**。
    --   e-ink 保持久了黑颗粒会退灰 ⇒ 睡醒第一眼发灰 ⇒ 重新写一遍就好（见
    --   `r7sForceFullRepaint`）。取值：
    --     on  = 默认：睡够 `wake_repaint_min` 秒就重画；
    --     off = 关（不重画 ⇒ 睡醒第一眼继续是褪色的那一帧）。
    --   ⚠️ **`wake_repaint_min`**（秒，默认 600）：睡不到 10 分钟**不重画**
    --   （短睡不会褪色 ⇒ 白花 63 ms 没意义）。
    --   ⇒ 两个键都在**同一个策略文件**里 ⇒ 约 1 秒生效，**不用重启、不用重装**。
    local v = { enabled = "1", erase = "clear", erase_on = "full", gray = "auto", probe = "0", epdcwait = "2000", epdcwait_local = "700", wake_repaint = "on", wake_repaint_min = "600" }
    local f = io.open(POLICY_FILE, "r")
    if f then
        for line in f:lines() do
            local k, val = line:match("^%s*([%w_]+)%s*=%s*(%S+)%s*$")
            if k then v[k] = val end
        end
        f:close()
    end
    v.enabled = (v.enabled ~= "0" and v.enabled ~= "false")
    policy_cache.v = v
    return v
end

-- ==== 等 EPDC 空闲（v14，2026-11-08）====================================
--
-- == 为什么需要它（真机证据链）==
--   ① 帧迹（`/user/ko_submit.log`）：切 tab 时**成对**提交 `GC16` → `CLEAR`，
--      两笔只隔 **25 ms**（v13 装的就是这个时序）。
--   ② dmesg：那一轮只有 **1 个** `eink_new_process begin`（后面跟两段
--      `power_state 1/0`）⇒ **CLEAR 那一笔没有自己的 EPDC process**
--      ⇒ 它**从未落屏**。
--      对照：**单独**提交一笔 CLEAR 时是有的（1 个 process / 2 段 / ~1.19 s）。
--   ③ 面板结果：停在 **GC16 的二阶画面** ⇒ 灰药丸变成「白底白字」
--      （用户 2026-11-08 23:08：「有些应该显示灰色的地方，它现在显示得很浅」）。
--   ④ 反证：**v12**（只提交一笔 CLEAR）时灰药丸是**实心中灰**（21:18 照片）
--      ⇒ CLEAR 本身**能画 16 阶灰** ⇒ 问题**只在于两笔挨太近**。
--
-- == 为什么不能用上游的等待原语 ==
--   * `marker_data[0]` 在本机**恒为 0**（驱动不回填帧标记）
--     ⇒ `mech_wait_update_complete` / `refreshWaitForLastImp()` 都是**空操作**
--     （实测 <20 ms 返回；帧迹里一条 `W ` 都没有）。
--   * `DISP_EINK_WAIT_FRAME_SYNC_COMPLETE` 也要 frame_id ⇒ 同上。
--   ⇒ 只能**定长等待**。
--
-- ==== v18 订正（2026-11-26）：**「上游那个是空操作」不等于「面板没在等」** ====
--   上游 `refreshWaitForLastImp()` 确实是空操作（`dont_wait_for_marker` 也被写成 0 ⇒
--   `0 ~= 0` 恒假 ⇒ 第二次起就跳过）。**但我们自己的 `disp_submit` 不是这么写的**：
--   它对**每个 `is_flashing` 提交**都无条件调 `mech_wait_update_complete(marker)`
--   （**没有** `marker ~= 0` 的判断）⇒ **那个 ioctl 是真在等**。
--   真机账本（2026-11-26）：`R#`（ioctl 返回）→ 下一条 `W#` 之间稳定有 **537–563 ms**，
--   而 dmesg 显示面板做完**同一笔**只要 **476 ms**
--   ⇒ 等的正是「面板做完这一笔」⇒ **2 秒定长等待是重复等待**。
--   ⇒ 实测把 `epdcwait` 设 0：灰底正常、无竖条纹、画面完整（人眼），
--     且每次灰度更新**省 1.97 s**。
--   ⇒ **v18 直接把灰度路径的第二笔删掉**（GC16 自己就画 16 阶灰）⇒ 这一档等待
--     在灰度路径上**不再需要**（只留给擦除路径与唤醒重画）。
--
-- == 等多少 ==
--   EPDC 忙窗 = **begin 延迟 ~0.4 s**（提交 → `eink_new_process begin`）
--              + **波形 ~1.05–1.2 s**（两段 power_state）
--              ⇒ ~1.5–1.6 s ⇒ 取 **2000 ms** 留余量。
--   ⚠️ 这个等待**阻塞 UI 线程** ⇒ 设置面板切 tab 会顿一下（可调）。
--   策略键：`epdcwait=<毫秒>`（`/user/r7s_wave_policy`，约 1 秒生效，0 = 不等）。
--
-- == 机器可判据 ==
--   修好之后，16 阶那笔的 `R#` **dt 应回到 ~60–80 ms**
--   （EPDC 空闲时提交）；修之前是 ~500–625 ms（忙 ⇒ 被丢）。
local function r7s_wait_epdc(pol, why)
    local ms = tonumber(pol.epdcwait or "") or 2000
    if ms <= 0 then
        trace_write("W# epdc wait skipped (%s)", tostring(why))
        return 0
    end
    local t0 = trace_ms()
    C.usleep(ms * 1000)
    trace_write("W# epdc wait %d ms (%s) actual=%.0f", ms, tostring(why), trace_ms() - t0)
    return ms
end

-- 面板基线：最后一次交给面板的像素（与 bb 同布局）。
function framebuffer:_r7s_base()
    local bb = self.full_bb or self.bb
    if not bb then return nil end
    local stride = tonumber(bb.stride)
    local h = tonumber(bb.h)
    if not stride or not h then return nil end
    if self._r7s_base_buf then
        if tonumber(self._r7s_base_buf.stride) == stride
            and tonumber(self._r7s_base_buf.h) == h then
            return self._r7s_base_buf
        end
        pcall(function() self._r7s_base_buf:free() end)
        self._r7s_base_buf = nil
    end
    local okc, cp = pcall(function() return bb:copy() end)
    if not okc or not cp then return nil end
    self._r7s_base_buf = cp
    pcall(function() ffi.copy(cp.data, bb.data, stride * h) end)
    return cp
end

-- 这块（**物理/内存坐标**、**字节**）要不要擦？
--   判据（v12）：**面板比缓冲「更黑」** ⇒ 局部刷新救不回来 ⇒ 必须用能擦的波形。
--
--   为什么不是老判据「缓冲变白而基线非白」：
--     老判据只认「白 ⇒ 白」这一种情况，漏掉了
--     * 面板是**黑**、缓冲要**灰**（0 → 136）：1 阶只能加黑，**变不出灰**；
--     * 面板是**灰**、缓冲要**白**（136 → 255）：局部刷新的「白」=「别碰那些黑颗粒」
--       ⇒ 灰**留在屏上**。
--     ⇒ 新判据统一成一句话：**面板只要比缓冲暗，就擦不掉**。
--
-- 快路径：先按行 `memcmp`（**C 级**）找出「变了的行」，只有变了的行才逐像素扫
--   ⇒ 小区域（状态栏时钟 / 选区高亮）几乎零成本；
--   ⇒ 整页最坏 ~2.6M 次循环（LuaJIT 约 10~30 ms，相对面板本身 450 ms 可忽略）。
function framebuffer:_r7s_needs_erase(px, py, pw, ph)
    local base = self:_r7s_base()
    local bb = self.full_bb or self.bb
    if not base or not bb then return false end
    local stride = tonumber(bb.stride)
    local bstride = tonumber(base.stride)
    local rows = tonumber(bb.h)
    if not stride or stride ~= bstride or not rows then return false end
    if px < 0 then pw = pw + px; px = 0 end
    if py < 0 then ph = ph + py; py = 0 end
    if px + pw > stride then pw = stride - px end
    if py + ph > rows then ph = rows - py end
    if pw <= 0 or ph <= 0 then return false end
    local bp = ffi.cast("uint8_t*", bb.data)
    local rp = ffi.cast("uint8_t*", base.data)
    for i = 0, ph - 1 do
        local off = (py + i) * stride + px
        -- 这一行一个字节都没变 ⇒ 不可能有「要擦」的像素
        if C.memcmp(bp + off, rp + off, pw) ~= 0 then
            for j = 0, pw - 1 do
                -- 基线（面板）比缓冲（期望）暗 ⇒ 局部刷新救不回来
                if rp[off + j] + ERASE_TOL < bp[off + j] then
                    return true
                end
            end
        end
    end
    return false
end

-- 这块（**物理/内存坐标**、**字节**）里有没有「**实心灰块**」？
--
-- == 为什么需要它（2026-11-07 真机实证）==
--   这块面板的**局部刷新**（`EINK_PARTIAL_MODE`）是 **1 阶**的：
--   8 位灰度缓冲里 **> ~128 的中灰落到面板上就是白**。
--   ⇒ KOReader 用「灰底 + 白字」画出来的选中项药丸（`COLOR_GRAY` = 136）、
--      行间距的灰刻度块，**在局部刷新里必然整块消失**；
--      抗锯齿的灰边（136~235）也被抹成白 ⇒ **笔画变细、字变浅**。
--   ⇒ 对照组：书封面屏保（灰度图）走**整屏 GC16/CLEAR** ⇒ 画面干净
--      ⇒ **面板能画灰，只是局部刷新这条路上画不出来。**
--
-- == 判据：水平**极大游程** >= `GRAY_RUN` 个连续中灰像素 ==
--   只看**游程**不看**像素数**，是为了把「实心灰块」和「抗锯齿灰边」分开：
--   真机缓冲实测（2026-11-07，同一块屏幕的两段）：
--     菜单区（含药丸/刻度）：游程 >= 32 ⇒ 1325 条 / 132k 像素
--     正文区（纯文字）    ：游程 >= 32 ⇒ **0 条**；>= 24 只有 1 条 / 25 像素
--   ⇒ 阈值 32 在真机数据上**零误判**（纯文字页永远不触发）。
--   ⚠️ 阈值再往上（比如 64）会漏掉行间距那种 30 px 的小块；
--      再往下（<= 16）正文页也会命中 ⇒ **每页都整屏刷** ⇒ 不能取。
function framebuffer:_r7s_has_gray_block(px, py, pw, ph)
    local bb = self.full_bb or self.bb
    if not bb then return false end
    local stride = tonumber(bb.stride)
    local rows = tonumber(bb.h)
    if not stride or not rows then return false end
    if px < 0 then pw = pw + px; px = 0 end
    if py < 0 then ph = ph + py; py = 0 end
    if px + pw > stride then pw = stride - px end
    if py + ph > rows then ph = rows - py end
    if pw <= 0 or ph <= 0 then return false end
    local bp = ffi.cast("uint8_t*", bb.data)
    for i = 0, ph - 1 do
        local off = (py + i) * stride + px
        local run = 0
        for j = 0, pw - 1 do
            local v = bp[off + j]
            if v >= GRAY_LO and v <= GRAY_HI then
                run = run + 1
                if run >= GRAY_RUN then return true end
            else
                run = 0
            end
        end
    end
    return false
end

-- 提交完：把刚提交的这块并进基线（基线 = **面板现在显示的样子**）。
--
-- ⚠️ **v12：局部提交不能拷贝！**
--   1 阶局部刷新**只加黑、擦不掉、也画不出灰** ⇒ 提交之后面板的样子是
--     「旧的样子 ∪ 新的黑」⇒ 基线必须按这个规则更新：
--       * 缓冲里 `< INK_THRESH` 的像素 ⇒ 面板上是**黑** ⇒ 基线记 0；
--       * 其余（白/中灰）⇒ 局部刷新**做不了任何事** ⇒ 基线**保持原值**。
--   ⇒ 这样基线才**如实反映面板上还剩多少墨** ⇒ `needs_erase` 才看得见残留。
--   非局部提交（整屏/非 PARTIAL）⇒ 面板 == 缓冲 ⇒ 照旧拷贝。
--
-- @param partial boolean|nil  这一笔是不是 **1 阶局部刷新**（带 PARTIAL）
function framebuffer:_r7s_base_merge(px, py, pw, ph, partial)
    local base = self:_r7s_base()
    local bb = self.full_bb or self.bb
    if not base or not bb then return end
    local stride = tonumber(bb.stride)
    local bstride = tonumber(base.stride)
    local rows = tonumber(bb.h)
    if not stride or stride ~= bstride or not rows then return end
    if px < 0 then pw = pw + px; px = 0 end
    if py < 0 then ph = ph + py; py = 0 end
    if px + pw > stride then pw = stride - px end
    if py + ph > rows then ph = rows - py end
    if pw <= 0 or ph <= 0 then return end
    local bp = ffi.cast("uint8_t*", bb.data)
    local rp = ffi.cast("uint8_t*", base.data)
    if not partial then
        pcall(function()
            for i = 0, ph - 1 do
                local off = (py + i) * stride + px
                ffi.copy(rp + off, bp + off, pw)
            end
        end)
        return
    end
    -- 局部提交：**只允许基线变黑**。
    pcall(function()
        for i = 0, ph - 1 do
            local off = (py + i) * stride + px
            if C.memcmp(bp + off, rp + off, pw) ~= 0 then
                for j = 0, pw - 1 do
                    if bp[off + j] < INK_THRESH then
                        rp[off + j] = 0
                    end
                end
            end
        end
    end)
end

--- ==== v16：残影账（stuck map）==========================================
--
-- 残影账 = 「面板底下还粘着多深的墨」，与基线**并行**记，但**语义不同**：
--   * 基线（`_r7s_base`）= 面板**看起来**是什么 ⇒ 16 阶写完照抄缓冲。
--   * 残影账（`_r7s_stuck`）= 面板**底下**还剩什么 ⇒ 写灰**不覆盖**旧值。
--
-- 生命周期：跟着 fb 缓冲走（转屏/尺寸变 ⇒ 重新分配 ⇒ 初值 0 = 保守）。
function framebuffer:_r7s_stuck()
    local bb = self.full_bb or self.bb
    if not bb then return nil end
    local stride = tonumber(bb.stride)
    local h = tonumber(bb.h)
    if not stride or not h then return nil end
    if self._r7s_stuck_buf then
        if tonumber(self._r7s_stuck_buf.stride) == stride
            and tonumber(self._r7s_stuck_buf.h) == h then
            return self._r7s_stuck_buf
        end
        pcall(function() self._r7s_stuck_buf:free() end)
        self._r7s_stuck_buf = nil
    end
    local okc, cp = pcall(function() return bb:copy() end)
    if not okc or not cp then return nil end
    -- ⚠️ **初值必须是 0（= 底下有黑）**：开机后我们不知道面板上有什么
    --   ⇒ 第一次画灰一定走「先复位」那条（慢但干净）⇒ **保守方向**。
    pcall(function() ffi.fill(cp.data, stride * h, 0) end)
    self._r7s_stuck_buf = cp
    return cp
end

-- 提交完：把这一笔的「物理后果」记进残影账。
--
-- @param partial boolean 这一笔是不是 1 阶局部刷新（带 PARTIAL）
-- @param mode number 这一笔用的波形（`C.EINK_*_MODE`）
function framebuffer:_r7s_stuck_merge(px, py, pw, ph, partial, mode)
    local stuck = self:_r7s_stuck()
    local bb = self.full_bb or self.bb
    if not stuck or not bb then return end
    local stride = tonumber(bb.stride)
    local sstride = tonumber(stuck.stride)
    local rows = tonumber(bb.h)
    if not stride or stride ~= sstride or not rows then return end
    if px < 0 then pw = pw + px; px = 0 end
    if py < 0 then ph = ph + py; py = 0 end
    if px + pw > stride then pw = stride - px end
    if py + ph > rows then ph = rows - py end
    if pw <= 0 or ph <= 0 then return end
    local bp = ffi.cast("uint8_t*", bb.data)
    local sp = ffi.cast("uint8_t*", stuck.data)
    -- 三类语义（**别混**）：
    --   clear  = CLEAR（0x88，16 阶）：写白 = 复位脉冲；写灰 = 局部脉冲。
    --   reset  = GC16（黑闪→白闪→落内容）：整块结构干净。
    --   一阶   = PARTIAL 局部刷新，以及实测「写白 = 别碰黑」的 GL16/A2：
    --            只加黑、不复位 ⇒ 底下那层墨原封不动。
    local is_clear = (mode == C.EINK_CLEAR_MODE)
    local is_reset = (mode == C.EINK_GC16_MODE)
    pcall(function()
        for i = 0, ph - 1 do
            local off = (py + i) * stride + px
            if is_clear then
                for j = 0, pw - 1 do
                    local v = bp[off + j]
                    if v >= WHITE_THRESH then
                        sp[off + j] = 255          -- 写白 = 完整复位脉冲 ⇒ 底下干净
                    elseif v < INK_THRESH then
                        sp[off + j] = 0            -- 写黑 = 全黑
                    else
                        local s = sp[off + j]        -- 写灰 = 局部脉冲 ⇒ 旧的留着
                        sp[off + j] = (s < v) and s or v
                    end
                end
            elseif is_reset then
                for j = 0, pw - 1 do
                    sp[off + j] = (bp[off + j] < INK_THRESH) and 0 or 255
                end
            else
                for j = 0, pw - 1 do
                    if bp[off + j] < INK_THRESH then
                        sp[off + j] = 0            -- 只加黑
                    end
                end
            end
        end
    end)
end

-- 这块（**物理/内存坐标**、**字节**）里的灰块底下，**真有会透出来的旧墨**吗？
--
-- == 判据（两重，缺一不可）==
--   ① **只看实心灰块**（水平游程 >= `GRAY_RUN`）的像素：
--      抗锯齿的灰边（1~3 px）不参与 ⇒ 正文页的字边缘**不会**每次都触发
--      整屏复位（那会白白慢 2.4 s，而那点残留根本看不见）。
--   ② 残影账里那块比要画的灰**暗够多**（`STUCK_DELTA`）⇒ 会透出来 ⇒ 要复位。
--
-- == 为什么用残影账而不是基线 ==
--   基线在 16 阶写完就照抄缓冲 ⇒ 灰药丸那块记成灰 ⇒ **底下的黑墨丢失**
--   ⇒ 永远判成干净 ⇒ 残影回来（v13 的坑）。见 `_r7s_stuck` 的注释。
--
-- @return boolean true = 底下有旧墨 ⇒ 必须先 GC16 复位；false = 干净 ⇒ 只画 CLEAR
function framebuffer:_r7s_gray_dirty(px, py, pw, ph)
    -- ⚠️ **整段包在 pcall 里**：设备上**没有独立的 lua/luajit** ⇒ 推上去的代码
    --   没法在设备端做语法检查 ⇒ 万一这里抛异常，不能让整个灰度路径挂掉。
    --   ⇒ 出错时**返回 true（保守）** ⇒ 退化成 `gc16` 档（慢但干净）。
    local ok, res = pcall(function()
        return self:_r7s_gray_dirty_raw(px, py, pw, ph)
    end)
    if not ok then
        trace_write("G# gray_dirty error=%s", tostring(res))
        return true
    end
    return res
end

function framebuffer:_r7s_gray_dirty_raw(px, py, pw, ph)
    local stuck = self:_r7s_stuck()
    local bb = self.full_bb or self.bb
    -- 账不可用 ⇒ **保守**（走复位档）
    if not stuck or not bb then return true end
    local stride = tonumber(bb.stride)
    local rows = tonumber(bb.h)
    if not stride or not rows then return true end
    if px < 0 then pw = pw + px; px = 0 end
    if py < 0 then ph = ph + py; py = 0 end
    if px + pw > stride then pw = stride - px end
    if py + ph > rows then ph = rows - py end
    if pw <= 0 or ph <= 0 then return true end
    local bp = ffi.cast("uint8_t*", bb.data)
    local sp = ffi.cast("uint8_t*", stuck.data)
    for i = 0, ph - 1 do
        local off = (py + i) * stride + px
        local j = 0
        while j < pw do
            local v = bp[off + j]
            if v < GRAY_LO or v > GRAY_HI then
                j = j + 1
            else
                -- 一段连续灰
                local s = j
                while j < pw do
                    local v2 = bp[off + j]
                    if v2 < GRAY_LO or v2 > GRAY_HI then break end
                    j = j + 1
                end
                if (j - s) >= GRAY_RUN then
                    for k = s, j - 1 do
                        if sp[off + k] + STUCK_DELTA < bp[off + k] then
                            return true
                        end
                    end
                end
            end
        end
    end
    return false
end

-- 给**接下来**的提交打一个标记，写进 ko_submit.log 的 `tag=` 字段。
--- 上层在同步的 `forceRePaint()` 前后调它（那几笔提交就在调用之内发生）。
--- @param tag string|nil 传 nil = 清除标记
function framebuffer:setTraceTag(tag)
    trace_tag = tag
end

-- ==================================================================== 探针
-- （探针方法定义在 `disp_submit` **之后** —— Lua 的 local 不向前看。）


--- 读回当前标记（给上层自检用）。
function framebuffer:getTraceTag()
    return trace_tag
end


--[[ refresh list management: --]]

-- Returns true if waveform_mode arg matches the UI waveform mode for the current device
-- NOTE: This is to avoid explicit comparison against device-specific waveform constants in disp_update()
function framebuffer:_isUIWaveFormMode(waveform_mode)
    return waveform_mode == self.waveform_ui
end

-- Returns true if waveform_mode arg matches the FlashUI waveform mode for the current device
-- NOTE: This is to avoid explicit comparison against device-specific waveform constants in disp_update()
function framebuffer:_isFlashUIWaveFormMode(waveform_mode)
    return waveform_mode == self.waveform_flashui
end

-- Returns true if waveform_mode arg matches the REAGL waveform mode for the current device
-- NOTE: This is to avoid explicit comparison against device-specific waveform constants in disp_update()
function framebuffer:_isREAGLWaveFormMode(waveform_mode)
    return waveform_mode == self.waveform_reagl
end

-- Returns true if waveform_mode arg matches the partial waveform mode for the current device
-- NOTE: This is to avoid explicit comparison against device-specific waveform constants in disp_update()
function framebuffer:_isPartialWaveFormMode(waveform_mode)
    return waveform_mode == self.waveform_partial
end

-- Returns the device-specific nightmode waveform mode
function framebuffer:_getNightWaveFormMode()
    return self.waveform_night
end

-- Returns the device-specific flashing nightmode waveform mode
function framebuffer:_getFlashNightWaveFormMode()
    return self.waveform_flashnight
end

-- Returns true if w & h are equal or larger than our visible screen estate (i.e., we asked for a full-screen update)
function framebuffer:_isFullScreen(w, h)
    -- NOTE: fb:getWidth() & fb:getHeight() return the viewport size, but obey rotation, which means we can't rely on them directly.
    --       fb:getScreenWidth() & fb:getScreenHeight return the full screen size, without the viewport, and in the default rotation, which doesn't help either.
    -- Settle for getWidth() & getHeight() w/ rotation handling, like what bb:getPhysicalRect() does...
    if band(self:getRotationMode(), 1) == 1 then w, h = h, w end

    if w >= self:getWidth() and h >= self:getHeight() then
        return true
    else
        return false
    end
end

--[[ handlers for the power management API of the eink driver --]]

local function kobo_sunxi_wakeup_epdc()
    ffiUtil.writeToSysfs("lcd0",   "/sys/kernel/debug/dispdbg/name")
    ffiUtil.writeToSysfs("enable", "/sys/kernel/debug/dispdbg/command")
    ffiUtil.writeToSysfs("1",      "/sys/kernel/debug/dispdbg/start")
end

--[[ handlers for the wait API of the eink driver --]]

-- Kobo's Mk8 DISP_EINK_WAIT_FRAME_SYNC_COMPLETE
local function kobo_sunxi_wait_for_update_complete(fb, marker)
    -- Wait for a specific update to be completed
    fb.ioc_cmd.wait_for.frame_id = marker
    return C.ioctl(fb.fd, C.DISP_EINK_WAIT_FRAME_SYNC_COMPLETE, fb.ioc_cmd)
end

-- Stub version that simply sleeps for 1ms
local function stub_wait_for_update_complete()
    return C.usleep(1000)
end


--[[ refresh functions ]]--

-- NOTE: Heavily based on framebuffer_mxcfb's mxc_update ;)
-- 波形名（账本可读）。
--
-- ⚠️ 为什么加这个（2026-10-30）：
--   波形编号是**二进制常量**（DU=2 / GC16=4 / A2=16 / GL16=32 / GLR16=64），
--   而账本里只印数字 ⇒ **极易读错**。2026-10-30 就把「整屏 GL16」读成了
--   「整屏 DU」，差点得出相反的结论（连 `tools/r7s_ledger_analyze.py` 的
--   注释都写反了）。⇒ 账本里直接印名字。
local function wfm_name(mode)
    if mode == C.EINK_GC16_MODE then return "GC16" end
    if mode == C.EINK_DU_MODE then return "DU" end
    if mode == C.EINK_GL16_MODE then return "GL16" end
    if mode == C.EINK_GLR16_MODE then return "GLR16" end
    if mode == C.EINK_A2_MODE then return "A2" end
    if mode == C.EINK_GLD16_MODE then return "GLD16" end
    if mode == C.EINK_GLK16_MODE then return "GLK16" end
    if mode == C.EINK_GCK16_MODE then return "GCK16" end
    if mode == C.EINK_GCC16_MODE then return "GCC16" end
    if mode == C.EINK_CLEAR_MODE then return "CLEAR" end
    return "W" .. tostring(mode)
end

-- 真正的提交：**x,y,w,h 已是物理（内存）坐标**。
--   策略（要不要先擦）在外层 `disp_update` 里做，这里只管把这一笔交到驱动。
--[[ `skip_partial`：这一笔**不要**带 `EINK_PARTIAL_MODE`。
--
--   为什么需要它：`PARTIAL` 在这台面板上的语义是「局部更新、**只加黑不擦黑**」
--   （实测：局部刷新后旧墨留在屏上，翻页留上一页的字）。
--   ⇒ **擦除那一笔绝不能带 PARTIAL**：带了它，A2 就退化成局部更新 ⇒ 擦不掉黑
--   ⇒ 菜单白底盖不住正文、菜单关掉后菜单的字留在正文上（= 残影）。
--
--   顺带一个「不闪」的关键：`PARTIAL` 也是**局部**刷新 ⇒ 驱动只处理那一小块，
--   不做整屏波形 ⇒ 不闪。带 PARTIAL 的 GL16 实测 6 ms，不带的 GL16 是 1155 ms
--   （退化成整屏操作）⇒ **要闪的面积由「带不带 PARTIAL」决定，不由区域大小决定**。
--]]
local function disp_submit(fb, ioc_cmd, ioc_data, no_merge, is_flashing, waveform_mode, waveform_info, x, y, w, h, skip_partial)
    local bb = fb.full_bb or fb.bb
    -- Wake the EPDC up manually, in the vague hope it'll help with missed refreshes after a wakeup from standby...
    if fb.mech_poweron then
        fb:mech_poweron()
    end

    -- We've got the final region, update the area_info struct
    ioc_data.area.x_top = x
    ioc_data.area.y_top = y
    ioc_data.area.x_bottom = x + w - 1
    ioc_data.area.y_bottom = y + h - 1

    -- NOTE: If we're trying to send a:
    --         * REAGL update,
    --         * GC16 update,
    --         * Full-screen, flashing UI update,
    --       then wait for completion of previous marker first.
    local marker = fb.marker_data[0]
    -- Make sure the marker is valid, too.
    if (fb:_isREAGLWaveFormMode(waveform_mode)
      or waveform_mode == C.EINK_GC16_MODE
      or (is_flashing and fb:_isFlashUIWaveFormMode(waveform_mode) and fb:_isFullScreen(w, h)))
      and fb.mech_wait_update_complete
      and not os.getenv("R7S_NOPREWAIT")
      and (marker ~= 0 and marker ~= fb.dont_wait_for_marker) then
        fb.debug("refresh: wait for completion of (previous) marker", marker)
        local wt = trace_ms()
        local wret = fb:mech_wait_update_complete(marker)
        trace_write("W marker=%d ret=%d dt=%.0f", marker, wret, trace_ms() - wt)
        if wret == -1 then
            local err = ffi.errno()
            fb.debug("DISP_EINK_WAIT_FRAME_SYNC_COMPLETE ioctl failed:", ffi.string(C.strerror(err)))
        end
    end

    -- Handle night mode shenanigans
    if fb.night_mode then
        -- Enforce a nightmode-specific mode to limit ghosting, where appropriate (i.e., partial & flashes).
        if fb:_isPartialWaveFormMode(waveform_mode) then
            waveform_mode = fb:_getNightWaveFormMode()
            waveform_info = band(waveform_info, bnot(C.EINK_REGAL_MODE))
        elseif waveform_mode == C.EINK_GC16_MODE or is_flashing then
            waveform_mode = fb:_getFlashNightWaveFormMode()
            waveform_info = band(waveform_info, bnot(C.EINK_REGAL_MODE))
        end
    end

    -- Handle the !flashing flag
    -- ⚠️ v10：探针要能测「**不带 PARTIAL**」的波形 ⇒ 留一个口子
    --   （`_r7s_no_partial` 只在探针期间为真，正常路径永远为 nil）。
    -- ⚠️ v10.1：擦除那一笔走 `skip_partial` 参数（见函数头注释）⇒ **擦除不带 PARTIAL**。
    if not is_flashing and waveform_mode ~= C.EINK_AUTO_MODE
            and not fb._r7s_no_partial and not skip_partial then
        -- For some reason, AUTO shouldn't specify PARTIAL...
        -- (it trips the unknown mode warning, which falls back to... plain AUTO ;)).
        waveform_info = bor(waveform_info, C.EINK_PARTIAL_MODE)
    end

    -- Make sure we actually flash by bypassing the "working buffer was untouched" memcmp "optimization"...
    -- NOTE: This appeared in the Sage kernel on FW 4.29.
    -- NOTE: no_merge is always true if is_flashing is enabled, but we also have [ui] and [partial] modes
    --       that will request NO_MERGE without flashing, to avoid some more kernel bugs around collision handling...
    if no_merge then
        waveform_info = bor(waveform_info, C.EINK_NO_MERGE)
    end

    -- And finally bake mode + info into the update_mode bitmask
    ioc_data.update_mode = bor(waveform_mode, waveform_info)

    -- Recap the actual details of the ioctl, vs. what UIManager asked for...
    fb.debug(string.format("disp_update: %ux%u region @ (%u, %u) (WFM: %u [flash: %s])", w, h, x, y, waveform_mode, is_flashing))

    trace_seq = trace_seq + 1
    local sid = trace_seq
    trace_write("S#%d mode=0x%x wfm=%d info=0x%x xywh=%d,%d,%d,%d area=%d,%d,%d,%d layers=%d flash=%s nomerge=%s marker=%d rot=%d y8fd=%d win=%d,%d,%d,%d len=%s tag=%s wfmname=%s",
        sid, tonumber(ioc_data.update_mode), waveform_mode, waveform_info,
        x, y, w, h,
        tonumber(fb.area.x_top), tonumber(fb.area.y_top),
        tonumber(fb.area.x_bottom), tonumber(fb.area.y_bottom),
        tonumber(ioc_data.layer_num), tostring(is_flashing), tostring(no_merge),
        tonumber(fb.marker_data[0]),
        tonumber(fb.g2d_rota[0]),
        tonumber(fb.layer.info.fb.y8_fd),
        tonumber(fb.layer.info.screen_win.x), tonumber(fb.layer.info.screen_win.y),
        tonumber(fb.layer.info.screen_win.width), tonumber(fb.layer.info.screen_win.height),
        tostring(fb.layer.enable),
        tostring(trace_tag or "-"),
        wfm_name(waveform_mode))

    -- ==== v15（2026-11-09）：整屏笔的「让路等待」====
    --   **这是「灰药丸时有时无」的根因修复**（三方对账：帧迹 + dmesg + 人眼）。
    --   切设置面板的 tab 时，KOReader **先**单独发一笔 **DU 局部刷新**
    --   （画右侧 tab 栏高亮，94×188），**50 ms 后**端口才发整屏笔（灰度升级）。
    --   而 DU 自己也要占住 EPDC **~0.6 s**（dmesg：`eink_new_process begin` →
    --   `power_state 1 … 0`）⇒ 整屏笔落在这个忙窗里 ⇒ **驱动把它吞掉**
    --   （dmesg：整屏笔**没有**自己的 `eink_new_process begin`）⇒ 面板停在上一帧
    --   ⇒ **灰药丸时有时无**（有时是上一帧碰巧落过屏的残留）。
    --   ⇒ 这里让整屏笔**等前一笔局部笔的事务结束**再提交。
    --   阈值 700 ms = DU 事务实测 610 ms（copy → power_state 0）+ 余量。
    --
    -- ⚠️ 判「本次是整屏笔」**只看 `skip_partial`**（= 端口自己标记的
    --   「这一笔不带 PARTIAL、走整屏波形」）⇒ 不去调 `fb:_isFullScreen()`：
    --   那个函数依赖 `fb:getRotationMode()`，**离线测试桩没有这个方法**
    --   ⇒ 调用即报 "attempt to call method 'getRotationMode' (a nil value)"。
    --   `skip_partial` 恰好覆盖了真正会撞车的那条路径（擦除笔 / 灰度升级笔）。
    local full_wave = skip_partial and true or false
    if full_wave and last_submit_up and last_submit_partial then
        local gap = (r7s_uptime() - last_submit_up) * 1000
        local lwait = tonumber(read_policy().epdcwait_local) or 700
        if gap < lwait then
            local wait = lwait - gap
            trace_write("W# epdc yield %.0f ms (full after partial, gap=%.0f)",
                        wait, gap)
            C.usleep(math.floor(wait * 1000))
        end
    end

    local t0 = trace_ms()
    local ret = C.ioctl(fb.fd, ioc_cmd, ioc_data)
    trace_write("R#%d ret=%d dt=%.0f marker=%d errno=%d tag=%s", sid, ret, trace_ms() - t0,
        tonumber(fb.marker_data[0]), ffi.errno(), tostring(trace_tag or "-"))

    -- v15：记下这一笔的「痕迹」⇒ 下一笔整屏笔据此判断要不要让路。
    --   ⚠️ 必须在 waveform_info 定稿**之后**记（PARTIAL 标志是提交前 bor 进去的）。
    last_submit_up = r7s_uptime()
    last_submit_partial = band(waveform_info, C.EINK_PARTIAL_MODE) ~= 0

    -- R7S_DUMPPNG=/path writes the blitbuffer *after* the submit.
    --
    -- Why: the panel's real output cannot be read back on this device (fb0 is a
    -- zeroed decoy, /dev/disp has no GET-layer ioctl), so orientation has to be
    -- judged from the buffer we handed over. Dumping after the ioctl means the
    -- PNG is what the driver just consumed, not the pre-refresh state.
    -- Sequence-numbered so a landscape run does not silently overwrite a
    -- portrait one and get compared against the wrong reference.
    local dump = os.getenv("R7S_DUMPPNG")
    if dump and ret == 0 then
        pcall(function()
            local n = dump:gsub("PNG$", "")
            bb:writePNG(string.format("%s%03d.png", n, sid))
        end)
    end

    if ret == -1 then
        local err = ffi.errno()
        fb.debug("DISP_EINK_UPDATE2 ioctl failed:", ffi.string(C.strerror(err)))
    end

    -- R7S_COOLDOWN=<ms>: idle before letting KOReader submit the next frame.
    -- If the wedge is "submitted while the previous image is still in flight",
    -- this turns it into a plain slowdown instead of a hang.
    local cooldown = tonumber(os.getenv("R7S_COOLDOWN") or "")
    if cooldown and cooldown > 0 then
        C.usleep(cooldown * 1000)
    end

    -- NOTE: We want to fence off FULL updates.
    --       c.f., framebuffer_mxcfb for more details.
    --       On sunxi, the actual update calls will block for sensibly longer than on mxcfb,
    --       so these are likely to always return immediately.
    if is_flashing and fb.mech_wait_update_complete then
        marker = fb.marker_data[0]
        fb.debug("refresh: wait for completion of marker", marker)
        if fb:mech_wait_update_complete(marker) == -1 then
            local err = ffi.errno()
            fb.debug("DISP_EINK_WAIT_FRAME_SYNC_COMPLETE ioctl failed:", ffi.string(C.strerror(err)))
        end
        -- And make sure we won't wait for it again, in case the next refresh trips one of our wait_for_*  heuristics ;).
        fb.dont_wait_for_marker = marker
    end

    -- v10：这块已经交给面板了 ⇒ 基线同步更新（基线 = **面板当前状态**）。
    --   ⇒ 基线是「面板上还剩多少墨」的唯一真相，擦除判定全靠它。
    --
    -- ⚠️ **v12**：必须区分「这一笔是不是 1 阶局部刷新」——
    --   带 PARTIAL 的局部刷新**只加黑** ⇒ 基线只能**变黑**（见 `_r7s_base_merge`）；
    --   非局部的 16 阶提交**面板 == 缓冲** ⇒ 基线照抄。
    local was_partial = band(tonumber(ioc_data.update_mode) or 0, C.EINK_PARTIAL_MODE) ~= 0
    fb:_r7s_base_merge(x, y, w, h, was_partial)
    -- v16：残影账同步更新（**与基线同一块区域、同一坐标系、同一次提交**）
    --   ⇒ 账本记的是「这一笔之后，面板底下还剩多深的墨」。
    --   ⚠️ `waveform_mode` 用的是**定稿后的**波形（夜模式的替换已在上面做完）。
    fb:_r7s_stuck_merge(x, y, w, h, was_partial, waveform_mode)
    -- 基线**可信**的标志：只有整屏提交之后，面板状态才完全已知。
    --   （启动后的第一笔小局部提交只能证明「那一小块」的状态。）
    if w >= (tonumber(bb.w) or 0) and h >= (tonumber(bb.h) or 0) then
        fb._r7s_base_ready = true
    end
end

-- 提交入口：**策略层**。
--   * 把 UI 坐标换算成物理坐标；
--   * 判定「这块要不要擦」（面板上有旧墨、缓冲里变白了 ⇒ 必须擦）；
--   * 要擦 ⇒ 先用能擦的波形擦这块，再画；不要擦 ⇒ 直接画（**不闪**）。
local function disp_update(fb, ioc_cmd, ioc_data, no_merge, is_flashing, waveform_mode, waveform_info, x, y, w, h)
    local bb = fb.full_bb or fb.bb

    -- If we're fresh off a rotation, make it full-screen and no_merge to avoid layer blending glitches...
    if fb._just_rotated then
        x = 0
        y = 0
        w = bb:getWidth()
        h = bb:getHeight()
        fb._just_rotated = nil
        no_merge = true
    end

    -- Sanitize refresh rect
    x, y, w, h = bb:getBoundedRect(x, y, w, h)
    x, y, w, h = bb:getPhysicalRect(x, y, w, h)

    -- Discard empty or bogus regions
    if w <= 1 or h <= 1 then
        fb.debug("discarding bogus refresh region, w:", w, "h:", h)
        return
    end

    -- ==== v10：擦除判定 + 波形选择 ====
    --   上游让我们刷什么，我们就刷什么（**不降级、不缩区域、不拆块**）；
    --   只有「用哪个物理波形」由这一层决定 —— 因为只有这一层知道
    --   这块面板的波形能不能擦。
    --
    -- == 配方（波形层面统一；**擦不擦**由 `erase_on` 按上游语义分档）==
    --   * **要擦**（面板上有旧墨、缓冲里变白了）⇒
    --       ① 用 `ERASE_RECIPE[pol.erase]` 那一笔**一次做掉**：它读的是当前缓冲
    --          ⇒ 既把旧墨擦掉、也把新内容画上去（`no_merge` ⇒ 不被合并丢掉；
    --          **不带 PARTIAL** ⇒ 见下）
    --       ② `paints = false` 的波形（a2/gc16）只动墨、不写灰度 ⇒ 补一笔 GL16 画
    --     ⇒ 一次擦 = 一次闪；闪的样子由波形决定（`a2` 白闪、`gc16` 黑白闪）。
    --   * **不用擦** ⇒ 直接 `GL16` 画（**不闪**）
    --     ⇒ 连「整屏 / flashui」也不闪：面板已经和缓冲一致，闪它只是白闪一场。
    --
    -- ⚠️ **擦除波形 = GC16（黑白闪：先黑后白再落内容）** —— 用户看到的那一下
    --   「黑一下再白一下」就是它，**不是故障**。
    --   ⚠️ **2026-11-04 订正**：v10 当时默认推 `gl16`（理由「一笔到位、不黑白闪」），
    --     **已被真机证伪**：`gl16` 在这块面板上**根本擦不掉旧墨**（「写白」＝别碰黑
    --     颗粒 ⇒ 看着白了、墨还在）⇒ 那一档是**空动作**（详见 `ERASE_RECIPE`）。
    --   ⇒ 现在**默认就是 gc16**（`/user/r7s_wave_policy` 的 `erase=gc16`，
    --     端口的兜底值也是 `gc16`），代价就是那个黑白闪。
    --     **要少闪就调 `full_refresh_count`**（上游设置，本机 6 ⇒ 每 6 页清一次），
    --     **不要退回 gl16**。
    --
    -- ⚠️ **PARTIAL 是这台面板上「不闪」与「擦不掉」的同一个开关**：
    --   带 PARTIAL ⇒ 局部更新、只加黑不擦黑、且不做整屏波形（不闪）；
    --   不带 PARTIAL ⇒ 走完整波形（能擦、会闪）。
    --   ⇒ **擦的那一笔必须不带 PARTIAL**；画的那一笔**要带**（不闪）。
    --   ⇒ 代价：一次擦 = 一次白闪，这在这块面板上无法回避（物理限制）。
    --   ⇒ **但一次擦只该有一笔**：`paints = true` 的波形不许再补画（见 ERASE_RECIPE）。
    local pol = read_policy()
    if pol.enabled and not fb._r7s_in_erase then
        local is_draw = (waveform_mode == fb.waveform_ui
                      or waveform_mode == fb.waveform_partial)
        -- 上游 `UIManager:_refresh` 的两种整刷**语义不同**，端口要分开对待：
        --   * `"full"`     ⇒ `refreshFullImp`   ⇒ **升格**（`uimanager.lua:1163-1172`：
        --                     `partial` 计数到 `FULL_REFRESH_COUNT-1` 且**无 region**）。
        --                     阅读器里就是「每 N 页清一次残影」那一笔
        --                     （翻页是 `readerpaging.lua` 的 `setDirty(dialog, "partial")`，
        --                     无 region ⇒ 升格成 `full`）。
        --   * `"flashui"`  ⇒ `refreshFlashUIImp` ⇒ **菜单/对话框**自己要求的闪。
        -- ⚠️ 两者**波形常量相同**（都是 `EINK_GC16_MODE`）⇒ 只能靠入口函数打标记
        --    （`_r7s_req`，由上面两个 `*Imp` 写入）。读完就清，避免跨帧残留。
        local req = fb._r7s_req
        fb._r7s_req = nil
        local is_escalation = (req == "full")
        local is_flashui    = (req == "flashui")
        local is_full = is_escalation or is_flashui
        -- ==== v11（2026-11-07）：**灰度感知** ====
        --   这块面板的**局部刷新是 1 阶的** ⇒ 缓冲里的中灰（> ~128）在局部刷新里
        --   **被抹成白** ⇒ KOReader 用「灰底 + 白字」画的选中项药丸
        --   （`COLOR_GRAY`=136）、行间距的灰刻度块，**整块消失**；
        --   抗锯齿的灰边（136~235）也被抹成白 ⇒ **笔画变细、字变浅**。
        --   （实证：缓冲 PNG vs 面板照片 —— 灰元素「缓冲里有、面板上没有」；
        --     对照组：书封面屏保是灰度图，走**整屏** GC16/CLEAR ⇒ 画面干净
        --     ⇒ 面板**能**画灰，只是局部刷新这条路画不出来。）
        --
        --   ⇒ 命中「实心灰块」的**局部**区块 ⇒ 改用**非局部（16 阶）整屏波形**重刷。
        --
        --   ⚠️ **只对「局部」请求生效**（整屏请求不走这条路）：
        --     ① 整屏请求最常见的是**正文翻页** —— 正文里只要有插图/灰底表格，
        --        就会命中 ⇒ 每页都整屏重刷 ⇒ 阅读时狂闪。**必须排除**。
        --     ② 设置菜单那块是**局部**（canvas 1190,0,682,1404 = 屏面 35%）⇒ 命中 ✓
        --   ⇒ 阈值 `_r7s_has_gray_block` 的 `GRAY_RUN=32` 是**真机标定值**：
        --     纯文字页实测游程 >= 32 的条数 = **0** ⇒ 正文页永远不会误触发。
        --
        --   ⚠️ **放在 `is_draw` 判断之前**：菜单项切换走的是 `"fast"`（**DU**，2 阶），
        --     它既不是 `waveform_ui` 也不是 `waveform_partial` ⇒ `is_draw` 为假。
        --     所以灰度判定必须对**任何波形**生效，否则切换那一笔就漏掉了。
        --
        --   波形：`pol.gray` = clear | gl16 | none（策略文件实时可切，约 1 秒生效）
        --     clear = CLEAR（0x88）：整屏 + **自己把内容画上屏** ⇒ 灰能出来；
        --            实测整屏 63 ms +「白一下」（PPT 溶解感）。
        --     gl16  = GL16 不带 PARTIAL：整屏 + 16 阶灰；**慢**（~1155 ms）。
        --   ⇒ 两者 `paints = true` ⇒ **不需要补第二笔**（补了就是重复劳动）。
        if pol.gray and pol.gray ~= "none" and pol.erase ~= "none" then
            local mw = tonumber(bb.stride) or 0
            local mh = tonumber(bb.h) or 0
            local is_full_rect = (x <= 0 and y <= 0 and w >= mw and h >= mh)
            -- ⚠️ **v12（2026-11-08）**：整屏请求**要不要**升级成 16 阶，
            --   取决于**上游要的是哪一种**（不能只看区域大小）：
            --   * 翻页的整屏 partial / `"full"` 升格 ⇒ **不升级**
            --     （正文页只要有插图就会命中 ⇒ 每页整屏重刷 ⇒ 狂闪；v11 注释已警告）。
            --   * `"flashui"`（菜单/对话框**自己要求**的整屏防鬼影）⇒ **升级**
            --     ⇒ 这正是「设置面板切 tab」需要的：整屏 16 阶重刷
            --       ⇒ 旧墨被清掉 + 中灰药丸能画出来（不再叠块、不再发白）。
            local allow_escalate = (not is_full_rect) or is_flashui
            if allow_escalate and fb:_r7s_has_gray_block(x, y, w, h) then
                -- ⚠️ **v13（2026-11-08）：16 阶的「灰」**不会重置**面板像素。**
                --
                -- == 真机证据（2026-11-08 21:18）==
                --   * **缓冲真值干净**：切 tab 后的 dump（`/tmp/ko_dump.png`，166366 B）
                --     整屏只有 **2 个**实心灰块（241×75 / 242×75，mean=137）
                --     ⇒「文字间距」= 一个灰药丸（中）、「文字扩展」= 一个灰药丸（无），
                --     **没有任何叠块**。
                --   * **面板上却有叠块**：照片里那两个药丸里分别是「96中」和
                --     「无 + 四道白竖条」⇒ 旧内容**透**在灰底上。
                --   * 那个「96」是 **Zoom (dpi)** 的值（`creoptions.lua:339`，
                --     `toggle = {off, 48, 96¹’¹, 167, 212, 300}`、`default_value = 96`）
                --     ⇒ **上一个 tab 的灰滑块**残留在新 tab 的灰药丸底下。
                --   * 帧迹显示那一笔提交的是**整屏 CLEAR**（`mode=0x80000088 wfmname=CLEAR`）
                --     且提交时缓冲已经干净 ⇒ **不是「没擦」，是「擦了但没复位」。**
                --
                -- == 物理原因 ==
                --   16 阶写入时，**写白 = 完整复位脉冲**（旧结构被清干净），
                --   **写灰 = 局部脉冲**（只把粒子拨到中间态）⇒ 底下那层旧结构
                --   还在 ⇒ 旧内容从灰底里透出来。
                --   ⇒ CLEAR（0x88，63 ms）**也是一次 16 阶写入**，同样不复位
                --   ⇒ 它能「清掉旧墨」是因为旧墨所在处被写成了白，**不是**因为它复位。
                --
                -- == 结论 ==
                --   要画灰，**先复位**：GC16（黑白闪）是唯一被真机证实能**复位像素**的波形
                --   （见 ERASE_RECIPE.gc16 与 2026-11-04 硬件账本），再用 **16 阶**波形
                --   把新内容画上去（**必须不带 PARTIAL**，否则 1 阶画不出中灰）。
                --
                -- ⚠️ **代价**：多一次整屏黑白闪（GC16 的黑段 + 白段）。
                --   ⇒ 这一档做成**策略可切**（`gray=gc16` / `clear` / `gl16` / `none`），
                --   改 `/user/r7s_wave_policy` **约 1 秒生效，不用重装、不用重启**。
                --
                -- ==== v16（2026-11-24 晚）：`gray=auto` = **按需复位** ====
                --   「灰块底下**真有会透出来的旧墨**」才走上面那条贵的路；
                --   否则**只画 CLEAR 一笔**（16 阶、~63 ms、**不黑闪**）。
                --   ⇒ 判据在 `_r7s_gray_dirty`（残影账 + 实心灰块）。
                --   ⇒ **账本里留一行 `G#`** ⇒ 人眼验收时能机器判定「这次走了哪条」。
                local gray_dirty = false
                if pol.gray == "auto" then
                    gray_dirty = fb:_r7s_gray_dirty(x, y, w, h)
                    trace_write("G# gray=auto dirty=%s region=%d,%d,%d,%d",
                                tostring(gray_dirty), x, y, w, h)
                    fb.debug("r7s: gray=auto -> reset needed =", gray_dirty)
                end
                local need_reset = (pol.gray == "gc16" or pol.gray == "gc16only") or gray_dirty
                if need_reset then
                    fb.debug("r7s: gray block detected -> GC16 one-pass (reset + 16-level paint)",
                             x, y, w, h)
                    -- ==== v18（2026-11-26）：**GC16 一笔搞定** ====
                    --
                    -- == 为什么要改（两段真机证据，账本 + dmesg 对齐）==
                    --  ① **E2（去掉写死的 2 秒等待）**：v14 当年加 `r7s_wait_epdc(2000)`
                    --     是因为**以为**没有真等待（上游 `refreshWaitForLastImp()` 在本机
                    --     是空操作：marker 恒 0）。但**我们自己的 `disp_submit` 里对每个
                    --     `is_flashing` 提交都调了 `mech_wait_update_complete`**
                    --     （ioctl `DISP_EINK_WAIT_FRAME_SYNC_COMPLETE`）⇒ **它真在等**：
                    --     账本里 `R#` → `W#` 之间稳定有 **537–563 ms**，
                    --     而 dmesg 显示面板做完同一笔只要 **476 ms**
                    --     ⇒ 等的正是面板做完，**2 秒固定等待是重复等待**。
                    --     实测把 `epdcwait` 设 0 后：**灰底正常、无竖条纹、画面完整**
                    --     （人眼 2026-11-26），且每次灰度更新**省 1.97 s**。
                    --  ② **E1（GC16 自己就画 16 阶灰）**：切到诊断档 `gray=gc16only`
                    --     （**只复位、不补画**）后，dmesg 里每次交互**只有一笔
                    --     `mode=0x4`（GC16）、没有第二笔 `mode=0x88`（CLEAR）**，
                    --     人眼确认「**灰还在、字清楚**」
                    --     ⇒ **GC16 = 复位 + 16 阶画，一步到位** ⇒ 补画那笔是冗余。
                    --
                    -- == 改完省了多少 ==
                    --     旧：GC16 → 等 2 s → CLEAR ⇒ 一次灰度更新 **~2.5–3.2 s**（还黑闪）
                    --     新：GC16 一笔 ⇒ **~0.55 s**（一次面板事务）
                    --
                    -- ⚠️ **回退档 `gray=gc16_clear`** = 旧的两笔行为（GC16 + 等 + CLEAR），
                    --   留着做 A/B；万一将来发现 GC16 的灰在某处不对，改一行策略即可。
                    fb._r7s_in_erase = true
                    disp_submit(fb, ioc_cmd, ioc_data, true, true, fb.waveform_flashui, 0,
                                0, 0, mw, mh, true)
                    fb._r7s_in_erase = nil
                    if pol.gray == "gc16_clear" then
                        -- **旧行为（回退档）**：等 EPDC 空闲 + 再补一笔 16 阶 CLEAR。
                        r7s_wait_epdc(pol, "gray:gc16->clear")
                        fb._r7s_in_erase = true
                        disp_submit(fb, ioc_cmd, ioc_data, true, true, fb.waveform_clear, 0,
                                    0, 0, mw, mh, true)
                        fb._r7s_in_erase = nil
                    end
                    return
                end
                local rec = (pol.gray == "gl16") and ERASE_RECIPE.gl16 or ERASE_RECIPE.clear
                fb.debug("r7s: gray block detected -> full-screen 16-level refresh",
                         rec.wfm, x, y, w, h)
                -- 整屏 + 不带 PARTIAL ⇒ 驱动走完整波形 ⇒ 灰能画出来。
                --   no_merge=true ⇒ 这一笔是独立的，不会被上一帧合并掉。
                fb._r7s_in_erase = true
                disp_submit(fb, ioc_cmd, ioc_data, true, rec.flashing, fb[rec.wfm], 0,
                            0, 0, mw, mh, true)
                fb._r7s_in_erase = nil
                -- clear/gl16 都是 `paints = true` ⇒ 这一笔已经把整屏画上去了
                --   ⇒ **不能再补第二笔**（同一块像素刷两遍 = 用户看到「闪两下」）。
                return
            end
        end
        if is_draw or is_full then
            -- ⚠️ **基线还没建立**（刚启动 / 刚转屏）：面板上到底有什么**不知道**
            --   ⇒ 整屏请求**必须如实执行**（不能因为「以为没东西要擦」就降级成
            --   不闪的局部刷新 ⇒ 那样会把上一次会话的残留永久留在屏上）。
            --
            -- == 擦不擦：按上游语义分档（`erase_on`）==
            --   **v10.2（2026-11-01 真机验证）**：v10.1 的判据是「区域内只要有
            --   1 个像素『基线非白 → 缓冲变白』就擦」⇒ 翻页是**整屏 partial**、
            --   整屏扫描必然命中 ⇒ **每一页都擦 ⇒ 每一页都整屏白闪**。
            --   而这块面板上「擦」= 不带 PARTIAL = **整屏波形**（与区域大小无关），
            --   ⇒ 闪的次数 = 判定的次数。用户投诉「翻页、开关对话框都闪白」即源于此。
            --
            --   ⇒ 把「什么时候值得闪一次」交回**上游自己的节奏**，端口只做翻译：
            --   * `erase_on=full`（默认）：只在**升格**那一笔擦（每 N 页一次，
            --     N 由用户在 KOReader 设置里选，本机 `full_refresh_count=6`）。
            --     翻页/菜单/对话框一律 GL16 + PARTIAL ⇒ 不擦、不闪。
            --     残影由上游那笔 `full` 按周期清 —— 这正是 KOReader 原本的设计。
            --   * `erase_on=all`：v10.1 的老行为（任何「变白」都擦），留作对照。
            --   * `erase_on=none`：只画不擦（对照用）。
            --   `erase=none` 仍然优先于以上任何一档。
            local need
            if pol.erase == "none" then
                need = false
            elseif not fb._r7s_base_ready and is_full then
                need = true
            elseif pol.erase_on == "all" then
                need = fb:_r7s_needs_erase(x, y, w, h)
            elseif pol.erase_on == "none" then
                need = false
            else
                -- `full`：升格那一笔才擦；且**只有真变了才值得闪**
                --   （面板已经和缓冲一致 ⇒ 闪它只是白闪一场）。
                --
                -- ⚠️ **v12（2026-11-08）：`flashui` 故意**不**当成擦除请求。**
                --   `flashui` 是上游的「整屏闪一下避免鬼影」，但本机用户 2026-10-31
                --   投诉过「翻页/开关对话框都闪白」⇒ 项目当时的结论是
                --   **只有升格那一笔才闪**。
                --   ⇒ 若让 `flashui` 也触发擦除，触摸菜单每次打开都会整屏闪一次
                --     （菜单的白底下面确实有正文墨 ⇒ 擦除判定必然命中）⇒ 回归。
                --   ⇒ `flashui` 的防鬼影语义由**灰度升级**那条路兑现：
                --     flashui 的区域命中实心灰块 ⇒ 升级成整屏 16 阶 CLEAR
                --     ⇒ 既清旧墨、又画得出中灰（见上面的 `allow_escalate`）。
                need = is_escalation and fb:_r7s_needs_erase(x, y, w, h)
            end
            if need then
                -- ① 擦：波形由**策略文件**决定（`erase=a2|gc16|gl16`）
                --    ⇒ 探针测出「哪种波形真能擦掉黑」之后，**改一行策略即可**，
                --      不用重装、不用重启。
                --
                --    ⚠️ **绝对不能带 PARTIAL**：PARTIAL 的语义是「局部、**只加黑
                --      不擦黑**」（实测：翻页留上一页的字、菜单白底盖不住正文）。
                --      带 PARTIAL 的擦除 = 擦了个寂寞 ⇒ 残影原封不动留下来；
                --      而且带 PARTIAL 就不做整屏波形 ⇒ 也不闪 ⇒ 等于白擦一场。
                --    ⇒ skip_partial = true（见 disp_submit 的函数头注释）。
                --
                --    no_merge = true：这一笔是**独立**的，不能被上一帧合并掉
                --      （v9.5 实测：「no-merge 的帧忙时会被丢 ⇒ 面板停在旧内容上」）。
                local rec = ERASE_RECIPE[pol.erase] or ERASE_RECIPE.a2
                -- ⚠️ `clear` 是**整屏**波形：区域参数多半被忽略 ⇒ 面板被**整块清白**，
                --   而补画只补回请求的那一块 ⇒ 其余部分会变成空白。
                --   ⇒ 非整屏请求自动退回 `a2`（不会比现在更糟）。
                --   （判据用**内存坐标**的尺寸：`bb.stride` × `bb.h` = 1872×1404，
                --     与 `_r7s_base_merge` 用的是同一套。）
                if rec.full_only then
                    local bbx = fb.full_bb or fb.bb
                    local mw = tonumber(bbx and bbx.stride) or 0
                    local mh = tonumber(bbx and bbx.h) or 0
                    if not (x <= 0 and y <= 0 and w >= mw and h >= mh) then
                        -- ⚠️ **v12**：`flashui` 的语义就是「整屏闪一下避免鬼影」
                        --   ⇒ 局部擦除请求**升级成整屏 CLEAR**（整块清白 + 自己画上去）。
                        --   退回 `a2` 是错的：`a2` 实测**擦不掉黑** ⇒ 擦了个寂寞。
                        if is_flashui then
                            rec = ERASE_RECIPE.clear
                            x, y, w, h = 0, 0, mw, mh
                        else
                            rec = ERASE_RECIPE.a2
                        end
                    end
                end
                fb._r7s_in_erase = true
                disp_submit(fb, ioc_cmd, ioc_data, true, rec.flashing, fb[rec.wfm], 0,
                            x, y, w, h, true)
                fb._r7s_in_erase = nil
                -- 这一笔读的就是当前缓冲 ⇒ 它已经把新内容画到面板上了。
                --   **不能再补第二笔**：同一块像素用两个波形刷两遍，
                --   用户看到的就是「内容出来了又闪一下」（2026-11-01 真机账本）。
                if rec.paints then
                    return
                end
                -- 只动墨、不写灰度的波形（a2/gc16）⇒ 必须补一笔 GL16 才看得见新内容。
                --   **擦完再画**：等这一帧真的落到面板上 ⇒ 顺序有保证，
                --   不会出现「擦和画被合并进同一次更新」的情况。
                --
                -- ⚠️ **v14（2026-11-08）**：上面那句「等这一帧落到面板上」在 v13 里
                --   靠 `refreshWaitForLastImp()` 实现 ⇒ **空操作**（marker 恒 0）
                --   ⇒ 补画只隔 25 ms 就提交 ⇒ **被驱动丢掉**（dmesg：没有第二个
                --   `eink_new_process begin`）⇒ 面板停在 GC16 的二阶画面。
                -- ⇒ 整屏波形（GC16）之后必须**真的等 EPDC 空闲**。
                if rec.wfm == "waveform_flashui" then
                    r7s_wait_epdc(pol, "erase:gc16->gl16")
                end
                fb:refreshWaitForLastImp()
                -- ② 画：GL16（**不闪**）
                disp_submit(fb, ioc_cmd, ioc_data, false, false, fb.waveform_ui, 0,
                            x, y, w, h)
                return
            end
            -- 不用擦 ⇒ **一律按普通 ui 提交（不闪）**
            waveform_mode = fb.waveform_ui
            is_flashing = false
            no_merge = false
        end
    end

    disp_submit(fb, ioc_cmd, ioc_data, no_merge, is_flashing, waveform_mode, waveform_info,
                x, y, w, h)
end

-- ==================================================================== 探针
-- 探针实现放在**补丁层**（`r7s-buffer-restore-patch.lua` 的 `probe` 命令）——
--   那里有已验证的快照/还原机制，也能直接调 `sc:mech_refresh(...)` 控制
--   波形与标志位（PARTIAL / NO_MERGE），而端口里的 `disp_update` 会自动加
--   PARTIAL 标志 ⇒ 不适合做「对比实验」。
--   ⚠️ 端口的 `disp_update` 里留了 `_r7s_no_partial` 这个口子给探针用。

local function refresh_kobo_sunxi(fb, no_merge, is_flashing, waveform_mode, x, y, w, h)
    -- Store the auxiliary update flags in a separate bitmask we'll bake in later,
    -- as it makes identifying waveform modes easier in disp_update...
    local update_info = 0
    if waveform_mode == C.EINK_GLR16_MODE or waveform_mode == C.EINK_GLD16_MODE then
        update_info = bor(update_info, C.EINK_REGAL_MODE)
    end
    --[[
    -- NOTE: Unlike on mxcfb, this isn't HW assisted, this just uses the "simple" Y8->Y1 dither algorithm...
    --       As such, given the use-case for A2 (or DU, for that matter), this is wholly counter-productive ;).
    if waveform_mode == C.EINK_DU_MODE then
        update_info = bor(update_info, C.EINK_MONOCHROME)
    end
    --]]

    return disp_update(fb, C.DISP_EINK_UPDATE2, fb.update, no_merge, is_flashing, waveform_mode, update_info, x, y, w, h)
end


--[[ framebuffer API ]]--

function framebuffer:refreshPartialImp(x, y, w, h, dither)
    self.debug("refresh: partial", x, y, w, h, dither)
    self:mech_refresh(false, false, self.waveform_partial, x, y, w, h, dither)
end

function framebuffer:refreshNoMergePartialImp(x, y, w, h, dither)
    self.debug("refresh: no-merge partial w/ flash", x, y, w, h, dither)
    self:mech_refresh(true, false, self.waveform_partial, x, y, w, h, dither)
end

function framebuffer:refreshFlashPartialImp(x, y, w, h, dither)
    self.debug("refresh: partial w/ flash", x, y, w, h, dither)
    self:mech_refresh(true, true, self.waveform_partial, x, y, w, h, dither)
end

function framebuffer:refreshUIImp(x, y, w, h, dither)
    self.debug("refresh: ui-mode", x, y, w, h, dither)
    self:mech_refresh(false, false, self.waveform_ui, x, y, w, h, dither)
end

function framebuffer:refreshNoMergeUIImp(x, y, w, h, dither)
    self.debug("refresh: no-merge ui-mode w/ flash", x, y, w, h, dither)
    self:mech_refresh(true, false, self.waveform_ui, x, y, w, h, dither)
end

function framebuffer:refreshFlashUIImp(x, y, w, h, dither)
    self.debug("refresh: ui-mode w/ flash", x, y, w, h, dither)
    -- 上游 `"flashui"` = 「菜单/对话框请整屏闪一下」（`touchmenu.lua` 原文）。
    --   ⚠️ 它和 `"full"` 在**波形上是同一个常量**（都是 `EINK_GC16_MODE`，见 init），
    --   只能靠**入口函数**区分：`uimanager.lua:1064-1073` 的 `refresh_methods`
    --   把 `flashui` 指到 `refreshFlashUI`、`full` 指到 `refreshFull`。
    self._r7s_req = "flashui"
    self:mech_refresh(true, true, self.waveform_flashui, x, y, w, h, dither)
    self._r7s_req = nil
end

function framebuffer:refreshFullImp(x, y, w, h, dither)
    self.debug("refresh: full", x, y, w, h, dither)
    -- 上游 `"full"` = **升格**（`uimanager.lua:1163-1172`：`partial` 攒够
    --   `FULL_REFRESH_COUNT` 次且无 region）⇒ 阅读器里就是「每 N 页清一次残影」。
    --   ⇒ 这一笔**值得闪**（这是 KOReader 自己的防残影节奏）。
    self._r7s_req = "full"
    self:mech_refresh(true, true, self.waveform_full, x, y, w, h, dither)
    self._r7s_req = nil
end

function framebuffer:refreshFastImp(x, y, w, h, dither)
    self.debug("refresh: fast", x, y, w, h, dither)
    self:mech_refresh(false, false, self.waveform_fast, x, y, w, h, dither)
end

function framebuffer:refreshA2Imp(x, y, w, h, dither)
    self.debug("refresh: A2", x, y, w, h, dither)
    self:mech_refresh(false, false, self.waveform_a2, x, y, w, h, dither)
end

-- ====================================================================
-- v17（2026-11-25）：**挂起恢复后强制整屏 16 阶重画**
-- ====================================================================
--
-- == 为什么需要它 ==
--   e-ink 面板是**保持型**器件：画面靠颗粒停在原位保持，不耗电；
--   但**保持久了黑颗粒会慢慢退灰**（图像保持衰减）。
--   ⇒ 设备深睡几小时后醒来，屏上那一帧（锁屏封面）看着「发灰」——
--   **不是画错了，是颗粒褪色了**（2026-11-25 00:32 取证：面板 22:41→00:32
--   **1h51m 没写过一笔**，照片拍到的就是 22:41 那帧）。
--   ⇒ 唯一的治法：**把这一帧重新写一遍**（写黑 = 全黑脉冲 ⇒ 复黑）。
--
-- == 为什么 `refreshFull` 治不了它 ==
--   端口判「要不要擦」用的是**基线**（面板此刻长什么样）
--   ⇒ 恢复时缓冲 == 基线 ⇒ `_r7s_needs_erase` 返回 false ⇒ **不擦**
--   ⇒ 褪色的像素**根本不会被重新驱动** ⇒ 白刷一次（用户看到的还是发灰）。
--   ⇒ 必须有**一条绕过基线比较的强制路径** —— 就是这个方法。
--
-- == 这一笔是什么 ==
--   **整屏 CLEAR（0x88）**：16 阶、**不带 PARTIAL** ⇒
--     · 写白 = 完整复位脉冲（褪色的黑被洗掉）
--     · 写黑 = 全黑脉冲（褪色的黑重新压黑）
--     · 写灰 = 局部脉冲（中灰保持）
--   ⇒ **一次 ~63 ms、不黑闪**（比 GC16 的「黑一下 + 迅速白两下」便宜得多）。
--   ⚠️ 坐标用**内存坐标**（`bb.stride` × `bb.h` = 1872×1404）⇒ 与灰度路径一致。
--
-- == 开关（`/user/r7s_wave_policy`，约 1 秒生效、**不用重启**）==
--   `wake_repaint=on|off`    默认 on
--   `wake_repaint_min=<秒>`  默认 600（睡不到 10 分钟不重画：短睡不会褪色）
--
-- @param suspend_seconds number|nil 本次挂起持续了多久（由端口给）
-- @return boolean 是否真的画了（false = 被策略跳过或拿不到缓冲）
function framebuffer:r7sForceFullRepaint(suspend_seconds)
    local pol = read_policy()
    if tostring(pol.wake_repaint or "on") == "off" then
        trace_write("F# wake repaint skipped (policy=off)")
        return false
    end
    local min_s = tonumber(pol.wake_repaint_min or "") or 600
    local slept = tonumber(suspend_seconds or "")
    if slept and slept < min_s then
        trace_write("F# wake repaint skipped (slept=%.0fs < min=%ss)", slept, tostring(min_s))
        return false
    end
    local bb = self.full_bb or self.bb
    if not bb then return false end
    local mw = tonumber(bb.stride) or 0
    local mh = tonumber(bb.h) or 0
    if mw <= 0 or mh <= 0 then return false end
    -- ① **整屏 16 阶 CLEAR**，**提交两次**（中间等 EPDC 空闲）。
    --
    -- ⚠️ **为什么必须提交两次**（2026-11-26 夜里补，起因是「醒来第一眼发灰 + 竖条纹」）：
    --   * 本机**没有**面板唤醒步骤：`mech_poweron` 在 sunxi 后端是 **nil**
    --     （`disp_submit` 里那句是 kobo 血统的遗留）⇒ 整机挂起后 EPDC 要时间醒透。
    --   * ⇒ 唤醒后**第一笔**可能落进 EPDC 的启动忙窗：被丢掉，或**只更新了一半**
    --     （e-ink 逐列更新 ⇒ 半张更新 = 面板上留一条**竖带**！2026-11-26 实测）。
    --   * ⇒ 第二笔在 EPDC 空闲时提交 ⇒ **必定落屏** ⇒ 面板回到「缓冲的样子」。
    --   * 代价：多 ~2 s + 一次多余的整屏写（~63 ms、不黑闪；同内容重写是幂等的）。
    --
    -- ⚠️ **不带 PARTIAL**（带 PARTIAL = 1 阶 ⇒ 只加黑不擦黑 ⇒ 褪色的像素照样褪色）。
    -- ⚠️ **基线与残影账不用在这里再合并一次**：`disp_submit` 的末尾已经并排做了
    --   （`_r7s_base_merge` + `_r7s_stuck_merge`，同一块区域、同一坐标系、同一次提交）
    --   ⇒ 这里再合并就是重复劳动（虽幂等，但多一份将来漂移的隐患）。
    for i = 1, 2 do
        if i > 1 then r7s_wait_epdc(pol, "wake:settle") end
        self._r7s_in_erase = true
        disp_submit(self, C.DISP_EINK_UPDATE2, self.update, true, true, self.waveform_clear, 0,
                    0, 0, mw, mh, true)
        self._r7s_in_erase = nil
    end
    trace_write("F# wake repaint done (CLEAR x2 full %dx%d, slept=%s)",
                mw, mh, tostring(suspend_seconds))
    return true
end

function framebuffer:refreshWaitForLastImp()
    if self.mech_wait_update_complete and self.dont_wait_for_marker ~= self.marker_data[0] then
        self.debug("refresh: waiting for previous update", self.marker_data[0])
        self:mech_wait_update_complete(self.marker_data[0])
        self.dont_wait_for_marker = self.marker_data[0]
    end
end

--[[-- Rotation has to stay in the blitbuffer on this panel.

The disp driver consumes our ION buffer 1:1 as a landscape 1872x1404 canvas and
ignores vinfo.rotate (measured earlier: g2d 0 and g2d 270 produced the same
panel image). So the buffer layout must stay landscape forever, and every pixel
turn has to come from the blitbuffer. Device:init sets that up as
`bb:setRotation(1)` for the portrait UI.

framebuffer_ion's built-in setRotationMode does the opposite: it rewrites
vinfo.rotate, calls reinit(), and re-creates bb at rotation 0 -- for even modes
it even rebuilds the canvas as 1404x1872. After one trip to landscape the UI was
therefore laid out without its 90 deg turn, which is exactly the reported
symptom ("landscape, but the coordinates drifted"): the page lost its
rotation while r7sTouchAdjust kept swapping X/Y for the portrait case.

Keep the canvas fixed and derive the bb turn from the requested mode.

Every mode carries a 180 deg offset on top of the stock mapping, because the
panel's physical upright is the opposite of what this driver's landscape canvas
implies. The reference is the vendor's own shutdown picture, /home/close.bmp
(1404x1872, text upright): the UI drawn at what KOReader calls mode 0 came out
rotated 180 deg against it, and mode 2 came out upright, verified on the panel
on 2026-10-19 (mode 2 / bb 3: text upright, taps hit).

    mode 0 (UR)  -> bb 3    portrait, upright on this panel
    mode 1 (CW)  -> bb 2    landscape
    mode 2 (UD)  -> bb 1    portrait upside down
    mode 3 (CCW) -> bb 0    landscape flipped

Written as `band(3 - mode, 3)` = stock `band(1 - mode, 3)` plus 180 deg.
r7sTouchAdjust in device-r7s.lua uses the same bb rotation to pick its axis
mapping, so the two can never disagree -- the bb 3 branch was tapped on the
panel in that same run.
--]]
function framebuffer:setRotationMode(mode)
    if mode == self.cur_rotation_mode then return end
    self.debug("setRotationMode:", mode, "old:", self.cur_rotation_mode)
    self.cur_rotation_mode = mode
    local bb_rot = band(3 - mode, 3)
    self.bb:setRotation(bb_rot)
    self.screen_size = self:getRawSize()
    -- Next refresh must be full-screen and no-merge: after a re-layout a
    -- partial diff against the old orientation would leave stale pixels.
    self._just_rotated = true
    -- Leave a trail. From the outside there is no way to tell whether a tap
    -- reached this override or the built-in ion path (which would call
    -- reinit() and, for even modes, rebuild the canvas as 1404x1872). One line
    -- per turn, canvas and screen size side by side, answers that at a glance.
    --
    -- ⚠️ **2026-11-09：从 /user 挪到 /tmp。**
    --   原来写 /user/ko_rot.log，而 /user 是正在变坏的 SD 卡（一次 append 要
    --   ~1 s，dmesg 里累计上百次 "sunxi-mmc sdc1 ... RTO"）⇒ 每次转屏都卡一次
    --   写盘。原本一年也转不了几次屏，无所谓；**重力旋转上线后每次转屏都会写**
    --   ⇒ 必须挪到 tmpfs。历史证据还在设备上（/user/ko_rot.log，10-20 那份）。
    local f = io.open("/tmp/ko_rot.log", "a")
    if f then
        f:write(string.format("rot mode=%d bb=%d canvas=%dx%d screen=%dx%d\n",
            mode, bb_rot, self.bb:getWidth(), self.bb:getHeight(),
            self.screen_size.w or -1, self.screen_size.h or -1))
        f:close()
    end
end


function framebuffer:init()
    framebuffer.parent.init(self)

    if self.device:isKobo() or self.device:isR7s() then
        require("ffi/sunxi_kobo_h")

        self.mech_refresh = refresh_kobo_sunxi
        self.mech_wait_update_complete = kobo_sunxi_wait_for_update_complete

        -- NOTE: Nickel uses a mix of A2 & DU for the keyboard (A2 on keys, DU on the input field).
        --       We use A2 & GL16 to avoid losing AA on the input field.
        self.waveform_a2 = C.EINK_A2_MODE
        self.waveform_fast = C.EINK_DU_MODE
        self.waveform_ui = C.EINK_GL16_MODE
        -- You can't make GL16 flash :/
        self.waveform_flashui = C.EINK_GC16_MODE
        self.waveform_full = C.EINK_GC16_MODE
        -- GLR16 implies EINK_REGAL_MODE (see refresh_kobo_sunxi). On this driver
        -- that combination is what wedges: the three submits right before every
        -- hang were full-screen `mode=0x80440` (GLR16|REGAL|PARTIAL), and the
        -- worker then never releases the disp pipe, so the next mode change spins
        -- forever in disp_ioctl's "Has image to be processed" poll waiting for
        -- __is_ring_queue_empty/query_used_pipe to go idle. GL16 (mode 0x420) has
        -- never wedged here, so use it unless explicitly asked otherwise.
        if os.getenv("R7S_PARTIAL") == "glr16" then
            self.waveform_partial = C.EINK_GLR16_MODE
        else
            self.waveform_partial = C.EINK_GL16_MODE
        end
        self.waveform_night = C.EINK_GLK16_MODE
        self.waveform_flashnight = C.EINK_GCK16_MODE
        -- ⚠️ **CLEAR 是实验档**（2026-11-04）：驱动枚举里有 `EINK_CLEAR_MODE`（0x88），
        --   但**本机从未验证过**这块面板支不支持它。
        --   它的用处：把 GC16 的「黑 → 白 → 目标」三段压成「白 → 目标」两段
        --   ⇒ 用户少看一次黑闪。**没验过之前不许设为默认**（默认仍是 gc16）。
        self.waveform_clear = C.EINK_CLEAR_MODE

        self.mech_poweron = kobo_sunxi_wakeup_epdc

        local bypass_wait_for = self:getMxcWaitForBypass()
        -- If the user (or a device cap check) requested bypassing the WAIT_FOR ioctls, do so.
        if bypass_wait_for then
            -- The stub implementation just fakes this ioctl by sleeping for a tiny amount of time instead... :/.
            self.mech_wait_update_complete = stub_wait_for_update_complete
        end

        -- Keep our data structures around
        self.marker_data = ffi.new("uint32_t[1]")
        self.area = ffi.new("struct area_info")
        self.update = ffi.new("sunxi_disp_eink_update2")
        self.ioc_cmd = ffi.new("sunxi_disp_eink_ioctl")

        -- Start by setting up stuff that will never change
        self.update.area = self.area
        self.update.layer_num = 1
        self.update.lyr_cfg2 = self.layer  -- From framebuffer_ion
        self.update.frame_id = self.marker_data
        self.update.rotate = self.g2d_rota  -- From framebuffer_ion
        self.update.cfa_use = 0
    else
        error("unknown device type")
    end
end

return require("ffi/framebuffer_ion"):extend(framebuffer)
