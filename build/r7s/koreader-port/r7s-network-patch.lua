-- r7s-network-patch.lua -- remove the three dangerous Wi-Fi actions from the
-- dispatcher (P4), and prove that it happened.
--
-- Install: copy into KOReader's patch directory as a "late" priority patch:
--     /user/koreader/patches/2-r7s-network.lua
-- (apply.sh does this.)
--
-- Two facts about this KOReader build that decide the file name and the
-- directory (both measured on the real device, 2026-10-22/23):
--   * The patch directory is `<install dir>/patches`, NOT `data/patches`.
--     DataStorage:getPatchesDir() is getDataDir().."/patches", and with KO_HOME
--     unset getDataDir() returns "." -- i.e. the install dir itself -- so the
--     real path is /user/koreader/patches.  The reader's log confirms it:
--     "Applying patch: ./patches/2-r7s-flash-clear.lua".
--   * The only priorities reader.lua ever applies are "0" (early_once), "1"
--     (early), "2" (late), "8" (before_exit) and "9" (on_exit); the matcher
--     is `entry:match("^" .. priority .. "%d*%-")`.  A file named "3-..." is
--     therefore never executed -- it is silently ignored forever.  Hence "2-".
--
-- What is left for a patch
-- ------------------------
-- The backend itself does NOT need a patch: upstream has a designed injection
-- point for it, Device:initNetworkManager(NetworkMgr), which
-- frontend/ui/network/manager.lua calls at the top of NetworkMgr:init().  The
-- R7s device port implements it (frontend/device/r7s/device.lua), so the
-- backend is attached by upstream's own mechanism, with no ordering games.
--
-- What is left is the one thing a device port cannot express: removing three
-- entries from the dispatcher's action table.
--
-- Why these three
-- ---------------
-- dispatcher.lua registers
--     wifi_on / wifi_off / toggle_wifi  (the "Turn on/off Wi-Fi" actions)
-- and they are reachable from the gesture plugin and from any plugin that
-- lists dispatcher actions.  "Turn off Wi-Fi" ends in Device:turnOffWifi(),
-- i.e. tearing down wlan0 -- and wlan0's telnet is the only command channel
-- this device has (AGENTS.md §0.1: losing it means a physical power cycle at
-- the device).  On this device the radio belongs to the guard
-- (/user/r7s_net_guard.sh): there is no radio switch for KOReader to throw.
--
-- The backend refuses disableWifi()/turnOffWifi() anyway (defence in depth),
-- but an action that appears in a list and then does nothing is a lie the
-- user can act on, so it is removed from the list as well.
--
-- Note that Device:hasWifiToggle() deliberately stays yes: that is what keeps
-- the *useful* "Wi-Fi connection" entry in the Network section of the settings
-- menu (spec §4.4.2), and our backend replaces that entry's action (it opens
-- the connection page instead of toggling the radio).
--
-- Deleting this file restores the stock dispatcher behaviour and nothing else.

local logger = require("logger")

-- The three dispatcher actions that must not exist any more.
local DANGER = { "wifi_on", "wifi_off", "toggle_wifi" }
-- A registered action this patch never touches.  It is the control for the
-- self-check: if the registry we read back does not contain it, then we did
-- not read the registry at all and every other answer would be meaningless.
local CANARY = "filemanager"
-- Where the self-check writes its verdict (readable over telnet).  The
-- environment override exists so that the offline gate can point it at a
-- sandbox file instead of the real /tmp.
local REPORT = os.getenv("R7S_NET_CHECK_REPORT") or "/tmp/r7s_net_check"

local function write_report(lines)
    local f = io.open(REPORT, "w")
    if not f then return end
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
end

local ok, Dispatcher = pcall(require, "dispatcher")
if not ok then
    logger.warn("r7s network patch: cannot load dispatcher:", Dispatcher)
    write_report({ "result=FAIL", "reason=dispatcher_not_loadable", "detail=" .. tostring(Dispatcher) })
    return
end

for _, name in ipairs(DANGER) do
    pcall(Dispatcher.removeAction, Dispatcher, name)
