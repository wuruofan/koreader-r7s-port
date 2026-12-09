--[[ 端口层（fb_sunxi.device.lua）刷新配方的**离线逻辑测试**（纯 Mac 端，跑在 luajit 上）：
--     luajit tools/r7s_port_logic_test.lua
--
-- == 验什么 ==
--   1. **要擦**（且只在值得擦的时候，`erase_on=full`）⇒ 一次闪，且**只允许一笔**
--      （当波形能画时）：`erase=clear` / `erase=gl16` 一笔（不带 PARTIAL）同时擦 + 画；
--      `a2`/`gc16` 不写灰度 ⇒ 才补一笔 GL16。
--      ⚠️ 「同一块内容刷两遍」是 2026-11-01 用户投诉的「内容出来了又闪白一下」。
--   2. **不要擦** ⇒ 只有 `GL16`（带 PARTIAL）——**一帧都不多**（这就是「不接受展示以后再闪」）。
--      2026-11-01 起：翻页/菜单/对话框（`partial`/`ui`/`flashui`）**都不擦**，
--      只有上游升格那一笔（`full`，每 N 页一次）才擦 ⇒ 闪的次数 = 上游的整刷次数。
--   3. **默认档是 `erase=clear`**（2026-11-04 真机验证后的最终档）：
--      演进史：`gl16`（一笔到位）⇒ 真机证伪「写白 ≠ 擦掉，旧墨还在」⇒ 改 `gc16`
--      （真的复位像素，但多一段黑闪 + 还要补画一笔）⇒ 最终改 `clear`
--      （`EINK_CLEAR_MODE` = 0x88：**清得掉旧墨 + 自己画目标** ⇒ 免补画 + 只白一下）。
--      ⇒ 兜底默认与设备策略（`/user/r7s_wave_policy`）都是 `clear`。
--   4. 策略开关：`enabled=0`（完全退回上游行为）、`erase=none`（只画不擦，作对照）。
--   5. 基线合并：提交过一次 ⇒ 同样的内容再提交**不再擦**。
--
-- == 为什么必须有这个测试 ==
--   v10.1 的核心修复是「**擦除那一笔不能带 `EINK_PARTIAL_MODE`**」。
--   `PARTIAL` 在这块面板上的语义是「局部、**只加黑不擦黑**」——
--   带着它擦 = 擦了个寂寞 ⇒ 菜单关掉后菜单的字留在正文上（残影）。
--   真机账本已经证实：v10.0（擦除带 PARTIAL）菜单关闭后仍有残影，
--   v10.1（擦除不带 PARTIAL）整屏擦除已发生但残影仍在 ⇒ 这条物理结论由本测试锁死。
--
-- == 桩件说明 ==
--   端口文件本身**原样加载**（`/user/` 与 `/proc/uptime` 重定向到临时目录）；
--   只把 KOReader 侧的模块（`ffi/sunxi_kobo_h` / `ffi/framebuffer_ion` / `ffi/util`）
--   换成桩件。断言的对象是端口写进 `ko_submit.log` 的**提交账本**
--   （mode / info / 区域 / 波形名）—— 也就是它真正交给驱动的东西。
--]]

local ffi = require("ffi")

local PORT = "build/r7s/koreader-port/fb_sunxi.device.lua"

local failures = 0
local function check(name, cond, extra)
    if cond then
        print(string.format("  ok   %s", name))
    else
        failures = failures + 1
        print(string.format("  FAIL %s%s", name, extra and ("  -- " .. tostring(extra)) or ""))
    end
end

-- ------------------------------------------------------------ 临时目录
local TMP = (os.getenv("TMPDIR") or "/tmp"):gsub("/$", "") .. "/r7s_port_test"
os.execute("rm -rf '" .. TMP .. "' && mkdir -p '" .. TMP .. "'")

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

-- ------------------------------------------------------------ 波形常量（与设备上 ffi/sunxi_kobo_h.lua 一致）
local EINK = {
    DU = 0x02, GC16 = 0x04, GC4 = 0x08, A2 = 0x10, GL16 = 0x20,
    GLR16 = 0x40, GLD16 = 0x80, GU16 = 0x84, CLEAR = 0x88, GC4L = 0x8C,
    GCK16 = 0x90, GLK16 = 0x94, GCC16 = 0xA0,
    PARTIAL = 0x400, AUTO = 0x8000, NEGATIVE = 0x10000,
    REGAL = 0x100000, GAMMA_CORRECT = 0x200000, MONOCHROME = 0x400000,
    NO_MERGE = 0x80000000,
}

-- ------------------------------------------------------------ 桩件：ffi/sunxi_kobo_h
ffi.cdef[[
typedef unsigned int uint32_t;
struct area_info {
  unsigned x_top;
  unsigned y_top;
  unsigned x_bottom;
  unsigned y_bottom;
};
enum eink_update_mode {
  EINK_INIT_MODE = 0x01,
  EINK_DU_MODE = 0x02,
  EINK_GC16_MODE = 0x04,
  EINK_GC4_MODE = 0x08,
  EINK_A2_MODE = 0x10,
  EINK_GL16_MODE = 0x20,
  EINK_GLR16_MODE = 0x40,
  EINK_GLD16_MODE = 0x80,
  EINK_GU16_MODE = 0x84,
  EINK_CLEAR_MODE = 0x88,
  EINK_GC4L_MODE = 0x8C,
  EINK_GCK16_MODE = 0x90,
  EINK_GLK16_MODE = 0x94,
  EINK_GCC16_MODE = 0xA0,
  EINK_PARTIAL_MODE = 0x400,
  EINK_AUTO_MODE = 0x8000,
  EINK_NEGATIVE_MODE = 0x10000,
  EINK_REGAL_MODE = 0x100000,
  EINK_GAMMA_CORRECT = 0x200000,
  EINK_MONOCHROME = 0x400000
};
/* NO_MERGE = 0x80000000 超出了 enum 的 int 范围 ⇒ 单独声明 */
static const unsigned EINK_NO_MERGE = 0x80000000;
/* v15：端口的 EPDC「让路等待」会调 usleep ⇒ 桩件必须声明它，
   否则加载端口时直接报 "missing declaration for symbol 'usleep'"。 */
int usleep(unsigned int usec);
struct disp_rect { int x; int y; unsigned width; unsigned height; };
struct disp_rect64 { long long x; long long y; unsigned long long width; unsigned long long height; };
struct disp_rectsz { unsigned width; unsigned height; };
struct disp_fb_info {
  unsigned long long addr[3];
  struct disp_rectsz size[3];
  unsigned align[3];
  int format;
  int color_space;
  unsigned trd_right_addr[3];
  bool pre_multiply;
  struct disp_rect64 crop;
  int flags;
  int scan;
  unsigned y8_fd;
};
struct disp_layer_info {
  int mode;
  unsigned char zorder;
  unsigned char alpha_mode;
  unsigned char alpha_value;
  struct disp_rect screen_win;
  bool b_trd_out;
  int out_trd_mode;
  union { unsigned color; struct disp_fb_info fb; };
  unsigned id;
};
struct disp_layer_config2 {
  struct disp_layer_info info;
  bool enable;
  unsigned channel;
  unsigned layer_id;
};
typedef struct {
  struct area_info *area;
  unsigned long layer_num;
  unsigned long update_mode;
  struct disp_layer_config2 *lyr_cfg2;
  unsigned *frame_id;
  uint32_t *rotate;
  unsigned long cfa_use;
} sunxi_disp_eink_update2;
typedef struct { uint32_t frame_id; } sunxi_disp_eink_wait_frame_sync_complete;
typedef union {
  sunxi_disp_eink_wait_frame_sync_complete wait_for;
  unsigned long u[8];
} sunxi_disp_eink_ioctl;
static const unsigned DISP_EINK_UPDATE2 = 1030;
static const unsigned DISP_EINK_WAIT_FRAME_SYNC_COMPLETE = 16404;
/* macOS 的 ffi.C 默认不暴露 ioctl ⇒ 自己声明（名字相同 ⇒ 仍然调 libc 那个） */
int ioctl(int fd, unsigned long request, ...);
int memcmp(const void *p1, const void *p2, size_t n);
char *strerror(int errnum);
]]

package.loaded["ffi/sunxi_kobo_h"] = true
package.loaded["ffi/util"] = { writeToSysfs = function() end }
pcall(function()
    ffi.cdef[[ struct timeval { long tv_sec; long tv_usec; }; ]]
end)
package.loaded["ffi/posix_h"] = true

-- v15：端口的 EPDC「让路等待」用 C.usleep。
--   `ffi.C` 的符号是常量、不可替换 ⇒ 这里**不**做 sleep 桩（真机上 usleep 也是
--   libc 的真函数），改为**读帧迹日志**来断言让路等待是否发生、让了多久。
--   ⇒ 端口源码里的 cdef 必须能看到 usleep（下面那行声明），否则加载即报错
--      "missing declaration for symbol 'usleep'"（v15 首次装机时踩到）。

-- ------------------------------------------------------------ 桩件：blitbuffer
--
-- ⚠️ 坐标约定（与真机一致，**不要**写反）：
--   UI  = 用户看到的 1404×1872（端口 `refresh*Imp` 收的就是这个）
--   MEM = 内存画布 1872×1404（rotation 3 ⇒ 转置）
--   memory_x = UI_y，memory_y = 1403 − UI_x
local UI_W, UI_H = 1404, 1872
local MEM_W, MEM_H = 1872, 1404

local function make_bb()
    local stride = MEM_W
    local buf = ffi.new("uint8_t[?]", stride * MEM_H)
    local bb = { w = MEM_W, h = MEM_H, stride = stride, data = buf }
    bb.__index = bb
    function bb:copy()
        local nb = ffi.new("uint8_t[?]", stride * MEM_H)
        ffi.copy(nb, self.data, stride * MEM_H)
        return { w = MEM_W, h = MEM_H, stride = stride, data = nb, free = function() end }
    end
    function bb:free() end
    function bb:getWidth() return UI_W end
    function bb:getHeight() return UI_H end
    function bb:getRotation() return 3 end
    function bb:getBoundedRect(x, y, w, h)
        if x < 0 then w = w + x; x = 0 end
        if y < 0 then h = h + y; y = 0 end
        if x + w > UI_W then w = UI_W - x end
        if y + h > UI_H then h = UI_H - y end
        return x, y, w, h
    end
    function bb:getPhysicalRect(x, y, w, h)
        -- rotation 3：转置（UI 的 y 轴变成内存的 x 轴）
        return y, (UI_W - 1) - (x + w - 1), h, w
    end
    return setmetatable(bb, bb)
