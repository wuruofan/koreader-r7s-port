-- R7s：退出 KOReader 时，趁 UI 还活着先刷一屏提示。
--
-- 为什么需要：
--   wrapper 在 koreader-launch.sh 返回之后才 exec 原厂 UI，而原厂
--   qpeentry → bookreader 实测要 12.4 秒（见 .workbuddy/memory/2026-10-21.md）。
--   e-ink 退出时不刷屏，这十几秒屏幕一直停在最后一页，看起来像死机。
--
-- 为什么挂在 before_exit：
--   reader.lua 的退出顺序是
--       applyPatches(before_exit) → exitReader() → Device:exit() → os.exit()
--   而 exitReader() 只调 Device:exit()，里面 self.screen:close() 关掉 fb 后端，
--   全程没有任何重绘。所以 before_exit 是最后一个「还能画、画完不会被清掉」
--   的时刻；on_exit（"9"）在 Device:exit() 之后，screen 已关，画不了。
--
-- 为什么不用 fbink（/user/koreader/fbink 就在设备上）：
--   fb0 的 virtual_size 是 1872x2808，即双缓冲（两个 1404 帧），fbink 自报
--   1872x1404、只认第一个 frame，写哪个 buffer 不由调用方控制；它的 rotation
--   恒为 0，而物理面板是横向 1872x1404，竖持时文字侧躺 90°；Unifont=No 表示
--   没有中文点阵。这里复用 chooser 那套 UIManager + Blitbuffer，刷新走
--   DISP_EINK_UPDATE2 —— 与屏幕上已经验证过的选择框完全同一条路径，逻辑坐标
--   仍是 1404x1872，旋转由驱动负责。
--
-- 失败不影响退出：整段包在 pcall 里；CJK 字体拿不到只会退回 cfont。

local ok, err = pcall(function()
    local UIManager       = require("ui/uimanager")
    local Blitbuffer      = require("ffi/blitbuffer")
    local Geom            = require("ui/geometry")
    local Font            = require("ui/font")
    local TextWidget      = require("ui/widget/textwidget")
    local WidgetContainer = require("ui/widget/container/widgetcontainer")
    local Device          = require("device")

    local Screen = Device.screen
    local w, h = Screen:getWidth(), Screen:getHeight()

    -- font.lua 的 fontmap 全是拉丁字体（cfont = NotoSans-Regular.ttf），一个汉字
    -- 都没有。中文字体在 fonts/noto/NotoSansCJKsc-Regular.otf，要带扩展名去要
    -- （getFace 先把入参当 fontmap 的 key，未命中就原样当文件名拼路径）。
    -- 拿不到就退回 cfont 并改用英文文案 —— 宁可变英文，也不要在屏幕上摆一排方块。
    local CJK_FONT = "NotoSansCJKsc-Regular.otf"

    local function face(size)
        local ok2, f = pcall(Font.getFace, Font, CJK_FONT, size)
        if ok2 and f then return f end
        return Font:getFace("cfont", size)
    end

    -- 两个返回值都要看：pcall 失败时第二个是错误信息（非 nil），只看它会把
    -- 「抛错了」误判成「字体可用」。
    local cjk_ok, cjk_probe = pcall(Font.getFace, Font, CJK_FONT, 42)
    local has_cjk = cjk_ok and cjk_probe ~= nil

    -- 与 r7s-chooser.lua 里的 Root 相同：这版本没有能装多个绝对定位子控件的
    -- 基础 container（WidgetContainer:paintTo 只转发给 self[1]），所以自己实现
    -- 一个「铺白底 + 逐个按 x/y 画」的 root。
    local Frame = WidgetContainer:extend{}
    function Frame:paintTo(bb, x, y)
        bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_WHITE)
        for _, child in ipairs(self) do
            child:paintTo(bb, x + (child.x or 0), y + (child.y or 0))
        end
    end

    local root = Frame:new{dimen = Geom:new{x = 0, y = 0, w = w, h = h}}

    -- 两行按「量出来的实际高度」依次往下排，而不是各给一个写死的 dy。
    -- 写死 dy 的后果是字号一改两行就贴在一起：2026-10-21 真机上第一版用
    -- dy=-40/+45，实测行间只剩 ~20 逻辑像素，小字那行像被大字压着。
    -- 现在 GAP 是独立参数，改字号不会再把间距吃掉。
    local GAP = 40

    local function stack(lines)
        local laid, total = {}, 0
        for _, line in ipairs(lines) do
            local tw = TextWidget:new{text = line[1], face = face(line[2])}
            local sz = tw:getSize()
            tw.x = math.floor((w - sz.w) / 2)
            laid[#laid + 1] = {widget = tw, h = sz.h}
            total = total + sz.h
        end
        total = total + GAP * (#laid - 1)

        local y = math.floor((h - total) / 2)
        for _, item in ipairs(laid) do
            item.widget.y = y
            y = y + item.h + GAP
            root[#root + 1] = item.widget
        end
    end

    if has_cjk then
        stack{{"正在启动原厂系统", 42}, {"约需 15 秒，请稍候", 28}}
    else
        stack{{"Starting factory reader", 34}, {"about 15 seconds", 24}}
    end

    -- 直接画进 blitbuffer 再显式全刷，**不走 UIManager:show**。
    --
    -- 2026-10-21 的第一版是 show 一个 widget 上去的，那会往 window stack 里
    -- 永久塞一个东西：KOReader 判断「该退出了」靠的就是栈空
    -- (UIManager:run 的 `repeat ... until self._exit_code`)，栈非空 ⇒ 关掉
    -- 文件管理器后不再触发退出，人就卡在一片白屏上，before_exit 根本轮不到。
    -- 这里一个 widget 都不进栈，画完直接刷，退出流程完全不受影响。
    local bb = Screen.bb
    bb:paintRect(0, 0, w, h, Blitbuffer.COLOR_WHITE)
    for _, child in ipairs(root) do
        child:paintTo(bb, child.x or 0, child.y or 0)
    end
    Screen:refreshFull(0, 0, w, h)

    -- 刷新是交给驱动异步做的。os.exit 太快会把还没处理完的刷新截断，
    -- 屏幕就停在半张图上。一秒足够一次全刷走完。
    os.execute("sleep 1")
end)

if not ok then
    local f = io.open("/user/r7s_chooser.log", "a")
    if f then
        f:write(os.date("%H:%M:%S ") .. "exit-hint: " .. tostring(err) .. "\n")
        f:close()
    end
end
