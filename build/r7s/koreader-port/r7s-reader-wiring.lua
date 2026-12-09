--[[-- 给 KOReader 的 `reader.lua` 打上「开机选择器接线」（D1=A，2026-11-12）
--
-- 用法（**设备侧**，装机时跑）：
--     cd /user/koreader && ./luajit /tmp/ko-port/r7s-reader-wiring.lua reader.lua
--
-- == 为什么不是「把整份 reader.lua 当受管文件」 ==
--   ① 仓库规矩：**不入库 KOReader 官方包**（AGENTS.md §1）⇒ 整份文件进仓库就破了规矩；
--   ② 上游一升级，整份文件立刻落后 ⇒ 每次升级都要人工重做接线；
--   ③ 整份覆盖会把上游的其它改动一起盖掉。
--   ⇒ 改成：**只管理我们自己加的那几段**，幂等地打进官方 reader.lua。
--      上游升级后重跑一次即可（锚点变了会**明确报错**，不会默默打坏）。
--
-- == 幂等与失败 ==
--   * 已经打过 ⇒ 检测到标记就跳过（exit 0，报告 "already wired"）。
--   * 锚点找不到 / 找到多处 ⇒ **报错退出，且不写文件** ⇒ 装机器据此中止。
--   * 写文件是「先写 .tmp 再 mv」的原子替换；原文件备份成 `reader.lua.r7sorig`
--     （**只备份一次**，和 apply.sh 的既有纪律一致）。
--
-- == 这几段是干什么的 ==
--   ① 声明 `r7s_chooser_requested`（选项循环之前）
--   ② 在选项循环里**消费** `--r7s-chooser`（不消费的话它会掉进路径分支 ⇒
--      `lfs.attributes()` 返回 nil ⇒ 循环 break ⇒ 请求被静默丢掉 ⇒ 直接进书架）
--   ③ 在 "Start app" 之前调 `chooser.run(Device)`（只有 wrapper 传了那个 flag 才调）
--      —— 用 `dofile` 而不是 `require`：模块住在 KOREADER_DIR，
--      那时它不一定在 package.path 上，而**静默的 require 失败看起来
--      和「选择器没接线」一模一样**。
--
-- 原件的留证：`artifacts/logs/r7s-reader-lua-device-20261104.lua`
-- （设备上那份的 md5 `adc3e7c6`；官方原版 md5 `b9568863`）。
--]]

local path = (arg and arg[1]) or "reader.lua"

local MARK = "-- R7s: set by the wrapper's --r7s-chooser flag"

local ANCHOR_DECL = "local Profiler = nil"
local ANCHOR_OPT = '    if arg == "-h" then'
local ANCHOR_START = "-- Start app"

local BLOCK_DECL = MARK .. ". Consumed below in the\n" ..
    "-- \"Start app\" section; declared here so the option loop can set it.\n" ..
    "local r7s_chooser_requested = false"

local BLOCK_OPT = '    if arg == "--r7s-chooser" then\n' ..
    "        -- R7s: the wrapper asked for the boot chooser. This has to be consumed\n" ..
    "        -- here -- without it the flag falls through to the path branch below,\n" ..
    "        -- lfs.attributes() returns nil for it, and the loop breaks, dropping\n" ..
    "        -- the request silently and booting straight into the bookshelf.\n" ..
    "        r7s_chooser_requested = true\n" ..
    '    elseif arg == "-h" then'

local BLOCK_RUN = "-- R7s boot chooser. Runs only when the wrapper passed --r7s-chooser, so opening\n" ..
    "-- KOReader by hand from the factory side never shows it. chooser.run() exits\n" ..
    "-- the process for the factory and timeout paths and returns \"koreader\" for the\n" ..
    "-- reader path, so there is no return value to act on here.\n" ..
    "-- dofile rather than require: the module lives in KOREADER_DIR, which is not\n" ..
    "-- guaranteed to be on package.path at this point, and a silent require failure\n" ..
    "-- would look exactly like \"the chooser is not wired\".\n" ..
    "if r7s_chooser_requested and not exit_code then\n" ..
    "    local ok, chooser = pcall(dofile, \"/user/koreader/r7s-chooser.lua\")\n" ..
    "    if ok and type(chooser) == \"table\" and chooser.run then\n" ..
    "        chooser.run(Device)\n" ..
    "    else\n" ..
    "        local f = io.open(\"/user/r7s_chooser.log\", \"a\")\n" ..
    "        if f then\n" ..
    "            f:write(os.date(\"%H:%M:%S \") .. \"wire: load failed: \" .. tostring(chooser) .. \"\\n\")\n" ..
    "            f:close()\n" ..
    "        end\n" ..
    "    end\n" ..
    "end\n" ..
    "\n"