end

-- One line in the reader's log says the patch ran; it is NOT the evidence that
-- the removal worked (removeAction() is called through pcall(), so a failure
-- would be silent and this line would still be printed).  The evidence is the
-- self-check below.
logger.info("r7s network patch: wifi_on/wifi_off/toggle_wifi removed")

-- ---------------------------------------------------------------------------
-- Self-check
-- ---------------------------------------------------------------------------
--
-- The dispatcher's registry (settingsList, dispatcher_menu_order) is a *local*
-- of frontend/dispatcher.lua with no public accessor -- but upstream ships
-- userpatch.getUpValue() for exactly this: reach a module local through the
-- upvalue of a function that closes over it.  Dispatcher.removeAction closes
-- over both tables, so the real registry can be read back and asserted on.
--
-- The check runs a few seconds after start-up rather than right here:
--   * by then the whole patch batch has been applied, so the verdict does not
--     depend on the order in which the patch files are applied, and
--   * the reader UI is up and the network manager has been initialised by
--     frontend/apps/reader/readerui.lua -> ui/network/networklistener.lua ->
--     ui/network/manager.lua, so the backend can be inspected as it really is
--     on the running device (not as it is in the source tree).
--
-- The verdict is written to /tmp/r7s_net_check as key=value lines, one
-- section per subject, and summarised in a single log line.
--
-- What it proves (P3 acceptance items in brackets):
--   dispatcher section  [1, 5] the three actions are gone from both the
--                              registry and the menu order, the canary is
--                              still there, i.e. we really read the registry;
--   backend section    [2, 3] upstream's NetworkMgr:init() called our
--                              Device:initNetworkManager, the attached
--                              functions are ours (checked by their source
--                              file, not by their name), and the saved-network
--                              list matches /home/wpa_supplicant.conf entry by
--                              entry, including the lock flags [4];
--   menu section       [5] the Network section of the settings menu contains
--                              exactly the three entries we build, and none of
--                              the ones that would tear the link down;
--   info section       [6] the "Network info" page shows the real SSID / IP /
--                              gateway and the guard's own status.

-- How long to wait before looking again when the only thing missing was the
-- link itself.  Cold boot: DHCP starts at up=17 s and the lease lands at
-- up=25 s (docs/handoff/2026-10-23-device-back-and-loss-verdict.md §3).
local RETRY_AFTER = 25

