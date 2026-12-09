-- R7s：通过 /dev/uinput 注入触摸事件（用设备自带的 luajit + FFI，不需要交叉编译）
--
-- 为什么需要它
-- ------------
-- 这台机器的「唯一生命通道」是 telnet 2323，而验证「原厂桌面图标能不能拉起我们的入口」
-- 需要**真的点一下那个图标**。真人点一次当然也行，但：
--   * 用户不一定在设备旁；
--   * 一次实验要跑很多轮（探针 → 正式 → 回滚），每轮都叫人点不现实；
--   * 点错了会误开别的 app（最近阅读/我的书屋…），画面就乱了，判断成本更高。
-- ⇒ 自己注入，实验才能无人值守地反复跑。
--
-- 为什么是守护进程
-- ----------------
-- uinput 的 fd 一旦关闭，内核就销毁这个虚拟设备。而 Qtopia 是在**启动时**把输入设备
-- 固化进 QWS_MOUSE_PROTO 的（run_env 的 check_inputevent 扫 /dev/input/event*，
-- 看 /sys/class/input/inputN/uevent 里有没有 ABS=）⇒
--   * 虚拟设备必须**先存在**，然后才重启 qpe，qpe 才会认领它；
--   * 认领之后设备号就固定了，注入时**不能**再新建一个 ⇒ fd 必须一直握着。
-- ⇒ 起一个常驻进程：建好设备后轮询命令文件。
--
-- 为什么用 luajit
-- -------------
-- 设备上没有 python3、没有 gcc，但**有 luajit**（/user/koreader/luajit），而 LuaJIT 的
-- FFI 能直接做 ioctl + write ⇒ 不需要任何交叉编译工具链。
--
-- ABI 说明（内核 2.6.36 / sun8iw15p1，用的是**老版 uinput_user_dev 写法**，
-- 新内核的 UI_DEV_SETUP 是 2.6.38 才加的，这台机器没有）：
--   struct uinput_user_dev { char name[80]; input_id id; u32 ff_effects_max;
--                             s32 absmax[64], absmin[64], absfuzz[64], absflat[64]; }
--   32 位下总长 = 80 + 8 + 4 + 1024 = 1116 字节（运行时用 sizeof 自检）。
--
-- 事件协议：照抄面板上真实触摸设备（goodix-ts）的形态 —— MT-A（**没有 ABS_MT_SLOT**，
-- 靠 SYN_REPORT 分帧）+ BTN_TOUCH。坐标量程取真机实测值 X 0..1872 / Y 0..1404。
--
-- 用法
-- ----
--   luajit r7s-touch-inject.lua daemon              # 建虚拟设备并常驻（推荐）
--   luajit r7s-touch-inject.lua list                # 列出本机 /dev/input/event*
--   # 常驻之后，从 telnet 下命令（一行一条）：
--   echo "tap 100 200"      > /tmp/r7s_touch.cmd
--   echo "swipe 100 200 300 400" > /tmp/r7s_touch.cmd
--
-- 参考：docs/07-hardware/SPEC-device-facts.md §7（触摸）与 .agents/skills/r7s-device-debug/SKILL.md

local ffi = require("ffi")
ffi.cdef [[
typedef int int32_t;
typedef unsigned int uint32_t;
typedef unsigned short uint16_t;
typedef long time_t;
struct input_id {
    uint16_t bustype, vendor, product, version;
};
struct uinput_user_dev {
    char name[80];
    struct input_id id;
    uint32_t ff_effects_max;
    int32_t absmax[64];
    int32_t absmin[64];
    int32_t absfuzz[64];
    int32_t absflat[64];
};
struct input_event {
    time_t tv_sec;
    long tv_usec;
    uint16_t type, code;
    int32_t value;
};
int open(const char *pathname, int flags, ...);
int close(int fd);
long ioctl(int fd, unsigned long request, ...);
long write(int fd, const void *buf, unsigned long count);
int usleep(unsigned int usec);
]]