--------------------------------------------------------------------- 工具

local function die(msg)
    io.stderr:write("r7s-reader-wiring: " .. msg .. "\n")
    os.exit(1)
end

local function count_of(hay, needle)
    local n, pos = 0, 1
    while true do
        local s, e = hay:find(needle, pos, true)
        if not s then break end
        n = n + 1
        pos = e + 1
    end
    return n
end

--- 在 anchor **之前**插入一段（anchor 必须唯一）
local function insert_before(src, anchor, block)
    local n = count_of(src, anchor)
    if n ~= 1 then
        die(string.format("锚点出现 %d 次（期望 1 次）：%q", n, anchor))
    end
    local s = src:find(anchor, 1, true)
    return src:sub(1, s - 1) .. block .. src:sub(s)
end

--- 在 anchor **之后**插入一段（anchor 必须唯一）
-- ⚠️ block **不带**首尾换行：插入点是「anchor 之后、原文换行之前」⇒
--    结果恰好是 anchor\nblock\n原文继续 ⇒ 不会多出空行。
local function insert_after(src, anchor, block)
    local n = count_of(src, anchor)
    if n ~= 1 then
        die(string.format("锚点出现 %d 次（期望 1 次）：%q", n, anchor))
    end
    local s, e = src:find(anchor, 1, true)
    return src:sub(1, e) .. "\n" .. block .. src:sub(e + 1)
end

--------------------------------------------------------------------- 主流程

local fh = io.open(path, "r")
if not fh then die("打不开 " .. path) end
local src = fh:read("*a")
fh:close()

if src:find(MARK, 1, true) then
    print("r7s-reader-wiring: already wired -- " .. path)
    os.exit(0)
end

for _, a in ipairs({ ANCHOR_DECL, ANCHOR_OPT, ANCHOR_START }) do
    if count_of(src, a) ~= 1 then
        die(string.format("锚点不是唯一出现（上游 reader.lua 变了？）：%q", a))
    end
end

local out = insert_after(src, ANCHOR_DECL, BLOCK_DECL)

-- 选项分支：`if arg == "-h" then` ⇒ 改成 `--r7s-chooser` 分支 + `elseif`
local s, e = out:find(ANCHOR_OPT, 1, true)
if not s then die("找不到选项锚点") end
out = out:sub(1, s - 1) .. BLOCK_OPT .. out:sub(e + 1)

-- 启动前调用 chooser（插在 "-- Start app" 之前）
out = insert_before(out, ANCHOR_START, BLOCK_RUN)

--------------------------------------------------------------------- 落盘

-- 备份**只做一次**（和 apply.sh 的 .r7sorig 纪律一致）
local bak = path .. ".r7sorig"
local bf = io.open(bak, "r")
if bf then
    bf:close()
else
    local src_fh = io.open(path, "r")
    if src_fh then
        local data = src_fh:read("*a")
        src_fh:close()
        local out_fh = io.open(bak, "w")
        if out_fh then
            out_fh:write(data)
            out_fh:close()
        end
    end
end

local tmp = path .. ".tmp"
local tf = io.open(tmp, "w")
if not tf then die("写不了 " .. tmp) end
tf:write(out)
tf:close()

-- mv 是原子的（同一文件系统内）
local ok, err = os.rename(tmp, path)
if not ok then
    -- busybox 的 rename 偶尔会跨设备失败 ⇒ 退化成 shell mv
    local so = io.popen(string.format("mv '%s' '%s' 2>&1", tmp, path))
    local msg = so and so:read("*a") or ""
    if so then so:close() end
    if not msg or msg == "" then
        die("替换 " .. path .. " 失败：" .. tostring(msg))
    end
end

print(string.format("r7s-reader-wiring: wired %s（备份 %s）", path, bak))