local function selfcheck(is_retry)
    local out = {}
    local failures = 0
    local function put(key, value)
        out[#out + 1] = key .. "=" .. tostring(value)
    end
    -- check(cond, key, value_when_true, value_when_false)
    local function check(cond, key, good, bad)
        if cond then
            put(key, good)
        else
            failures = failures + 1
            put(key, "FAIL(" .. tostring(bad or "assertion") .. ")")
        end
    end

    put("ts", os.time())

    -- The backend module and the identity of its chunk.  "Is this our
    -- backend?" is answered by comparing the chunk a function comes from with
    -- the chunk the backend module comes from -- not by matching a path, which
    -- differs between the install layout and the offline sandbox.
    local net = require("device/r7s/network")
    local function source_of(fn)
        if type(fn) ~= "function" then return "?" end
        local info = debug.getinfo(fn)
        return (info and info.source) or "?"
    end
    local backend_src = source_of(net.list)

    -- ------------------------------------------------------------ dispatcher
    local userpatch = require("userpatch")
    local settingsList = userpatch.getUpValue(Dispatcher.removeAction, "settingsList")
    local menu_order  = userpatch.getUpValue(Dispatcher.removeAction, "dispatcher_menu_order")
    local dispatcher_failures = failures
    if not settingsList or not menu_order then
        check(false, "dispatcher_registry", "reachable", "unreachable")
    else
        put("dispatcher_registry", "reachable")
        check(settingsList[CANARY] ~= nil, "dispatcher_canary", CANARY, "canary missing")
        for _, name in ipairs(DANGER) do
            check(settingsList[name] == nil, "dispatcher_" .. name, "removed", "still registered")
            local listed = false
            for _, n in ipairs(menu_order) do
                if n == name then listed = true break end
            end
            check(not listed, "dispatcher_order_" .. name, "absent", "still in the menu order")
        end
    end
    local dispatcher_result = failures == dispatcher_failures and "PASS" or "FAIL"
    put("dispatcher_result", dispatcher_result)

    -- --------------------------------------------------------------- backend
    local backend_failures = failures
    local mgr_ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not mgr_ok then
        check(false, "backend", "attached", "not loadable: " .. tostring(NetworkMgr))
    else
        local src = source_of(NetworkMgr.getNetworkList)
        put("backend_source", src)
        check(src == backend_src, "backend_is_r7s", "yes", src .. " != " .. backend_src)

        local iface = NetworkMgr:getNetworkInterfaceName()
        check(iface == "wlan0", "backend_interface", tostring(iface), tostring(iface))

        local wifi_on, connected = NetworkMgr:isWifiOn(), NetworkMgr:isConnected()
        put("backend_wifi_on", tostring(wifi_on))
        put("backend_connected", tostring(connected))

        -- The two dangerous overrides must be *our* functions, not upstream's
        -- empty stubs: upstream's turnOffWifi() does nothing at all, which
        -- would look like "it worked" to every caller.
        local off_src = source_of(NetworkMgr.turnOffWifi)
        local dis_src = source_of(NetworkMgr.disableWifi)
        check(off_src == backend_src, "backend_turnoff_guarded", "yes", off_src)
        check(dis_src == backend_src, "backend_disablewifi_guarded", "yes", dis_src)

        -- The saved-network list, and its agreement with the device's own
        -- supplicant configuration file.  The parsing below is deliberately a
        -- second, independent implementation: verifying a function with
        -- itself proves nothing.
        local list = NetworkMgr:getNetworkList()
        local n, open_n, locked_n, malformed = 0, 0, 0, 0
        local ssids = {}
        if type(list) == "table" then
            for _, e in ipairs(list) do
                n = n + 1
                if type(e) ~= "table" or type(e.ssid) ~= "string" or e.ssid == ""
                    or type(e.flags) ~= "string" or e.password == nil
                    or type(e.signal_quality) ~= "number" then
                    malformed = malformed + 1
                else
                    ssids[#ssids + 1] = e.ssid
                    if e.flags == "" then open_n = open_n + 1 else locked_n = locked_n + 1 end
                end
            end
        end
        put("backend_network_count", n)
        put("backend_open", open_n)
        put("backend_locked", locked_n)
        put("backend_ssids", table.concat(ssids, ","))
        check(n > 0, "backend_list_not_empty", "yes", "empty list")
        check(malformed == 0, "backend_entries_wellformed", "yes", malformed .. " malformed entries")

        -- Second opinion on the list: parse the conf again, independently.
        local conf_ssids, conf_flags = {}, {}
        local f = io.open(net.CONF, "r")
        if f then
            local cur, cur_km = nil, nil
            local function flush()
                if cur and cur ~= "" and not conf_ssids[cur] then
                    conf_ssids[cur] = true
                    local km = cur_km
                    if not km or km == "NONE" then
                        conf_flags[cur] = ""
                    elseif km:find("WEP") then
                        conf_flags[cur] = "WEP"
                    else
                        conf_flags[cur] = "WPA"
                    end
                end
                cur, cur_km = nil, nil
            end
            for line in f:lines() do
                local s = line:match('^%s*ssid%s*=%s*"(.*)"%s*$')
                if s then
                    flush()
                    cur = s
                else
                    local k = line:match("^%s*key_mgmt%s*=%s*(%S+)")
                    if k and cur then cur_km = k end
                end
            end
            flush()
            f:close()
        end
        local conf_count, missing_in_conf, flag_mismatch, missing_in_list = 0, 0, 0, 0
        for ssid in pairs(conf_ssids) do conf_count = conf_count + 1 end
        for _, e in ipairs(list or {}) do
            if type(e) == "table" and type(e.ssid) == "string" then
                if not conf_ssids[e.ssid] then
                    missing_in_conf = missing_in_conf + 1
                elseif conf_flags[e.ssid] ~= e.flags then
                    flag_mismatch = flag_mismatch + 1
                end
            end
        end
        for ssid in pairs(conf_ssids) do
            local found = false
            for _, e in ipairs(list or {}) do
                if type(e) == "table" and e.ssid == ssid then found = true break end
            end
            if not found then missing_in_list = missing_in_list + 1 end
        end
        put("conf_count", conf_count)
        check(conf_count > 0, "conf_readable", "yes", "cannot read " .. tostring(net.CONF))
        check(missing_in_conf == 0, "list_from_conf", "yes", missing_in_conf .. " entries are not in the conf")
        check(missing_in_list == 0, "conf_fully_listed", "yes", missing_in_list .. " conf entries are missing")
        check(flag_mismatch == 0, "flags_match_conf", "yes", flag_mismatch .. " wrong lock flags")
    end
    local backend_result = failures == backend_failures and "PASS" or "FAIL"
    put("backend_result", backend_result)
    -- ------------------------------------------------------------------ menu
    local menu_failures = failures
    local menu_ok, NetworkMgr2 = pcall(require, "ui/network/manager")
    if not menu_ok then
        check(false, "menu", "built", "not loadable")
    else
        local scratch = {}
        NetworkMgr2:getMenuTable(scratch)
        local keys = {}
        for k in pairs(scratch) do keys[#keys + 1] = k end
        table.sort(keys)
        put("menu_keys", table.concat(keys, ","))
        check(#keys == 3, "menu_key_count", "3", #keys .. " keys")
        for _, wanted in ipairs({ "network_wifi", "network_proxy", "network_info" }) do
            check(scratch[wanted] ~= nil, "menu_has_" .. wanted, "yes", "missing")
        end
        for _, forbidden in ipairs({
            "network_powersave",         -- "Disable Wi-Fi connection when inactive"
            "network_before_wifi_action", -- "leave on / turn off / prompt"
            "network_after_wifi_action",
            "network_dismiss_scan",
            "network_restore",
        }) do
            check(scratch[forbidden] == nil, "menu_lacks_" .. forbidden, "yes", "present")
        end
        -- The "Wi-Fi connection" entry must be *our* action (open the page),
        -- not upstream's toggle (which would turn the radio off).
        local cb = scratch.network_wifi and scratch.network_wifi.callback
        local src = source_of(cb)
        check(src == backend_src, "menu_wifi_entry_ours", "yes", src)
    end
    local menu_result = failures == menu_failures and "PASS" or "FAIL"
    put("menu_result", menu_result)

    -- ------------------------------------------------------------------ info
    local info_failures = failures
    local info_skips = 0
    local skip_reason = nil
    local s = net.status()
    local info = ""
    local info_ok = pcall(function()
        info = require("device"):retrieveNetworkInfo() or ""
    end)
    if not info_ok then
        check(false, "info_readable", "yes", "cannot read the network info")
    else
        local function has(needle)
            return needle and needle ~= "" and info:find(needle, 1, true) ~= nil
        end
        -- ----------------------------------------------------------- 三态
        -- 自检在 KOReader 起来 3 秒后跑。冷启动时那是**DHCP 都还没开始**
        -- （租约 up=25 s 才到）⇒ 设备此刻真的没有 IP ⇒「信息页里没有 IP」
        -- 不是端口的缺陷；但把它写成 FAIL 是一次撒谎，会把真结论埋掉
        -- （2026-10-23 / 2026-11-06 都在健康设备上看到过 result=FAIL(2)）。
        --
        -- SKIP 只在**后端自己也报不出链路**时才允许：
        -- 后端有 IP 而信息页不显示它 ⇒ 真缺陷 ⇒ 仍然是 FAIL。
        local no_ssid = not (s.ssid and s.ssid ~= "")
        local no_ip = not (s.ip and s.ip ~= "")
        skip_reason = no_ip and "no_ip_yet" or (no_ssid and "no_ssid_yet" or nil)
        if no_ssid then
            info_skips = info_skips + 1
            put("info_has_ssid", "SKIP(no_ssid_yet)")
        else
            check(has(s.ssid), "info_has_ssid", tostring(s.ssid), "not in the info text")
        end
        if no_ip then
            info_skips = info_skips + 1
            put("info_has_ip", "SKIP(no_ip_yet)")
        else
            check(has(s.ip), "info_has_ip", tostring(s.ip), "not in the info text")
        end
        if no_ip then
            info_skips = info_skips + 1
            put("info_has_gateway", "SKIP(no_ip_yet)")
        elseif not (s.gw and s.gw ~= "") then
            -- 有 IP 却没有默认路由：链路只起来一半 ⇒ 真问题，不是「还没好」。
            failures = failures + 1
            put("info_has_gateway", "FAIL(no_default_route)")
        else
            check(has(s.gw), "info_has_gateway", tostring(s.gw), "not in the info text")
        end
        -- The guard's own status must be in there too.  Counting lines instead
        -- of matching the (translatable) label: the info text is five status
        -- lines, a blank line, the label and the guard's status file.
        local function count_lines(str)
            local n = 1
            for _ in str:gmatch("\n") do n = n + 1 end
            return n
        end
        local guard_lines, guard_present = 0, false
        local gf = io.open(net.STATUS, "r")
        if gf then
            guard_present = true
            -- The info text appends the status with its trailing whitespace
            -- stripped, so count it the same way.
            guard_lines = count_lines((gf:read("*a") or ""):gsub("%s+$", ""))
            gf:close()
        end
        local expected_lines = guard_present and (5 + 1 + 1 + guard_lines) or 5
        local info_lines = count_lines(info)
        put("info_lines", info_lines)
        put("info_expected_lines", expected_lines)
        check(guard_present, "info_has_guard_file", "yes", "the guard status file is missing")
        check(info_lines >= expected_lines, "info_has_guard", "yes",
            info_lines .. " lines, expected at least " .. expected_lines)
    end
    local info_result
    if failures ~= info_failures then
        info_result = "FAIL"
    elseif info_skips > 0 then
        info_result = "SKIP"
    else
        info_result = "PASS"
    end
    put("info_result", info_result)

    local result_str
    if failures ~= 0 then
        result_str = "FAIL(" .. failures .. ")"
    elseif info_skips > 0 then
        result_str = "SKIP"
        put("result_reason", skip_reason or "unknown")
    else
        result_str = "PASS"
    end
    put("result", result_str)
    write_report(out)
    logger.info("r7s network patch: self-check",
        "result=" .. result_str,
        "dispatcher=" .. dispatcher_result,
        "backend=" .. backend_result,
        "menu=" .. menu_result,
        "info=" .. info_result)

    -- 租约落地后再回来写一次**真结论**。没有这一步，开机那份报告会永远停在
    -- SKIP，「开机自检」就永远不是验收判据（2026-10-23 的原话）。
    -- 只在「其余全过、只差链路」时才回来：真失败不会自己好。
    if failures == 0 and skip_reason and not is_retry then
        local ok_retry = pcall(function()
            require("ui/uimanager"):scheduleIn(RETRY_AFTER, function() selfcheck(true) end)
        end)
        if not ok_retry then
            logger.warn("r7s network patch: self-check retry could not be scheduled")
        end
    end
end

-- Defer: see the comment above.  pcall around the scheduling itself so that a
-- broken UIManager can never keep KOReader from starting -- but say what
-- happened if it did: a silently skipped self-check is indistinguishable from
-- a self-check that passed.
local scheduled, err = pcall(function()
    require("ui/uimanager"):scheduleIn(3, selfcheck)
end)
if not scheduled then
    logger.warn("r7s network patch: self-check could not be scheduled:", err)
    write_report({ "result=FAIL", "reason=selfcheck_not_scheduled", "detail=" .. tostring(err) })
end