local C = ffi.C
local O_WRONLY = 1
-- ioctl request（ARM 32 位：unsigned long）
local UI_DEV_CREATE, UI_DEV_DESTROY = 0x5501, 0x5502
local UI_SET_EVBIT, UI_SET_KEYBIT, UI_SET_ABSBIT = 0x40045564, 0x40045565, 0x40045567
-- event type
local EV_SYN, EV_KEY, EV_ABS = 0, 1, 3
-- code
local SYN_REPORT = 0
local BTN_TOUCH = 0x14a
-- ⚠️ 能力集**照抄面板上真实的 goodix-ts**（/sys/class/input/input3/uevent 的
-- MODALIAS 段：ra30,32,35,36,39 + k14A）。
-- 原因：Qtopia 的 check_inputevent() 靠 uevent 里有没有 `ABS=` 行、以及那一行
-- 第一个数字的**末位**来判协议：
--     末位=3  → linuxinput（相对鼠标）
--     末位≠3 且非空 → evdevtouch（**绝对触摸**，我们要的）
--     没有 ABS= 行 → 当成键盘
-- ⇒ 少了 ABS 位 ⇒ 虚拟设备被塞进 QWS_KEYBOARD ⇒ Qtopia 根本不理它。
local ABS_MT_TOUCH_MAJOR = 0x30
local ABS_MT_TOUCH_MINOR = 0x32
local ABS_MT_POSITION_X, ABS_MT_POSITION_Y = 0x35, 0x36
local ABS_MT_TRACKING_ID = 0x39

local ABS_X_MAX, ABS_Y_MAX = 1872, 1404
local DEV_NAME = "r7s-virtual-touch"
local CMD_FILE = "/tmp/r7s_touch.cmd"
local LOG_FILE = "/tmp/r7s_touch.log"

