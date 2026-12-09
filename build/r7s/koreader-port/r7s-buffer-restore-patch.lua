-- R7s：widget 关闭 ⇒ **把缓冲还原** + 对那块区域**普通刷新**一次
--      （治「局部刷新之后展示残影」——用户 2026-10-29 21:38 拍到的叠字）
--
-- == v9.6（2026-10-31 晚）：**残影的真正根因 = 局部波形不清墨**；加「可切换的清墨策略」==
--
--   用户 2026-10-31 上午连拍两张照片（09:30 / 09:58）报「残影」。
--   v9.5 修掉了第一张（设置菜单整屏帧被驱动丢掉），**第二张是另一种形态**：
--   面板上是「正文压着设置菜单和弹窗」，**而缓冲里是干净的正文页**。
--
--   == 关键证据链（照片 + 账本 + 缓冲 PNG 三方对齐）==
--
--   * 用户澄清：**「提交」= 我问卷的提交按钮** ⇒ 残影出现时**用户根本没碰设备** ⇒
--     触发源不是触摸，而是**后台刷新**（60 s 的状态栏条 / 我们的闲置抛光）。
--   * 账本（09:56:30~09:59:02）：最后一次整屏帧是 `S#33`（09:56:53.106）；
--     之后**只有 31×1404 的窄条**（状态栏，60 s 一条）⇒ **面板停在 09:56:51 那一帧**
--     ⇒ 面板显示的是 2 分钟前的旧画面，而缓冲早就干净了（09:59:02 的 dump 是干净正文页）。
--   * 照片里那三层（正文 + 设置菜单 + 「不可用」词典面板）**在缓冲里根本不存在**
--     ⇒ 面板上那层「正文」不是缓冲画上去的，是**面板自己留着的旧墨**。
--
--   == 机制：GL16（局部波形）**不清墨** ==
--
--   e-ink 的局部刷新只把「新的黑」打上去，**原来黑的地方不会被擦成白** ⇒
--   菜单/对话框用局部波形画上去时，它的**白底盖不住**下面的正文 ⇒
--   面板上留下「正文压着菜单」的鬼影，**缓冲里却是干净的**。
--   ⇒ 这正是 KOReader 自己知道的：触摸菜单弹出/关闭都请求**整屏 flashui**
--     （touchmenu.lua:971 注释：*"We don't pass a region in order to ensure a
--     full-screen flash to avoid ghosting"*）—— **整屏 GC16 才是清墨的那一步**。
--   ⇒ 而我们 v9.2~v9.5 为了「不要整屏黑白闪」把 flashui 降级成了 GL16 ⇒ 残影就此出现。
--   ⇒ **「整屏黑白闪」与「残影」是同一枚硬币的两面**（闪 = 清墨的代价）。
--
--   == v9.6 的做法：把「清墨」做成**可切换的三档**，用真实波形去清，不再猜 ==
--
--     `/user/r7s_menu_wave`（**实时生效**，不用重启）：
--       * `ui`（默认）：**现状** —— 局部 GL16，不闪、不清墨 ⇒ 残影仍在。
--       * `a2`   ：菜单/对话框出现或消失后，对**它那块**补一帧 **A2**
--                 （`EINK_A2_MODE=16`）—— **清墨但不黑白闪**。
--                 KOReader 前端本来就有这个模式（`uimanager.lua:1065`
--                 `refresh_methods.a2 = Screen.refreshA2`），我们的端口也有
--                 `refreshA2Imp`（`fb_sunxi.device.lua:416`）⇒ **不用改端口**。
--       * `gc16` ：同一块补一帧 **GC16**（会闪，但**只闪菜单那块**，不是整屏）。
--   ⇒ 三档都能在真机上比出来，谁好谁坏由**人眼**判（面板像素读不回来）。
--
--   == 为什么 A2 要「补一帧」而不是改刷新模式 ==
--
--   KOReader 的刷新合并按 `refresh_modes` 数值取大者
--   （`uimanager.lua:1081 update_mode`），而 **a2=1 是最低优先级**
--   ⇒ 任何相交的 `ui`(3)/`partial`(4) 请求都会把 a2 **盖掉** ⇒ 走
--     `setDirty(..., "a2")` 不可靠。
--   ⇒ 改成**直接补一帧**（绕过 KOReader 的刷新队列）：
--     在 `_repaint` 之后、调端口的 `refreshA2Imp`/`refreshFullImp`，
--     **传 UI 坐标**（端口内部自己换算成内存坐标，见 `fb_sunxi.device.lua:212-213`）。
--     ⇒ 这帧排在 KOReader 那一帧**之后** ⇒ 面板最后看到的是清过墨的画面。
--
-- == v9.5（2026-10-31 上午）：降级目标改成可合并的 `"ui"` ==
--
--   v9.5 的结论（保留在下面 v9 一节的注释里）：no-merge 的帧被驱动丢掉 ⇒
--   面板永远停在旧内容 ⇒ 残影。降级目标从 `"[ui]"` 改成 `"ui"`。
--   ⚠️ 但 v9.6 证明：**那只治了「帧被丢」这一种**，没治「局部波形不清墨」——
--     两张照片里第二张就是后者。
--
-- == v9（2026-10-30 晚）：**降级 KOReader 显式请求的闪**，残影改由局部 GC16 擦 ==
--
--   用户 2026-10-30 下午实测：「阅读时还是有刷新残留」「长按拖拽时屏幕闪得厉害」。
--
--   == ⚠️ 归因翻案（v8 的判断是错的，这里记下来别再走回头路）==
--
--   v8 的结论是「闪的大头 = KOReader 的 partial→full **升格**」。
--   v8 上机后真机账本**直接否掉了它**：升格计数器 `refresh_count` **全程是 0**
--   （任何显式的整屏刷新都会把它重置回 0，`uimanager.lua:1135-1137`），
--   ⇒ 这些闪**根本不是升格来的**。
--
--   **真正在闪的是 KOReader 自己显式请求的**：
--     * `ui/widget/touchmenu.lua:754` —— 触摸菜单**弹出**时 `refresh_type = "flashui"`
--     * `ui/widget/touchmenu.lua:971` —— 触摸菜单**关闭**时
--       `UIManager:setDirty(nil, "flashui")`
--       （KOReader 自己的注释：*"We don't pass a region in order to ensure a
--       full-screen flash to avoid ghosting"* ⇒ **不带区域 = 整屏闪**）
--     * `ui/widget/menu.lua:1505` —— 斜向滑动时 `setDirty(nil, "full")`
--     * `ui/widget/inputdialog.lua:522` / `multiinputdialog.lua:298` —— 整屏 flashui
--
--   ⇒ **「长按」弹出触摸菜单 = 弹出闪一次 + 关闭闪一次，两次都是整屏黑白闪**
--   ⇒ 这就是用户说的「长按拖拽时屏幕闪得厉害」。
--   ⇒ 而且那次整屏 GC16 **既是闪的来源、也是清残影的手段**
--   （KOReader 用整屏闪来清菜单留在面板上的鬼影）⇒ 这是一个**取舍**，不是单纯的 bug。
--
--   == v9 的取舍：闪让给「局部」，整屏不闪 ==
--   * **交互期**（最近 `FLASH_GUARD_IDLE` 秒内有输入 / 正在滚动）：
--     把 KOReader 显式请求的 `full`/`flashui` **降级成 `ui`**(GL16，不闪)、
--     `flashpartial` → `partial` ⇒ 操作过程中**一次黑白闪都没有**。
--   * **残影**改由**我们自己的局部 GC16**（polish，只闪 widget 那一小块）擦，
--     而且只在**用户闲下来**时才发 ⇒ 不打断交互，闪的面积也小得多。
--   * KOReader 的升格（`FULL_REFRESH_COUNT`）同样在交互期关掉（`= 0`）。
--
--   == v9 ②：闲置整屏 GC16 **默认不做** ==
--   用户实测反馈：「我啥也没动突然全刷一下，这个方案就是智障」⇒ 默认关，
--   要开必须显式 `touch /user/r7s_idle_full_on`（实时生效，不用重启）。
--   残影的主力现在是**局部** polish，不是整屏。
--
-- == v9.3（2026-10-30 晚 2nd 轮）：**polish 改队列，不再合并** ==
--
--   用户复测 v9.2 后仍然说：「长按选中文字还是全屏闪」。
--   真机账本（用户自己重启后的那次开机，up 0~160 s）把原因钉死了：
--
--     * 整个长按过程（up≈115~135 s）**一帧 GC16 都没有** ⇒ KOReader 自己那些
--       整屏 flashui **确实被降级掉了**（v9 的修法生效）。
--     * 唯一的 GC16 出现在 **up=139.63 s**，`mode=flashui guard=0`
--       —— guard=0 ⇒ 不是交互期 ⇒ 这是**我们自己**的 polish 发的。
--     * ⚠️ 那次 polish 请求的是**菜单那块** `1263x545`（占屏 26%），
--       **实际刷出来的帧却是整屏** `0,0,1872,1404`。
--
--   ⇒ 根因 = **我们自己的 `merge_rect`**：v9.2 把所有待擦区域**合并成一个
--     包围盒**。菜单那块 `1263x545` 与另一块**整屏** `1404x1872`
--     （`FrontLightWidget` 的 dimen 就是整屏，见下面 v7 节的实测订正）
--     一合并 ⇒ 包围盒 = 整屏 ⇒ **局部 GC16 变成整屏黑白闪**。
--     ⇒ 用户看到的「长按拖拽时闪得厉害」就是这么来的。
--
--   == v9.3 三条修法 ==
--   ① **polish 改队列**：一次只擦一块，各擦各的，**不再合并**
--      ⇒ 菜单那块就只闪菜单那么大（26% 屏面），不是整屏。
--   ② **单块超过屏面 80% ⇒ 直接放弃**（`polish_skipped note=too_big`）：
--      这么大一块本来就≈整屏（多半是「整屏换图的 widget」关闭时留下的），
--      为它做一次 GC16 ≈ 整屏闪 ⇒ 不如不做；而且那种 widget 关闭时
--      本来就会整屏重绘，残影由那次重绘覆盖。
--   ③ **show / close 也算「用户活动」**：v9.2 只看 `handleInputEvent`，
--      而**长按期间手不动 ⇒ 没有新的输入事件** ⇒ 闸门 2 秒后自己打开
--      ⇒ 菜单关闭那一瞬的整屏 GC16 照样漏出去。
--      ⇒ 现在 `show`/`close` 也更新「最近活动时间」⇒ 菜单活动期间闸门**一直关着**。
--
--   附带：`FLASH_GUARD_IDLE` 2 → 2.5 s、`POLISH_IDLE_DELAY` 3 → 3.5 s。
--
-- == v8（2026-10-30 傍晚）：把「闪」的时机收进我们自己手里 ==
--   ⚠️ **本节的归因已被 v9 推翻**（升格不是主因，见上）⇒ 保留它是为了记下
--      「为什么会判断错」：只读代码推不出「谁在发闪」，必须看真机账本里的
--      `refresh_count` 到底动没动。
--
--   用户 2026-10-30 下午实测：「阅读时还是有刷新残留」「长按拖拽时屏幕闪得厉害」。
--   真机账本（当前开机 778 帧）把两条都定案了：
--
--   **A. 闪屏的大头是 KOReader 自己发的，不是残影补丁发的**
--      `uimanager.lua:1163-1174` 的「partial → full/flashui」**升格**：
--      每 `FULL_REFRESH_COUNT`(=6) 次 `"partial"` 刷新，下一次就被升格成
--      `"full"`(无 region ⇒ 整屏) 或 `"flashui"`(有 region) ⇒ 面板黑白闪一下。
--      当前开机 **171 帧 GC16** 里 **115 帧是它发的**（96 全屏 + 19 局部），
--      我们补丁自己发的只有 56 帧（全是**局部**的，51/56 区域精确吻合，
--      **0 次**被合并升级成全屏 ⇒ 抛光本身是干净的）。
--
--   **B. 拖拽中那一下是我们自己的 polish**
--      旧判据只看「有没有新的 widget 活动」，**不看用户是否还在操作**。
--      实测 polish 触发时距最近一次输入中位数只有 **1.16 s**（34/56 在 2 s 内）；
--      拖拽窗口 up=12187..12198 抓到一次：对话框关闭后 3 s，拖拽还没停，
--      落了一帧 `GC16 663,71,545,1263`（S#284）。
--
--   **C. 残留不是缓冲级的**
--      129 次 close 里 122 次还原成功、7 次是 `nochange`（缓冲本来就对）
--      ⇒ **close 路径的缓冲还原是好的**。残留是**面板级 e-ink 残影**：
--      只有 GC16 能清，而 GC16 现在要么落在用户操作时（闪），要么压根没有
--      （升格只在有 partial 刷新时才会走到）。
--
--   == v8 四条修法 ==
--   ① **交互期一律不闪**：hook `UIManager:_refresh`，「最近有输入」
--      （`FLASH_GUARD_IDLE` 秒内）或 `currently_scrolling` 时把
--      `self.FULL_REFRESH_COUNT` 置 **0** —— 升格的前提就是
--      `FULL_REFRESH_COUNT > 0`（uimanager.lua:1163）⇒ 升格整条被掐断。
--      空闲时恢复用户设置里的值（跟随 `setRefreshRate` / 夜间模式）。
--   ② **polish 真空闲才发**：判据从「没有新 widget 活动」改成
--      「距最后一次输入 ≥ `POLISH_IDLE_DELAY`」⇒ 拖拽中绝不发。
--   ③ **不再丢区域**：以前「限速 / 滚动中」是**直接 return 丢掉**那块待擦区域
--      （`pending_polish` 在检查**之前**就被清空了）⇒ 那块残影**永远不会被擦**。
--      现在改成**重新排**（推迟，不丢）。
--   ④ **闲置整屏 GC16**：升格被接管之后，清残影的责任落到我们自己身上。
--      停手 `IDLE_FULL_DELAY` 秒后，若**自上次整屏 GC16 以来屏幕动过**，
--      整屏 GC16 一次（每 `IDLE_FULL_INTERVAL` 最多一次）——
--      这正是 Kindle 那一类阅读器的行为（滚动停了会自己整屏清一次）。
--      间隔可以用设备文件 `/user/r7s_idle_full_interval`（秒）**实时调**，
--      `/user/r7s_idle_full_off` 存在 ⇒ 整条不做（都不用重启）。
--
-- == v7（2026-10-30 11:5x）：还原区域取自 `widget.dimen`，**不再扫屏幕缓冲** ==
--
--   v4~v6 用「快照与当前缓冲的像素差分」来算 widget 实际画到哪，真机实测
--   `diff=170 ms`（每次 close 都是）。换成块粗扫也没用 —— 纯算法在堆上 7 ms，
--   进真机还是 170 ms ⇒ **瓶颈是读屏幕缓冲本身**（ION/DMA 内存，非缓存，
--   读它比读普通堆慢 5 倍以上）。⇒ 想省这 170 ms 只有一条路：**不读它**。
--
--   现在默认取 `widget.dimen`（KOReader 的 widget 就是按 dimen 布局并绘制的），
--   dimen 缺失 ⇒ 退回整屏。
--   ⚠️ 实测订正（2026-10-30 12:0x，读的是 `f673b695` 那版的账本）：
--      **`FrontLightWidget` 的 dimen 不是 nil，是整屏 `1404x1872`**
--      （账本行：`cls=FrontLightWidget dimen=1404x1872`）。
--      ⇒ 它走 `dimen` 分支，但区域 = 整屏 ⇒ 还原时仍要**写** 2.6 MB 屏幕缓冲。
--      预估 total 从 170 ms 降到 30~60 ms（写屏幕比写堆慢 5 倍），**不是个位数**。
--   代价：widget 若画到自己 dimen **之外**，那块不会被还原（测试里有一条专门
--   盯着这个取舍）。核对用 `/user/r7s_diff_verify`（存在则走差分），实时生效。
--
-- == 根因（2026-10-30 真机定位，证据链见 docs/handoff/2026-10-30-ghost-after-close-rootcause.md）==
--
--   KOReader 的屏幕缓冲（`Device.screen.bb`）是**持久**的：
--   关掉一个 widget 并不会清缓冲，底下的 widget 只重画**它自己那几块**
--   （文件管理器只画行与页脚），两块之间的**空隙**于是留着上一个 widget 的像素。
--   面板只忠实显示缓冲里的内容 ⇒ 那一块的旧墨迹**永久**留在屏上。
--
--   真机证据（2026-10-29 21:38，用户提供的照片）：
--     * 照片里「文件管理器」是**活的**（底部时钟在走），而「前光 / 夜间模式 /
--       网络 / 屏幕 / 手势」那叠设置菜单是**陈旧墨迹** ——
--       `frontend/ui/widget/menu.lua:53` 显示菜单是不透明白底，
--       活着的菜单不可能和底下的文件行叠印。
--     * 那一段帧迹里有一帧 `S#62 mode=0x80000004 wfm=4 flash=true` ——
--       **GC16 闪**，波形是能消残影的，可残影**还在**
--       ⇒ 面板上那点旧墨迹不是「面板没清」，而是**缓冲里就是这份陈旧内容**
--       ⇒ 闪只是把它又忠实地画了一遍。
--
-- == 修法（show 快照 / close 还原 / 再刷新）==
--
--   1. `UIManager:show`  → 把屏幕缓冲**整块快照**下来。
--   2. `UIManager:close` → 把快照**贴回**缓冲（v5：只贴「差分出来的那块」，
--                          v4：整块贴回；两者效果等价，整块更粗）
--                          ⇒ 缓冲回到「这个 widget 盖住之前」的样子，
--                            它的墨迹不在缓冲里了。
--   3. 再对**它真正画到的那块**发一次刷新（v6：**普通 `"ui"` 刷新 = GL16，不闪**）
--                          ⇒ 面板这一块立刻拿到**正确像素**（叠字当场消失），
--                            而且**不占面板** ⇒ 交互不卡。
--   4. v6 新增：**闲下来再擦一次残墨** —— 把要擦的区域攒起来，等 ~3 s 没有
--      任何 widget 活动才发**一次** GC16+flash（合并成一个区域）。
--      e-ink 的物理残墨（黑字刷回白留下的浅灰影子）只有 GC16+flash 能擦干净。
--
--   第 3 步的「哪一块」= **快照与当前缓冲的像素差分包围盒**
--   （v5 改；v4 用的是 `widget.dimen`）。
--   理由：`dimen` 是 widget **声称**要占的地方，不是它**实际画到**的地方。
--   2026-10-30 真机实测：自测 widget 的黑块画在 dimen 之外
--   ⇒ 按 dimen 闪 ⇒ 面板上留了一条黑条（而缓冲是干净的）。
--
--   为什么第 2 步不能省：面板显示的就是缓冲的内容，缓冲里是陈旧的 ⇒ 刷也没用。
--
--   ⚠️ **为什么第 3 步不能用 `"flashui"`（v4/v5 的做法）**：
--   用户 2026-10-30 实测「**整个交互都卡**」。GC16+flash 是**全面板**黑白闪周期
--   （~1~3 s），期间驱动的 disp pipe 一直 busy ⇒ **之后任何刷新**都在
--   `disp_ioctl` 的 "Has image to be processed" 轮询里阻塞 ⇒ UI 线程被卡住。
--   而且 KOReader 的 `_refresh` 会把**相交**的刷新区域合并、模式取优先级高的
--   ⇒ 我们的 `flashui`(7) 把底下 widget 的普通 `ui`(3) 刷新**升级成 GC16**。
--   ⇒ v6 拆成「普通刷新（立刻）+ 残墨抛光（闲下来时）」两步。
--
-- == 为什么用「裸 memcpy」而不是 `bb:blitFrom()` ==
--
--   `bb:copy()` 本身就是 malloc + 整块 `ffi.copy`（快，且与旋转无关）⇒ 快照用它。
--   但 `bb:blitFrom()` 在**带旋转**的缓冲上会退化成逐像素的 Lua 慢路径
--   （`blitbuffer.lua:1229`：`self:getRotation() ~= 0` ⇒ `blitDefault`
--     ⇒ 每像素一次 `setPixel`）
--   ⇒ 1404×1872 = 260 万像素逐个画 ⇒ 几秒一帧，绝不能用。
--   ⇒ **还原也用裸 memcpy**（整块贴回），同样快、同样与旋转无关。
--
-- == 覆盖范围的变化（2026-10-30）==
--
--   v3 只拦 `covers_fullscreen` 的 widget。实测设置菜单关闭时**没有** P# 事件
--   ⇒ 它根本不走那条路（KOReader 的 Menu widget 自己不设 `covers_fullscreen`）
--   ⇒ **v3 从来没覆盖到它**，这就是「前光亮度 dialog 消失后残影」的漏网原因。
--   v4 改成**所有 widget 都管**（快照栈按 widget 身份配对）。
--
--   代价：每次 `show` 多一次 2.6 MB 的 memcpy（~1 ms），
--   快照栈最多留 6 份（~16 MB；设备有 940 MB 内存，实测 MemFree 790 MB）。
--
-- == 取证 ==
--
--   决策事件追加到 **`/user/ko_submit.log`**（端口自己的提交帧迹也在同一个文件里）
--   ⇒ **事件与帧严格同序**，不靠两个文件的时钟去对齐（这台机器的墙钟会跳 8 小时）。
--   事件行格式（在 v3 的字段后面追加）：
--       <墙钟ms> P#<序号> up=<开机秒> action=<action> forced=<0|1> w=<地址>
--           stack=<窗口栈深度> dimen=<宽>x<高>
--           cls=<widget 类名> snap=<快照字节数> restored=<0|1>
--           region=<x,y,w,h>
--   另有一份人类可读的 `/user/r7s_fs_refresh.log`。
--
-- == 取证通道（无人值守验收用）==
--
--   往 `/user/r7s_dbg_cmd` 写一行命令（补丁每 0.5 s 轮询一次）：
--       dump      → 把当前屏幕缓冲存成 PNG（`/tmp/ko_dump.png`）+ 记窗口栈
--       stack     → 只记窗口栈（每个 widget 的类名 + dimen）
--       selftest  → **端到端自测**（见下），不需要人点屏幕
--       bench [N] → **量补丁自己的开销**：跑 N 轮 show/close，记 show/close 的
--                     CPU 耗时（`bench_done` 那行是汇总）⇒ 分不清卡顿来自
--                     「面板被闪刷占住」还是「补丁 CPU」时用它
--       full      → **整屏 GC16+flash**：刷掉面板上残留的旧墨
--                     （缓冲对、面板脏时用；面板像素读不回来，只能靠刷）
--       idlefull  → **立刻**做一次「闲置整屏 GC16」（不等空闲阈值；验 ④ 用）
--       flashstat → 打出闸门/节奏的当前状态（base/dirty/idle/待擦区域）
--   ⇒ 面板像素远程读不出来（fb0 是零填充诱饵、/dev/disp 没有读回 ioctl），
--     **缓冲真值**是唯一能自动判「缓冲里到底有没有陈旧墨迹」的东西。
--
-- == 端到端自测（`selftest`）==
--
--   无人值守时怎么证明「关掉 widget 之后缓冲真的被还原了」？做法：
--     1. 记下当前**整块缓冲**的采样校验和（弹之前）；
--     2. `UIManager:show` 一个**真的** `ButtonDialog`（模态、带白底，
--        `covers_fullscreen` 为 false —— 与设置菜单同型）；
--     3. 1.2 s 后记下「对话框开着」时的校验和（应当**不同**），然后关掉它；
--     4. 再 1.5 s 后记下校验和（应当与第 1 步**逐位相同**）。
--   ⇒ 第 4 步 == 第 1 步 ⇒ 缓冲被**原样还原**了 ⇒ 这就是修复的核心。
--   同时帧迹账本里应当出现一帧 `flash=true` 的 GC16（面板侧的旧墨由它清）。
--
--   为什么用真的 dialog 而不是「往缓冲里画个黑块」：后者只验证了 memcpy，
--   验证不到「show 时拍的快照」与「close 时贴回去的内容」是不是同一个东西。

