--[[--
R7s 电源 / 网络开关 —— KOReader「设置」里那个子菜单的实现。

它管三件**互相独立**的事：

1. **保活档位**（三选一，radio）
   ------------------------------------------------------------------
   这一档决定**原厂能不能把整机挂起**，也就决定 **telnet 还在不在**。
   机制链（SPEC §5 第 9 条 / §13 故障 A）：

       /user/r7s_keepawake 存在 ⇒ guard 的 keepawake() 维护闸门文件
       /tmp/ignorepowerbutton ⇒ 厂商 /opt/script/gotosleep_suspend 第 3 行
       `[ -f /tmp/ignorepowerbutton ] && exit 0` ⇒ **原厂永不挂起**
       ⇒ 挂起那条「先拆网卡 → telnet 断 34 分钟」的路被堵死。

   三档与 guard 的对应（guard 的 `aw_mode()` = `tr -d '\r\n '`）：

   | 档位       | /user/r7s_keepawake | guard 行为                                 |
   |------------|----------------------|--------------------------------------------|
   | 一直保活   | `debug`              | 闸门常在、**不设 6h 自毁**（guard v6.14）   |
   | 仅插电保活 | `ac`                 | 插电时闸门在；拔电 20s 去抖后撤闸门          |
   | 允许挂起   | **文件不存在**       | 撤闸门 ⇒ 原厂挂起链恢复 ⇒ **挂起期间失联**  |

   ⚠️ 第三档必须是**删文件**，不是写空串：guard 的 case 分支里「空/其它内容」
   是「一直保活 + 6h 自毁」，**不是「不保活」**。

2. **详细日志**（独立勾选）
   ------------------------------------------------------------------
   /user/r7s_debug_verbose 存在 ⇒ 端口的 r7s_log_verbose() 开始输出细节
   （屏幕几何、窗口栈、电源键事件、前光 duty、wlan0 carrier/IP、up= 挂起时钟）。
   与保活档位**无关** —— 这就是把它拆出来的原因（2026-10-26 那版把三件事捆在
   一个 checkbox 里，结果「想开详细日志就必须连带一直保活」，粒度太粗）。

3. **独占网络链路**（独立勾选）
   ------------------------------------------------------------------
   /user/r7s_net_coexist_off **存在** ⇒ guard 强制 `solo`（独占链路、真的锁网）；
   不存在 ⇒ guard 留在 `coexist`（给 Qtopia 让位、不硬抢网卡 —— AGENTS.md §0.0
   的硬约束）。
   ⚠️ 这个文件在 /user（flash）上 ⇒ 置位后**重启也还在**，直到手动删掉
   ⇒ 勾上之后要是觉得网络行为不对，回这里取消即可。

**判据只有文件本身**：不再另设「开关开着吗」的标记文件。
2026-10-28 实测发现旧版留下的状态是 `keepawake=debug` 但 `/user/r7s_debug`
不存在 ⇒ 旧 UI 显示「关」而实际是「一直保活」⇒ 两套判据会打架。

**生效时延**：guard 主循环每 2s 读一次这几个文件 ⇒ 约 2~10 秒内生效；
`ac` 档另有 20 秒的 AC_OFF_HOLD 去抖 ⇒ 最坏约 30 秒。
**前提**：guard 必须在跑（/user/r7s_net.status 里 carrier=1 且进程在）。
--]]

local dbg = {}

--- 三个状态文件（都在 /user ⇒ 断电重启后仍在 ⇒ 开机即生效）。
dbg.KEEP_AWAKE_FILE  = "/user/r7s_keepawake"
dbg.COEXIST_OFF_FILE = "/user/r7s_net_coexist_off"
dbg.VERBOSE_FILE     = "/user/r7s_debug_verbose"

--- 保活档位（UI 的三选一）。
dbg.MODE_ALWAYS = "always"
dbg.MODE_AC     = "ac"
dbg.MODE_OFF    = "off"