local function log(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    local line = "[r7s-touch] " .. (ok and msg or tostring(fmt)) .. "\n"
    io.write(line)
    io.flush()
    local f = io.open(LOG_FILE, "a")
    if f then f:write(line) f:close() end
end

local function write_event(fd, etype, code, value)
    local ev = ffi.new("struct input_event")
    ev.tv_sec = 0
    ev.tv_usec = 0
    ev.type = etype
    ev.code = code
    ev.value = value
    local n = C.write(fd, ev, ffi.sizeof("struct input_event"))
    return n == ffi.sizeof("struct input_event")
end

local function emit(fd, etype, code, value)
    if not write_event(fd, etype, code, value) then
        log("write failed type=%d code=%d value=%d", etype, code, value)
        return false
    end
    return true
end

-- ⚠️ **变参调用的坑**：ioctl/open 是 C 变参函数，LuaJIT 会把 Lua number
-- 当 **double** 传 ⇒ 进去的是垃圾值（ABS 位压根没设上，症状就是 uevent 里
-- 没有 `ABS=` 行 ⇒ 被 Qtopia 当成键盘）。必须显式用 int cdata 传。
local function ioctl_int(fd, req, val)
    local c = ffi.cast("int", val)
    return C.ioctl(fd, req, c)
end

local function create_device()
    local sz = ffi.sizeof("struct uinput_user_dev")
    local evsz = ffi.sizeof("struct input_event")
    if sz ~= 1116 then
        log("WARN sizeof(uinput_user_dev)=%d (expect 1116)", sz)
    end
    local fd = C.open("/dev/uinput", ffi.cast("int", O_WRONLY))
    if fd < 0 then
        log("open /dev/uinput failed")
        return nil
    end

    local rc
    rc = ioctl_int(fd, UI_SET_EVBIT, EV_SYN);   log("SET_EVBIT SYN rc=%d", rc)
    rc = ioctl_int(fd, UI_SET_EVBIT, EV_KEY);   log("SET_EVBIT KEY rc=%d", rc)
    rc = ioctl_int(fd, UI_SET_EVBIT, EV_ABS);   log("SET_EVBIT ABS rc=%d", rc)
    rc = ioctl_int(fd, UI_SET_KEYBIT, BTN_TOUCH); log("SET_KEYBIT BTN_TOUCH rc=%d", rc)
    for _, code in ipairs({
        ABS_MT_TOUCH_MAJOR, ABS_MT_TOUCH_MINOR, ABS_MT_POSITION_X,
        ABS_MT_POSITION_Y, ABS_MT_TRACKING_ID,
    }) do
        rc = ioctl_int(fd, UI_SET_ABSBIT, code)
        log("SET_ABSBIT 0x%02x rc=%d", code, rc)
    end

    local ud = ffi.new("struct uinput_user_dev")
    ffi.fill(ud, 0)
    ffi.copy(ud.name, DEV_NAME)
    ud.id.bustype = 0x06 -- BUS_VIRTUAL
    ud.id.vendor = 0x1234
    ud.id.product = 0x5678
    ud.id.version = 1
    ud.ff_effects_max = 0
    -- ⚠️⚠️ **量程必须按 ABS 码号索引**，不是按「第几个轴」！
    --   `uinput_user_dev.absmax[]` / `absmin[]` 的下标 = **ABS 码号**本身：
    --       ABS_MT_POSITION_X = 0x35 = 53
    --       ABS_MT_POSITION_Y = 0x36 = 54
    --   之前这里写的是 `absmax[0]` / `absmax[1]` ⇒ 那两个轴的量程是 **0..0**
    --   ⇒ 内核**根本不创建这两个轴**（`/sys/class/input/inputN/abs53` 都不存在）
    --   ⇒ 所有坐标事件被 `input_abs_set_val()` 按越界**丢弃**
    --   ⇒ **注入看着"发出去了"，设备那边一个字节都收不到**
    --   （2026-10-30 查出来的：这就是 uinput 注入一直没反应的原因）
    ud.absmax[ABS_MT_POSITION_X] = ABS_X_MAX
    ud.absmax[ABS_MT_POSITION_Y] = ABS_Y_MAX
    ud.absmin[ABS_MT_POSITION_X] = 0
    ud.absmin[ABS_MT_POSITION_Y] = 0
    -- 其余用到的轴也声明一下（TOUCH_MAJOR/MINOR、TRACKING_ID）
    ud.absmax[ABS_MT_TOUCH_MAJOR] = 4096
    ud.absmax[ABS_MT_TOUCH_MINOR] = 4096
    ud.absmax[ABS_MT_TRACKING_ID] = 65535
    ud.absmin[ABS_MT_TOUCH_MAJOR] = 0
    ud.absmin[ABS_MT_TOUCH_MINOR] = 0
    ud.absmin[ABS_MT_TRACKING_ID] = -1

    local n = C.write(fd, ud, sz)
    if n ~= sz then
        log("write(uinput_user_dev) failed n=%d", n)
        C.close(fd)
        return nil
    end
    C.ioctl(fd, UI_DEV_CREATE)
    log("virtual touch device created name=%s (udev=%d evsz=%d)", DEV_NAME, sz, evsz)
    return fd
end

-- ⚠️ **MT-A 必须有 `ABS_MT_TRACKING_ID`**（2026-10-30 查出来的第二个坑）：
--   KOReader 的 `Input:handleTouchEv`（input.lua:1051）用
--   `setCurrentMtSlotChecked("x"/"y", ...)` —— **槽位没建立起来时，
--   坐标事件会被直接丢掉**；而槽位是靠 `ABS_MT_SLOT` 或
--   `ABS_MT_TRACKING_ID` 建立的。
--   只发坐标 + BTN_TOUCH ⇒ KOReader 收到了字节、但**什么也没发生**
--   （真机验证：事件到达 event 节点，账本零变化）。
--   ⇒ 按下要发 `TRACKING_ID=<id>`，抬起要发 `TRACKING_ID=-1`。
local TRACKING_ID = 0

local function tap(fd, x, y, hold_ms)
    hold_ms = hold_ms or 60
    emit(fd, EV_ABS, ABS_MT_POSITION_X, x)
    emit(fd, EV_ABS, ABS_MT_POSITION_Y, y)
    emit(fd, EV_ABS, ABS_MT_TRACKING_ID, TRACKING_ID)
    emit(fd, EV_KEY, BTN_TOUCH, 1)
    emit(fd, EV_SYN, SYN_REPORT, 0)
    C.usleep(hold_ms * 1000)
    emit(fd, EV_KEY, BTN_TOUCH, 0)
    emit(fd, EV_ABS, ABS_MT_TRACKING_ID, -1)
    emit(fd, EV_SYN, SYN_REPORT, 0)
    log("tap (%d,%d)", x, y)
end

local function swipe(fd, x1, y1, x2, y2, steps, hold_ms)
    steps = steps or 12
    hold_ms = hold_ms or 60
    -- ⚠️ 顺序与真实触摸一致：**先位置、后按下**（`tap` 就是这个顺序）。
    --   反过来（先 BTN_TOUCH 再位置）有竞态：按下时坐标还是上一次的值。
    emit(fd, EV_ABS, ABS_MT_POSITION_X, x1)
    emit(fd, EV_ABS, ABS_MT_POSITION_Y, y1)
    emit(fd, EV_ABS, ABS_MT_TRACKING_ID, TRACKING_ID)
    emit(fd, EV_KEY, BTN_TOUCH, 1)
    emit(fd, EV_SYN, SYN_REPORT, 0)
    -- 长按：**先按住不动 hold_ms 毫秒**（KOReader 的长按阈值约 500 ms），
    --   这才是「长按拖拽」的关键 —— 之前 hold 只有 60 ms，等于普通滑动。
    C.usleep(hold_ms * 1000)
    for i = 1, steps do
        local t = i / steps
        local x = math.floor(x1 + (x2 - x1) * t + 0.5)
        local y = math.floor(y1 + (y2 - y1) * t + 0.5)
        emit(fd, EV_ABS, ABS_MT_POSITION_X, x)
        emit(fd, EV_ABS, ABS_MT_POSITION_Y, y)
        emit(fd, EV_SYN, SYN_REPORT, 0)
        C.usleep(16000)
    end
    emit(fd, EV_KEY, BTN_TOUCH, 0)
    emit(fd, EV_ABS, ABS_MT_TRACKING_ID, -1)
    emit(fd, EV_SYN, SYN_REPORT, 0)
    log("swipe (%d,%d) -> (%d,%d) hold=%dms steps=%d", x1, y1, x2, y2, hold_ms, steps)
end

local function handle_line(fd, line)
    local cmd = line:match("^%s*(%S+)")
    if not cmd then return end
    if cmd == "tap" then
        local x, y, ms = line:match("tap%s+(%-?%d+)%s+(%-?%d+)%s*(%-?%d*)")
        if x and y then tap(fd, tonumber(x), tonumber(y), tonumber(ms) or 60) else log("bad tap: %s", line) end
    elseif cmd == "swipe" or cmd == "holddrag" then
        -- swipe X1 Y1 X2 Y2 [steps] [hold_ms]
        -- holddrag 与 swipe 同义：**hold_ms 是长按按住不动的时长**，
        --   用来复现「长按 → 拖拽选区」（KOReader 的长按阈值约 500 ms）。
        local x1, y1, x2, y2, st, hold = line:match(
            "%S+%s+(%-?%d+)%s+(%-?%d+)%s+(%-?%d+)%s+(%-?%d+)%s*(%-?%d*)%s*(%-?%d*)")
        if x1 and y1 and x2 and y2 then
            swipe(fd, tonumber(x1), tonumber(y1), tonumber(x2), tonumber(y2),
                  tonumber(st) or 12, tonumber(hold) or 60)
        else log("bad swipe: %s", line) end
    elseif cmd == "ping" then
        log("pong")
    else
        log("unknown cmd: %s", line)
    end
end

local cmd = arg[1] or "help"

if cmd == "daemon" then
    local fd = create_device()
    if not fd then os.exit(1) end
    -- 清掉旧命令文件，建立轮询循环
    local w = io.open(CMD_FILE, "w") w:close()
    log("daemon ready; write commands to %s", CMD_FILE)
    local last = nil
    while true do
        local f = io.open(CMD_FILE, "r")
        if f then
            local content = f:read("*a")
            f:close()
            if content and content ~= "" and content ~= last then
                last = content
                for line in content:gmatch("[^\n]+") do
                    handle_line(fd, line)
                end
                local t = io.open(CMD_FILE, "w") t:close()
            end
        end
        C.usleep(100000)
    end
elseif cmd == "tap" or cmd == "swipe" or cmd == "holddrag" then
    -- 一次性模式：建 → 注 → 销。**注意**：这样建出来的设备号是新的，
    -- Qtopia 不会认领它（它认的是启动时固定下来的那个）⇒ 只适合自测。
    local fd = create_device()
    if not fd then os.exit(1) end
    if cmd == "tap" then
        tap(fd, tonumber(arg[2]) or 0, tonumber(arg[3]) or 0, tonumber(arg[4]) or 60)
    else
        swipe(fd, tonumber(arg[2]) or 0, tonumber(arg[3]) or 0,
            tonumber(arg[4]) or 0, tonumber(arg[5]) or 0,
            tonumber(arg[6]), tonumber(arg[7]))
    end
    C.usleep(300000)
    C.ioctl(fd, UI_DEV_DESTROY)
    C.close(fd)
elseif cmd == "list" then
    local p = io.popen("cat /proc/bus/input/devices 2>/dev/null | grep -E '^N:|^H:'")
    if p then print(p:read("*a")) p:close() end
elseif cmd == "where" then
    -- 打印本虚拟设备对应的 event 号（注入方据此做软链接）
    local p = io.popen("cat /proc/bus/input/devices 2>/dev/null | grep -A4 'r7s-virtual-touch' | grep '^H:'")
    if p then print(p:read("*a")) p:close() end
else
    log("usage: r7s-touch-inject.lua {daemon|tap X Y [ms]|swipe X1 Y1 X2 Y2 [steps] [hold_ms]|list|where}")
    os.exit(1)
end