end

-- ------------------------------------------------------------ 桩件：ffi/framebuffer_ion
local ION = {}
ION.__index = ION
function ION:extend(class)
    -- 真机上的 framebuffer_ion 就是把 `parent` 挂在**类**上：
    --   端口的 `init()` 里写的是 `framebuffer.parent.init(self)`（用类，不是实例）。
    class.parent = ION
    local t = setmetatable({}, { __index = class })
    t.parent = ION
    t.getMxcWaitForBypass = function() return false end
    return t
end
function ION.init(self)
    self.debug = function() end
    self.fd = -1                       -- ioctl 必然失败（-1）⇒ 不会真的碰面板
    self.g2d_rota = ffi.new("uint32_t[1]")
    self.layer = ffi.new("struct disp_layer_config2")
    self.layer.info.fb.y8_fd = 4
    self.layer.info.screen_win.x = 0
    self.layer.info.screen_win.y = 0
    self.layer.info.screen_win.width = MEM_W
    self.layer.info.screen_win.height = MEM_H
    self.layer.enable = true
    self.bb = make_bb()
end
package.loaded["ffi/framebuffer_ion"] = ION

-- ------------------------------------------------------------ 加载端口（原文，只重定向路径）
local src = io.open(PORT, "r"):read("*a")
src = src:gsub("/user/", TMP .. "/")
src = src:gsub("/proc/uptime", TMP .. "/uptime")
local chunk, lerr = load(src, "@port")
if not chunk then
    print("端口加载失败（语法/编译）: " .. tostring(lerr))
    os.exit(1)
end
local ok, mod = pcall(chunk)
if not ok then
    print("端口运行失败: " .. tostring(mod))
    os.exit(1)
end
print("端口加载 OK（临时目录 " .. TMP .. "）")

-- ------------------------------------------------------------ 账本读取
local TRACE = TMP .. "/ko_submit.log"
local function read_trace()
    local out = {}
    local f = io.open(TRACE, "r")
    if not f then return out end
    for line in f:lines() do
        local m, i, x, y, w, h, nm =
            line:match("mode=0x(%x+) wfm=%d+ info=0x(%x+) xywh=(%d+),(%d+),(%d+),(%d+) .*wfmname=(%S+)")
        if m then
            out[#out + 1] = {
                mode = tonumber(m, 16), info = tonumber(i, 16),
                x = tonumber(x), y = tonumber(y),
                w = tonumber(w), h = tonumber(h),
                name = nm,
            }
        end
    end
    f:close()
    return out
end

local trace_n = 0
local function fresh_trace()
    local t = read_trace()
    local n = #t
    trace_n = n
    return t
end

-- v15 专用：让路等待写的是 `W# epdc yield ...`（**不是**提交行）⇒
--   需要帧迹**原文**。顺带提供清空：断言「某一步之前没有让路」时，
--   必须先清空，否则会读到上一步留下的痕迹（测试自己踩过的「陈旧痕迹」坑）。
local function trace_text()
    local f = io.open(TRACE, "r")
    if not f then return "" end
    local s = f:read("*a")
    f:close()
    return s
end
local function reset_trace()
    os.remove(TRACE)
    trace_n = 0
end
local function new_submits()
    local t = read_trace()
    local out = {}
    for i = trace_n + 1, #t do out[#out + 1] = t[i] end
    trace_n = #t
    return out
end

local function dump(list)
    local out = {}
    for i, e in ipairs(list) do
        out[#out + 1] = string.format("%s(mode=0x%x info=0x%x %d,%d,%d,%d)",
            e.name, e.mode, e.info, e.x, e.y, e.w, e.h)
    end
    return table.concat(out, " | ")
end

local function policy(txt)
    local f = io.open(TMP .. "/r7s_wave_policy", "w")
    if f then f:write(txt); f:close() end
    advance(2)              -- 越过 read_policy 的 1 秒缓存
end

-- ------------------------------------------------------------ 造一个端口实例
local Device = {}
function Device:isKobo() return false end
function Device:isR7s() return true end

local function new_screen()
    local fb = setmetatable({}, { __index = mod })
    fb.device = Device
    fb:init()
    fb.mech_poweron = nil           -- 别去写 dispdbg
    return fb
end

-- 往缓冲里画（**内存坐标**）
local function paint(fb, mx, my, mw, mh, val)
    local bb = fb.bb
    local bp = ffi.cast("uint8_t*", bb.data)
    for yy = 0, mh - 1 do
        ffi.fill(bp + (my + yy) * bb.stride + mx, mw, val)
    end
end

-- UI 矩形 → 内存矩形的**左上角**（内存坐标，1872×1404）。
--
-- ⚠️ 公式必须与端口的 `bb:getPhysicalRect` **逐字一致**：
--   内存 x = UI y；内存 y = (UI_W-1) − (UI x + w − 1)。
--   （2026-11-04 修：这个 helper 原来少减了 `w-1` ⇒ 画到了内存画布**外面** ——
--    越界写把进程打进死循环，整个测试根本跑不完。
--    而且画的那块与端口真正刷的那块只重叠 1 行 ⇒ 断言本来也测不到东西。）
local function mem_of(ui_x, ui_y, w)
    return ui_y, (UI_W - 1) - (ui_x + w - 1)
end

-- ==================================================================== 场景
--
-- 「面板上有黑、缓冲里变白」的标准动作（换屏 ⇒ 每次都用新屏幕）。
local function erase_combo()
    local fbx = new_screen()
    fresh_trace()
    local bx2, by2 = mem_of(200, 200, 150)
    paint(fbx, bx2, by2, 150, 150, 0)
    fbx:refreshUIImp(200, 200, 150, 150)
    new_submits()
    paint(fbx, bx2, by2, 150, 150, 255)
    fbx:refreshUIImp(200, 200, 150, 150)
    return new_submits()
end

-- 策略文件里**只删掉 `erase=` 那一行** ⇒ 专门验 `read_policy()` 的 `erase` 兜底值
-- （其余键照常给，否则 `erase_on=full` 不会在局部刷新上触发擦，测不到波形）。
local function policy_without_erase()
    local f = io.open(TMP .. "/r7s_wave_policy", "w")
    if f then f:write("enabled=1\nerase_on=all\n"); f:close() end
    advance(2)
end

print("\n[1] 刚开机（面板基线未知）+ 上游请求整屏 ⇒ 必须擦一次："
    .. "A2（不带 PARTIAL）+ GL16（带 PARTIAL）")