--- 档位 → /user/r7s_keepawake 的内容。
--- ⚠️ 内容必须与 guard 的 case 分支一字不差（guard: aw_mode() = tr -d '\r\n '）。
local MODE_CONTENT = {
    [dbg.MODE_ALWAYS] = "debug", -- 一直保闸门、且不自毁
    [dbg.MODE_AC]     = "ac",    -- 只在插着外接电源时保闸门
}

local MODE_LABEL = {
    [dbg.MODE_ALWAYS] = "一直保活",
    [dbg.MODE_AC]     = "仅插电保活",
    [dbg.MODE_OFF]    = "允许挂起",
}

local function read_file(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local v = f:read("*all")
    f:close()
    return v
end

local function write_file(path, content)
    local f, err = io.open(path, "w")
    if not f then return false, err end
    f:write(content)
    f:close()
    return true
end

local function remove_file(path)
    -- ⚠️ 没有 unlink 的纯 Lua 办法；os.remove 是 POSIX 的，KOReader 跑在设备上。
    os.remove(path)
end

--- 当前保活档位。
--- ⚠️ 判据是**文件本身**：文件不存在 ⇒ 撤闸门（guard: want=off）。
function dbg.keepawake_mode()
    local v = read_file(dbg.KEEP_AWAKE_FILE)
    if not v then return dbg.MODE_OFF end
    v = v:gsub("%s+", "")
    if v == "ac" then return dbg.MODE_AC end
    -- "debug" / 空 / 其它 ⇒ guard 都会保住闸门（"其它"另有 6h 自毁兜底）
    return dbg.MODE_ALWAYS
end

--- 设置保活档位。
--- @treturn string|nil 出错时的说明；成功返回 nil
function dbg.set_keepawake(mode)
    if mode == dbg.MODE_OFF then
        -- ⚠️ 必须真删：guard 判 `[ -f "$AW" ]`，写空串反而是「一直保活 + 6h 自毁」
        remove_file(dbg.KEEP_AWAKE_FILE)
        return nil
    end
    local content = MODE_CONTENT[mode]
    if not content then return "未知档位: " .. tostring(mode) end
    local ok, err = write_file(dbg.KEEP_AWAKE_FILE, content)
    if not ok then
        return "写 " .. dbg.KEEP_AWAKE_FILE .. " 失败: " .. tostring(err)
    end
    return nil
end

--- 「KOReader 侧输出更详细日志」是否开着。
--- 单独读一次文件 ⇒ 端口的日志函数可以在**每次调用时**现读，
--- 改开关不需要重启 KOReader。
function dbg.verbose()
    return read_file(dbg.VERBOSE_FILE) ~= nil
end

--- @treturn string|nil 出错时的说明；成功返回 nil
function dbg.set_verbose(on)
    if on then
        local ok, err = write_file(dbg.VERBOSE_FILE, "on\n")
        if not ok then
            return "写 " .. dbg.VERBOSE_FILE .. " 失败: " .. tostring(err)
        end
    else
        remove_file(dbg.VERBOSE_FILE)
    end
    return nil
end

--- guard 是否被强制独占链路（/user/r7s_net_coexist_off 存在 ⇒ solo）。
function dbg.solo()
    return read_file(dbg.COEXIST_OFF_FILE) ~= nil
end

--- @treturn string|nil 出错时的说明；成功返回 nil
function dbg.set_solo(on)
    if on then
        local ok, err = write_file(dbg.COEXIST_OFF_FILE, "on\n")
        if not ok then
            return "写 " .. dbg.COEXIST_OFF_FILE .. " 失败: " .. tostring(err)
        end
    else
        remove_file(dbg.COEXIST_OFF_FILE)
    end
    return nil
end

--- 当前档位的中文名（设置项副标题 / 日志用）。
function dbg.mode_label()
    return MODE_LABEL[dbg.keepawake_mode()] or "未知"
end

--- 一句话现状，给设置项的提示框 / 日志用。
function dbg.status_line()
    return string.format("保活：%s ｜ 详细日志：%s ｜ 独占链路：%s",
        dbg.mode_label(),
        dbg.verbose() and "开" or "关",
        dbg.solo() and "开（solo）" or "关（coexist）")
end

return dbg