local ok, err = pcall(function()
    local UIManager = require("ui/uimanager")
    local Device   = require("device")
    local Geom     = require("ui/geometry")
    local ffi      = require("ffi")
    local C        = ffi.C
    -- v9.6：**早声明**「清墨档位」——`queue_polish`（第 ~900 行）要用它，
    --   而它的定义在后面 ⇒ 不提前声明的话那里会解析成 **全局 nil**。
    require("ffi/posix_h")
    -- ⚠️ 必须先 loadlib：`ffi/png.lua` 在 **require** 时就会去取 lodepng，
    --   没有 loadlib 就直接报 `loadlib` 为 nil（2026-10-29 踩过）。
    pcall(function() require("ffi/loadlib") end)

    local trace_tv = ffi.new("struct timeval")

    local TRACE_LOG    = "/user/ko_submit.log"   -- 与端口的提交帧迹同一个账本
    local READABLE_LOG = "/user/r7s_fs_refresh.log"
    local DBG_CMD      = "/user/r7s_dbg_cmd"
    local DUMP_PNG     = "/tmp/ko_dump.png"
    local MAX_SNAPS    = 6

    local seq = 0

    -- ---------------------------------------------------------------- 工具

    -- 毫秒墙钟：与端口提交帧迹用**同一个时钟**（`ffi.C.gettimeofday`），
    -- 这样 P# 行与 S#/R# 行的时间戳列可以直接互相比较。
    -- （这台机器的墙上时钟会跳 —— 跳的是「值」，不是「间隔」；
    --   而我们靠的是同文件内的**先后顺序**，那是不受跳变影响的。）
    local function wall_ms()
        if pcall(function() C.gettimeofday(trace_tv, nil) end) then
            return tonumber(trace_tv.tv_sec) * 1000 + tonumber(trace_tv.tv_usec) / 1000
        end
        return os.time() * 1000
    end

    -- /proc/uptime 的第一段 = 开机以来的秒数（单调，不受墙钟跳变影响）。
    local function uptime()
        local f = io.open("/proc/uptime", "r")
        if not f then return -1 end
        local s = f:read("*l")
        f:close()
        return tonumber((s or ""):match("^(%S+)")) or -1
    end

    -- 自己的 pid（/proc/self/stat 的第一个字段）。
    local function self_pid()
        local f = io.open("/proc/self/stat", "r")
        if not f then return -1 end
        local s = f:read("*l")
        f:close()
        return tonumber((s or ""):match("^(%d+)")) or -1
    end

    local function write_line(path, line)
        local f = io.open(path, "a")
        if not f then return end
        f:write(line, "\n")
        f:close()
    end

    -- widget 的标识：KOReader 的 widget **没有统一的类名字段**
    -- （`Widget:extend` 只设元表，见 widget.lua:26-31）⇒
    -- 优先用 name / id；都没有就退到「元类表地址」（同一会话内稳定，
    -- 可与 KOReader 自己的日志对应）+ 单独的 title 字段。
    -- ⚠️ v9.4：优先用 `w.name` —— KOReader 里**一部分** widget 会在 `init()` 里
    --   写 `self.name = "ReaderUI"`（`apps/reader/readerui.lua:78`），
    --   所以「类名」实际上是**可选的 name 字段**，不是所有 widget 都有
    --   （选词菜单那个 1263x545 的就没有 ⇒ 只能打出 "table: 0x…"）。
    --   ⇒ 认不出名字时，用**元类表地址**（同一会话内稳定）跨帧比对：
    --   例如选词菜单恒为 `0xb68da400`，用它把两次出现的同一个 widget 对上。
    local function widget_class(w)
        if not w then return "-" end
        if type(w.name) == "string" and w.name ~= "" then return w.name end
        if type(w.id) == "string" then return w.id end
        if type(w.class) == "string" and w.class ~= "" then return w.class end
        local mt = getmetatable(w)
        local okc, cls = pcall(function() return mt and mt.__index end)
        if okc and type(cls) == "table" then
            local n = rawget(cls, "name")
            if type(n) == "string" then return n end
            local c = rawget(cls, "class")
            if type(c) == "string" then return c end
            return tostring(cls)
        end
        return "?"
    end

    local function widget_title(w)
        if not w then return "-" end
        if type(w.title) == "string" and w.title ~= "" then return w.title end
        return "-"
    end

    local function dimen_str(d)
        if not d then return "?" end
        return tostring(d.w) .. "x" .. tostring(d.h)
    end

    local function region_str(d)
        if not d then return "?" end
        -- ⚠️ v9.6f：待清墨的 widget 在 flush 前可能还没有 dimen ⇒
        --   这时候它是个 `{ widget = ... }` 的壳（没有 x/y/w/h）
        --   ⇒ 印成 "?"，别印成 "0,0,0,0"（那看着像「刷了 0 宽」）。
        local rw = tonumber(d.w) or 0
        local rh = tonumber(d.h) or 0
        if rw <= 0 or rh <= 0 then return "?" end
        return string.format("%d,%d,%d,%d", d.x or 0, d.y or 0, rw, rh)
    end

    -- 决策事件：写进**同一份帧迹账本**（与帧严格同序）。
    local function log_event(uimgr, action, widget, extra)
        extra = extra or {}
        seq = seq + 1
        local st = uimgr and uimgr._window_stack
        local n = st and #st or 0
        local up = uptime()
        local body = string.format(
            "P#%d up=%.2f action=%s forced=%s w=%s stack=%d dimen=%s",
            seq, up, tostring(action), tostring(extra.forced and 1 or 0),
            tostring(widget), n, dimen_str(widget and widget.dimen))
        body = body .. string.format(" cls=%s title=%s snap=%d restored=%d region=%s",
            widget_class(widget), widget_title(widget), tonumber(extra.snap) or 0,
            (extra.restored and 1) or 0, region_str(extra.region))
        if extra.note then
            body = body .. " note=" .. tostring(extra.note)
        end
        write_line(TRACE_LOG, string.format("%10.1f %s", wall_ms(), body))
        write_line(READABLE_LOG, string.format("%s up=%.2f %s",
            os.date("%Y-%m-%d %H:%M:%S"), up, body))
    end

    -- ------------------------------------------------- 屏幕缓冲：快照 / 还原

    -- 屏幕缓冲（`Device.screen.bb`）。本端口自己建了这个 framebuffer，
    -- KOReader 的各个界面就是往它上面画（`filemanager.lua:44`
    -- `local Screen = Device.screen`）⇒ 它就是「面板当前该显示什么」的真值。
    local function screen_bb()
        local s = Device and Device.screen
        return s and s.bb or nil
    end

    -- 快照**内存池**（v6）：
    --   `bb:copy()` 每次都是 `C.malloc(2.6 MB)` ⇒ 大块走 mmap ⇒
    --   每次都要 mmap + 650 次缺页 + munmap（还给内核）
    --   ⇒ 真机上不便宜，而且**反复 mmap/munmap 是在给内核添活**。
    -- ⇒ 复用：池里最多留 3 块；尺寸对不上（转屏/改分辨率）就丢弃重建。
    local SNAP_POOL_MAX = 3
    local SNAP_POOL = {}

    -- 整块快照：`bb:copy()` = malloc + 整块 `ffi.copy`（快、且与旋转无关）。
    -- 返回的对象带自己的 `data` 指针，记得 `free()`（或还回池子）。
    local function take_snapshot()
        local bb = screen_bb()
        if not bb then return nil end
        local n = tonumber(bb.stride) * tonumber(bb.h)
        for i = #SNAP_POOL, 1, -1 do
            local buf = SNAP_POOL[i]
            if tonumber(buf.stride) == tonumber(bb.stride)
                and tonumber(buf.h) == tonumber(bb.h) then
                table.remove(SNAP_POOL, i)
                local okc = pcall(function()
                    ffi.copy(buf.data, bb.data, n)
                end)
                if okc then
                    return { bb = buf, bytes = n }
                end
            else
                table.remove(SNAP_POOL, i)
                pcall(function() buf:free() end)
            end
        end
        local okc, cp = pcall(function() return bb:copy() end)
        if not okc or not cp then return nil end
        return { bb = cp, bytes = n }
    end

    -- 整块还原：**裸 memcpy**。
    -- ⚠️ 不能用 `bb:blitFrom()`：带旋转的缓冲会退化成逐像素 Lua 慢路径
    --   （`blitbuffer.lua:1229`），260 万像素逐个画 ⇒ 几秒一帧。
    local function restore_snapshot(snap)
        local bb = screen_bb()
        if not bb or not snap or not snap.bb then return false end
        local n = math.min(tonumber(snap.bytes), tonumber(bb.stride) * tonumber(bb.h))
        if n <= 0 then return false end
        local okc = pcall(function() ffi.copy(bb.data, snap.bb.data, n) end)
        return okc and true or false
    end

    local function free_snapshot(snap)
        if not snap or not snap.bb then return end
        local buf = snap.bb
        if #SNAP_POOL < SNAP_POOL_MAX then
            -- 还回池子（下次 show 直接复用 ⇒ 不再 mmap/munmap）
            table.insert(SNAP_POOL, buf)
        else
            pcall(function() buf:free() end)
        end
    end

    -- ----------------------------------------- 差分：这个 widget 实际画到了哪
    --
    -- 为什么不能直接拿 `widget.dimen` 当闪刷区域：
    --   `dimen` 是 widget **声称**要占的地方，不是它**实际画到**的地方。
    --   2026-10-30 真机踩到过：自测 widget 的 dimen 是 (100,100,640,160)，
    --   它却把黑块画在 (10,10)-(410,110) ⇒ 闪刷区域**没盖住黑块**
    --   ⇒ 面板上留了一条黑条（而缓冲是干净的）。
    -- ⇒ 改成**像素差分**：close 时把「快照」与「当前缓冲」逐字节比，
    --   差异的包围盒 = 这个 widget 真正动过的像素 = 该刷的区域。
    --
    -- 坐标系（别搞混）：
    --   * UI 坐标 = KOReader 画的、用户看到的：1404 宽 × 1872 高。
    --   * 内存（画布）坐标 = 缓冲的行/列布局：1872 宽 × 1404 高（stride 1872 字节）。
    --     ⚠️ 内存坐标**不是**面板上看到的位置 —— 面板上是转置后的 UI 图。
    --   两者关系由 `blitbuffer.lua:781 getPhysicalRect`（rotation 3）给出：
    --       memory = (UI_y, self.h − (UI_x + UI_w), UI_h, UI_w)
    --   反解：UI_x = self.h − py1 − 1、UI_y = px0、
    --         UI_w = py1 − py0 + 1、UI_h = px1 − px0 + 1
    --
    -- 耗时：整块 2.6 MB 先整块比一次（相同就直接返回），
    --   不同才逐行比 + 每行两次前缀二分 ⇒ 十几毫秒（本机 x86 实测 ~6 ms）。
    --
    -- ⚠️ **两条实现，选一条**：
    --   A. **指针 memcmp**（首选）：`ffi.C.memcmp` —— **零字符串分配**。
    --      ⚠️ LuaJIT **没有** `ffi.memcmp` 这个 helper（2026-10-30 实测：
    --      `attempt to call field 'memcmp'`），但 libc 的 `memcmp` 可以用
    --      —— 只是要先 `ffi.cdef` 声明（不声明就是
    --      "missing declaration for symbol 'memcmp'"）。
    --      零分配 ⇒ 真机 ARM 上不会给 GC 添垃圾（之前每行两次 `sub`
    --      ≈ 5 MB 临时字符串 ⇒ 会触发 GC）。
    --   B. **字符串比较**（fallback，设备上若 libc 声明不了就用它）：
    --      `ffi.string(ptr, len)` + Lua 的 `==`（内部就是 memcmp），
    --      只是每行要切两段字符串 ⇒ 有分配。
    --
    -- 「前 k 字节是否相等」是**单调**的（前缀相等 ⇒ 前面每个字节都相等）
    -- ⇒ 可以二分出这一行里**第一个**不同的字节。
    local HAS_MEMCMP = false
    pcall(function()
        ffi.cdef[[ int memcmp(const void *a, const void *b, size_t n); ]]
    end)
    pcall(function()
        -- ⚠️ `ffi.C.memcmp` 是 **cdata 函数指针**，`type()` 返回 "cdata"
        --   而不是 "function" ⇒ 判「非 nil」而不是判类型（2026-10-30 实测）。
        HAS_MEMCMP = (ffi.C.memcmp ~= nil)
    end)

    -- 实现 A：指针 memcmp（无分配）
    local function row_first_diff_c(pa, pb, off, stride)
        local lo, hi = 1, stride
        while lo < hi do
            local mid = math.floor((lo + hi) / 2)
            if ffi.C.memcmp(pa + off, pb + off, mid) == 0 then
                lo = mid + 1
            else
                hi = mid
            end
        end
        return lo - 1
    end

    local function row_last_diff_c(pa, pb, off, stride)
        local lo, hi = 0, stride
        while lo < hi do
            local mid = math.floor((lo + hi) / 2)
            if ffi.C.memcmp(pa + (off + stride - mid), pb + (off + stride - mid), mid) ~= 0 then
                hi = mid
            else
                lo = mid + 1
            end
        end
        return stride - lo
    end

    -- 行块粗扫的块高（行）。一次 `memcmp` 盖 32 行 = 32 × 1872 = 59904 B，
    -- 整屏只要 44 次 `memcmp` 就能判出「哪些块一个字都没变」。
    -- 局部 widget（只盖几十行）走这条路几乎零成本。
    local DIFF_BLOCK_ROWS = 32

    -- 一行里「第一个 / 最后一个」不同的**字节**下标（0 基）。
    --
    -- ⚠️ 先拿两端的**单字节**试探：widget 整块盖上去时（前光对话框、菜单这类
    --   全屏控件）行首行尾必然都不同 ⇒ **2 次 memcmp** 就够，不走二分。
    --   只有「差分落在行中间」时才退回二分（每次 22 次 memcmp）。
    --   2026-10-30：全屏 close 1404 行全部走二分 ⇒ 32k 次 memcmp/次 close。
    local function row_extent_c(pa, pb, off, stride)
        local f
        if ffi.C.memcmp(pa + off, pb + off, 1) == 0 then
            f = row_first_diff_c(pa, pb, off, stride)
        else
            f = 0
        end
        local l
        local last = off + stride - 1
        if ffi.C.memcmp(pa + last, pb + last, 1) == 0 then
            l = row_last_diff_c(pa, pb, off, stride)
        else
            l = stride - 1
        end
        return f, l
    end

    -- 实现 B：字符串比较（有分配，但不需要 libc 符号）
    local function row_first_diff(a, b, off, stride)
        -- 找「最小的 k，使得前 k 个字节里出现了不同」= 首个不同字节下标 + 1
        -- ⇒ 返回时减 1。（前缀相等是单调的，所以能二分。）
        local lo, hi = 1, stride
        while lo < hi do
            local mid = math.floor((lo + hi) / 2)
            if a:sub(off + 1, off + mid) == b:sub(off + 1, off + mid) then
                lo = mid + 1
            else
                hi = mid
            end
        end
        return lo - 1
    end

    -- 「末尾 k 字节是否不同」也是单调的 ⇒ 二分出**最后一个**不同的字节。
    local function row_last_diff(a, b, off, stride)
        local lo, hi = 0, stride
        while lo < hi do
            local mid = math.floor((lo + hi) / 2)
            local s = off + stride - mid
            if a:sub(s + 1, off + stride) ~= b:sub(s + 1, off + stride) then
                hi = mid
            else
                lo = mid + 1
            end
        end
        return stride - lo
    end

    -- 返回 (差分信息, 状态)：
    --   "same"  ⇒ 缓冲与快照**逐字节相同** ⇒ widget 一个像素都没动 ⇒ 无残影
    --   "diff"  ⇒ 有差异，差分信息里有**内存坐标**的包围盒（已按像素对齐）
    --   其它     ⇒ 差分不可用（调用方退回「整块还原 + widget.dimen」）
    local function diff_bytes(snap)
        local bb = screen_bb()
        if not bb or not snap or not snap.bb then return nil, "no_bb" end
        local stride  = tonumber(bb.stride)
        local h       = tonumber(bb.h)
        local w       = tonumber(bb.w)
        local sstride = tonumber(snap.bb.stride)
        local sh      = tonumber(snap.bb.h)
        if not (stride and h and w and sstride and sh) then return nil, "no_dims" end
        -- 布局必须一致，否则「整块 memcpy 还原」这个前提本身就不成立。
        if stride ~= sstride or h ~= sh then return nil, "layout_mismatch" end
        if w <= 0 or stride % w ~= 0 then return nil, "bad_stride" end
        local ps = stride / w            -- 每像素字节数（本机 1872/1872 = 1）
        local n = stride * h
        local minx, maxx, miny, maxy

        local path = "str"
        if HAS_MEMCMP then
            path = "memcmp"
            -- 实现 A：指针 memcmp（零分配）
            local okp, pa, pb = pcall(function()
                return ffi.cast("uint8_t*", snap.bb.data), ffi.cast("uint8_t*", bb.data)
            end)
            if not okp or not pa or not pb then return nil, "cast_fail" end
            -- ⚠️ **整段只包一次 pcall**，内层绝不再逐行包 ——
            --   原来是「每行 3 个 pcall + 3 个闭包」⇒ 一次全屏 close 要分配
            --   4212 个闭包。在 KOReader 那个几十 MB 的堆上，这点分配被 GC
            --   放大成 **180 ms**（真机 `total=180 diff=180 pre=0 orig=0 post=0`
            --   实测，见 docs/handoff/2026-10-30-ghost-flash-stall-lag-v6.md §10）。
            local oks = pcall(function()
                local y = 0
                while y < h do
                    local rows = math.min(DIFF_BLOCK_ROWS, h - y)
                    local off = y * stride
                    -- ① 先整块比：相同的块一个字节都不必再看
                    if ffi.C.memcmp(pa + off, pb + off, rows * stride) ~= 0 then
                        for r = 0, rows - 1 do
                            local roff = off + r * stride
                            -- ② 块内逐行，只为定位到底哪几行动了
                            if ffi.C.memcmp(pa + roff, pb + roff, stride) ~= 0 then
                                local f, l = row_extent_c(pa, pb, roff, stride)
                                if not minx or f < minx then minx = f end
                                if not maxx or l > maxx then maxx = l end
                                if not miny then miny = y + r end
                                maxy = y + r
                            end
                        end
                    end
                    y = y + rows
                end
            end)
            if not oks then return nil, "memcmp_fail" end
        else
            -- 实现 B：字符串比较（有分配）
            local okr, a, b = pcall(function()
                return ffi.string(snap.bb.data, n), ffi.string(bb.data, n)
            end)
            if not okr or not a or not b or #a ~= n or #b ~= n then return nil, "read_fail" end
            if a == b then return nil, "same" end
            for y = 0, h - 1 do
                local off = y * stride
                if a:sub(off + 1, off + stride) ~= b:sub(off + 1, off + stride) then
                    local okf, f = pcall(function() return row_first_diff(a, b, off, stride) end)
                    local okl, l = pcall(function() return row_last_diff(a, b, off, stride) end)
                    if not okf or not okl then return nil, "diff_fail" end
                    if not minx or f < minx then minx = f end
                    if not maxx or l > maxx then maxx = l end
                    if not miny then miny = y end
                    maxy = y
                end
            end
        end

        if not minx then return nil, "same" end
        -- 对齐到像素边界（ps > 1 时差分可能落在半个像素上）
        local x0 = math.floor(minx / ps) * ps
        local x1 = (math.floor(maxx / ps) + 1) * ps - 1
        local y0 = math.floor(miny / ps) * ps
        local y1 = (math.floor(maxy / ps) + 1) * ps - 1
        return { x0 = x0, x1 = x1, y0 = y0, y1 = y1,
                 stride = stride, ps = ps, w = w, h = h, path = path }, "diff"
    end

    -- 只把「差分出来的区域」从快照贴回缓冲（逐行 memcpy）。
    local function restore_region(snap, d)
        local bb = screen_bb()
        if not bb or not snap or not snap.bb or not d then return false end
        local stride = tonumber(bb.stride)
        local sstride = tonumber(snap.bb.stride)
        if not stride or not sstride or stride ~= sstride then return false end
        local bw = d.x1 - d.x0 + 1
        local bh = d.y1 - d.y0 + 1
        if bw <= 0 or bh <= 0 then return false end
        local okc = pcall(function()
            local pa = ffi.cast("uint8_t*", snap.bb.data)
            local pb = ffi.cast("uint8_t*", bb.data)
            -- 整行宽 ⇒ 一次 memcpy 搞定（整屏就是这一支：1404 行 → 1 次）
            if d.x0 == 0 and bw == stride then
                ffi.copy(pb + d.y0 * stride, pa + d.y0 * stride, bw * bh)
                return
            end
            for i = 0, bh - 1 do
                local off = (d.y0 + i) * stride
                ffi.copy(pb + off + d.x0, pa + off + d.x0, bw)
            end
        end)
        return okc and true or false
    end

    -- 内存坐标包围盒 ⇒ UI 坐标矩形（`setDirty` 的刷新区域走 UI 坐标）。
    local function diff_to_ui_rect(d)
        local bb = screen_bb()
        if not bb or not d then return nil end
        local h = tonumber(bb.h)     -- 内存布局的高 = 1404
        if not h or h <= 0 then return nil end
        local ps = d.ps or 1
        local px0 = math.floor(d.x0 / ps)
        local px1 = math.floor(d.x1 / ps)
        local py0 = math.floor(d.y0 / ps)
        local py1 = math.floor(d.y1 / ps)
        -- 反解 getPhysicalRect(rotation 3)
        return { x = h - py1 - 1, y = px0,
                 w = py1 - py0 + 1, h = px1 - px0 + 1 }
    end

    -- ------------------------------------------------- GC16 闸门（v8）
    --
    -- 「交互期」的定义 = **最近 `FLASH_GUARD_IDLE` 秒内有输入**，或正在滚动。
    -- 「输入」用 `UIManager:handleInputEvent` 计数 —— 那是主循环里
    -- **每个输入事件**都会走到的入口（uimanager.lua:1541），
    -- 比「主循环迭代」精确得多（后者一直在跑，不能当交互信号）。
    local FLASH_GUARD_IDLE   = 2.5    -- 输入后多久之内算「交互期」
    local IDLE_FULL_DELAY    = 10.0   -- 停手多久算「闲下来」
    local IDLE_FULL_INTERVAL = 30.0   -- 闲下来之后，多久整屏 GC16 一次

    -- ⚠️ 开机头 ~3 秒**闸门是开的**：`2-r7s-flash-clear.lua` 故意把
    --   「logo → 书架」那趟整屏换图升格成 `"full"`（GC16），好把 logo 的鬼影擦掉
    --   （它自己的注释：*"全屏换图必然留残影"*）。
    --   若那时闸门已经关着 ⇒ 我们的降级会把它变成 `[ui]` ⇒ **logo 残影留在屏上**。
    -- ⇒ 装补丁时把「最后一次活动」往前推 3 秒 ⇒ 开机那趟放行。
    --
    -- v9.3：活动有**两个来源**：
    --   * `last_input_at` —— `UIManager:handleInputEvent`（每个输入事件都走）
    --   * `last_ui_at`    —— `UIManager:show` / `UIManager:close`（菜单活动）
    -- ⇒ 「最近活动时间」= 两者取大。
    -- ⚠️ **只看输入是不够的**（v9.2 的漏洞）：长按期间手不动 ⇒ **没有新的输入事件**
    --   ⇒ 光看输入的话，闸门 2 秒后就自己开了 ⇒ 菜单关闭那一瞬的整屏 GC16
    --   照样漏出去（真机账本里 up=139.63 那帧就是 `guard=0`）。
    local last_input_at      = uptime() - FLASH_GUARD_IDLE - 1.0
    local last_ui_at         = uptime() - FLASH_GUARD_IDLE - 1.0
    local last_full_gc16_at  = uptime()   -- 上一次整屏 GC16
    local dirty_since_full   = 0          -- 自上次整屏 GC16 以来屏幕动过几次
    local base_full_count    = nil        -- 用户设置里的升格基准值
    local last_written_count = nil        -- 我们上一次写进去的值（用来发现用户改设置）

    -- 最近一次「用户活动」的时刻（输入 或 widget 开关）。
    local function last_activity()
        if last_ui_at > last_input_at then return last_ui_at end
        return last_input_at
    end

    -- 矩形 a 是否**包含**矩形 b。
    local function ui_rect_to_mem_bytes(r)
        local bb = screen_bb()
        if not bb or not r then return nil end
        local mh = tonumber(bb.h) or 1404
        local ps = (tonumber(bb.stride) or 1) / (tonumber(bb.w) or 1)
        local ux = tonumber(r.x) or 0
        local uy = tonumber(r.y) or 0
        local uw = tonumber(r.w) or 0
        local uh = tonumber(r.h) or 0
        if uw <= 0 or uh <= 0 then return nil end
        local mx0 = math.floor(uy * ps)
        local my0 = math.floor((mh - ux - uw) * ps)
        local bw = math.floor(uh * ps)
        local bh = math.floor(uw * ps)
        if bw <= 0 or bh <= 0 then return nil end
        return mx0, my0, bw, bh
    end

    -- 开关：`/user/r7s_no_shrink` 存在 ⇒ 不缩（回老行为，不用重装补丁）。
    --   ⚠️ **必须缓存**：每帧 `io.open` 一次会在文件存在时泄漏 fd。
    local function file_exists(path)
        local f = io.open(path, "r")
        if not f then return false end
        f:close()
        return true
    end

    -- 排一次「闲下来再擦」。有新活动就作废上一次计时（polish_gen）。
    --
    -- --------------------------------------------------- 升格闸门 + 闲置整刷

    -- 「升格基准值」：跟用户设置走（用户改「屏幕刷新频率」要能生效），
    -- 但我们要能**临时**把它压成 0。
    local function desired_full_count(uimgr)
        local cur = tonumber(uimgr and uimgr.FULL_REFRESH_COUNT) or 0
        if base_full_count == nil then
            base_full_count = cur
        elseif cur ~= 0 and cur ~= last_written_count then
            -- 有人（用户设置 / 夜间模式）改过 ⇒ 跟随，别覆盖
            base_full_count = cur
        end
        return base_full_count
    end

    -- 现在是不是「交互期」？交互期 ⇒ 一律不闪。
    --
    -- v9.3：判据用「最近活动」= 输入 **或** widget show/close（`last_activity()`）。
    --   ⚠️ 只看输入的话，**长按期间手不动** ⇒ 没有新输入事件 ⇒ 闸门 2 秒后自己打开
    --   ⇒ 触摸菜单关闭那一瞬的整屏 GC16 照样漏出去（真机账本 up=139.63 `guard=0`）。
    local function flash_guard_active(uimgr)
        if uimgr and uimgr.currently_scrolling then return true end
        local up = uptime()
        if up < 0 then return false end
        return (up - last_activity()) < FLASH_GUARD_IDLE
    end

    -- v9.3：认出「这一次刷新是我们自己的局部 GC16（polish）」。
    --   用途：① polish **不许被降级**（它存在的意义就是闪那一小块）；
    --         ② 账本里 `flash_req ... src=polish` 一眼能分清是我们擦的还是 KOReader 要的。
    local orig_refresh = UIManager._refresh
    -- v9.6：**最后一次刷新覆盖的区域**（UI 坐标）。
    --   用途：「菜单/对话框在 show 的那一刻还没有 `dimen`」（KOReader 是延迟布局的，
    --   真机账本里触摸菜单 show 时 `dimen=?`、close 时才有 `1263x545`）
    --   ⇒ 那时我们不知道它多大 ⇒ 退而用「KOReader 刚刷的那块」。
    --   触摸菜单弹出时 KOReader 自己请求的就是**整屏**刷新
    --   （`touchmenu.lua` 的 flashui ⇒ 被我们降级成整屏 ui）⇒ 那就整屏清。
    local last_refresh_rect = nil
    function UIManager:_refresh(mode, region, dither)
        local base = desired_full_count(self)
        local guard = flash_guard_active(self)
        -- ✅ **v10（2026-11-01）：补丁层**不再碰刷新路径**。**
        --   上游显式请求的 `"full"`/`"flashui"` **原样转发**给端口层：
        --   * **不降级** —— v9.x 把 flashui 降成不闪的 GL16，而 GL16 在这块面板上
        --     **只加黑、擦不掉黑** ⇒ 上游要的「整屏闪一下清鬼影」被我们改没了
        --     ⇒ 旧墨永久留在屏上（**残影的根源**）。
        --   * **不掐升格** —— `FULL_REFRESH_COUNT` 交回上游（默认 6），
        --     上游自己的「每 N 次 partial 升格整屏」防鬼影机制保持有效。
        --   * **不缩区域 / 不拆块 / 不抑制帧 / 不自己插帧** —— v9.10 那一整套已删。
        --   ⇒ 「要不要闪、用哪个物理波形」全部由**端口层**决定：
        --     它按「面板基线 vs 缓冲 ⇒ 这块到底有没有该擦的旧墨」来选。
        -- ✅ **v10：不再把 `FULL_REFRESH_COUNT` 置 0。**
        --   上游的「每 N 次 partial 升格整屏」是**上游自己的防鬼影机制**
        --   （`uimanager.lua:1163`）⇒ 掐断它 = 掐断上游的自愈。
        --   ⇒ 现在完全交给上游设置（默认 6）。
        -- （`base` / `guard` / `is_polish` 保留：下面的仪表日志还要用。）
        local before = self._refresh_stack and #self._refresh_stack or 0
        local r = orig_refresh(self, mode, region, dither)
        local after = self._refresh_stack and #self._refresh_stack or 0
        if after > before then
            -- 新入队了一次刷新 ⇒ 记它的**最终**模式与区域（仪表）
            local e = self._refresh_stack[after]
            -- v9.6：记下**这一次刷新的区域**（UI 坐标）——
            --   「菜单在 show 时还没有 dimen」时的兜底（见 flush_pending_clear）。
            --   `region` 为 nil ⇒ 整屏（`e.region` 在整屏请求时也是 nil）。
            local rr = e.region or region
            if rr then
                local rw = tonumber(rr.w) or 0
                local rh = tonumber(rr.h) or 0
                if rw > 0 and rh > 0 then
                    last_refresh_rect = { x = tonumber(rr.x) or 0,
                                         y = tonumber(rr.y) or 0,
                                         w = rw, h = rh }
                end
            else
                last_refresh_rect = nil      -- 整屏 ⇒ 没有局部区域
            end
            if e.mode == "full" or e.mode == "flashui" then
                log_event(self, "flash_req", nil,
                    { region = e.region,
                      note = string.format("mode=%s cnt=%d base=%d guard=%d",
                          e.mode, tonumber(self.refresh_count) or -1,
                          base, guard and 1 or 0) })
            else
                dirty_since_full = dirty_since_full + 1
            end
        end
        return r
    end

    -- 用户改「屏幕刷新频率」/ 切夜间模式 ⇒ 基准值跟着走。
    if type(UIManager.setRefreshRate) == "function" then
        local orig_set_rate = UIManager.setRefreshRate
        function UIManager:setRefreshRate(rate, night_rate)
            local r = orig_set_rate(self, rate, night_rate)
            base_full_count = tonumber(self.FULL_REFRESH_COUNT) or base_full_count
            last_written_count = nil
            return r
        end
    end
    if type(UIManager.ToggleNightMode) == "function" then
        local orig_toggle_night = UIManager.ToggleNightMode
        function UIManager:ToggleNightMode(night_mode)
            local r = orig_toggle_night(self, night_mode)
            base_full_count = tonumber(self.FULL_REFRESH_COUNT) or base_full_count
            last_written_count = nil
            return r
        end
    end

    -- **闲置整屏 GC16**：清「翻页 / 滚动累积的面板残影」。
    --
    -- 为什么需要它：升格被我们接管（交互期置 0）之后，**清残影的责任落到这里**。
    -- e-ink 的残影只有整屏 GC16 才清得掉；而拖拽/翻页时一律 fast(DU) 刷新
    -- ⇒ 残影一路累积 ⇒ 用户看到的「刷新残留」。
    -- ⇒ 停手 `IDLE_FULL_DELAY` 秒之后，整屏 GC16 一次；
    --   **只在「自上次整屏 GC16 以来屏幕确实动过」时才做**（`dirty_since_full > 0`）
    --   ⇒ 静止看一页书时**不会**莫名其妙闪。
    --
    -- 这正是 Kindle 那一类阅读器的行为：滚动停了会自己整屏清一次。
    -- ---------------------------------------------------------- 快照栈

    -- 每个条目 = { widget = 被显示的 widget, snap = 快照 }
    -- close 时按 **widget 身份**配对（不是按栈序：同一个 widget 可能被反复 show/close）。
    local snaps = {}

    local function push_snapshot(widget, snap)
        table.insert(snaps, { widget = widget, snap = snap })
        while #snaps > MAX_SNAPS do
            local old = table.remove(snaps, 1)
            free_snapshot(old.snap)
        end
    end

    local function take_snapshot_for(widget)
        for i = #snaps, 1, -1 do
            if snaps[i].widget == widget then
                return table.remove(snaps, i)
            end
        end
        return nil
    end

    -- v9.8：**只查不弹**（show 侧要知道「这个 widget 画到了哪儿」，
    --   但快照还要留给 close 侧还原 ⇒ 不能用 `take_snapshot_for`）。
    local function ui_to_mem(rect, mem_rows)
        local px0 = rect.y
        local px1 = rect.y + rect.h - 1
        local py1 = mem_rows - 1 - rect.x
        local py0 = py1 - rect.w + 1
        return { x0 = px0, x1 = px1, y0 = py0, y1 = py1 }
    end

    local function rect_contains(outer, inner)
        if not outer or not inner then return false end
        local ox0, oy0 = tonumber(outer.x) or 0, tonumber(outer.y) or 0
        local ix0, iy0 = tonumber(inner.x) or 0, tonumber(inner.y) or 0
        local ox1, oy1 = ox0 + (tonumber(outer.w) or 0), oy0 + (tonumber(outer.h) or 0)
        local ix1, iy1 = ix0 + (tonumber(inner.w) or 0), iy0 + (tonumber(inner.h) or 0)
        return ox0 <= ix0 and oy0 <= iy0 and ox1 >= ix1 and oy1 >= iy1
    end

    local function rect_area(r)
        if not r then return 0 end
        return (tonumber(r.w) or 0) * (tonumber(r.h) or 0)
    end

    -- v9.6：widget 自己的区域（UI 坐标）；没有 dimen / dimen 无效 ⇒ nil。
    local function widget_rect_ui(widget)
        local d = widget and widget.dimen
        if not d then return nil end
        local w = tonumber(d.w) or 0
        local h = tonumber(d.h) or 0
        if w <= 0 or h <= 0 then return nil end
        return { x = tonumber(d.x) or 0, y = tonumber(d.y) or 0, w = w, h = h }
    end

    -- v9.10：「show 侧待清墨的 widget 的 dimen 并集」是否**盖住**某块区域？
    --
    -- ------------------------------------------------------------ hooks

    -- 打开一个 widget：**先快照**缓冲（在它画上去之前）。
    --
    -- ⚠️ 快照必须在 `orig_show` **之前**取：`orig_show` 会
    --   `setDirty(widget, ...)` 排队一次刷新，并 `handleEvent(Event:new("Show"))`，
    --   两者都只**排队**、不落笔 ⇒ 取在前面取在后面等价；
    --   但取在前面能保证「哪怕 widget 在 Show 回调里就画了一笔」也是干净的底。
    --[[-- 计时（2026-10-30 加）

    用户实测：点「前光」后 5~9 s 才出对话框，关它时又是 5~8 s。真机采样证明那段时间
    是**纯 CPU**（state 一直是 R，utime 按 1 CPU 满跑上涨，wchan 从不落到 ioctl），
    可是把这几个原语单独 bench 出来只有 6~100 ms ⇒ 说明钱花在**我们没在量的地方**。

    所以把整条 close / show 路径按阶段拆开计时，写进已有的 `note=` 字段：

      pre   = `take_snapshot_for`（按 widget 身份找快照，应该 ~0）
      orig  = `orig_close`（`UIManager.close` 本体：两个事件 + setDirty + _refresh）
      diff  = `diff_bytes` + `restore_region`
      post  = `setDirty` + 抛光排期
      total = 整条钩子

    `repaint` 单独一行（`action=repaint`）：它在主循环里跑、不在 close 里，
    但如果它才是大头，前面那几个数会全都对不上——那就直接指向它。

    单位全是 ms，`os.clock()` 是**进程 CPU 时间**（这段本来就是 CPU 密集，正合适）。
    --]]
    local function now_ms()
        return os.clock() * 1000
    end

    local orig_show = UIManager.show
    function UIManager:show(widget, ...)
        local t_all = now_ms()
        local before = self._window_stack and #self._window_stack or 0
        local snap = nil
        if widget and not widget.invisible then
            snap = take_snapshot()
        end
        local t_snap = now_ms()
        local r = orig_show(self, widget, ...)
        local t_show = now_ms()
        local after = self._window_stack and #self._window_stack or 0
        if snap then
            if after > before then
                push_snapshot(widget, snap)
                log_event(self, "snapshot", widget,
                    { snap = tonumber(snap.bytes) or 0,
                      note = string.format("snap=%.0f show=%.0f",
                          t_snap - t_all, t_show - t_snap) })
            else
                -- 没真的显示（nil widget / silent mode）⇒ 丢弃快照
                free_snapshot(snap)
            end
        end
        -- v9.6：这个 widget 马上要画上去 ⇒ 它那块**原来的墨**必须清掉，
        --   否则面板上会留下「正文压着菜单」的鬼影（缓冲干净、面板脏）。
        --   ⇒ 记下它自己的 dimen，等下一次 `_repaint` 之后补一帧清墨。
        --   ⚠️ **很多菜单在 show 的那一刻还没有 dimen**（KOReader 延迟布局；
        --   真机账本：触摸菜单 show 时 `dimen=?`，close 时才有 `1263x545`）
        --   ⇒ 那时不知道它多大 ⇒ **先把 widget 记下来**，
        --   等 flush 时（`_repaint` 之后）**回头再看一次它的 dimen**
        --   —— 那时它已经 layout 完了 ⇒ 拿到的是**菜单那块**，不是整屏。
        --   ⇒ 闪的面积从「整屏」缩到「菜单那块」。
        --   实在还拿不到 ⇒ 退而用「KOReader 刚刷的那块」。
        --   ⚠️ v9.8：**不要在这里用 dimen 定死区域**。
        --   dimen 是 widget「声称」占的地方（常常是整屏）⇒ 清墨面积被撑大
        --   ⇒ 整屏闪白。真正要擦的是「widget **画到**的那块」⇒ flush 时再算。
        -- ✅ **v10（2026-11-01）：show 侧不再登记「待清墨区域」。**
        --   「这块要不要擦」由**端口层**按「面板基线 vs 缓冲」判断
        --   （`fb_sunxi.device.lua` 的 v10 区块）⇒ 我们不用再猜、也不用再插帧。
        -- 「打开 / 关闭」也是**用户活动**（v9.3）：计入交互窗口（仪表用）。
        last_ui_at = uptime()
        return r
    end

    -- 关闭一个 widget：**还原缓冲** + 对它**真正画到的那块**刷一次。
    --
    -- 顺序要紧：
    --   * 还原放在 `orig_close` **之后** —— `orig_close` 只改窗口栈、
    --     把底下的 widget 标脏、排队一次刷新，**不落笔**；
    --     真正的重绘在后面的 `_repaint` 里，那时缓冲已经是还原过的 ⇒
    --     底下的 widget 画在**正确底子**上。
    --   * 刷新请求用 `setDirty(nil, 函数)` —— 它进 `_refresh_func_stack`，
    --     在 `_repaint` 的**最后**执行 ⇒ 一定在底下 widget 重绘**之后**。
    --
    -- 还原 / 刷新区域怎么定（**v7，2026-10-30 又改回来**）：
    --
    --   默认 = `widget.dimen`（KOReader 的 widget 就是按 dimen 布局、也按 dimen 绘制）
    --          dimen 缺失 ⇒ 退回**整屏**。
    --   ⚠️ `FrontLightWidget` 的 dimen **不是 nil**，是整屏 1404x1872（真机账本实测）
    --      ⇒ 它仍要写一遍 2.6 MB 屏幕缓冲，预估 total 30~60 ms、不是个位数。
    --
    --   ⚠️ v6 曾用「快照与当前缓冲的像素差分包围盒」算「实际画到哪」。
    --      代价是**把 2.6 MB 屏幕缓冲扫一遍以上**，真机实测 `diff=170ms`，
    --      而且**换算法没用**：块粗扫和逐行二分在堆内存上都是 7 ms，
    --      进了真机都是 170 ms ⇒ 瓶颈是**读屏幕缓冲**本身。
    --      屏幕缓冲是 ION/DMA 内存（非缓存），读它比读普通堆慢 5 倍以上
    --      （`ffi.copy` 2.6 MB：堆→堆 5 ms，屏幕→堆 20~30 ms）。
    --      ⇒ 想省这 170 ms，唯一办法是**根本不去读屏幕**。
    --
    --   验证开关：`/user/r7s_diff_verify` 存在 ⇒ 改用差分包围盒，
    --      并把 `src=diff` 记进账本，用来核对 dimen 是否真的盖住了 widget 画的东西。
    --      **实时生效、不用重启**（每次 close 现查文件）。
    local DIFF_VERIFY_FLAG = "/user/r7s_diff_verify"
    -- v9.8：差分已经是**默认** ⇒ 这个开关反过来用：存在 ⇒ 强制走 dimen（老行为），
    --   万一差分在某台机器上出问题，可以一个文件回退，不用重装补丁。
    local DIMEN_ONLY_FLAG = "/user/r7s_dimen_only"

    -- 返回 (UI 矩形, 内存矩形, 来源)。来源进账本，方便一眼看出走的是哪条路。
    local function region_for(widget)
        local bb = screen_bb()
        if not bb then return nil, nil, "no_bb" end
        local mem_rows = tonumber(bb.h)      -- 1404：等于 UI 的**宽**
        local mem_cols = tonumber(bb.w)      -- 1872：等于 UI 的**高**
        if not mem_rows or not mem_cols or mem_rows <= 0 or mem_cols <= 0 then
            return nil, nil, "no_dims"
        end
        local d = widget and widget.dimen
        if d and tonumber(d.w) and tonumber(d.h)
                and tonumber(d.w) > 0 and tonumber(d.h) > 0 then
            local x = math.max(0, tonumber(d.x) or 0)
            local y = math.max(0, tonumber(d.y) or 0)
            local w = math.min(tonumber(d.w), mem_rows - x)
            local h = math.min(tonumber(d.h), mem_cols - y)
            if w > 0 and h > 0 then
                local ui = { x = x, y = y, w = w, h = h }
                return ui, ui_to_mem(ui, mem_rows), "dimen"
            end
        end
        return { x = 0, y = 0, w = mem_rows, h = mem_cols },
               { x0 = 0, x1 = mem_cols - 1, y0 = 0, y1 = mem_rows - 1 }, "full"
    end

    -- ⚠️ **v6：用 `"ui"`（GL16，不闪）而不是 `"flashui"`（GC16+flash）**。
    --   每次 close 都 GC16 闪 ⇒ 面板被占住 ⇒ 之后任何刷新都阻塞
    --   ⇒ **整个交互卡死**（用户 2026-10-30 实测：触摸、电源键、对话框全不跟手）。
    --   详见上面「残墨抛光」一节：普通刷新让叠字当场消失，
    --   擦 e-ink 残墨的 GC16 闪**推迟到用户闲下来时**再做一次。
    local orig_close = UIManager.close
    function UIManager:close(widget, ...)
        local t_all = now_ms()
        -- v9.3：「关闭」也是**用户活动** ⇒ 计入交互窗口。
        --   触摸菜单关闭那一瞬 KOReader 会发一次**整屏** `flashui`
        --   （touchmenu.lua:971，注释写着 *"to ensure a full-screen flash to avoid ghosting"*）
        --   ⇒ 只要此刻还在交互窗口里，它就会被降级成不闪的 `[ui]`。
        last_ui_at = uptime()
        local entry = take_snapshot_for(widget)
        local t_pre = now_ms()
        local r = orig_close(self, widget, ...)
        local t_orig = now_ms()
        if entry then
            -- v9.8：**默认走差分**（widget 真正画到的那块）⇒ 清墨/还原面积最小。
            --   为什么：dimen 是 widget「声称」占的地方，dialog 这类常常是整屏
            --   ⇒ 清墨区被撑成整屏 ⇒ 整屏闪白（真机账本：词典面板 show 的
            --   清墨区 = 0,0,1404,1872）。
            --   差分包围盒 = widget 画过的像素 ⇒ 正好是要擦干净的那块。
            --   逃逸：`/user/r7s_dimen_only` 存在 ⇒ 强制走 dimen（老行为）。
            local rect, mem_rect, src = region_for(widget)
            if rect and not file_exists(DIMEN_ONLY_FLAG) then
                local d = diff_bytes(entry.snap)
                if d then
                    local drect = diff_to_ui_rect(d)
                    if drect then
                        -- v9.9c：**dimen 被差分完全包住** ⇒ dimen 才是它自己那块
                        --   （差分里混进了**别的** widget 的变化）⇒ 用 dimen（更小）。
                        --   真机账本（2026-10-31）：触摸菜单的差分 = `70,320,1263,888`，
                        --   而菜单自己的框只有 `70,663,1263,545` ⇒ 多出来的 88 行
                        --   是**选区高亮**（那块早就单独清过了）⇒ 白擦一大片。
                        -- ⚠️ **还原也必须一起收窄**（mem_rect）：
                        --   还原的面积与提交给面板的面积**必须一致**
                        --   ⇒ 否则「缓冲已经还原、面板还是旧的」⇒ 两边不一致，
                        --   下一次整屏刷新会突然变样。
                        local dr = widget_rect_ui(widget)
                        local clipped = nil
                        if dr and rect_contains(drect, dr)
                                and rect_area(dr) >= 0.35 * rect_area(drect) then
                            local bbx = screen_bb()
                            local mem_rows = bbx and tonumber(bbx.h) or nil
                            if mem_rows then
                                local dm = ui_to_mem(dr, mem_rows)
                                local x0 = math.max(d.x0, dm.x0)
                                local x1 = math.min(d.x1, dm.x1)
                                local y0 = math.max(d.y0, dm.y0)
                                local y1 = math.min(d.y1, dm.y1)
                                if x1 >= x0 and y1 >= y0 then
                                    clipped = { x0 = x0, x1 = x1, y0 = y0, y1 = y1 }
                                end
                            end
                        end
                        if clipped then
                            rect = dr
                            mem_rect = clipped
                            src = "diff*dimen"
                        else
                            rect = drect
                            mem_rect = d
                            src = "diff"
                        end
                    end
                end
            end
            local t0 = os.clock()
            local restored = false
            if mem_rect then
                restored = restore_region(entry.snap, mem_rect)
                if not restored then
                    -- 逐行还原失败 ⇒ 退回整块 memcpy（区域偏大，但一定盖得住）
                    restored = restore_snapshot(entry.snap)
                end
            end
            local dt = (os.clock() - t0) * 1000
            free_snapshot(entry.snap)
            local t_work = now_ms()
            if rect and (rect.w or 0) > 0 and (rect.h or 0) > 0 then
                -- 拷一份：`_refresh` 可能会拿它去 combine，别把 widget 自己的
                -- dimen 对象搅了。
                local rcopy = Geom:new{ x = rect.x, y = rect.y,
                                        w = rect.w, h = rect.h }
                -- ① 立刻把还原后的像素送上面板。
                --    ⚠️ **v10（2026-11-01）：不再「攒起来闲时再擦」（polish），
                --    也不再登记待清墨区域** ⇒ 擦不擦、擦多大、用什么波形，
                --    **全部由端口层**决定（它知道面板当前长什么样
                --    ⇒ 知道哪里有该擦的旧墨）。
                self:setDirty(nil, function()
                    return "ui", rcopy
                end)
            end
            local t_post = now_ms()
            log_event(self, "restore", widget,
                { restored = restored, region = rect,
                  note = string.format("%s diff=%.0f pre=%.0f orig=%.0f post=%.0f total=%.0f",
                      src or "-",
                      dt, t_pre - t_all, t_orig - t_pre, t_post - t_work,
                      t_post - t_all) })
        end
        return r
    end

    -- **ko-watch 的「主循环还活着吗」心跳**（2026-11-02）。
    --   写 `/proc/uptime` 的秒数（**单调、不受墙钟跳变影响**，与 ko-watch 读的是
    --   同一个时间基 ⇒ 可直接相减）。
    --   为什么需要它：ko-watch 原来的判据是「进程卡在 `DISP_EINK_UPDATE2` 里」，
    --   而**合法但慢的整屏刷新**（我们补丁层的 A2 清墨帧，ioctl 中位 366 ms、
    --   最大 606 ms）也会命中它 ⇒ 误报。区分二者只看一点：
    --   **卡着的时候，主循环还在不在推进。**
    --   ⇒ 心跳停 + 仍在 ioctl 里 才是真卡死。
    --   节流 2 s：主循环每轮都跑，不节流会在这台 e-ink 设备上做无谓 IO。
    --   ⚠️ 落在 /tmp（tmpfs）：重启自动清掉 ⇒ 开机后第一笔心跳由本函数补上；
    --   文件不存在时 ko-watch 会**退回旧判据**（不引入新的失败模式）。
    local BEAT_FILE = "/tmp/r7s_ko_beat"
    local last_beat_at = 0
    local function beat()
        local u = uptime()
        if u < 0 or (u - last_beat_at) < 2.0 then return end
        last_beat_at = u
        local f = io.open(BEAT_FILE, "w")
        if f then
            f:write(string.format("%.2f", u))
            f:close()
        end
    end

    -- **交互活动标记（v8）**：主循环里**每个输入事件**都会走
    -- `UIManager:handleInputEvent`（uimanager.lua:1541）⇒ 这是最准的
    -- 「用户此刻在操作」信号（拖拽的每一次移动都算）。
    --
    -- ⚠️ `UIManager:handleInput` **不是**输入处理，它是**主循环本身**
    --   （uimanager.lua:1459：`_checkTasks` + `_repaint` 都在它里面）
    --   ⇒ 拿它当交互信号 = 永远「在操作」⇒ 闸门永远关着 ⇒ **不能**用它。
    local orig_handleInputEvent = UIManager.handleInputEvent
    function UIManager:handleInputEvent(input_event)
        last_input_at = uptime()
        return orig_handleInputEvent(self, input_event)
    end

    -- 兜底：一次**主循环迭代**（事件分发 → widget 回调 → close）整段的耗时。
    -- 如果 `restore` 记的 total 很小、而这里很大 ⇒ 钱花在分发/回调里，不在 close。
    -- 反过来也一样有用：两边都小 ⇒ 卡的根本不是输入，得往外找。
    -- ⚠️ v8 改名：这个钩子量的是**主循环**，不是「一次输入」⇒ 账本里
    --   action 从 `input` 改成 `loop`（旧名字有歧义）。
    local orig_handleInput = UIManager.handleInput
    function UIManager:handleInput()
        local t0 = now_ms()
        orig_handleInput(self)
        local dt = now_ms() - t0
        -- 心跳：**每轮主循环都写**（节流在 beat() 里）⇒ ko-watch 能区分
        -- 「卡在 ioctl 里」和「主循环还在跑」。
        beat()
        if dt > 150 then
            log_event(self, "loop", nil, { note = string.format("dt=%.0f", dt) })
        end
    end

    -- `_repaint` 在主循环里跑，不在 close 里面 ⇒ 单独计时。
    -- 只有超过 150 ms 才记账，免得把日志刷满。
    local orig_repaint = UIManager._repaint
    function UIManager:_repaint()
        local t0 = now_ms()
        -- ✅ **v10（2026-11-01）：不再在这里补清墨帧，也不再装收缩钩子。**
        --   KOReader 刷什么就让它刷什么；「用什么波形」由端口层决定。
        orig_repaint(self)
        local dt = now_ms() - t0
        if dt > 150 then
            log_event(self, "repaint", nil, { note = string.format("dt=%.0f", dt) })
        end
    end

    -- -------------------------------------------------- 取证通道（按需）

    -- 采样校验和：对**文件字节**做（不是对缓冲裸字节）。
    --
    -- ⚠️ 为什么不对缓冲裸字节做：本机缓冲的 `data` 字段指向的不是「每像素一字节」
    --   的裸数组（BBRGB16/BB8A 之类是结构体数组），逐字节索引会拿到 nil
    --   ⇒ 2026-10-30 第一次写自测时踩了这个坑，报
    --   "attempt to perform arithmetic on a nil value"。
    -- ⇒ 改用 PNG：lodepng 把像素压成字节流，**同样的像素 ⇒ 同样的字节**
    --   （PNG 里没有时间戳），而且拉回 Mac 还能做像素级比对 ⇒ 证据更强。
    local function file_hash(path)
        local f = io.open(path, "rb")
        if not f then return -1, -1 end
        local data = f:read("*a")
        f:close()
        if not data then return -1, -1 end
        local acc = 0
        for i = 1, #data do
            acc = (acc + data:byte(i) * 31 + i) % 4294967296
        end
        return acc, #data
    end

    -- 把当前屏幕缓冲存成 PNG（缓冲真值；面板像素是读不回来的）。
    local function dump_png(path)
        local bb = screen_bb()
        if not bb then return false end
        return (pcall(function() bb:writePNG(path) end)) and true or false
    end

    -- 端到端自测：弹一个自绘 widget → 关掉它 → 断言缓冲**逐位**回到弹之前。
    -- 详见文件头「端到端自测」一节。
    --
    -- ⚠️ **先等 2 s 再开始**：KOReader 启动后约 1 s 才画第一帧（文件管理器），
    --   在那之前缓冲是**全白**的 ⇒ 基准 PNG 会拍到一片空白，断言就没意义了。
    --   （2026-10-30 第一次跑就撞上了：基准 1550 字节、纯白，
    --     而 2.4 s 后的"关掉后"那张是 47 KB 的文件管理器 ⇒ same=0，
    --     差点被误读成"还原失败"。真相是取样时机，不是还原。）
    local run_selftest
    local function selftest(uimgr)
        UIManager:scheduleIn(2.0, function()
            pcall(function() run_selftest(uimgr) end)
        end)
    end

    run_selftest = function(uimgr)
        local bb = screen_bb()
        if not bb then
            log_event(uimgr, "selftest_failed", nil, { note = "no_bb" })
            return
        end
        local okc, WidgetContainer = pcall(function()
            return require("ui/widget/container/widgetcontainer")
        end)
        if not okc then
            log_event(uimgr, "selftest_failed", nil,
                { note = "no_widgetcontainer" })
            return
        end
        -- 顺手把屏幕尺寸记下来：`ButtonDialog` 在本机构造失败
        -- （textboxwidget.lua:394 "width must be strictly positive"
        --  ⇒ 它算出来的宽度是 0），尺寸一打出来就知道是不是端口的问题。
        local sc = Device.screen
        log_event(uimgr, "selftest_sizes", nil, { note = string.format(
            "screen=%s x %s size=%s x %s",
            tostring(sc and sc:getWidth() or -1), tostring(sc and sc:getHeight() or -1),
            tostring(sc and sc.screen_size and sc.screen_size.w or -1),
            tostring(sc and sc.screen_size and sc.screen_size.h or -1)) })

        dump_png("/tmp/ko_st_before.png")
        local before, before_len = file_hash("/tmp/ko_st_before.png")
        local dialog
        local okn, errn = pcall(function()
            -- 自绘一个 widget：**覆写 paintTo**，直接往缓冲里刷一块黑。
            --
            -- 为什么不用现成的 widget：
            --   * `ButtonDialog` 在本机构造失败（textboxwidget.lua:394
            --     "width must be strictly positive"）；
            --   * `TextBoxWidget` 也要字体面（font.lua:386 face 为 nil）；
            --   * `Menu`/`HorizontalSpan` 要么依赖布局、要么只有 1 px 高。
            -- ⇒ 自己画一个 400×100 的黑块，既确定又能被肉眼认出来。
            --
            -- ⚠️ **黑块故意画在 dimen 之外**（dimen 是 (100,100,640,160)，
            --   黑块画在 (10,10)-(410,110)）—— 这正是 2026-10-30 踩到的坑：
            --   闪刷区域取 `widget.dimen` 时**盖不住**这块墨 ⇒ 面板上留黑条。
            --   ⇒ 这就是「闪刷区域必须按**实际画到的像素**算」的回归用例。
            local Blitbuffer = require("ffi/blitbuffer")
            local w = WidgetContainer:new{
                dimen = Geom:new{ x = 100, y = 100, w = 640, h = 160 },
            }
            function w:paintTo(bb, x, y)
                bb:paintRect((x or 0) + 10, (y or 0) + 10, 400, 100,
                    Blitbuffer.COLOR_BLACK)
            end
            dialog = w
            UIManager:show(dialog)
        end)
        if not okn then
            log_event(uimgr, "selftest_failed", nil, { note = tostring(errn) })
            return
        end
        log_event(uimgr, "selftest_begin", dialog,
            { note = "before=" .. tostring(before) .. "/" .. tostring(before_len) })
        UIManager:scheduleIn(1.2, function()
            -- ⚠️ 定时任务里同样要包 pcall：异常会直接打死 KOReader（见 handle_dbg）。
            pcall(function()
                dump_png("/tmp/ko_st_open.png")
                local mid, mid_len = file_hash("/tmp/ko_st_open.png")
                log_event(uimgr, "selftest_open", dialog,
                    { note = "mid=" .. tostring(mid) .. "/" .. tostring(mid_len) })
                pcall(function() UIManager:close(dialog) end)
                UIManager:scheduleIn(1.5, function()
                    pcall(function()
                        dump_png("/tmp/ko_st_after.png")
                        local after, after_len = file_hash("/tmp/ko_st_after.png")
                        local same = (after == before)
                        log_event(uimgr, "selftest_end", dialog,
                            { note = string.format("after=%d/%d same=%d",
                                after, after_len, same and 1 or 0) })
                    end)
                end)
            end)
        end)
    end

    -- `bench`：**不用人眼**就能量出「补丁自己在真机上有多贵」。
    --
    -- 为什么要它：2026-10-30 用户报「整个交互都卡」，而**帧迹没取到**
    -- ⇒ 分不清是「面板被 GC16 闪占住」还是「补丁自己的 CPU 开销」。
    -- ⇒ 这里直接量：跑 N 轮「show（含快照）→ 画一块 → close（含差分+还原）」，
    --   分别记 show / close 的 CPU 耗时，最后给一行汇总。
    --   判据：show_avg 与 close_avg 若都在**几十毫秒以内** ⇒ 补丁不是元凶
    --   ⇒ 卡顿来自面板/波形那一侧 ⇒ v6 的「少发 GC16 闪」就是对症的。
    local function bench(uimgr, n)
        n = tonumber(n) or 20
        local okc, WidgetContainer = pcall(function()
            return require("ui/widget/container/widgetcontainer")
        end)
        if not okc then
            log_event(uimgr, "bench_failed", nil, { note = "no_widgetcontainer" })
            return
        end
        local okb, Blitbuffer = pcall(function() return require("ffi/blitbuffer") end)
        if not okb then
            log_event(uimgr, "bench_failed", nil, { note = "no_blitbuffer" })
            return
        end
        local bb = screen_bb()
        if not bb then
            log_event(uimgr, "bench_failed", nil, { note = "no_bb" })
            return
        end
        local w = WidgetContainer:new{
            dimen = Geom:new{ x = 100, y = 100, w = 640, h = 160 },
        }
        function w:paintTo(bb, x, y)
            bb:paintRect((x or 0) + 10, (y or 0) + 10, 400, 100,
                Blitbuffer.COLOR_BLACK)
        end
        local show_ms, close_ms = 0, 0
        for i = 1, n do
            local t0 = os.clock()
            pcall(function() UIManager:show(w) end)
            local t1 = os.clock()
            -- 直接往缓冲里画一块（模拟「widget 画过东西」）
            pcall(function()
                bb:paintRect(10, 10, 400, 100, Blitbuffer.COLOR_BLACK)
            end)
            local t2 = os.clock()
            pcall(function() UIManager:close(w) end)
            local t3 = os.clock()
            show_ms  = show_ms + (t1 - t0) * 1000
            close_ms = close_ms + (t3 - t2) * 1000
            -- 把排队的刷新请求消费掉（只取值，不真的刷屏）
            for _, f in ipairs(uimgr._refresh_func_stack or {}) do pcall(f) end
            uimgr._refresh_func_stack = {}
            if i == 1 or i == n then
                log_event(uimgr, "bench_iter", w, { note = string.format(
                    "i=%d show=%.1fms close=%.1fms",
                    i, (t1 - t0) * 1000, (t3 - t2) * 1000) })
            end
        end
        log_event(uimgr, "bench_done", nil, { note = string.format(
            "n=%d show_avg=%.1fms close_avg=%.1fms", n, show_ms / n, close_ms / n) })
    end

    local function log_stack(uimgr)
        local st = uimgr and uimgr._window_stack
        if not st then
            log_event(uimgr, "dbg_stack", nil, {})
            return
        end
        for i = 1, #st do
            local w = st[i].widget
            seq = seq + 1
            local body = string.format("P#%d up=%.2f action=dbg_stack_entry idx=%d w=%s cls=%s dimen=%s",
                seq, uptime(), i, tostring(w), widget_class(w), dimen_str(w and w.dimen))
            write_line(TRACE_LOG, string.format("%10.1f %s", wall_ms(), body))
            write_line(READABLE_LOG, string.format("%s up=%.2f %s",
                os.date("%Y-%m-%d %H:%M:%S"), uptime(), body))
        end
    end

    -- ⚠️ 这里必须**整段**包在 pcall 里：调试命令是在 `UIManager` 的定时任务里
    --   跑的，一次异常就会一路穿到 `uimanager.lua:_checkTasks` → `run()` →
    --   `reader.lua` 主 chunk ⇒ **直接把 KOReader 打死**（2026-10-30 踩过：
    --   自测里的 checksum 越界就是这么把进程带走的）。
    -- **v10 探针**：一次性在屏上摆出 6 条带，每条带用**不同的波形组合**
    --   测「这块面板上哪种波形**能擦掉旧墨**、而且**不闪**」。
    --
    --   ① 整屏刷成黑（GC16）⇒ 面板上现在全是黑墨；
    --   ② 第 i 条带在**缓冲**里改成白，用第 i 种组合刷那条带；
    --   ③ 刷完的带子**变白了** ⇒ 这种组合**能擦**；还是黑 ⇒ **不能擦**。
    --   ⇒ 用户**看一眼**就知道（handoff §5 的「一眼可判」做法）。
    --   ⇒ 顺便能看出**闪不闪**：擦得掉的那几条带会闪一下。
    --
    -- ⚠️ 用 `sc:mech_refresh(...)` 而不是 `refresh*Imp`：
    --   它能精确控制 NO_MERGE / is_flashing ⇒ 就能测「带 PARTIAL / 不带 PARTIAL」。
    --   （端口的 `disp_update` 只在 `is_flashing=false` 时自动加 PARTIAL 标志。）
    -- ⚠️ 只测**已知不会 wedge 的波形**（GL16 / A2 / GC16）。
    --   GLR16|REGAL 历史上把 disp 管道 wedge 过 ⇒ 不进探针。
    local PROBE_WFM = {}
    pcall(function()
        require("ffi/sunxi_kobo_h")
        PROBE_WFM.GL16 = ffi.C.EINK_GL16_MODE
        PROBE_WFM.A2   = ffi.C.EINK_A2_MODE
        PROBE_WFM.GC16 = ffi.C.EINK_GC16_MODE
    end)
    -- ⚠️ v10.1：组合改成 4 条，且**顺序固定**（从上到下 = 下面这个顺序），
    --   用户报「第几条带上有小黑方块」就能直接对上。
    --   ① a2        —— 端口 v10 用的擦除波形（**要验的就是它擦不擦得掉**）
    --   ② gc16      —— 上游整屏刷新的波形（v9.5 那次实验：**用户确认它能消残影**）
    --   ③ gl16      —— 不带 PARTIAL 的 GL16（整屏波形，候选）
    --   ④ gl16+part —— **对照组**：只加黑不擦黑 ⇒ 预期「看不到方块」
    local PROBE_COMBOS = {
        -- name        波形     NO_MERGE  is_flashing
        { "a2",        "A2",    false,    true  },
        { "gc16",      "GC16",  true,     true  },
        { "gl16",      "GL16",  false,    true  },
        { "gl16+part", "GL16",  false,    false },
    }
    -- 探针每条带之间要**等面板把上一帧跑完**（否则后发的帧会在面板忙时被丢）。
    --   面板一帧 140~540 ms（真机 dmesg：`set_eink_power_state` 配对的时间差）
    --   ⇒ 900 ms 留足余量。
    local PROBE_SETTLE_MS = 900
    local function settle_panel()
        pcall(function() ffi.C.usleep(PROBE_SETTLE_MS * 1000) end)
    end

    local probe_snap = nil

    local function probe_waveforms(uimgr)
        local bb = screen_bb()
        local sc = Device and Device.screen
        if not bb or not sc then return "no_bb_or_screen" end
        if not (PROBE_WFM.GL16 and PROBE_WFM.A2 and PROBE_WFM.GC16) then
            return "no_waveform_consts"
        end
        local stride = tonumber(bb.stride)
        local rows = tonumber(bb.h)
        local uw = tonumber(sc:getWidth()) or 1404
        local uh = tonumber(sc:getHeight()) or 1872
        if not (stride and rows) then return "no_dims" end
        if not probe_snap then
            probe_snap = take_snapshot()
            if not probe_snap then return "no_snap" end
        end
        local ok, err = pcall(function()
            local bp = ffi.cast("uint8_t*", bb.data)
            -- ⚠️ **必须绕过端口的 v10 策略层**：`disp_update` 会把任何 GL16/A2 的
            --   请求改写成「自己的 A2+GL16 配方」⇒ 探针就测不到原始组合了。
            --   `fb._r7s_in_erase` 正是端口留的旁路口（它只在擦除那一笔内部为真）。
            sc._r7s_in_erase = true
            -- ① 整屏刷成黑（GC16）⇒ 面板上现在全是黑墨
            settle_panel()                 -- 先等面板闲下来（别让这一笔被丢）
            ffi.fill(bp, stride * rows, 0)
            sc:mech_refresh(true, true, PROBE_WFM.GC16, 0, 0, uw, uh)
            settle_panel()
            -- ② 逐条带：**一次提交**（白底 + 正中一个 60×60 黑方块）
            --    ⇒ 擦干净了的带 = 白底 + **看得见的黑方块**；
            --      没擦掉的带 = 全黑 ⇒ 方块看不见。
            --
            -- ⚠️ **每条带之间必须等面板把上一帧跑完**（2026-11-01 第一版探针栽在这）：
            --   面板一帧要 140~540 ms，连续提交 ⇒ 后面的帧在面板忙时被**丢掉**
            --   （v9.5 记录过：「no-merge 的帧忙时会被丢 ⇒ 面板停在上一个内容上」）
            --   ⇒ 第一版的结果里「GC16 那条全黑」很可能是**帧被丢**，不是「GC16 不能擦」。
            --   ⇒ 现在每条带之间 `usleep(PROBE_SETTLE_MS)`。
            local n = #PROBE_COMBOS
            for i = 1, n do
                local y0 = math.floor((i - 1) * uh / n)
                local y1 = math.floor(i * uh / n)
                -- 带子刷白
                local mx, my, bw, bh = ui_rect_to_mem_bytes(
                    { x = 0, y = y0, w = uw, h = y1 - y0 })
                if mx and bw and bh then
                    for yy = 0, bh - 1 do
                        ffi.fill(bp + (my + yy) * stride + mx, bw, 255)
                    end
                end
                -- 正中画一个黑方块（**同一次提交**刷出去）
                local sq = 60
                local qx = math.floor((uw - sq) / 2)
                local qy = math.floor((y0 + y1) / 2 - sq / 2)
                local sx, sy, sw, sh = ui_rect_to_mem_bytes(
                    { x = qx, y = qy, w = sq, h = sq })
                if sx and sw and sh then
                    for yy = 0, sh - 1 do
                        ffi.fill(bp + (sy + yy) * stride + sx, sw, 0)
                    end
                end
                local c = PROBE_COMBOS[i]
                sc:mech_refresh(c[3], c[4], PROBE_WFM[c[2]], 0, y0, uw, y1 - y0)
                settle_panel()
            end
        end)
        sc._r7s_in_erase = nil
        if not ok then return "ERR: " .. tostring(err) end
        return string.format("probe done: %d bands", #PROBE_COMBOS)
    end

    -- 探针收尾：把缓冲还原 + 整屏 GC16 ⇒ 面板回到正常画面。
    local function probe_restore(uimgr)
        local bb = screen_bb()
        local sc = Device and Device.screen
        if not bb or not sc then return "no_bb_or_screen" end
        if not probe_snap then return "no_snap" end
        local ok, err = pcall(function()
            restore_snapshot(probe_snap)
            local uw = tonumber(sc:getWidth()) or 1404
            local uh = tonumber(sc:getHeight()) or 1872
            -- ⚠️ 同上：绕过 v10 策略层，否则这里会被改写成 A2+GL16
            --   （探针要的是**一次真正的整屏 GC16**，才能把探针的黑底彻底清掉）。
            sc._r7s_in_erase = true
            sc:mech_refresh(true, true, PROBE_WFM.GC16, 0, 0, uw, uh)
            sc._r7s_in_erase = nil
        end)
        free_snapshot(probe_snap)
        probe_snap = nil
        if not ok then return "ERR: " .. tostring(err) end
        return "probe restored"
    end

    local function handle_dbg(uimgr, cmd)
        cmd = (cmd or ""):gsub("%s+$", "")
        local okc, err = pcall(function()
            if cmd == "dump" then
                local okp = dump_png(DUMP_PNG)
                log_event(uimgr, "dbg_dump", nil, { restored = okp })
            elseif cmd == "stack" then
                log_stack(uimgr)
            elseif cmd == "probe" or cmd == "probeend" then
                -- **v10 探针**：6 条带各测一种波形组合 ⇒ 用户**看一眼**就知道
                --   哪种波形「能擦掉旧墨」、闪不闪。
                -- ⚠️ `probe` 会把屏幕涂成测试图案 ⇒ 看完必须跑 `probeend` 还原。
                local res = "?"
                if cmd == "probe" then
                    res = probe_waveforms(uimgr) or "?"
                else
                    res = probe_restore(uimgr) or "?"
                end
                log_event(uimgr, "dbg_probe", nil, { note = cmd .. " => " .. tostring(res) })
            elseif cmd == "selftest" then
                selftest(uimgr)
            elseif cmd:match("^bench") then
                local n = tonumber(cmd:match("%d+"))
                bench(uimgr, n or 20)
            elseif cmd == "full" then
                -- 整屏 GC16 + flash：把面板上**残留的旧墨**一次性刷掉。
                -- 什么时候需要：缓冲是对的、面板是脏的（例如补丁上线前
                -- 留下的痕迹）—— 面板像素读不回来（fb0 是零填充诱饵、
                -- /dev/disp 没有读回 ioctl），只能靠刷。
                local done = false
                pcall(function()
                    uimgr:setDirty(nil, function() return "full" end)
                    done = true
                end)
                log_event(uimgr, "dbg_full", nil, { restored = done })
            elseif cmd == "idlefull" then
                -- v8：**立刻**做一次「闲置整屏 GC16」（不等空闲阈值）。
                -- 用来验证 ④ 这条修法（清残影）在真机上到底刷不刷得掉。
                local done = false
                pcall(function()
                    uimgr:setDirty(nil, function() return "full" end)
                    last_full_gc16_at = uptime()
                    dirty_since_full = 0
                    done = true
                end)
                log_event(uimgr, "dbg_idlefull", nil, { restored = done })
            elseif cmd == "flashstat" then
                -- v8：把闸门/节奏的当前状态打出来（调参用）。
                -- v9.3：多打「队列」与「闸门」状态（调参最常用这两条）。
                log_event(uimgr, "dbg_flashstat", nil, { note = string.format(
                    "base=%d written=%d dirty=%d idle=%.1f last_full=%.1f guard=%d",
                    tonumber(base_full_count) or -1,
                    tonumber(last_written_count) or -1,
                    dirty_since_full, uptime() - last_activity(),
                    uptime() - last_full_gc16_at,
                    flash_guard_active(uimgr) and 1 or 0) })
            elseif cmd == "wave" then
                -- v10：清墨策略已经搬到**端口层**（`/user/r7s_wave_policy`），
                --   补丁层不再自己决定波形 ⇒ 这里只把那个文件的内容报出来。
                local pf = io.open("/user/r7s_wave_policy", "r")
                local ptxt = "-"
                if pf then
                    ptxt = (pf:read("*a") or "-"):gsub("%s+", " ")
                    pf:close()
                end
                log_event(uimgr, "dbg_wave", nil, { note = "policy=" .. ptxt })
            elseif cmd == "a2full" then
                -- v9.6：**整屏 A2** —— 清墨但**不黑白闪**。
                -- 什么时候需要：缓冲是对的、面板是脏的（残影），
                --   而 `full`（整屏 GC16）会黑白闪一下。
                local done = false
                local err = nil
                pcall(function()
                    local sc = Device and Device.screen
                    if not sc then return end
                    -- ⚠️ **UI 坐标**（端口的 *Imp 内部自己换算成内存坐标）
                    local uw = tonumber(sc:getWidth()) or 1404
                    local uh = tonumber(sc:getHeight()) or 1872
                    sc:refreshA2Imp(0, 0, uw, uh, nil)
                    done = true
                end)
                log_event(uimgr, "dbg_a2full", nil,
                    { restored = done, note = tostring(err) })
            elseif cmd == "a2test" then
                -- == v9.6：**一眼可判**的 A/B 自测（GL16 → A2），用**真 widget** ==
                --
                -- 目的：回答一个只有人眼能回答的问题 ——
                --   **「A2 在本机面板上到底会不会清墨？」**
                --   （面板像素读不回来：fb0 是零填充诱饵、/dev/disp 没有读回 ioctl。）
                --
                -- == 为什么用「真 widget」而不是往缓冲里画 ==
                --   2026-10-31 第一版是**直接往缓冲里涂白 + 画方块**，
                --   测完用户回来看时画面已被后来的重绘抹掉 ⇒ 白测。
                --   ⇒ 改成**真的 show 一个 widget**（和真实菜单一样画白底）：
                --     * 由 KOReader 自己画、自己刷新 ⇒ 状态**扛得住重绘**；
                --     * 它复现的正是用户的 bug：菜单的白底盖不住下面的字。
                --
                -- 步骤：
                --   ① show 一个 widget：在文件列表的文字上盖一条**白底** + 一个黑方块；
                --   ② KOReader 用 GL16 刷它 ⇒ **旧墨不会被擦掉** ⇒
                --      面板上应当看到「旧字透出白底」（= 用户的残影）；
                --   ③ 2.5 s 后对**同一块**补一帧 **A2** ⇒ 若 A2 清墨 ⇒ 旧字消失。
                --
                -- ⇒ **用户只看最后一眼**：白底上还有没有字？
                --   有 ⇒ A2 不清墨（退回 gc16 档）；没有 ⇒ A2 清墨（用 a2 档）。
                --
                -- ⚠️ **默认档现在是 `a2`** ⇒ show 的自动补帧会**先**清掉，
                --   测出来就成了「A2 之前就没墨了」⇒ 自测自相矛盾。
                -- ⇒ 测之前**临时**把档位切成 `ui`，测完（补完 A2 那帧）再切回来。
                local okc, WidgetContainer = pcall(function()
                    return require("ui/widget/container/widgetcontainer")
                end)
                local okb, Blitbuffer = pcall(function()
                    return require("ffi/blitbuffer")
                end)
                if not okc or not okb then
                    log_event(uimgr, "dbg_error", nil,
                        { note = "a2test: no widgetcontainer/blitbuffer" })
                else
                    -- ⚠️ **先把上一次那个测试 widget 关掉**（否则两层白带叠着，
                    --   而且上一次那个画错了位置 ⇒ 测出来的东西没法解释）。
                    if a2test_widget then
                        pcall(function() UIManager:close(a2test_widget) end)
                        a2test_widget = nil
                    end
                    local R = { x = 0, y = 280, w = 1404, h = 460 }
                    local w = WidgetContainer:new{
                        dimen = Geom:new{ x = R.x, y = R.y, w = R.w, h = R.h },
                    }
                    -- ⚠️⚠️ **`paintTo(bb, x, y)` 收到的是「父级原点」，不是自己的位置！**
                    --   KOReader 的 `uimanager.lua:63` 是
                    --       widget:paintTo(Screen.bb, window.x, window.y, ...)
                    --   而标准的 `WidgetContainer:paintTo` 内部会先
                    --   `x, y = self:toGlobalCoord(x, y)`（加上自己的 dimen 偏移）。
                    --   我们**覆盖**了 paintTo ⇒ 必须自己加这个偏移，
                    --   否则白带会画到 (0,0)（2026-10-31 踩过：白带画到了屏幕最上面，
                    --   A2 却刷在 y280~739 ⇒ 两边对不上，测试白做）。
                    function w:paintTo(bb, x, y)
                        local gx = (x or 0) + (self.dimen and self.dimen.x or 0)
                        local gy = (y or 0) + (self.dimen and self.dimen.y or 0)
                        bb:paintRect(gx, gy, R.w, R.h, Blitbuffer.COLOR_WHITE)
                        -- 标记方块：证明那一帧真的落笔了（画在**白带里**，不压住字）
                        bb:paintRect(gx + 600, gy + 170, 140, 140,
                            Blitbuffer.COLOR_BLACK)
                    end
                    -- 点一下就关掉（别让用户被这个 widget 困住）
                    function w:onTap()
                        pcall(function() UIManager:close(self) end)
                    end
                    a2test_widget = w
                    pcall(function() UIManager:show(w) end)
                    log_event(uimgr, "a2test_show", w,
                        { region = R, note = "widget shown (white band + black square)" })
                    UIManager:scheduleIn(2.5, function()
                        pcall(function()
                            local sc = Device and Device.screen
                            if sc then
                                -- ⚠️ **UI 坐标**（*Imp 内部自己换算，见端口 212-213）
                                sc:refreshA2Imp(R.x, R.y, R.w, R.h, nil)
                            end
                            log_event(uimgr, "a2test_a2", w,
                                { region = R, note = "a2 sent" })
                        end)
                    end)
                end
            elseif cmd == "a2close" then
                -- 手动关掉测试 widget（不等用户点）。
                local w = a2test_widget
                a2test_widget = nil
                local closed = false
                if w then
                    closed = pcall(function() UIManager:close(w) end)
                end
                log_event(uimgr, "dbg_a2close", nil,
                    { note = "closed=" .. tostring(closed) })
            end
        end)
        if not okc then
            log_event(uimgr, "dbg_error", nil, { note = tostring(err) })
        end
    end

    local last_cmd = nil
    local function poll_dbg(uimgr)
        local f = io.open(DBG_CMD, "r")
        if f then
            local content = f:read("*a")
            f:close()
            if content and content ~= "" and content ~= last_cmd then
                last_cmd = content
                handle_dbg(uimgr, content)
                -- ⚠️ 处理完必须**清空命令文件**并把 `last_cmd` 复位，
                --   否则同一条命令（最常见的 `selftest`）**只能执行一次**。
                --   2026-10-30 第一次跑自测就踩了这个：第二次写同样的
                --   `selftest`，轮询器认为「没变」⇒ 静默跳过。
                local tf = io.open(DBG_CMD, "w")
                if tf then tf:close() end
                last_cmd = nil
            end
        end
        -- 自己再排一次 ⇒ 每 0.5 s 轮询一次命令文件。
        -- ✅ **v10：不再做「闲置整屏 GC16」** —— 上游的升格机制已恢复，
        --   而整屏 GC16 = 一次整屏黑白闪 ⇒ 属于用户明确不要的「多余闪」。
        pcall(function() UIManager:scheduleIn(0.5, poll_dbg, uimgr) end)
    end
    pcall(function() UIManager:scheduleIn(1.0, poll_dbg, UIManager) end)

    -- ------------------------------------------------------- 启动 banner

    -- ✅ **v10（2026-11-01）：不再装「只刷变了的那块」的钩子。**
    --   那个钩子会**缩区域 / 拆块 / 抑制帧** ⇒ 替 KOReader 决定它刷什么
    --   ⇒ 面板与缓冲不一致 ⇒ 残影。
    --   ⇒ 现在补丁层**不碰刷新路径**；波形选择在端口层。

    -- 帧迹账本里**每次 KOReader 启动**的分段锚点
    -- （`trace_seq` 每进程重置，光靠它分段很脆 —— 这一行让分段一眼可见）。
    local up0 = uptime()
    local pid0 = self_pid()
    write_line(TRACE_LOG, string.format("%10.1f P#0 up=%.2f patch_install pid=%d",
        wall_ms(), up0, pid0))
    write_line(READABLE_LOG, string.format("%s up=%.2f patch_install pid=%d",
        os.date("%Y-%m-%d %H:%M:%S"), up0, pid0))
end)

if not ok then
    local f = io.open("/user/r7s_fs_refresh.log", "a")
    if f then
        f:write(os.date("%H:%M:%S ") .. "install error: " .. tostring(err) .. "\n")
        f:close()
    end
end