policy("enabled=1\nerase=a2\n")
local fb = new_screen()
fresh_trace()
fb:refreshFullImp(0, 0, UI_W, UI_H)
local s = new_submits()
check("提交了 2 笔", #s == 2, #s)
if #s == 2 then
    check("第 1 笔是 A2", s[1].name == "A2", s[1].name)
    check("第 1 笔**不带 PARTIAL**", bit.band(s[1].info, EINK.PARTIAL) == 0,
        string.format("info=0x%x", s[1].info))
    check("第 1 笔是整屏", s[1].x == 0 and s[1].y == 0
        and s[1].w == MEM_W and s[1].h == MEM_H,
        string.format("%d,%d,%d,%d", s[1].x, s[1].y, s[1].w, s[1].h))
    check("第 2 笔是 GL16", s[2].name == "GL16", s[2].name)
    check("第 2 笔**带 PARTIAL**（不闪）", bit.band(s[2].info, EINK.PARTIAL) ~= 0,
        string.format("info=0x%x", s[2].info))
end

print("\n[2] 同一块内容再刷一次 ⇒ 面板已一致 ⇒ **不擦、不多刷**（不闪）")
-- 缓冲没变（内容与面板一致）
fb:refreshFullImp(0, 0, UI_W, UI_H)
s = new_submits()
check("只提交了 1 笔", #s == 1, #s)
if #s == 1 then
    check("那 1 笔是 GL16（不闪）", s[1].name == "GL16", s[1].name)
    check("没有 A2（= 没擦）", true)
end

print("\n[3] 面板上有黑、缓冲里变白 ⇒ 要擦 ⇒ A2（不带 PARTIAL）+ GL16")
-- `erase_on=all`：本场景只验**波形配方**（真擦了以后交什么给驱动），
--   用最宽的口子让「变白」立刻触发擦；生产默认是 `erase_on=full`（见场景 10）。
policy("enabled=1\nerase=a2\nerase_on=all\n")
-- 在 UI (100,100)-(300,300) 这块画黑（内存坐标），先刷上去（面板上就有黑了）
local mx, my = mem_of(100, 100, 200)
paint(fb, mx, my, 200, 200, 0)
fb:refreshUIImp(100, 100, 200, 200)
s = new_submits()
check("画黑那笔只提交 1 笔 GL16（不闪）", #s == 1 and s[1].name == "GL16",
    #s .. " 笔 / " .. (s[1] and s[1].name or "-"))
-- 现在把同一块变回白 ⇒ 面板上那圈黑必须被擦掉
paint(fb, mx, my, 200, 200, 255)
fb:refreshUIImp(100, 100, 200, 200)
s = new_submits()
check("变白那笔提交了 2 笔", #s == 2, #s)
if #s == 2 then
    check("第 1 笔是 A2", s[1].name == "A2", s[1].name)
    check("第 1 笔**不带 PARTIAL**（= 真的能擦）",
        bit.band(s[1].info, EINK.PARTIAL) == 0,
        string.format("info=0x%x", s[1].info))
    check("第 2 笔是 GL16", s[2].name == "GL16", s[2].name)
end

print("\n[4] **默认档必须是 `clear`**（策略文件没写 `erase=` 时的兜底）")
-- 兜底值的历史：v10 是 `gl16`（理由「一笔到位、不黑白闪」）⇒ **被真机证伪**：
--   `gl16` 在这块面板上**擦不掉旧墨**（"写白"＝别碰黑颗粒）⇒ 那一档是**空动作**
--   （账本实录那一笔是 `mode=0x80000020 wfm=32(GL16) flash=true nomerge=true`
--    —— 整屏、不带 PARTIAL，用户既没看到闪、旧字也没被清掉）。
-- ⇒ 2026-11-04 改成 `clear`：清得掉旧墨，**而且自己就把内容画上屏**（不用补画）。
policy_without_erase()
-- ⚠️ 必须用**整屏**请求：`clear` 是整屏波形（`full_only`），
--   区域请求会被守卫退回 `a2`（见场景 [11]）。
local fb4 = new_screen()
fresh_trace()
fb4:refreshFullImp(0, 0, UI_W, UI_H)   -- 基线未建立 ⇒ 要擦
s = new_submits()
check("兜底 ⇒ **只 1 笔**（clear 自己就画了内容）", #s == 1, #s .. " :: " .. dump(s))
check("兜底 ⇒ 那一笔是 **CLEAR**（不是 gl16/gc16）", #s == 1 and s[1].name == "CLEAR",
    #s .. " :: " .. dump(s))
check("兜底 ⇒ 那一笔不带 PARTIAL（真的能擦）",
    #s == 1 and bit.band(s[1].info, EINK.PARTIAL) == 0,
    #s > 0 and string.format("0x%x", s[1].info) or "-")

print("\n[5] 策略 `erase=none` ⇒ 只画不擦（对照档）")
policy("enabled=1\nerase=none\n")
-- 再制造一次「变白」
paint(fb, mx, my, 200, 200, 0)
fb:refreshUIImp(100, 100, 200, 200)
new_submits()
paint(fb, mx, my, 200, 200, 255)
fb:refreshUIImp(100, 100, 200, 200)
s = new_submits()
check("只提交 1 笔（不擦）", #s == 1, #s .. " :: " .. dump(s))
if #s == 1 then
    check("那 1 笔是 GL16", s[1].name == "GL16", s[1].name)
end

print("\n[6] 策略 `enabled=0` ⇒ 完全退回上游行为（不插 A2，flashui 就真是 GC16）")
policy("enabled=0\nerase=a2\n")
fb:refreshFlashUIImp(0, 0, UI_W, UI_H)
s = new_submits()
check("只提交 1 笔", #s == 1, #s .. " :: " .. dump(s))
if #s == 1 then
    check("那 1 笔是 GC16（= 上游的 flashui 原样转发）", s[1].name == "GC16", s[1].name)
end

print("\n[7] `enabled=1` 时，整屏 flashui 请求若「不需要擦」⇒ 只画、不闪")
policy("enabled=1\nerase=a2\n")
local fb2 = new_screen()
fresh_trace()
fb2:refreshFlashUIImp(0, 0, UI_W, UI_H)   -- 基线未建立 ⇒ 要擦
s = new_submits()
check("首次整屏 flashui ⇒ 擦 + 画（2 笔）", #s == 2, #s)
if #s == 2 then
    check("第 1 笔是 A2 且不带 PARTIAL",
        s[1].name == "A2" and bit.band(s[1].info, EINK.PARTIAL) == 0,
        string.format("%s info=0x%x", s[1].name, s[1].info))
end
fb2:refreshFlashUIImp(0, 0, UI_W, UI_H)   -- 内容没变 ⇒ 不该再擦
s = new_submits()
check("第二次整屏 flashui ⇒ 只画 1 笔（**不闪**）", #s == 1, #s)
if #s == 1 then
    check("那 1 笔是 GL16", s[1].name == "GL16", s[1].name)
end

print("\n[8] 擦除那一笔的区域 = 请求的区域（**不缩区域**）")
policy("enabled=1\nerase=a2\nerase_on=all\n")
local fb3 = new_screen()
fresh_trace()
-- 先画一块黑
local bx, by = mem_of(400, 400, 300)
paint(fb3, bx, by, 300, 300, 0)
fb3:refreshUIImp(400, 400, 300, 300)
new_submits()
-- 再把它变白 ⇒ 要擦
paint(fb3, bx, by, 300, 300, 255)
fb3:refreshUIImp(400, 400, 300, 300)
s = new_submits()
check("提交了 2 笔", #s == 2, #s)
if #s == 2 then
    -- UI (400,400,300,300) → 内存 (400, 1403-699, 300, 300) = (400, 704, 300, 300)
    check("A2 的区域就是请求的那块", s[1].x == 400 and s[1].y == 704
        and s[1].w == 300 and s[1].h == 300,
        string.format("%d,%d,%d,%d", s[1].x, s[1].y, s[1].w, s[1].h))
    check("GL16 的区域同上", s[2].x == 400 and s[2].y == 704
        and s[2].w == 300 and s[2].h == 300,
        string.format("%d,%d,%d,%d", s[2].x, s[2].y, s[2].w, s[2].h))
end

print("\n[9] 擦除波形可**实时切换**（策略文件 `erase=a2|gc16|gl16`）")
-- 每种都要走一遍「面板有黑、缓冲变白」⇒ 只有「能画的波形」才允许一笔到位。
policy("enabled=1\nerase=gc16\nerase_on=all\n")
s = erase_combo()
check("erase=gc16 ⇒ 擦 + 画两笔", #s == 2, #s .. " :: " .. dump(s))
check("erase=gc16 ⇒ 擦那一笔是 GC16", #s == 2 and s[1].name == "GC16",
    #s .. " :: " .. dump(s))
check("erase=gc16 ⇒ 擦那一笔不带 PARTIAL",
    #s == 2 and bit.band(s[1].info, EINK.PARTIAL) == 0,
    #s > 0 and string.format("0x%x", s[1].info) or "-")
policy("enabled=1\nerase=gl16\nerase_on=all\n")
s = erase_combo()
-- ⚠️ 核心回归：擦笔读的就是当前缓冲 ⇒ 擦完 = 画完 ⇒ **多一笔就是把同一块刷两遍**。
--    真机账本 S#38/S#39 就是这么来的，用户观感「内容出来了又闪白一下」。
check("erase=gl16 ⇒ **只提交 1 笔**（擦笔即画笔，不许重复刷新）", #s == 1,
    #s .. " :: " .. dump(s))
check("erase=gl16 ⇒ 那一笔是 GL16", #s == 1 and s[1].name == "GL16",
    #s .. " :: " .. dump(s))
check("erase=gl16 ⇒ 那一笔**不带 PARTIAL**（真的能擦）",
    #s == 1 and bit.band(s[1].info, EINK.PARTIAL) == 0,
    #s > 0 and string.format("0x%x", s[1].info) or "-")
check("erase=gl16 ⇒ 那一笔带 NO_MERGE（独立帧，不许被合并丢掉）",
    #s == 1 and bit.band(s[1].info, EINK.NO_MERGE) ~= 0,
    #s > 0 and string.format("0x%x", s[1].info) or "-")
policy("enabled=1\nerase=a2\nerase_on=all\n")
s = erase_combo()
check("erase=a2 ⇒ 仍是擦 + 画两笔（A2 不写灰度）", #s == 2, #s .. " :: " .. dump(s))

print("\n[10] 生产默认 `erase_on=full`：**闪的次数 = 上游升格的次数**")
-- 背景（2026-11-01 真机）：v10.1 的判据「区域内任一点变白就擦」在**整屏 partial**
--   上必然命中 ⇒ 每翻一页都擦 ⇒ 每页整屏白闪。用户投诉「翻页/开关对话框都闪白」。
--   ⇒ 现在把「值不值得闪」交回上游语义：
--     翻页 = `partial`（`readerpaging.lua` 的 `setDirty(dialog, "partial")`）⇒ 不擦
--     菜单 = `flashui`  ⇒ 不擦
--     升格 = `full`（`uimanager.lua:1163-1172`，每 N 页一次）⇒ 擦，且只擦一次
local function whiten_then(screen, refresh_fn)
    -- 面板上先有黑，再把同一块变白 ⇒ 「有旧墨该擦」的条件成立
    local mx2, my2 = mem_of(200, 200, 150)
    paint(screen, mx2, my2, 150, 150, 0)
    screen:refreshFullImp(0, 0, UI_W, UI_H)      -- 整屏落一次 ⇒ 基线可信
    new_submits()
    paint(screen, mx2, my2, 150, 150, 255)
    refresh_fn(screen)
    return new_submits()
end
policy("enabled=1\nerase=gl16\nerase_on=full\n")
s = whiten_then(new_screen(), function(x) x:refreshPartialImp(200, 200, 150, 150) end)
check("partial（翻页）⇒ **不擦**：只 1 笔 GL16 带 PARTIAL",
    #s == 1 and s[1].name == "GL16" and bit.band(s[1].info, EINK.PARTIAL) ~= 0,
    #s .. " :: " .. dump(s))
s = whiten_then(new_screen(), function(x) x:refreshUIImp(200, 200, 150, 150) end)
check("ui（局部）⇒ **不擦**：只 1 笔 GL16 带 PARTIAL",
    #s == 1 and s[1].name == "GL16" and bit.band(s[1].info, EINK.PARTIAL) ~= 0,
    #s .. " :: " .. dump(s))
s = whiten_then(new_screen(), function(x) x:refreshFlashUIImp(200, 200, 150, 150) end)
check("flashui（菜单/对话框）⇒ **不擦**：只 1 笔 GL16 带 PARTIAL",
    #s == 1 and s[1].name == "GL16" and bit.band(s[1].info, EINK.PARTIAL) ~= 0,
    #s .. " :: " .. dump(s))
s = whiten_then(new_screen(), function(x) x:refreshFullImp(200, 200, 150, 150) end)
check("full（升格，每 N 页一次）⇒ **擦**：1 笔 GL16 **不带 PARTIAL**",
    #s == 1 and s[1].name == "GL16" and bit.band(s[1].info, EINK.PARTIAL) == 0,
    #s .. " :: " .. dump(s))
policy("enabled=1\nerase=gl16\nerase_on=none\n")
s = whiten_then(new_screen(), function(x) x:refreshFullImp(200, 200, 150, 150) end)
check("erase_on=none ⇒ 连 full 也不擦（对照档）",
    #s == 1 and bit.band(s[1].info, EINK.PARTIAL) ~= 0, #s .. " :: " .. dump(s))
policy("enabled=1\nerase=none\n")
s = whiten_then(new_screen(), function(x) x:refreshFullImp(200, 200, 150, 150) end)
check("erase=none ⇒ 优先级最高，full 也不擦",
    #s == 1 and bit.band(s[1].info, EINK.PARTIAL) ~= 0, #s .. " :: " .. dump(s))

print("\n[11] `erase=clear`（2026-11-04 真机验证通过，现为默认档）")
-- CLEAR（EINK_CLEAR_MODE=0x88）：清得掉旧墨，**而且自己就把目标图像画上屏**
--   （用户观感：「像 PPT 换页的溶解特效」）⇒ `paints = true` ⇒ **不补画**。
--   ⚠️ 它大概率**忽略区域参数**（整块清白）⇒ 区域请求必须退回 a2，
--   否则「面板被整块清白、又不补画」⇒ 整屏变空白。
policy("enabled=1\nerase=clear\nerase_on=full\n")
s = whiten_then(new_screen(), function(x) x:refreshFullImp(0, 0, UI_W, UI_H) end)
check("整屏 ⇒ **只 1 笔**（CLEAR 自己就画了内容，不补画）", #s == 1, #s .. " :: " .. dump(s))
check("整屏 ⇒ 那一笔是 **CLEAR**（不是 GC16）", #s == 1 and s[1].name == "CLEAR",
    #s .. " :: " .. dump(s))
check("整屏 ⇒ 那一笔不带 PARTIAL（真的能擦）",
    #s == 1 and bit.band(s[1].info, EINK.PARTIAL) == 0,
    #s > 0 and string.format("0x%x", s[1].info) or "-")
policy("enabled=1\nerase=clear\nerase_on=all\n")
s = erase_combo()                     -- 区域请求（150×150）
check("区域请求 ⇒ 自动退回 **a2**（不能把整屏清白）",
    #s == 2 and s[1].name == "A2", #s .. " :: " .. dump(s))

print("\n[12] `erase=gc16`（对照档）：**仍要补画**那一笔 GL16")
-- GC16 的探针结论是「只动墨、不写灰度」⇒ 补画那笔必须留着。
--   （CLEAR 反而不用补：它自己就画目标。）
policy("enabled=1\nerase=gc16\nerase_on=full\n")
s = whiten_then(new_screen(), function(x) x:refreshFullImp(0, 0, UI_W, UI_H) end)
check("gc16 ⇒ 擦 + 画两笔", #s == 2, #s .. " :: " .. dump(s))
check("gc16 ⇒ 擦那一笔是 GC16", #s == 2 and s[1].name == "GC16", #s .. " :: " .. dump(s))
check("gc16 ⇒ 补画那一笔是 GL16", #s == 2 and s[2].name == "GL16", #s .. " :: " .. dump(s))

print("\n[13] 锁屏守卫：屏幕还锁着时，落屏触摸**不算「用户回来」**")
-- 为什么要这个测试：2026-11-05 真机**连着栽了两次** ——
--   ① 守卫根本没写：输入钩子把锁屏期间的触摸当成「用户回来」
--      ⇒ 锁屏期间**多计 2.5 分钟**（12:49:29 锁屏 ⇒ Suspend ⇒ 同秒触摸 ⇒ Resume
--      ⇒ 12:52:17 空闲判定才停，success_count 17 → 22）；
--   ② 守卫写了，但把框架 `_window_stack` 里的**窗口记录** `{x=,y=,widget=}`
--      当成 widget 比 ⇒ 永远不相等 ⇒ **守卫等于没写**
--      （13:40 真机复验**又**触发了一次 Suspend → Resume）。
-- ⇒ 这里把「锁屏 widget 在不在窗口栈上」这条判据 + 输入钩子的接线**一起**锁死。
--
-- 沙箱：端口文件（device-r7s.lua）**原文**加载，只换三样 ——
--   ① 路径（/proc/uptime、/tmp/r7s_last_activity）→ 临时目录；
--   ② KOReader 侧模块（logger / uimanager / event / generic device / linux_fb_h）→ 桩件；
--   ③ 在 `return Device` **之前**插一行，把三个 local 函数导出到 `_G.__r7s_test`
--      （局部变量在 chunk 末尾仍在作用域内 ⇒ 导出的是**同一个函数**，不是副本）。

local PORT2 = os.getenv("R7S_TEST_DEVICE_PORT") or "build/r7s/koreader-port/device-r7s.lua"

local LOG = {}
local function slog(tag)
    return function(...)
        local t = {}
        for i = 1, select("#", ...) do t[i] = tostring((select(i, ...))) end
        LOG[#LOG + 1] = tag .. table.concat(t, " ")
    end
end
package.loaded["logger"] = { info = slog(""), warn = slog("WARN "), dbg = function() end }

local BROADCAST = {}
package.loaded["ui/uimanager"] = {
    broadcastEvent = function(_, ev) BROADCAST[#BROADCAST + 1] = ev.name end,
}
package.loaded["ui/event"] = { new = function(_, name) return { name = name } end }
package.loaded["device/generic/device"] = {
    extend = function(_, t) t.extend = function(_, t2) return t2 end; return t end,
}
-- 2026-11-11：端口把 `touch_filter` 变成**加载期硬依赖**（`device-r7s.lua` 顶层 require；
-- 缺它=整块屏不可点）⇒ 桩件不补上，这份单测**连加载都过不去**（实测：11-11 装机后
-- 没人跑它，它一直红着）。这里用**真件**（纯逻辑、零依赖）当桩 ⇒ 桩不会与真件漂移。
package.path = "build/r7s/koreader-port/?.lua;" .. package.path
package.loaded["device/r7s/touch_filter"] = require("r7s-touch-filter")
-- 2026-11-12：端口改成按 `/proc/bus/input/devices` 的 `Name=` **反查**输入节点
-- （不再写死 event3/0/2）⇒ 加载期多一个依赖。Mac 上没有那个文件 ⇒ detect() 返 nil
-- ⇒ 端口走「反查失败 ⇒ 用写死路径」那条分支（**这是要被测到的降级路径**）。
-- 用**真件**当桩 ⇒ 桩不会与真件漂移；反查逻辑本身锁在 tools/r7s_input_dev_test.lua。
package.loaded["device/r7s/input_dev"] = require("r7s-input-dev")
-- 端口在**加载期**只用到 `C.FB_ROTATE_CW` 这一个 C 符号（`ffi/linux_fb_h` 的 cdef）。
-- ⚠️ KOReader 的真身 `build/r7s/dist/koreader/ffi/linux_fb_h.lua` 在 `dist/` 里、**不入库**
-- ⇒ 这里自己 cdef 一份（值相同：1）。端口若新增 C 符号，这个测试会**当场报错** ⇒ 补进来即可。
ffi.cdef[[ static const unsigned FB_ROTATE_CW = 1; ]]
package.loaded["ffi/linux_fb_h"] = true

local src2 = io.open(PORT2, "r"):read("*a")
src2 = src2:gsub("/proc/uptime", TMP .. "/uptime")
src2 = src2:gsub("/tmp/r7s_last_activity", TMP .. "/r7s_last_activity")
src2 = src2:gsub("/user/r7s_idle_seconds", TMP .. "/r7s_idle_seconds")
src2 = src2:gsub("/user/r7s_lock_style", TMP .. "/r7s_lock_style")
src2 = src2:gsub("/user/r7s_auto_lock", TMP .. "/r7s_auto_lock")
local retpos = assert(src2:find("return Device", 1, true), "端口里找不到 return Device")
src2 = src2:sub(1, retpos - 1)
    .. "_G.__r7s_test = { lock_is_up = r7s_lock_is_up, stamp = r7sActivityStamp,"
    .. " set_present = r7s_set_user_present, device = Device }\n"
    .. src2:sub(retpos)

local chunk2, lerr2 = load(src2, "@port-device")
if not chunk2 then
    print("端口（device-r7s）加载失败: " .. tostring(lerr2)); os.exit(1)
end
local ok2, err2 = pcall(chunk2)
if not ok2 then
    print("端口（device-r7s）运行失败: " .. tostring(err2)); os.exit(1)
end
local T = _G.__r7s_test
if not T then
    print("端口（device-r7s）没有导出测试接口"); os.exit(1)
end

local W = { id = "lock-widget" }
-- 框架的真形状：`_window_stack` 里放的是**窗口记录** `{x=,y=,widget=}`（uimanager.lua:167）
local function uimgr_record() return { _window_stack = { { x = 0, y = 0, widget = W } } } end
local function uimgr_flat()  return { _window_stack = { W } } end
local function uimgr_empty() return { _window_stack = {} } end
local function dev(lock, uimgr) return { r7s_lock = lock, r7s_uimgr = uimgr } end

check("栈里是**窗口记录** `{x,y,widget}` ⇒ 认得出锁屏",
    T.lock_is_up({ device = dev(W, uimgr_record()) }) == true)
check("栈里直接放 widget（另一种形状）⇒ 也认得出",
    T.lock_is_up({ device = dev(W, uimgr_flat()) }) == true)
check("栈里没有锁屏 widget ⇒ 不算锁着",
    T.lock_is_up({ device = dev(W, uimgr_empty()) }) == false)
check("没有锁屏 widget（`r7s_lock` 为 nil）⇒ 不算锁着",
    T.lock_is_up({ device = dev(nil, uimgr_record()) }) == false)
check("拿不到窗口栈 ⇒ **保守当锁着**（宁可停报）",
    T.lock_is_up({ device = dev(W, {}) }) == true)

-- 端到端：输入钩子 → 「用户回来」广播
local function reset_away()
    BROADCAST = {}
    T.set_present(false)      -- ⇒ 先翻成「离开」（广播 Suspend）
    BROADCAST = {}            -- 清掉，只看后面这条
end

reset_away()
T.stamp({ device = dev(W, uimgr_record()) }, { type = 3, code = 53 })
check("锁屏时来一次触摸 ⇒ **不广播 Resume**（真 bug 的正面判据）",
    #BROADCAST == 0, table.concat(BROADCAST, ","))

reset_away()
T.stamp({ device = dev(nil, uimgr_record()) }, { type = 3, code = 53 })
check("没锁屏时来一次触摸 ⇒ 广播 Resume（正常唤醒）",
    #BROADCAST == 1 and BROADCAST[1] == "Resume", table.concat(BROADCAST, ","))

reset_away()
T.stamp({ device = dev(W, uimgr_record()) }, { type = 1, code = 116 })
check("锁屏时按电源键 ⇒ 不广播 Resume（电源键本来就不算「回来」）",
    #BROADCAST == 0, table.concat(BROADCAST, ","))

print("\n[14] 空闲停报阈值：**持久化**（跨重启有效）+ 非法值拒绝 + 「只读一次」不反复动坏卡")
-- 为什么要这个测试：2026-11-05 用户要「书开着没人看也计时长」这条防护**跨重启有效**。
--   原实现把阈值放在 `/tmp/r7s_idle_seconds` ⇒ `/tmp` 是 tmpfs ⇒ **重启即清**
--   ⇒ 阈值一丢，空闲判定静默失效（`threshold == 0` ⇒ 永不上报 Suspend ⇒ 照旧计时长）。
--   现落 **`/user/r7s_idle_seconds`**（普通文件 ⇒ KOReader 不会重写它 ⇒ 跨重启保留）。
--
-- 三条要锁死的判据：
--   ① **读**：缺/空/非法/越界 ⇒ 一律 0（= 关闭，保守）；合法 ⇒ 原值；
--   ② **写**：setter 落盘 + 更新内存 ⇒ **下一个 tick 就生效**（不用重启 KOReader）；
--      非法值**拒绝且不碰盘**（半截数字比旧值更糟）；
--   ③ **只读一次**：tick 里**不能**再出现 `io.open` —— 那张是正在变坏的 SD 卡，
--      每分钟读一次 = 每分钟一次 RTO 风险（端口自己的注释：一次 open 可能 ≈1 s）。

local IDLE_FILE = TMP .. "/r7s_idle_seconds"

local function write_file(path, content)
    local f = io.open(path, "w")
    if f then f:write(content); f:close() end
end

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

--- 独立加载一份端口 ⇒ 得到**独立的模块级缓存**
--- （`r7s_idle_threshold` 是 chunk 里的 local ⇒ 每次加载都是干净的）
--- ⇒ 可以反复测「不同文件内容」的读路径，也用它模拟「重启」。
local function fresh_port(tag)
    local src = io.open(PORT2, "r"):read("*a")
    src = src:gsub("/proc/uptime", TMP .. "/uptime")
    src = src:gsub("/tmp/r7s_last_activity", TMP .. "/r7s_last_activity")
    src = src:gsub("/user/r7s_idle_seconds", TMP .. "/r7s_idle_seconds")
    src = src:gsub("/user/r7s_lock_style", TMP .. "/r7s_lock_style")
    src = src:gsub("/user/r7s_auto_lock", TMP .. "/r7s_auto_lock")
    -- ⚠️ 端口自己的日志（`POWER_LOG_FILE` = `/tmp/ko_r7s.log`）**必须重定向**：
    --   否则这份单测会往**这台 Mac 的真 /tmp** 里写日志（污染 + 不可断言）。
    src = src:gsub("/tmp/ko_r7s.log", TMP .. "/ko_r7s.log")
    local rp = assert(src:find("return Device", 1, true), "端口里找不到 return Device")
    src = src:sub(1, rp - 1)
        .. "_G.__r7s_test = { device = Device, resumed_lock = r7s_suspend_resumed_lock }\n"
        .. src:sub(rp)
    local chunk, lerr = load(src, "@port-device-" .. tag)
    if not chunk then
        print("端口（device-r7s fresh）加载失败: " .. tostring(lerr)); os.exit(1)
    end
    local ok, err = pcall(chunk)
    if not ok then
        print("端口（device-r7s fresh）运行失败: " .. tostring(err)); os.exit(1)
    end
    -- ⚠️ 返回**两个**值：第一个是 Device 类（老调用方只用它），
    --   第二个是测试接口表（新测试要拿里面的 `resumed_lock`）。
    return _G.__r7s_test.device, _G.__r7s_test
end

--- ① 读路径：每次用一份**全新**的端口（缓存是空的）
local function check_read(name, content, expected)
    if content == nil then os.remove(IDLE_FILE) else write_file(IDLE_FILE, content) end
    local dev = fresh_port("read")
    local ok, v = pcall(function() return dev:r7s_idle_threshold() end)
    if not ok then
        failures = failures + 1
        print(string.format("  FAIL %s  -- 读取抛错: %s", name, tostring(v)))
        return
    end
    check(name, v == expected, "读出 " .. tostring(v) .. "，期望 " .. tostring(expected))
end

check_read("缺文件 ⇒ 阈值 0（关闭）", nil, 0)
check_read("空文件 ⇒ 阈值 0", "", 0)
check_read("非数字 ⇒ 阈值 0", "abc\n", 0)
check_read("负数 ⇒ 阈值 0", "-5\n", 0)
check_read("越界（>86400）⇒ 阈值 0", "999999\n", 0)
check_read("合法 300 ⇒ 读出 300", "300\n", 300)
check_read("带空白/换行 ⇒ 仍读出 120", "  120  \n", 120)

-- ② 写路径：setter 落盘 + 更新内存 ⇒ 立即生效
os.remove(IDLE_FILE)
local devw = fresh_port("write")
local wok, wres = devw:r7s_set_idle_threshold(300)
check("setter(300) ⇒ 成功", wok == true, tostring(wres))
check("setter(300) ⇒ 内存立刻是 300（不用等 tick）",
    devw:r7s_idle_threshold() == 300, devw:r7s_idle_threshold())
check("setter(300) ⇒ 文件内容 = \"300\\n\"", read_file(IDLE_FILE) == "300\n", read_file(IDLE_FILE))
check("setter 成功 ⇒ 没有残留 .tmp（原子替换生效）",
    read_file(IDLE_FILE .. ".tmp") == nil)

-- ③ 非法值：拒绝**且不碰盘**（半截数字比旧值更糟）
local iok1 = devw:r7s_set_idle_threshold(-1)
check("setter(-1) ⇒ 拒绝", iok1 == false)
check("setter(-1) ⇒ **文件没被改**", read_file(IDLE_FILE) == "300\n", read_file(IDLE_FILE))
local iok2 = devw:r7s_set_idle_threshold(999999)
check("setter(999999) ⇒ 拒绝", iok2 == false)
local iok3 = devw:r7s_set_idle_threshold("abc")
check("setter(\"abc\") ⇒ 拒绝", iok3 == false)
check("非法调用后内存仍是 300", devw:r7s_idle_threshold() == 300, devw:r7s_idle_threshold())
check("非法调用后文件仍是 300", read_file(IDLE_FILE) == "300\n", read_file(IDLE_FILE))

-- 小数 ⇒ 向下取整（写盘的是整数）
local fok, fres = devw:r7s_set_idle_threshold(90.9)
check("setter(90.9) ⇒ 取整成 90", fok == true and fres == 90, tostring(fres))
check("setter(90.9) ⇒ 文件内容 = \"90\\n\"", read_file(IDLE_FILE) == "90\n", read_file(IDLE_FILE))

-- ④ 「跨重启」语义：**重新加载**端口 = 一次重启（模块级缓存是空的）
write_file(IDLE_FILE, "600\n")
check("外部直接改文件 ⇒ 运行中**不**立刻变（只读一次 ⇒ 需重启 KOReader）",
    devw:r7s_idle_threshold() == 90, devw:r7s_idle_threshold())
local devr = fresh_port("restart")
check("重启（重新加载端口）后 ⇒ 读到外部写的 600（跨重启保留）",
    devr:r7s_idle_threshold() == 600, devr:r7s_idle_threshold())

-- ⑤ 结构性断言：tick 里**不能**再出现 `io.open`（每分钟不再动那张坏卡）
local src_all = io.open(PORT2, "r"):read("*a")
local w0 = assert(src_all:find("function Device:r7s_idle_watch_start", 1, true),
    "找不到 r7s_idle_watch_start")
local w1 = assert(src_all:find("\nend\n", w0, true), "找不到 r7s_idle_watch_start 的结尾")
local watch_body = src_all:sub(w0, w1)
check("tick 里**没有** io.open（每分钟不再动坏卡）",
    watch_body:find("io.open", 1, true) == nil)
check("tick 用的是内存值 r7s_idle_threshold",
    watch_body:find("r7s_idle_threshold", 1, true) ~= nil)
check("阈值文件在 /user（跨重启有效），不是 /tmp（tmpfs 重启即失）",
    src_all:find('R7S_IDLE_FILE = "/user/r7s_idle_seconds"', 1, true) ~= nil)

print("\n[15] 锁屏画面：K 图案 vs 框架屏保（两条路并存，`/user/r7s_lock_style` 选）")
-- 为什么要这个测试：2026-11-05 用户问「K 锁屏能不能不要、换成框架的 screensaver
--   （上次的设计就是这样）」⇒ 决策：**两条路并存**（K 的代码**一行不删**），
--   用一个持久开关选 ⇒ 随时切回去对比效果。
-- 判据：① 读：缺/空/非法 ⇒ **"framework"**（**2026-11-15 用户拍板**：「不要 K 锁屏，
--        要默认按 KOReader 的锁屏处理」⇒ 缺省走框架屏保；**这条断言在 11-15 之后
--        一直红着**，因为断言还停在 11-05 的 "k"）；合法 ⇒ 原值；
--        ② 写：setter 落盘 + 更新缓存 ⇒ **下一个上锁就生效**；非法值拒绝**且不碰盘**；
--        ③ 结构性：端口里真的有框架那条分支；`supportsScreensaver()` 现在是 true
--           （⇒ 框架的「Sleep screen」配置菜单会出现 ⇒ 能换封面/随机图/阅读进度）。

local LOCK_FILE = TMP .. "/r7s_lock_style"

local function check_lock_read(name, content, expected)
    if content == nil then os.remove(LOCK_FILE) else write_file(LOCK_FILE, content) end
    local dev = fresh_port("lock")
    local ok, v = pcall(function() return dev:r7s_lock_style() end)
    if not ok then
        failures = failures + 1
        print(string.format("  FAIL %s  -- 读取抛错: %s", name, tostring(v)))
        return
    end
    check(name, v == expected, "读出 " .. tostring(v) .. "，期望 " .. tostring(expected))
end

check_lock_read("缺文件 ⇒ 样式 framework（11-15 用户拍板：默认按 KOReader 锁屏）", nil, "framework")
check_lock_read("空文件 ⇒ framework", "", "framework")
check_lock_read("非法值 ⇒ framework", "abc\n", "framework")
check_lock_read("合法 framework ⇒ framework", "framework\n", "framework")
check_lock_read("合法 k ⇒ k", "k\n", "k")

-- 写路径
os.remove(LOCK_FILE)
local devl = fresh_port("lockw")
local lok, lres = devl:r7s_set_lock_style("framework")
check("setter(framework) ⇒ 成功", lok == true, tostring(lres))
check("setter(framework) ⇒ 缓存立刻是 framework（下一个上锁生效）",
    devl:r7s_lock_style() == "framework", devl:r7s_lock_style())
check("setter(framework) ⇒ 文件内容 = \"framework\\n\"",
    read_file(LOCK_FILE) == "framework\n", read_file(LOCK_FILE))
check("setter 成功 ⇒ 没有残留 .tmp（原子替换生效）",
    read_file(LOCK_FILE .. ".tmp") == nil)
local lok2 = devl:r7s_set_lock_style("xyz")
check("setter(xyz) ⇒ 拒绝", lok2 == false)
check("setter(xyz) ⇒ **文件没被改**", read_file(LOCK_FILE) == "framework\n", read_file(LOCK_FILE))
check("setter(xyz) ⇒ 缓存仍是 framework", devl:r7s_lock_style() == "framework")

-- 结构性断言
check("supportsScreensaver() 现在是 true（框架的「Sleep screen」菜单会出现）",
    devl:supportsScreensaver() == true)
local src_lock = io.open(PORT2, "r"):read("*a")
check("端口里有框架屏保分支（Screensaver:setup()+show()）",
    src_lock:find("Screensaver:setup()", 1, true) ~= nil
    and src_lock:find("Screensaver:show()", 1, true) ~= nil)
check("**K 那条路的代码还在**（没删，可随时切回去）",
    src_lock:find('require("device/r7s/screensaver")', 1, true) ~= nil)
check("框架路径也记了「上了锁的 widget」（I14 守卫靠它）",
    src_lock:find("screensaver_lock_widget or sv.screensaver_widget", 1, true) ~= nil)

print("\n[16] 「离开时自动上锁」开关（**默认关** ⇒ 现有行为一点不变）")
-- 为什么要这个测试：2026-11-05 用户拍板「加『离开时自动上锁』开关，**默认关**」。
--   ⚠ **框架给不了这个功能**：`Screensaver:show()` 只在电源键/poweroff/reboot 时被调
--     ⇒ KOReader **没有空闲定时器** ⇒ 「闲 N 分钟自动锁」只能**我们自己**接
--     （空闲 tick 里判「离开」的同一刻调 `Device:lock_screen()`）。
-- 判据：① 读：缺/空/非法 ⇒ **off**（默认关！）；合法 "on" ⇒ "on"；
--        ② 写：setter 落盘 + 更新缓存；非法值拒绝**且不碰盘**；
--        ③ 结构性：空闲 tick 里真的有「自动上锁」那一步，且它被开关**包着**。

local AUTO_FILE = TMP .. "/r7s_auto_lock"

local function check_auto_read(name, content, expected)
    if content == nil then os.remove(AUTO_FILE) else write_file(AUTO_FILE, content) end
    local dev = fresh_port("auto")
    local ok, v = pcall(function() return dev:r7s_auto_lock() end)
    if not ok then
        failures = failures + 1
        print(string.format("  FAIL %s  -- 读取抛错: %s", name, tostring(v)))
        return
    end
    check(name, v == expected, "读出 " .. tostring(v) .. "，期望 " .. tostring(expected))
end

check_auto_read("缺文件 ⇒ **off**（默认关，行为不变）", nil, "off")
check_auto_read("空文件 ⇒ off", "", "off")
check_auto_read("非法值 ⇒ off", "yes\n", "off")
check_auto_read("合法 on ⇒ on", "on\n", "on")

os.remove(AUTO_FILE)
local deva = fresh_port("autow")
local aok, ares = deva:r7s_set_auto_lock("on")
check("setter(on) ⇒ 成功", aok == true, tostring(ares))
check("setter(on) ⇒ 缓存立刻是 on（下一个空闲判定生效）",
    deva:r7s_auto_lock() == "on", deva:r7s_auto_lock())
check("setter(on) ⇒ 文件内容 = \"on\\n\"", read_file(AUTO_FILE) == "on\n", read_file(AUTO_FILE))
check("setter 成功 ⇒ 没有残留 .tmp", read_file(AUTO_FILE .. ".tmp") == nil)
local aok2 = deva:r7s_set_auto_lock("maybe")
check("setter(maybe) ⇒ 拒绝", aok2 == false)
check("setter(maybe) ⇒ **文件没被改**", read_file(AUTO_FILE) == "on\n", read_file(AUTO_FILE))
check("setter(maybe) ⇒ 缓存仍是 on", deva:r7s_auto_lock() == "on")

-- 结构性：空闲 tick 里那一步
-- ⚠️ 2026-11-25 订正：实现已改成 `self:lock_screen({ from = "空闲自动上锁" })`
--   （2026-11-22 起 `lock_screen()` 三个调用方都带 `from=` 来源标记 ⇒ 日志能一眼
--   分辨「电源键 / 挂起恢复 / 空闲自动」）⇒ 断言也跟着升级成**带来源标记**的形状。
local src_auto = io.open(PORT2, "r"):read("*a")
check("空闲 tick 里调了 `lock_screen()`（自动上锁，且**带 from 来源标记**）",
    src_auto:find('self:lock_screen({ from = "空闲自动上锁" })', 1, true) ~= nil)
check("自动上锁那一步被开关**包着**（`if auto then`）",
    src_auto:find("if auto then", 1, true) ~= nil)
check("判「离开」时仍先广播 Suspend（停报不依赖上锁）",
    src_auto:find("r7s_set_user_present(false)", 1, true) ~= nil)

-- ==================================================================== [17]
print("\n[17] 关机提示屏：**整屏 CLEAR**，且**不手工调 refreshFullImp**")
-- 为什么要这个测试：2026-11-06 用户实测**证伪**了上一版「补一笔整屏擦除」的写法，
--   逐笔账本（`/user/ko_submit.log`，2026-11-06 16:30:57 一次长按）对齐如下：
--   ① 阶段1 的上游帧 `S#5 ... wfmname=GL16` ⇒ **GL16 只写黑、不写白**
--      ⇒ 关机屏的**白底根本没落屏** ⇒ 锁屏封面原样留着
--      （用户原话：「闪黑了下，展示的还是书籍封面图片」）。
--   ② 手工 `fb:refreshFullImp(0,0,bb.stride,bb.h)` 用的是**物理尺寸**当**逻辑坐标**
--      ⇒ 被 `bb:getBoundedRect()` 夹成 1404×1404 ⇒ 端口 `full_only` 护栏判「非整屏」
--      ⇒ 擦除配方退回 **A2**（这块面板擦不掉黑）⇒ 只剩一次闪黑
--      （实录 `S#6 ... xywh=0,0,1404,1404 wfmname=A2`）。
--   ③ 终态 `S#8` 之所以是干净的 **CLEAR**，是**蹭了**②的副作用：
--      它的区域不是全屏 ⇒ 没把 `_r7s_base_ready` 复位 ⇒ 端口
--      「基线不可信 ⇒ 无条件擦」那条分支被触发。
-- ⇒ 正确写法：**不碰 fb 的坐标**，只把 `_r7s_base_ready` 打成 false（显式要求擦），
--   让**上游**去构造整屏 region（`Screen:getWidth()×getHeight()` = 1404×1872
--   ⇒ 变换后正好是物理全屏 1872×1404 ⇒ `full_only` 护栏放行 ⇒ 提交 CLEAR 0x88）。

local SD_ORDER = {}
local SD_FB = { _r7s_base_ready = true }
function SD_FB:refreshFullImp(x, y, w, h)
    SD_ORDER[#SD_ORDER + 1] = string.format("refreshFullImp(%s,%s,%s,%s)",
        tostring(x), tostring(y), tostring(w), tostring(h))
end
local SD_UIMGR = {}
function SD_UIMGR:show(w, t) SD_ORDER[#SD_ORDER + 1] = "show:" .. tostring(t) end
function SD_UIMGR:setDirty(w, t) SD_ORDER[#SD_ORDER + 1] = "setDirty:" .. tostring(t) end
function SD_UIMGR:forceRePaint()
    SD_ORDER[#SD_ORDER + 1] =
        "forceRePaint(base_ready=" .. tostring(SD_FB._r7s_base_ready) .. ")"
end

local sd_mock = {
    r7s_uimgr = SD_UIMGR,
    screen = SD_FB,
    r7s_shutdown = { setFinalState = function() end },
    r7s_set_trace_tag = function() end,
}
-- 显式要求擦的那一步用**端口的真函数**（别用副本 ⇒ 测的就是真代码）
sd_mock.r7s_force_erase_next_refresh = T.device.r7s_force_erase_next_refresh

local sd_ok, sd_err = pcall(function() T.device.r7s_show_shutdown_screen(sd_mock) end)
check("阶段1 不抛错", sd_ok, tostring(sd_err))
check("先 `show(widget, \"full\")`（走**上游**整屏路径）",
    SD_ORDER[1] == "show:full", table.concat(SD_ORDER, " | "))
check("forceRePaint 之前**基线已被打成不可信** ⇒ 这一笔必然擦",
    SD_ORDER[2] == "forceRePaint(base_ready=false)", table.concat(SD_ORDER, " | "))
local sd_manual = false
for _, o in ipairs(SD_ORDER) do
    if o:match("^refreshFullImp") then sd_manual = true end
end
check("**没有**手工调 `refreshFullImp`（坐标会被夹成非整屏 ⇒ 退化成 A2）",
    not sd_manual, table.concat(SD_ORDER, " | "))

-- 结构性：终态那一笔也必须显式要求擦（否则「正在关机…」与「已关机」叠字）
local src_sd = io.open(PORT2, "r"):read("*a")
local sd_fpos = assert(src_sd:find("setFinalState()", 1, true), "找不到 setFinalState")
local sd_seg = src_sd:sub(sd_fpos, sd_fpos + 1600)
local sd_epos = sd_seg:find("r7s_force_erase_next_refresh", 1, true)
local sd_dpos = sd_seg:find('uimgr:setDirty(self.r7s_shutdown, "full")', 1, true)
check("终态那一笔**显式要求擦**", sd_epos ~= nil)
check("终态那一笔仍然走**上游整屏路径**（setDirty \"full\"）", sd_dpos ~= nil)
check("显式要求擦**排在** setDirty **之前**（否则那一笔已经刷出去了）",
    sd_epos ~= nil and sd_dpos ~= nil and sd_epos < sd_dpos,
    string.format("erase@%s setDirty@%s", tostring(sd_epos), tostring(sd_dpos)))

-- 结构性：**代码**里不再有手工整屏提交（注释里可以写「不要再手工调」）
local sd_code = ""
for line in src_sd:gmatch("[^\n]+") do
    if not line:match("^%s*%-%-") then sd_code = sd_code .. line .. "\n" end
end
check("**代码**里不再有手工 `refreshFullImp(` 调用",
    sd_code:find("refreshFullImp(", 1, true) == nil)

print("\n[18] 关机屏 widget：**modal = true**（否则锁屏状态下它被压到栈底 ⇒ 根本不画）")
-- 为什么要这个测试：2026-11-06 17:15 用户实测「长按关机过程中一直是锁屏界面」。
--   真机账本显示关机屏**确实进了窗口栈**（`P#10 ... stack=3`）、面板也确实刷了
--   两笔**整屏 CLEAR**（`wfmname=CLEAR`，判据全过）—— 但屏上还是锁屏封面。
--   根因在上游的**压栈规则**（`UIManager:show()`，uimanager.lua:167~186）：
--     · `modal` 的新窗口 ⇒ 压到**栈顶**；
--     · 非 modal 的新窗口 ⇒ 插到**已开着的 modal 窗口下面**。
--   锁屏 widget（`r7s-screensaver.lua`）**是 modal** ⇒ 非 modal 的关机屏
--   在「已锁屏」时会被压到栈底 ⇒ `_repaint` 找「最上面的 covers_fullscreen」
--   找到的是屏保 ⇒ **关机屏压根不会被画**。
--   ⇒ 关机屏 widget 必须 `modal = true`（与屏保持一致）。

local SHUTDOWN_SRC = os.getenv("R7S_TEST_SHUTDOWN_SRC")
    or "build/r7s/koreader-port/r7s-shutdown.lua"
local ssd = io.open(SHUTDOWN_SRC, "r")
if not ssd then
    print(string.format("  FAIL 找不到关机屏 widget 源文件：%s", SHUTDOWN_SRC))
    failures = failures + 1
else
    local ssrc = ssd:read("*a")
    ssd:close()
    check("关机屏 widget `covers_fullscreen = true`（盖满整屏）",
        ssrc:find("covers_fullscreen = true", 1, true) ~= nil)
    check("关机屏 widget **`modal = true`**（压栈到栈顶 ⇒ 锁屏时也画得出来）",
        ssrc:find("modal = true", 1, true) ~= nil)
end

-- 用**上游的压栈规则**建模一遍：栈里已有 modal 的屏保时，关机屏落在哪？
local function upstream_show(stack, widget)
    -- 复刻 uimanager.lua:167~186 的插入逻辑
    for i = #stack, 0, -1 do
        local top = stack[i]
        if top and top.toast then
            if widget.toast then
                table.insert(stack, i + 1, widget)
                break
            end
        elseif widget.modal or not top or not top.modal then
            table.insert(stack, i + 1, widget)
            break
        end
    end
    return stack
end

local function top_is_shutdown(modal)
    local stack = { { modal = false }, { modal = true } }   -- 主界面 + modal 的屏保
    upstream_show(stack, { modal = modal })
    return stack[#stack].modal == modal and #stack == 3
end

check("建模：关机屏 **modal** ⇒ 压到栈顶（锁屏时能盖住屏保）", top_is_shutdown(true))
check("建模：关机屏**非 modal** ⇒ 落到栈底（屏保会挡住它）⇒ 这就是那个 bug",
    not top_is_shutdown(false))

-- ==================================================================== [19]
print("\n[19] 关机语义：**提交点**（终态「已关机」上屏 = 提交 ⇒ 此后松手不可撤销）")
-- 为什么要这个测试：2026-11-07 用户拍板
--   「出现『已关机』字样的那一刻就是提交点，此后松手不允许取消」
--   「我甚至觉得 koa 的长按到一定时间长度之后也不应该取消」
-- —— 语义参照**原厂**：原厂那条关机链（udev → power_button → poweroffnotifier
--    → msgnotifier → qpe → /opt/script/poweroff）上**根本没有「取消」这一步**
--    （且本板 udev 那头是死的：`zlspower` 设备不存在；末端 busybox `poweroff`
--      也是空操作 ⇒ 原厂的断电同样只能靠 PMU 6 s 硬切电）。
--
-- 改之前的为：终态上屏之后用户一松手 → 撤屏 → **弹回正文界面**
--   （用户 2026-10-27 原话：「按下电源键大概 4 秒的时候会展示已关机，
--     但是此时松手又会展示到 koreader 界面」）。
--
-- 判据：
--   ① 提交态下松手 ⇒ **不撤屏**（且仍要吞掉 PMIC 补发的那一次按下）
--   ② 提交态**之前**松手 ⇒ 撤屏（旧行为不变）
--   ③ 提交态下**再次按下** ⇒ 撤屏 + 重来一轮（设备还活着时用户唯一的出路）
--   ④ 终态回调里立提交标记，且立在 forceRePaint **之前**
--   ⑤ 安全网在提交态**不撤屏**（只改副标题 + 灭前光）

-- ① 提交态下松手 ⇒ 不撤屏
local rel_calls = {}
local rel_committed = {
    r7s_power_done = true,
    r7s_power_long = true,
    r7s_power_committed = true,
    r7s_power_monitor_stop = function() end,
    r7s_cancel_shutdown_screen = function(self, reason)
        rel_calls[#rel_calls + 1] = reason or "cancel"
    end,
}
T.device.r7s_on_power_release(rel_committed)
check("提交态下松手 ⇒ **不撤屏**（提交不可撤销）",
    #rel_calls == 0, table.concat(rel_calls, " | "))
check("提交态下松手 ⇒ 仍然立「吞掉 PMIC 补发按下」的窗口（否则会误触发锁屏）",
    type(rel_committed.r7s_power_swallow_until) == "number",
    tostring(rel_committed.r7s_power_swallow_until))

-- ② 提交之前松手 ⇒ 撤屏（旧行为不变）
rel_calls = {}
local rel_pre = {
    r7s_power_done = true,
    r7s_power_long = true,
    r7s_power_monitor_stop = function() end,
    r7s_cancel_shutdown_screen = function(self, reason)
        rel_calls[#rel_calls + 1] = reason or "cancel"
    end,
}
T.device.r7s_on_power_release(rel_pre)
check("提交**之前**松手 ⇒ 撤屏（旧行为不变）",
    #rel_calls == 1, table.concat(rel_calls, " | "))

-- ③ 提交态下再次按下 ⇒ 撤屏 + 重来一轮
local press_calls = {}
local press_mock = {
    r7s_power_committed = true,
    r7s_power_monitor_start = function() end,
    r7s_cancel_shutdown_screen = function(self, reason)
        press_calls[#press_calls + 1] = reason or "cancel"
    end,
}
T.device.r7s_on_power_press(press_mock)
check("提交态下**再次按下** ⇒ 撤掉「已关机」屏（设备还活着时唯一的出路）",
    #press_calls == 1, table.concat(press_calls, " | "))
check("提交态下再次按下 ⇒ 提交标记被清掉（这一轮重新开始）",
    press_mock.r7s_power_committed == false, tostring(press_mock.r7s_power_committed))

-- ④ 终态回调里立提交标记，且在 forceRePaint 之前
local src_cm = io.open(PORT2, "r"):read("*a")
local cm_pos = assert(src_cm:find("self.r7s_power_committed = true", 1, true),
    "找不到提交标记")
local cm_final = assert(src_cm:find("已切成终态", 1, true), "找不到终态回调")
check("提交标记立在**终态回调**里（=「已关机」上屏那一刻）",
    cm_pos > cm_final, string.format("final@%s commit@%s",
        tostring(cm_final), tostring(cm_pos)))
local cm_repaint = assert(src_cm:find("forceRePaint()", cm_final, true),
    "找不到终态的 forceRePaint")
check("提交标记立在 forceRePaint **之后**（刷屏失败就不算提交 ⇒ 语义=「屏上出现『已关机』」）",
    cm_pos > cm_repaint, string.format("repaint@%s commit@%s",
        tostring(cm_repaint), tostring(cm_pos)))

-- ⑤ 安全网在提交态不撤屏
local sn_pos = assert(src_cm:find("SHUTDOWN_ALIVE_CHECK_S, function()", 1, true),
    "找不到安全网")
local sn_cm = src_cm:find("if self.r7s_power_committed then", sn_pos, true)
local sn_cancel = src_cm:find("self:r7s_cancel_shutdown_screen()", sn_pos, true)
check("安全网里有**提交态分支**", sn_cm ~= nil)
check("安全网在提交态**不撤屏**（提交分支排在撤屏之前）",
    sn_cm ~= nil and sn_cancel ~= nil and sn_cm < sn_cancel,
    string.format("commit@%s cancel@%s", tostring(sn_cm), tostring(sn_cancel)))

-- ⑥ 关机屏 widget 有「提交了但没断电」这个状态
local ssd2 = io.open(SHUTDOWN_SRC, "r"):read("*a")
check("关机屏 widget 有 `setSurvivedState()`（提交了但没断电 ⇒ 副标题说实话）",
    ssd2:find("setSurvivedState", 1, true) ~= nil)
check("关机屏 widget 有「未断电 · 请再长按电源键」那句文案",
    ssd2:find("SURVIVED_HINT_TEXT", 1, true) ~= nil)

-- ==================================================================== v15
-- [20] **整屏笔提交前**必须等前一笔**局部**笔的事务结束（EPDC 让路）。
--
--   根因（真机 2026-11-09 三方对账：帧迹 + dmesg + 人眼）：
--   切设置面板的 tab 时，KOReader **先**单独发一笔 DU 局部刷新（画 tab 栏高亮），
--   **50 ms 后**端口才发整屏笔；而 DU 自己占住 EPDC ~0.6 s
--   ⇒ 整屏笔落进忙窗 ⇒ **被驱动吞掉**（dmesg：没有自己的 eink_new_process begin）
--   ⇒ 面板停在上一帧 ⇒ **灰药丸时有时无**。
--   ⇒ 端口必须在整屏笔之前让路。
print("\n[20] v15：整屏笔提交前**让路**（等前一笔局部笔的 EPDC 事务结束）")
policy("enabled=1\nerase=a2\nerase_on=all\nepdcwait_local=700\n")
local fb4 = new_screen()
reset_trace()
-- ① 先一笔**局部**刷新（带 PARTIAL）⇒ 它会占住 EPDC
paint(fb4, 400, 400, 300, 300, 0)
fb4:refreshUIImp(400, 400, 300, 300)
s = new_submits()
check("① 局部笔提交了 1 笔", #s == 1, #s .. " :: " .. dump(s))
check("① 那一笔**带 PARTIAL**（局部笔同样占 EPDC）",
    #s == 1 and bit.band(s[1].info, EINK.PARTIAL) ~= 0,
    #s > 0 and string.format("%s info=0x%x", s[1].name, s[1].info) or "-")
-- ② 再一笔**整屏**笔（擦除笔 ⇒ skip_partial ⇒ 整屏）⇒ 必须先让路
fb4:refreshFlashUIImp(0, 0, UI_W, UI_H)
s = new_submits()
local txt20 = trace_text()
check("② 整屏笔提交了", #s >= 1, #s .. " :: " .. dump(s))
check("② 整屏笔之前**让路了**（帧迹里有 `epdc yield`）",
    txt20:find("epdc yield", 1, true) ~= nil,
    txt20:match("[^\n]*epdc[^\n]*") or "（帧迹里没有 epdc yield）")
-- ③ 反向：整屏笔之后**再**来整屏笔 ⇒ 上一笔不是局部笔 ⇒ **不该**让路
reset_trace()
policy("enabled=1\nerase=a2\nerase_on=all\nepdcwait_local=700\n")
fb4:refreshFlashUIImp(0, 0, UI_W, UI_H)
new_submits()
fb4:refreshFlashUIImp(0, 0, UI_W, UI_H)
new_submits()
check("③ 整屏笔接整屏笔 ⇒ **不让路**（上一笔不是局部笔）",
    trace_text():find("epdc yield", 1, true) == nil,
    trace_text():match("[^\n]*epdc[^\n]*") or "")

-- ==================================================================== v17
-- [21] **挂起恢复后强制整屏 16 阶重画**（治「睡醒第一眼发灰」）
--
-- == 背景 ==
--   e-ink 面板是**保持型**器件：画面靠颗粒停在原位保持，不耗电；
--   但**保持久了黑颗粒会退灰**（图像保持衰减）。
--   ⇒ 深睡几小时后醒来，屏上那一帧（锁屏封面）看着「发灰」——
--   **不是画错了，是颗粒褪色了**（2026-11-25 00:32 取证：面板 22:41→00:32
--   **1h51m 没写过一笔**，照片拍到的就是 22:41 那帧）。
--   ⇒ 治法只有一个：**把这一帧重新写一遍**（写黑 = 全黑脉冲 ⇒ 复黑）。
--
-- == 为什么必须是 fb 层的**专用**路径 ==
--   端口判「要不要擦」用的是**基线**（面板此刻长什么样）
--   ⇒ 恢复时缓冲 == 基线 ⇒ `_r7s_needs_erase` 返回 false ⇒ **不擦**
--   ⇒ 褪色的像素**根本不会被重新驱动** ⇒ 光调 `refreshFull` 是白刷一次。
print("\n[21] v17：挂起恢复后**强制整屏 16 阶重画**")

-- ① fb 层：睡够阈值 ⇒ 提交整屏 16 阶 CLEAR（不带 PARTIAL）
--    ⚠️ **提交两次**（2026-11-26 夜里补）：本机没有面板唤醒步骤（`mech_poweron` 在
--    sunxi 后端是 nil）⇒ 唤醒后第一笔可能落进 EPDC 启动忙窗 ⇒ 被丢掉或**只更新
--    一半**（e-ink 逐列更新 ⇒ 半张更新 = 面板上留一条竖带！）⇒ 第二笔在 EPDC
--    空闲时提交，必定落屏。
policy("enabled=1\nerase=clear\nerase_on=full\ngray=auto\nwake_repaint=on\nwake_repaint_min=600\n")
local fbr = new_screen()
paint(fbr, 100, 100, 200, 200, 0)
reset_trace()
local okr = fbr:r7sForceFullRepaint(3600)
s = new_submits()
check("① 睡够阈值 ⇒ 真的画了", okr == true, tostring(okr))
check("① 提交**两笔**整屏 CLEAR（第二笔保证落屏）", #s == 2, #s .. " :: " .. dump(s))
check("① 两笔都是 **CLEAR**（16 阶整屏）", #s == 2 and s[1].name == "CLEAR" and s[2].name == "CLEAR",
    #s > 0 and dump(s) or "-")
check("① 区域是**整屏** 1872x1404", #s == 2 and s[1].x == 0 and s[1].y == 0
    and s[1].w == MEM_W and s[1].h == MEM_H, #s > 0 and dump(s) or "-")
check("① **不带 PARTIAL**（带 PARTIAL = 1 阶 ⇒ 只加黑 ⇒ 褪色像素不会复黑）",
    #s == 2 and bit.band(s[1].info, EINK.PARTIAL) == 0 and bit.band(s[2].info, EINK.PARTIAL) == 0,
    #s > 0 and string.format("%s info=0x%x", s[1].name, s[1].info) or "-")
check("① 两笔之间**等过 EPDC**（帧迹里有 `wake:settle`）",
    trace_text():find("wake:settle", 1, true) ~= nil,
    trace_text():match("[^\n]*wake:settle[^\n]*") or "（帧迹里没有 wake:settle）")

-- ② 睡得太短 ⇒ 不画（短睡不会褪色 ⇒ 白花 63 ms 没意义）
reset_trace()
local okr2 = fbr:r7sForceFullRepaint(120)
check("② 睡不到阈值（120 s < 600 s）⇒ **不画**", okr2 == false, tostring(okr2))
check("② 确实没有新提交", #new_submits() == 0)

-- ③ 策略关掉 ⇒ 不画
policy("enabled=1\nerase=clear\nerase_on=full\ngray=auto\nwake_repaint=off\nwake_repaint_min=600\n")
reset_trace()
local okr3 = fbr:r7sForceFullRepaint(3600)
check("③ 策略 `wake_repaint=off` ⇒ **不画**", okr3 == false, tostring(okr3))
check("③ 确实没有新提交", #new_submits() == 0)

-- ④ 端口层：**挂起恢复**这条路径上才画（uptime 跳变 > 8 秒）
--    桩：把 `device` 模块换成一个假设备 ⇒ 记录端口叫了谁。
local repaint_calls = {}
local lock_calls = {}
local fake_device = {
    screen = {
        r7sForceFullRepaint = function(_, secs) repaint_calls[#repaint_calls + 1] = secs; return true end,
    },
    lock_screen = function(_, opts) lock_calls[#lock_calls + 1] = opts; return true end,
}
package.loaded["device"] = fake_device
local devres, tres = fresh_port("resume")
-- ⚠️ 让假设备**继承真端口的 Device 类** ⇒ `r7s_wake_repaint` 走的是**真接线**
--   （端口方法 → fb 方法），而不是把整条链桩掉。
setmetatable(fake_device, { __index = devres })
local up_now = math.floor(fake_uptime)
-- ④a 跳变 > 8 秒 ⇒ 强制重画 + 强制上锁
local did = tres.resumed_lock(up_now - 20)
check("④a 挂起恢复（uptime 跳 20 秒）⇒ 确实触发了", did == true, tostring(did))
check("④a ⇒ **强制整屏重画**被调用了一次", #repaint_calls == 1,
    #repaint_calls .. " :: " .. tostring(repaint_calls[1]))
check("④a ⇒ 重画拿到的是**挂起时长**（秒）", repaint_calls[1] == 20, tostring(repaint_calls[1]))
check("④a ⇒ 仍然**强制上锁**（来源标记 = 整机挂起恢复）",
    #lock_calls == 1 and lock_calls[1] and lock_calls[1].from == "整机挂起恢复后强制上锁",
    #lock_calls > 0 and tostring(lock_calls[1] and lock_calls[1].from) or "-")
-- ④b 跳变 <= 8 秒 ⇒ **什么都不做**（没挂起过）
repaint_calls = {}
lock_calls = {}
local did2 = tres.resumed_lock(up_now)
check("④b 没挂起（uptime 没跳）⇒ 不触发", did2 == false, tostring(did2))
check("④b ⇒ 没有重画、没有上锁", #repaint_calls == 0 and #lock_calls == 0,
    #repaint_calls .. "/" .. #lock_calls)
-- ④c 证据行落在端口自己的日志里（`/tmp/ko_r7s.log`）
--     ⚠️ 这条是 11-25 补的：`logger.warn` 走 stdout（`/tmp/ko.out`），
--     **不进** ko_r7s.log ⇒ 只看 ko_r7s.log 会误判「恢复路径从没触发过」。
local kolog = read_file(TMP .. "/ko_r7s.log") or ""
check("④c 端口日志里有「从整机挂起恢复」那一行",
    kolog:find("从整机挂起恢复", 1, true) ~= nil,
    kolog:match("[^\n]*挂起恢复[^\n]*") or "（日志里没有）")
check("④c 端口日志里有「强制整屏重画」那一行",
    kolog:find("强制整屏重画", 1, true) ~= nil,
    kolog:match("[^\n]*重画[^\n]*") or "（日志里没有）")

print("")
if failures == 0 then
    print("ALL OK")
    os.exit(0)
else
    print(string.format("%d 项失败", failures))
    os.exit(1)
end
