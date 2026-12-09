-- r7s-configdialog-flashui-patch.lua -- 设置面板切 tab 之后，请求一次
-- **整屏 flashui**（上游自己用来「闪一下避免鬼影」的刷新模式）。
--
-- Install: copy into KOReader's patch directory as:
--     /user/koreader/patches/2-r7s-configdialog-flashui.lua
-- (apply.sh does this.)
--
-- == 用户报的现象（2026-11-08 11:05 的照片）==
--   底部设置面板里，**文字间距**那一行的灰色药丸上叠着「96」（那是另一个 tab 的
--   Zoom DPI 值，`creoptions.lua:339`），**文字扩展**那一行是好几块互相重叠的
--   深色圆角块；用户原话：「底部菜单栏展示的时候，试过几次切换，底部 tab 灰色
--   选项还是重叠，或者就是展示效果发白」。
--
-- == 根因（三段证据）==
--   1. **这块面板的局部刷新是 1 阶的**：只把新的黑打上去，**原来黑的地方擦不掉**，
--      中灰（>~128）直接被抹成白。⇒ 局部刷新**既擦不掉旧墨，也画不出中灰**。
--      （项目已有实证：`r7s-buffer-restore-patch.lua` 头部 v9.6 记录，
--        「e-ink 的局部刷新只把新的黑打上去，原来黑的地方不会被擦成白」。）
--   2. KOReader 的设置面板切 tab 时请求的刷新模式是 **"ui"**
--      （`configdialog.lua:961 onShowConfigPanel` ⇒ `return "ui", refresh_dimen`）
--      ⇒ 局部刷新 ⇒ **上一个 tab 的墨留在屏上**，新 tab 的内容画在它上面 = 叠块。
--   3. **上游自己知道这件事**：触摸菜单弹出/关闭都请求**整屏 flashui**
--      （`touchmenu.lua:971` 原文：*"We don't pass a region in order to ensure a
--      full-screen flash to avoid ghosting"*）—— 设置面板没享受到同一个待遇。
--
-- == 证据（真机三方对账，2026-11-08）==
--   * **缓冲真值**（11:07 dump，`/tmp/ko_dump.png`）：三个设置行都**干净**
--     ——「文字间距」只有一个灰药丸（中）、「文字扩展」只有一个灰药丸（无），
--     连通域分析只有 **2 个**实心灰块（241×75 / 242×75，mean=141）。
--   * **照片**（11:05）：同一块屏幕上却有「96中」叠字 + 多块重叠圆角。
--   ⇒ **叠块不在缓冲里，只在面板上** ⇒ 正是「1 阶局部刷新擦不掉旧墨」。
--
-- == 这个补丁做什么 ==
--   面板被重建（= 切了 tab，或刚打开）之后，**额外请求一次整屏 flashui**：
--   端口层（`fb_sunxi.device.lua` v12）看到 flashui 就会：
--     * 用**非局部的 16 阶波形**（整屏 CLEAR）重刷 ⇒ **旧墨被清掉**；
--     * 中灰药丸以 **16 阶**画出来 ⇒ **不再发白**。
--   ⇒ 这是**上游自己的语义**，不是我们替 KOReader 决定刷什么。
--
-- == 为什么 hook `ConfigDialog:update()` 而不是 `onShowConfigPanel` ==
--   `update()` 是**面板被重建**的唯一入口（`onShowConfigPanel` 内部调它，
--   `init()` 也调它）⇒ 切 tab 一定经过它 ⇒ 挂在这里最稳，
--   不依赖「ShowConfigPanel」事件怎么派发。
--   （实测：本版本 KOReader 里 `"ShowConfigPanel"` 这个事件名只在
--     `configdialog.lua:750`（发）出现，**没有对应的处理函数**，
--     所以事件链本身不可靠。）
local ok, err = pcall(function()
    local UIManager = require("ui/uimanager")
    local Screen = require("device").screen
    local ConfigDialog = require("ui/widget/configdialog")

    -- 只装一次（userpatch 可能被重复加载）
    if ConfigDialog.__r7s_flashui_installed then return end
    ConfigDialog.__r7s_flashui_installed = true

    local orig_update = ConfigDialog.update
    ConfigDialog.update = function(self)
        local r = orig_update(self)
        -- 面板刚被重建 ⇒ 追加一次**整屏 flashui**。
        --
        -- ⚠️ 用 `setDirty(nil, func)` 而不是 `setDirty(self, ...)`：
        --   * 形状与上游 `ConfigDialog:onCloseWidget` 完全一致（那边就是
        --     `UIManager:setDirty(nil, function() return "partial", ... end)`）；
        --   * 这个 refresh func 在 **`_repaint` 的「执行待处理 refresh」阶段**被调用
        --     ⇒ **在 widget 画进缓冲之后** ⇒ 端口提交时缓冲已经是新内容
        --     ⇒ 整屏 CLEAR 刷上去的就是**正确的新画面**。
        --   * 它会与本帧待提交的刷新**合并**（`uimanager.lua:1104 _refresh`）：
        --     区域变成整屏、模式取更强的那个 ⇒ `flashui`(7) > `ui`(3)
        --     ⇒ 整块以 flashui 提交 ⇒ 端口走 16 阶 + 能擦的那条路。
        pcall(function()
            UIManager:setDirty(nil, function()
                return "flashui", Screen:getSize()
            end)
        end)
        return r
    end
end)

if not ok then
    -- 坏掉的补丁绝不能成为 KOReader 起不来的理由
    require("logger").warn("r7s configdialog flashui patch: could not install:", err)
end
