-- R7s：把启动首帧的全屏刷新提升为 GC16，避免 logo → 书架的整页换图留下残影。
--
-- 【历史】本补丁曾经还包含一步「铺黑 + refreshFull」，用来盖掉「文件浏览器
-- 页面上残留一块黑色圆角矩形」。2026-10-21 查实那块黑是 /eink_test_b300 在
-- 进度条被 kill 前多画的 3 段（60x40x3 = 180x40），不是靠铺黑该去覆盖的东西。
-- 在 startqpe 里同时 kill progress.sh + eink_test_b300、并把 progress.sh 的
-- -f 4 改成 -f 1026 之后，真机重启黑块消失 ⇒ 铺黑那一步已删除，只保留 hook。
--
-- 下面这段是当时的取证记录，留作背景，不必再照做：
--
-- 当时量到的黑块宽度恒为 42 画布像素，与 Qtopia 开机进度条
-- (/opt/image/opt/Qtopia/etc/boot_refresh_times = 10X1560Y995W40H600，W=40~42)
-- 一致，因此判定是进度条留下的 e-ink 残留（这个判定是对的，只是「清理手段」
-- 走错了方向：该从源头掐掉多余的绘制，而不是事后铺黑去盖）。
--
-- == 取证手段（本机唯一可靠的一条）==
-- ffi/framebuffer_sunxi.lua 自带提交追踪，每次 DISP_EINK_UPDATE2 前后写
-- /user/ko_submit.log（`S#n ... wfm= flash= xywh=` / `R#n ret= dt=`）。
-- fb0 和 mmap 都读不出面板内容（走 ION buffer），所以调刷新必须先看这个日志。
--
-- == 三次实测，逐个排除了三条路 ==
-- 1) 只铺白一次：dt 从 252ms 掉到 29ms —— 相邻两次提交内容相同，被驱动按
--    「工作 buffer 未变化」合并丢弃，等于没刷。
-- 2) 铺白 + 铺黑 + 铺白：有效（残留消失），但多闪一次、还多一段纯白，
--    观感差。
-- 3) 只把首帧提升为 GC16（不铺黑）：dt=26ms —— GC16 对「缓冲区与面板相同」
--    的像素同样不做驱动，白→白区域被跳过，等于没清。
--
-- 结论：**必须让缓冲区内容与面板不同**，驱动才会逐像素驱动。
-- 所以铺一屏黑（buffer=黑，panel=白 → 全屏都要驱动），紧接着让首帧用
-- GC16 把「黑 → 书架画面」（全画面变化）刷上去。这一趟本身就把残留覆盖掉，
-- 不需要再补一次纯白。
--
-- == 2026-10-21 16:31 收工：铺黑这一步已删除 ==
-- 真因查实了：那块黑来自 /eink_test_b300 在进度条被 kill 前多画的 3 段
-- （60x40x3 = 180x40），不是需要靠铺黑去「覆盖」的残留。
-- 修法是在 /opt/script/startqpe 的 stop_boot_progress() 里同时 kill
-- progress.sh 和 eink_test_b300，并在 /opt/script/progress.sh 把
-- -f 4 改成 -f 1026（DU_RECT，只刷自己的 40x60 矩形，不全屏闪）。
-- 真机重启后书架黑块消失 ⇒ 铺黑这一趟纯属额外开销，只换来一次全屏黑闪。
-- 现在只保留「首帧提升为 GC16」：logo → 书架本身是整页换图，本来就要刷，
-- 提升波形不增加闪烁次数；不提升则会用 ui/fast 局刷留下残影。
--
-- == 为什么一个 widget 都不 show（上一版的教训）==
-- 2026-10-21 的第一版 UIManager:show 了一个全屏 Frame 且从不 close，
-- 那个 widget 永久占据 window stack 底部。KOReader 判断「该退出了」的依据是
-- window stack 变空（UIManager:run 的 `repeat ... until self._exit_code`），
-- 栈永远非空 ⇒ 关掉文件管理器后不触发退出 ⇒ 那片白被重绘到屏上，用户看到
-- 「白屏 15 秒无响应」，before_exit 补丁也没机会跑（一个字的提示都没有）。
-- 现在只画 buffer + 发刷新 + hook 一次刷新决策，退出链路完全不受影响。
--
-- 失败不影响启动：整段 pcall，出错只写一行日志。

local ok, err = pcall(function()
    local UIManager  = require("ui/uimanager")
    local Device     = require("device")

    local Screen = Device.screen
    local w, h = Screen:getWidth(), Screen:getHeight()

    -- 只装 hook，不再动缓冲区。
    -- 早先这里还有一步 bb:paintRect(全屏黑) + Screen:refreshFull()，用来把
    -- 开机进度条残留「盖掉」。残留真因已修（见文件头），那一步就只剩下一趟
    -- 全屏黑闪的副作用了，删掉。

    -- 把 app 的第一帧全屏刷新提升为 GC16。
    -- logo → 书架是整页换图，这一趟本来就要全屏驱动；提升波形只是让它用
    -- GC16 做干净，不会多闪一次。反之若不提升，KOReader 会用 ui/fast 局刷，
    -- 全屏换图必然留残影。
    local orig_refresh = UIManager._refresh
    local armed = true
    -- 保险丝：万一首帧一直不是全屏刷新，观察若干次后放弃，
    -- 不要把 hook 永久挂在刷新热路径上。
    local budget = 12

    function UIManager:_refresh(mode, region, dither)
        if armed and mode then
            budget = budget - 1
            local fullscreen = (not region)
                or (region.w >= w * 0.9 and region.h >= h * 0.9)
            if fullscreen and (mode == "fast" or mode == "ui" or mode == "partial") then
                armed = false
                mode = "full"
            elseif budget <= 0 then
                armed = false
            end
        end
        return orig_refresh(self, mode, region, dither)
    end
end)

if not ok then
    local f = io.open("/user/r7s_chooser.log", "a")
    if f then
        f:write(os.date("%H:%M:%S ") .. "boot-clear: " .. tostring(err) .. "\n")
        f:close()
    end
end
