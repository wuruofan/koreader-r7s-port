-- r7s-network.lua -- network backend for the R7s port (P3).
--
-- The contract with the rest of the system
-- ----------------------------------------
-- There is exactly one owner of the network stack: /user/r7s_net_guard.sh.
-- KOReader runs as root on this device, so "the UI must not run DHCP" could
-- only ever be a convention -- and conventions break.  This module therefore
-- *never* executes a network action.  It writes one line of intent to
--   /tmp/r7s_net_intent
-- and waits for the guard to answer in
--   /tmp/r7s_net_intent.result
-- The guard takes the file away with an atomic rename before executing, so a
-- second tap while the first one is still running lands in a *different* file
-- and is never swallowed (spec docs/07-hardware/SPEC-network-single-owner.md
-- §4.3).
--
-- What is ours and what is upstream's
-- -----------------------------------
-- Upstream KOReader already ships the whole UI and the whole connection state
-- machine (frontend/ui/widget/networksetting.lua, frontend/ui/network/
-- manager.lua).  Reusing them is the point of this file: we only replace the
-- twelve empty stubs in manager.lua (getNetworkList, authenticateNetwork,
-- obtainIP, ...) with reads of sysfs/wpa_cli and writes of intents.  No widget,
-- no scan popup, no link management.
--
-- Why there is no "off" state
-- ----------------------------
-- Reading Wi-Fi state on this box has three progressively blinder tools:
--   1. wpa_cli status   (best: ssid + wpa_state + ip_address)
--   2. iw dev wlan0 link (association only; needs no supplicant)
--   3. ifconfig + /proc/net/route (IP only)
-- When all three come up empty that means "we cannot see", not "it is down".
-- Claiming "disconnected" from a blind read would be a lie that sends the user
-- poking at a link that is actually fine, so status() says "unknown" instead.

local _ = require("gettext")
local logger = require("logger")

local network = {}

network.IFACE   = "wlan0"
network.WPA     = "/usr/sbin/wpa_cli"
network.IW      = "/usr/sbin/iw"
network.IFCONFIG = "/sbin/ifconfig"
network.CONF    = "/home/wpa_supplicant.conf"
network.ROUTE   = "/proc/net/route"
network.INTENT  = "/tmp/r7s_net_intent"
network.RESULT  = "/tmp/r7s_net_intent.result"
network.REQFILE = "/tmp/r7s_net_req_id"
network.LOCK    = "/var/run/r7s_net_guard.pid"
network.PROC    = "/proc"
network.STATUS  = "/user/r7s_net.status"

-- Guard timings.
--   The guard (v6.11) may have to wait for the association to really land on
--   the target SSID (up to SWITCH_WAIT_SECS=15 s) before it accepts a switch,
--   and on failure it restores the previous network and renews the lease
--   again.  Worst case: 5 s (intent poll) + 15 s (wait) + DHCP + restore.
--   A timeout here would be a *lie by omission* (the guard may still be
--   working), so the budget is generous and the UI shows progress meanwhile.
network.CONNECT_TIMEOUT = 60
network.LEASE_TIMEOUT   = 20
-- After a successful switch the guard has already renewed the lease inside the
-- same action.  Upstream's network widget calls obtainIP() right after a
-- successful connect, so without this the UI would fire a second refresh-lease
-- that the guard's 300 s rate limit would answer with "deferred".
network.LEASE_FRESH = 30

local function readfile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    return s
end

local function writefile(path, data)
    local f = io.open(path, "w")
    if not f then return false end
    f:write(data)
    f:close()
    return true
end

-- Run a command, return its stdout (or nil when it produced nothing).
local function run(cmd)
    local p = io.popen(cmd .. " 2>/dev/null")
    if not p then return nil end
    local out = p:read("*a")
    p:close()
    if out == "" then return nil end
    return out
end

local function usleep(us)
    local ok, ffiUtil = pcall(require, "ffi/util")
    if ok and ffiUtil.usleep then ffiUtil.usleep(us) return end
    os.execute("usleep " .. tostring(us) .. " 2>/dev/null")
end

-- ---------------------------------------------------------------------------
-- Reading state (never scans the radio)
-- ---------------------------------------------------------------------------

-- wpa_cli status -> table of key=value.  nil when the supplicant is not
-- answering (a dead supplicant is normal on this box: Qtopia kills it).
local function wpa_fields()
    local out = run(network.WPA .. " -i " .. network.IFACE .. " status")
    if not out then return nil end
    local t = {}
    for line in out:gmatch("[^\n]+") do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k then t[k] = v end
    end
    if not t.wpa_state then return nil end
    return t
end

-- iw dev wlan0 link: works without a supplicant.  Returns ssid or nil.
local function iw_ssid()
    local out = run(network.IW .. " dev " .. network.IFACE .. " link")
    if not out then return nil end
    if out:find("Not connected", 1, true) then return nil end
    return out:match("SSID:%s*([^\n]+)")
end

local function ifconfig_ip()
    local out = run(network.IFCONFIG .. " " .. network.IFACE)
    if not out then return nil end
    return out:match("inet addr:(%d+%.%d+%.%d+%.%d+)")
        or out:match("inet (%d+%.%d+%.%d+%.%d+)")
end

-- Default gateway from /proc/net/route (hex, little-endian).
local function default_gw()
    local f = io.open(network.ROUTE, "r")
    if not f then return nil end
    local gw
    for line in f:lines() do
        local iface, dst, gate = line:match("^(%S+)%s+(%S+)%s+(%S+)")
        if iface == network.IFACE and dst == "00000000" then
            local n = tonumber(gate, 16)
            if n then
                gw = string.format("%d.%d.%d.%d",
                    n % 256, math.floor(n / 256) % 256,
                    math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
            end
            break
        end
    end
    f:close()
    return gw
end

-- state: "connected" | "associated" | "down" | "unknown"
function network.status()
    local s = { ssid = nil, ip = nil, gw = nil, state = "unknown", supp = false }
    local t = wpa_fields()
    if t then
        s.supp = true
        s.ssid = (t.ssid ~= "") and t.ssid or nil
        s.ip   = (t.ip_address ~= "") and t.ip_address or nil
        if not s.ip then s.ip = ifconfig_ip() end
        s.gw = default_gw()
        if s.ip then
            s.state = "connected"
        elseif s.ssid then
            s.state = "associated"
        else
            s.state = "down"
        end
        return s
    end
    -- Blind tool #2/#3: no supplicant.  Pull what the kernel still knows.
    s.ssid = iw_ssid()
    s.ip = ifconfig_ip()
    s.gw = default_gw()
    if s.ssid then
        s.state = s.ip and "connected" or "associated"
    elseif s.ip then
        -- An IP with no readable SSID is still a working link; do not call it down.
        s.state = "connected"
    else
        s.state = "unknown"
    end
    return s
end

-- Cheap cached view: NetworkMgr:isWifiOn / isConnected may be called several
-- times while a single menu is being built.
local cache, cache_at = nil, 0
function network.status_cached()
    local now = os.time()
    if cache and (now - cache_at) < 2 then return cache end
    cache = network.status()
    cache_at = now
    return cache
end

function network.link_up()
    local f = io.open("/sys/class/net/" .. network.IFACE .. "/carrier", "r")
    if f then
        local v = f:read("*number")
        f:close()
        if v then return v == 1 end
    end
    local s = network.status_cached()
    return s.state == "connected" or s.state == "associated"
end

function network.is_connected()
    return network.status_cached().state == "connected"
end

-- WAN reachability: "can we open a TCP connection to the public internet?"
--
-- Why not upstream's test: upstream's generic NetworkMgr:isOnline() answers
-- that question by *resolving a hostname* --
--     canResolveHostnames() -> socket.dns.toip("dns.msftncsi.com")
-- -- a blocking call, with no timeout and no cache, run on the UI thread.
-- The name itself is fine: it resolves everywhere, Chinese networks included
-- (2026-10-29: dns.msftncsi.com -> 131.107.255.255 on the device and on the
-- host).  An earlier version of this comment claimed the upstream name was
-- misspelled ("dns.msckncsi.com") and that the domain existed nowhere -- that
-- came from a stale CDN copy of the upstream file and was wrong; the
-- installed file (md5 fc750824, upstream master line 354) always spelled it
-- correctly.
--
-- The real defect is the *shape* of the test:
--   * It blocks the UI thread for as long as the resolver takes, and this
--     device has exactly one nameserver (the hotspot gateway 192.168.2.195,
--     see /etc/resolv.conf).  With glibc 2.13 defaults (timeout=5 s,
--     attempts=2) one failed probe is ~10 s of frozen UI.
--   * When the resolver gives up, canResolveHostnames() returns false and the
--     plugin reports "no network" -- which is what happened on 2026-10-29
--     (21 s of silence between 21:27:49 and 21:28:10, then
--     "WARN [WeRead] network unavailable"), and that dialog is what killed
--     KOReader (see patches/2-r7s-ui-guard.lua).
--
-- So ask the question we actually mean, directly: can we open a TCP
-- connection to the public internet?  Literal IPs only -- no name resolution
-- at all, hence no resolver stall -- a hard timeout per probe, a total budget
-- for the whole call, and a short cache, because the plugin asks on every
-- action.
--
-- The targets are picked by measuring, not by guessing (device, same AP,
-- 2026-10-29, 1.5 s timeout):
--     223.5.5.5:53 OK     223.5.5.5:443 OK     223.6.6.6:53 OK
--     223.6.6.6:443 OK    114.114.114.114:53 OK    119.29.29.29:53 OK
--     8.8.8.8:53 OK      1.1.1.1:443 OK
--     114.114.114.114:443 FAIL    119.29.29.29:443 FAIL
--     8.8.8.8:443 FAIL            1.1.1.1:53 FAIL
-- => :53 and :443 are not interchangeable (a network may block one of them),
--    so the list mixes providers *and* ports; the first accept wins.
network.WAN_PROBES = {
    { "223.5.5.5", 53 },
    { "223.5.5.5", 443 },
    { "223.6.6.6", 53 },
    { "223.6.6.6", 443 },
    { "1.1.1.1", 443 },
}
network.WAN_TIMEOUT = 1.5    -- per probe
network.WAN_BUDGET = 2.0     -- total per is_online() call
network.WAN_CACHE_TTL = 10

-- Test lever: report "offline" without touching the radio.
--
-- Why it exists: the plugin's offline path -- its "no network" dialog, the
-- widget whose unpainted button used to kill KOReader (2026-10-29) -- can
-- only be reached by being offline, and on this device "being offline" means
-- cutting wlan0, i.e. cutting the only command channel (AGENTS.md 0.1).
-- This lever keeps the link up and only lies about the WAN, so the offline
-- path can be exercised without putting the link at risk.
--
-- /user/r7s_force_offline contains a duration in seconds: the port answers
-- "offline" for that many seconds after it first sees the file, then ignores
-- it again.  A forgotten lever therefore cannot keep the device "offline"
-- forever.  An empty or malformed file is ignored.
network.FORCE_OFFLINE = "/user/r7s_force_offline"

-- nil = not seen yet; a number = until when; false = already expired.
local forced_state = nil

function network.forced_offline()
    local raw = readfile(network.FORCE_OFFLINE)
    if not raw then
        forced_state = nil
        return false
    end
    if forced_state == false then return false end
    local secs = tonumber((raw or ""):match("%d+"))
    if not secs or secs <= 0 then return false end
    local now = os.time()
    if forced_state == nil then
        forced_state = now + secs
        network.log_line("forced-offline lever engaged for " .. tostring(secs) .. "s")
    elseif now >= forced_state then
        forced_state = false
        network.log_line("forced-offline lever expired")
        return false
    end
    return true
end

local online_cache, online_at, online_value = nil, 0, false

function network.is_online()
    if network.forced_offline() then return false end
    if not network.is_connected() then
        online_cache, online_at, online_value = nil, 0, false
        return false
    end
    local now = os.time()
    if online_cache and (now - online_at) < network.WAN_CACHE_TTL then
        return online_value
    end
    local result = false
    local ok, socket = pcall(require, "socket")
    if ok and socket and socket.tcp then
        -- Wall clock, not CPU time: os.clock() does not advance while the
        -- socket blocks, so the budget needs socket.gettime().
        local now_fn = (socket.gettime and socket.gettime) or os.time
        local deadline = now_fn() + network.WAN_BUDGET
        for _, probe in ipairs(network.WAN_PROBES) do
            local remaining = deadline - now_fn()
            if remaining <= 0 then break end
            local timeout = math.min(remaining, network.WAN_TIMEOUT)
            local tcp = socket.tcp()
            pcall(function()
                tcp:settimeout(timeout, "b")
                tcp:settimeout(timeout, "t")
            end)
            local connected, res = pcall(function() return tcp:connect(probe[1], probe[2]) end)
            pcall(function() tcp:close() end)
            if connected and res == 1 then
                result = true
                break
            end
        end
    end
    online_cache, online_at, online_value = true, now, result
    return result
end

-- The stock widget only tests for "WPA" (secure icon) and "WEP" (refuses to
-- connect).  Map the conf's key_mgmt onto exactly that vocabulary.  Leaving
-- flags empty would paint every saved network as an open one, which is a lie
-- the user would act on.
local function flags_for(km)
    if not km or km == "NONE" then return "" end
    if km:find("WEP") then return "WEP" end
    return "WPA"
end

-- Saved networks, read from the supplicant's own configuration file.
--
-- ⛔ NOT from `wpa_cli list_networks`: that command talks to the *supplicant
-- process*, and on this device the supplicant is killed by Qtopia every few
-- tens of seconds (the vendor's stop script does `rm -rf
-- /var/run/wpa_supplicant`, leaving the process alive but its control socket
-- gone -- a zombie state).  Measured on the real device 2026-10-23 07:41:
--     $ wpa_cli -i wlan0 status
--     Failed to connect to non-global ctrl_ifname: wlan0
-- while the link itself was still up (carrier=1, IPv4 present, default route
-- present, gateway answering ping).
-- ⇒ A UI built on wpa_cli would show an empty network list most of the time,
-- and "no saved networks" is a lie the user acts on.
--
-- The configuration file is the durable truth: it is what the supplicant
-- loads at start-up, it survives the supplicant being killed, and it is the
-- same file the guard switches networks by (the guard resolves SSID -> id
-- through list_networks, but the SSIDs themselves come from here).
--
-- Read for the SSID and the encryption type only.  The `psk` line is never
-- touched and never returned.
--
-- Shaped for frontend/ui/widget/networksetting.lua:
--   { ssid, flags, password, signal_quality, signal_level }
function network.list()
    local f = io.open(network.CONF, "r")
    if not f then
        return nil, _("Cannot read the saved-network list.")
    end
    local nets, seen = {}, {}
    local ssid, km
    local function flush()
        if ssid and ssid ~= "" and not seen[ssid] then
            seen[ssid] = true
            nets[#nets + 1] = {
                ssid = ssid,
                flags = flags_for(km),
                -- Upstream's NetworkItem:onTapSelect() only calls connect()
                -- (i.e. our authenticateNetwork) when this field is truthy, and
                -- "" is truthy in Lua.  The password itself is not ours to
                -- know: it lives in the device's configuration file and is
                -- applied by the supplicant, not by us.
                password = "",
                -- Upstream compares this value numerically (nil would raise);
                -- we have no measurement without a radio scan, and a scan is
                -- forbidden here, so the bars stay empty rather than showing
                -- a signal strength we never measured.
                signal_quality = 0,
                signal_level = 0,
            }
        end
        ssid, km = nil, nil
    end
    for line in f:lines() do
        local s = line:match('^%s*ssid%s*=%s*"(.*)"%s*$')
        if s then
            -- A new network block starts with its ssid.
            flush()
            ssid = s
        else
            local k = line:match("^%s*key_mgmt%s*=%s*(%S+)")
            if k and ssid then km = k end
        end
    end
    flush()
    f:close()
    return nets
end

-- Text for "Network info" (Device.retrieveNetworkInfo).  Includes the guard's
-- own view, because the interesting question on this device is not only
-- "is there an IP" but "who is driving the link right now".
function network.info_text()
    local s = network.status()
    local state = s.state
    if state == "unknown" then
        state = _("association state unknown")
    elseif state == "associated" then
        state = _("associated, no IP")
    elseif state == "down" then
        state = _("not connected")
    else
        state = _("connected")
    end
    local lines = {
        string.format("%s: %s", _("SSID"), s.ssid or "-"),
        string.format("%s: %s", _("IP"), s.ip or "-"),
        string.format("%s: %s", _("Gateway"), s.gw or "-"),
        string.format("%s: %s", _("State"), state),
        string.format("%s: %s", _("Supplicant"), s.supp and _("answering") or _("not answering")),
    }
    local st = readfile(network.STATUS)
    if st then
        lines[#lines + 1] = ""
        lines[#lines + 1] = _("Guard status:")
        lines[#lines + 1] = st:gsub("%s+$", "")
    end
    return table.concat(lines, "\n")
end

-- ---------------------------------------------------------------------------
-- Intent channel
-- ---------------------------------------------------------------------------

-- The guard writes its pid here at start-up.  Checking it before writing an
-- intent turns "no answer, wait 30 s" into an immediate, explainable failure.
function network.guard_alive()
    local pid = (readfile(network.LOCK) or ""):match("%d+")
    if not pid then return false end
    local f = io.open(network.PROC .. "/" .. pid, "r")
    if f then f:close() return true end
    return false
end

local function next_req_id()
    local n = tonumber((readfile(network.REQFILE) or ""):match("%d+") or "") or 0
    n = n + 1
    if n > 999999 then n = 1 end
    writefile(network.REQFILE, tostring(n))
    return n
end

-- Write one intent line atomically (UI side), then wait for the matching
-- result.  Returns status, detail  (status: ok|deferred|failed|interrupted,
-- or nil on timeout).
function network.intent(verb, arg, timeout)
    if not network.guard_alive() then
        return nil, _("The network guard is not running. See /user/r7s_net_guard.log.")
    end
    local req = next_req_id()
    local line = verb .. " " .. req
    if arg and arg ~= "" then line = line .. " " .. arg end

    -- Atomic from the guard's point of view: a rename means it only ever sees a
    -- complete file.
    local tmp = "/tmp/.r7s_net_intent.tmp"
    if not writefile(tmp, line .. "\n") then
        return nil, _("Cannot write the intent file.")
    end
    os.rename(tmp, network.INTENT)

    local deadline = os.time() + (timeout or network.CONNECT_TIMEOUT)
    while os.time() <= deadline do
        local res = readfile(network.RESULT)
        if res then
            local rid, status, detail = res:gsub("%s+$", ""):match("^(%d+)%s+(%a+)%s*(.*)")
            if rid and tonumber(rid) == req then
                return status, detail
            end
        end
        usleep(250000)
    end
    return nil, _("Timed out. The network guard did not answer.")
end

local last_lease_at = 0

-- Connect, with **immediate** on-screen feedback.
--
-- Upstream's NetworkItem:connect() calls NetworkMgr:authenticateNetwork()
-- synchronously from the tap handler, and that is *our* function -- so the
-- wait happens with the event loop blocked.  Without a message the panel
-- stays frozen on the list for 5-60 s and the user cannot tell whether the
-- tap registered at all (reported on the device 2026-10-23: "no tap effect,
-- and Connected. only shows up a long time later").
--
-- The pattern is upstream's own (NetworkItem:disconnect()):
--     UIManager:show(InfoMessage) -> UIManager:forceRePaint() -> block -> close
-- UIManager:forceRePaint() is a *synchronous* repaint (uimanager.lua:
-- UIManager:forceRePaint -> _repaint), so the message really reaches the
-- panel while we are still blocked here.
--
-- The wording uses KOReader's own interpolation idiom (ui/network/manager.lua
-- does the same): T(_("... %1..."), value) with ffi/util.template.
function network.connect(ssid)
    logger.info("r7s network: switch to", ssid)
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")
    local T = require("ffi/util").template
    local msg = InfoMessage:new{
        text = T(_("Switching to network %1…"), ssid),
        dismissable = false,
    }
    UIManager:show(msg)
    UIManager:forceRePaint()
    local status, detail = network.intent("switch", ssid, network.CONNECT_TIMEOUT)
    UIManager:close(msg)
    if status == "ok" then
        last_lease_at = os.time()
        return true
    end
    return false, detail or _("Switch failed.")
end

function network.obtain_lease()
    if (os.time() - last_lease_at) < network.LEASE_FRESH then
        return true
    end
    local status, detail = network.intent("refresh-lease", nil, network.LEASE_TIMEOUT)
    if status == "ok" then
        last_lease_at = os.time()
        return true
    end
    if status == "deferred" then
        -- The guard renewed the lease recently; that is the state we wanted.
        logger.dbg("r7s network: lease refresh deferred:", detail)
        return true, detail
    end
    return false, detail or _("Lease renewal failed.")
end

-- Poll until connected.  Used by turnOnWifi (the beforeWifiAction framework),
-- never by the network page.
function network.ensure_link(timeout)
    local status, detail = network.intent("check-now", nil, 10)
    if not status then return false, detail end
    local deadline = os.time() + (timeout or 20)
    while os.time() <= deadline do
        if network.is_connected() then return true end
        usleep(500000)
    end
    return false, _("Not connected.")
end

-- ---------------------------------------------------------------------------
-- 「添加网络」：手动输入 SSID / 密码
-- ---------------------------------------------------------------------------
-- Why it is needed: the page lists the **saved** networks (read from the
-- supplicant config), so a hotspot we have never joined can never show up
-- there -- without this, there is no way in (spec §8 item 13).
-- ⛔ **No radio scan** (a scan hangs the driver and loses the device,
--    AGENTS.md §0.1): the user types the SSID and the password.
--
-- How the entry point works **without touching upstream**: upstream's
-- NetworkItem:onTapSelect only looks at the truthiness of info.password.
-- A row with password = "" therefore goes down the connect branch, which
-- calls NetworkMgr:authenticateNetwork(info) -- *our* function.  So one
-- synthetic row at the bottom of the list is enough.
network.ADD_LABEL = "＋ Add network…"
-- The password never travels in the intent line: the intent format is
-- "verb req_id arg" where the arg is everything after the second space
-- (SSIDs contain spaces), so a password with spaces would be truncated
-- (spec §4.3).  It goes into its own file, which the guard reads once and
-- deletes immediately.
network.PWDFILE    = "/tmp/r7s_net_pwd"
network.ADD_TIMEOUT = 90

function network.add_row()
    return {
        ssid = network.ADD_LABEL,
        flags = "",
        -- Truthy => upstream takes the connect branch => our
        -- authenticateNetwork.  It must be "" (not nil): nil would send the
        -- row into upstream's onAddNetwork (the broken password dialog).
        password = "",
        -- The page sorts by signal_quality, descending => -1 puts our row
        -- last.  It must be a number: upstream compares it (F26).
        signal_quality = -1,
        signal_level = -1,
        is_add = true,
    }
end

-- ---------------------------------------------------------------------------
-- Saying what actually happened
-- ---------------------------------------------------------------------------
--
-- The dialog's geometry and the pixels KOReader painted have to come out of
-- the running process: the panel cannot be read back, and logger.info does
-- not reach any file on this device (the KOReader stdout log carries only
-- the patch's own lines).  So the numbers and the picture go to files of
-- their own, in /tmp, where telnet can pick them up.
network.GEOMLOG   = "/tmp/r7s_net_geom.log"
network.DIALOGPNG = "/tmp/r7s_net_dialog.png"

local function uptime_secs()
    local f = io.open(network.PROC .. "/uptime", "r")
    if not f then return 0 end
    local s = f:read("*a")
    f:close()
    return tonumber((s or ""):match("^([%d%.]+)")) or 0
end

-- One line into a file we can read back.  The uptime is the only clock on
-- this device that can be trusted (the wall clock drifts, AGENTS.md §0.2).
function network.log_line(msg)
    local f = io.open(network.GEOMLOG, "a")
    if not f then return end
    f:write(string.format("[up=%s] %s\n", tostring(uptime_secs()), tostring(msg)))
    f:close()
    logger.info(msg)
end

-- The geometry of the dialog: upstream's input dialog plus the virtual
-- keyboard did not draw correctly on this panel (2026-10-23), and we cannot
-- look at the panel from here.
local function log_dialog_geometry(dlg, tag)
    local ok, Device = pcall(require, "device")
    local Screen = ok and Device and Device.screen
    if not Screen then
        network.log_line(tag .. ": no screen")
        return
    end
    local kb_h = 0
    if dlg._input_widget then
        local ok2, d = pcall(function() return dlg._input_widget:getKeyboardDimen() end)
        if ok2 and d then kb_h = d.h or 0 end
    end
    local function fmt(d)
        if not d then return "?" end
        return string.format("%dx%d@%d,%d", d.w or 0, d.h or 0, d.x or 0, d.y or 0)
    end
    network.log_line(string.format("%s screen=%dx%d scale1=%d kb_h=%d frame=%s",
        tag, Screen:getWidth(), Screen:getHeight(), Screen:scaleBySize(1), kb_h,
        fmt(dlg.dialog_frame and dlg.dialog_frame.dimen)))
    for i, f in ipairs(dlg.input_fields or {}) do
        network.log_line(string.format("%s field%d=%s", tag, i, fmt(f.dimen)))
    end
end

-- Export what KOReader painted.  This is the *drawing side* truth: it says
-- whether the dialog was laid out correctly.  Whether the *panel* shows it
-- correctly is a different question, and only a human eye can answer that.
function network.dump_ui(path)
    path = path or network.DIALOGPNG
    local ok, err = pcall(function()
        require("ffi/loadlib")   -- ffi/png.lua dies without it, before the refresh
        local Screen = require("device").screen
        Screen.bb:writePNG(path)
    end)
    network.log_line(string.format("ui dump %s ok=%s %s", path, tostring(ok), tostring(err)))
    return ok
end

-- Open the "add network" dialog.
--
-- ⛔ It must NOT report success.  Upstream's NetworkItem:connect() reads the
--    return value of authenticateNetwork(): true means "connected", and
--    upstream then calls obtainIP(), marks the row as connected and shows
--    "Connected.".  A dialog that is merely *open* is not a connection --
--    reporting success there is exactly the "Connected." the user saw without
--    any password ever being asked for (2026-10-23).
function network.add_network()
    local UIManager = require("ui/uimanager")
    local MultiInputDialog = require("ui/widget/multiinputdialog")
    local dlg
    dlg = MultiInputDialog:new{
        title = _("Add network"),
        fields = {
            {
                description = _("Network name (SSID)"),
                text = "",
                hint = _("SSID"),
            },
            {
                description = _("Password (leave empty for open networks)"),
                text = "",
                hint = _("password"),
                text_type = "password",
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dlg)
                    end,
                },
                {
                    text = _("Connect"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dlg:getFields()
                        UIManager:close(dlg)
                        network.submit_add_network(fields[1], fields[2])
                    end,
                },
            },
        },
    }
    UIManager:show(dlg)
    log_dialog_geometry(dlg, "add-dialog")
    dlg:onShowKeyboard()
    -- Showing the keyboard changes its height, and upstream re-inits the
    -- whole dialog when it does (InputDialog.onKeyboardHeightChanged =
    -- InputDialog.reinit) => the geometry *after* the keyboard is the one
    -- that decides whether the input box ends up under the keyboard.
    UIManager:scheduleIn(1, function()
        log_dialog_geometry(dlg, "add-dialog+kb")
        UIManager:forceRePaint()
    end)
    -- The picture of what was painted, one tick later: the canvas is only up
    -- to date after the repaint above.
    UIManager:scheduleIn(2, function()
        network.dump_ui()
    end)
    return false, _("Enter the network name and the password.")
end

-- Hand the new network to the guard.  The guard owns the supplicant config
-- (invariant 2: the UI never touches the network stack).
function network.submit_add_network(ssid, password)
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")
    ssid = (ssid or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if ssid == "" then
        UIManager:show(InfoMessage:new{
            text = _("The network name must not be empty."),
            timeout = 4,
        })
        return false
    end
    local status, detail = network.intent_add_network(ssid, password or "")
    if status == "ok" then
        UIManager:show(InfoMessage:new{
            text = string.format(_("Connected to %s."), ssid),
            timeout = 3,
        })
        return true
    end
    UIManager:show(InfoMessage:new{
        text = detail or _("Could not add the network."),
        timeout = 5,
    })
    return false
end

-- Write one intent line atomically, then wait for the matching result.
-- Same protocol as network.intent(), but the password rides in its own
-- file (see network.PWDFILE) and the wait is longer: the guard has to
-- write the supplicant config, reload it and switch before it can answer.
function network.intent_add_network(ssid, password, timeout)
    if not network.guard_alive() then
        return nil, _("The network guard is not running. See /user/r7s_net_guard.log.")
    end
    local req = next_req_id()
    if not writefile(network.PWDFILE, password or "") then
        return nil, _("Cannot write the password file.")
    end
    local tmp = "/tmp/.r7s_net_intent.tmp"
    if not writefile(tmp, "add-network " .. req .. " " .. ssid .. "\n") then
        os.remove(network.PWDFILE)
        return nil, _("Cannot write the intent file.")
    end
    os.rename(tmp, network.INTENT)

    local deadline = os.time() + (timeout or network.ADD_TIMEOUT)
    while os.time() <= deadline do
        local res = readfile(network.RESULT)
        if res then
            local rid, status, detail = res:gsub("%s+$", ""):match("^(%d+)%s+(%a+)%s*(.*)")
            if rid and tonumber(rid) == req then
                os.remove(network.PWDFILE)
                return status, detail
            end
        end
        usleep(250000)
    end
    os.remove(network.PWDFILE)
    return nil, _("Timed out. The network guard did not answer.")
end

-- ---------------------------------------------------------------------------
-- NetworkMgr backend
-- ---------------------------------------------------------------------------

-- The network page.  This is upstream's own widget fed with our list: we
-- paint nothing ourselves, and every action it offers goes through
-- authenticateNetwork -> switch intent.
--
-- prepare_list: hide the "edit" affordance of the upstream list item.
--
-- Upstream's NetworkItem draws an "edit" button on every row whose
-- `info.password` is truthy, and that button opens an InputDialog with a
-- keyboard.  Two reasons make that entry have to go:
--   * saving a password is not ours to do -- the credentials live in the
--     device's supplicant configuration, not in KOReader's settings, so
--     saveNetwork is refused (see attach() below).  The dialog would collect
--     something that has nowhere to go.
--   * measured on the real device (2026-10-23) that dialog does not draw
--     correctly on this panel: the whole list page disappears, or the
--     dialog vanishes when the keyboard comes up and the keyboard then
--     swallows the taps.
--
-- "Tap the row to connect" needs `password` to be truthy (F30: "" is truthy,
-- so upstream takes the connect branch).  Upstream ties the "edit" button and
-- the connect branch to the same field, so the only way to have one without
-- the other is to hide it while the widget is being built and put it back
-- afterwards:
--   * while building: nil  => upstream draws no "edit" button;
--   * after building: ""   => onTapSelect still takes the connect branch.
-- The item keeps a reference to the very same table, so restoring the field
-- restores it for the item as well.
function network.prepare_list(nets)
    local saved = {}
    for _, e in ipairs(nets) do
        saved[e] = e.password
        e.password = nil
    end
    return function()
        for e, pw in pairs(saved) do
            e.password = pw
        end
    end
end

-- ---------------------------------------------------------------------------
-- Taking over the page: two upstream behaviours that are wrong on this device
-- ---------------------------------------------------------------------------
--
-- 1. Upstream's NetworkItem:connect() *starts* by tearing the current link
--    down:
--        local connected_item = self.setting_ui:getConnectedItem()
--        if connected_item then connected_item:disconnect() end
--    Our backend refuses the disconnect (the guard owns the link), but
--    upstream still clears the connected flag and flashes a "Disconnecting…"
--    toast -- and a *failed* switch would leave the network we are really on
--    marked as disconnected.  We build the page ourselves, so these two
--    methods are ours to define:
--      * getConnectedItem() -> nil: upstream never tears the link down;
--      * setConnectedItem(item): the row that was connected before loses the
--        flag and is repainted.
local function own_connected_item(page)
    page.getConnectedItem = function() return nil end
    page.setConnectedItem = function(self, item)
        local prev = self.connected_item
        self.connected_item = item
        if prev and prev ~= item then
            prev.info.connected = nil
            prev:refresh()
        end
    end
end

-- 2. The synthetic "add network" row must not go through upstream's
--    connect(): that would disconnect the current network, call obtainIP()
--    and show a full-screen "Connected." toast over the dialog.
--    Upstream calls the row's connect() as `self:connect()` -- an *instance*
--    lookup -- so replacing the instance field is enough, and no upstream
--    file is touched.
--
--    Finding the row: upstream's NetworkSetting builds
--    VerticalGroup -> ListView -> NetworkItem, and WidgetContainer keeps its
--    children as *array items* (self[1], self[2], ...), not in a `children`
--    field; ListView keeps its rows in `items`.  So the walk looks at both.
local function find_add_item(root)
    local seen = {}
    local function walk(w, depth)
        if type(w) ~= "table" or seen[w] or depth > 12 then return nil end
        seen[w] = true
        if type(w.info) == "table" and w.info.is_add then return w end
        for _, child in ipairs(w) do
            local hit = walk(child, depth + 1)
            if hit then return hit end
        end
        if type(w.items) == "table" then
            for _, row in ipairs(w.items) do
                local hit = walk(row, depth + 1)
                if hit then return hit end
            end
        end
        return nil
    end
    return walk(root, 0)
end

local function open_page()
    local UIManager = require("ui/uimanager")
    local InfoMessage = require("ui/widget/infomessage")
    local nets, err = network.list()
    if not nets then
        UIManager:show(InfoMessage:new{ text = err, timeout = 4 })
        return
    end
    if #nets == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No saved networks. Join one in the factory reader first."),
            timeout = 4,
        })
        return
    end
    -- Which network are we on?  Upstream only learns that after a successful
    -- connect *in this session*, so a page opened on a working link would
    -- show nothing connected -- and "is it connected?" is exactly what the
    -- user is asking when they open this page.
    local cur = network.status_cached().ssid
    if cur then
        for _, e in ipairs(nets) do
            if e.ssid == cur then e.connected = true end
        end
    end
    -- The synthetic "add network" row goes at the end of the list, not into
    -- network.list(): that list is the durable truth read from the
    -- supplicant config, and the patch's self-check compares it against the
    -- config file in both directions (a made-up entry would fail that).
    table.insert(nets, network.add_row())
    local restore = network.prepare_list(nets)
    local ok, page = pcall(function()
        return require("ui/widget/networksetting"):new{ network_list = nets }
    end)
    -- Restore even if the widget failed to build: a list whose password is
    -- nil would send the next tap into the "add network" dialog.
    restore()
    if not ok then
        UIManager:show(InfoMessage:new{ text = tostring(page), timeout = 4 })
        return
    end
    own_connected_item(page)
    local item = find_add_item(page)
    if item then
        item.connect = function()
            network.add_network()
        end
    else
        -- The row was not found: fall back to upstream's path.  The false
        -- positive is fixed, but upstream's toast will cover the dialog.
        network.log_line("add row not found -> falling back to upstream's connect path")
    end
    UIManager:show(page)
end
network.open_page = open_page

function network.attach(NetworkMgr)
    NetworkMgr.interface = network.IFACE
    NetworkMgr.getNetworkInterfaceName = function() return network.IFACE end
    NetworkMgr.isWifiOn    = function() return network.link_up() end
    NetworkMgr.isConnected = function() return network.is_connected() end
    -- Without this, upstream's isOnline() runs canResolveHostnames() -- i.e.
    -- it resolves dns.msckncsi.com -- and answers "offline" on every network
    -- this device has ever been on (see network.is_online() for the whole
    -- story).  Plugins that gate on it (the WeRead one does) then stall for
    -- the resolver timeout and declare "no network".
    NetworkMgr.isOnline     = function() return network.is_online() end
    NetworkMgr.getConfiguredNetworks = function() return network.list() end
    NetworkMgr.getNetworkList = function()
        -- Upstream iterates this with ipairs() and has no nil check, so a blind
        -- supplicant must yield an empty table here, not nil.
        return network.list() or {}
    end
    -- Upstream treats the value as an object (it reads .ssid), not a string.
    NetworkMgr.getCurrentNetwork = function()
        local ssid = network.status_cached().ssid
        if not ssid then return nil end
        return { ssid = ssid }
    end
    NetworkMgr.authenticateNetwork = function(_, info)
        if not info or not info.ssid then return false, _("No network selected.") end
        -- The synthetic "add network" row lands here (upstream sends every
        -- row with a truthy password down the connect branch).
        if info.is_add then
            return network.add_network()
        end
        return network.connect(info.ssid)
    end
    NetworkMgr.obtainIP = function() return network.obtain_lease() end
    NetworkMgr.releaseIP = function() end
    NetworkMgr.disconnectNetwork = function()
        -- Tearing the link down would cut the only command channel
        -- (AGENTS.md §0.1).  The guard owns the link; say so instead of lying.
        require("ui/uimanager"):show(require("ui/widget/infomessage"):new{
            text = _("The network is managed by the system guard; it cannot be disconnected here."),
            timeout = 4,
        })
        return false, _("Disconnecting is not supported on this device.")
    end
    NetworkMgr.turnOnWifi = function(_, cb, interactive)
        local ok, err = network.ensure_link()
        if ok then
            if cb then cb() end
            return true
        end
        if interactive then
            require("ui/uimanager"):show(require("ui/widget/infomessage"):new{
                text = err or _("Not connected."),
                timeout = 4,
            })
        end
        return false
    end
    NetworkMgr.turnOffWifi = function()
        -- Never actually take the link down: that is the only command channel
        -- on this device (AGENTS.md §0.1).  Report failure so no caller
        -- believes it happened -- and say why, because "nothing happened" with
        -- no explanation is the worst outcome.
        require("ui/uimanager"):show(require("ui/widget/infomessage"):new{
            text = _("The Wi-Fi link is managed by the system guard and cannot be turned off from here."),
            timeout = 4,
        })
        return false, _("Turning Wi-Fi off is not supported on this device.")
    end

    -- disableWifi() is the path every "turn the radio off" action funnels
    -- into (the stock Wi-Fi toggle, the dispatcher actions, the inactivity
    -- timer).  Refuse it here, once, rather than in each caller.
    NetworkMgr.disableWifi = function()
        require("ui/uimanager"):show(require("ui/widget/infomessage"):new{
            text = _("The Wi-Fi link is managed by the system guard and cannot be turned off from here."),
            timeout = 4,
        })
        return false
    end

    -- The "edit" affordance of the stock network widget writes the password
    -- into KOReader's own settings file, which is *not* where this device
    -- keeps it: the supplicant's configuration file is, and the guard switches
    -- networks by SSID using the credentials already stored there.  Accepting
    -- the edit and silently dropping it would be a lie; refusing it and
    -- saying so is the honest option.
    NetworkMgr.saveNetwork = function()
        require("ui/uimanager"):show(require("ui/widget/infomessage"):new{
            text = _("Network settings are managed by the system, not by KOReader."),
            timeout = 4,
        })
        return false
    end
    NetworkMgr.deleteNetwork = NetworkMgr.saveNetwork

    -- The upstream "Wi-Fi connection" entry is a *toggle*: tapping it while
    -- connected turns the radio off (manager.lua getWifiToggleMenuTable ->
    -- toggleWifiOff -> Device:turnOffWifi).  On this device that is the one
    -- action we must never perform, so the entry opens the connection page
    -- instead.  The entry itself stays visible on purpose: it is the way the
    -- user reaches connection management (spec §4.4.2).
    local function menu_table()
        return {
            text = _("Wi-Fi connection"),
            enabled_func = function() return true end,
            checked_func = function() return network.is_connected() end,
            callback = open_page,
            hold_callback = open_page,
        }
    end
    NetworkMgr.getWifiMenuTable = menu_table
    NetworkMgr.getWifiToggleMenuTable = menu_table

    -- The whole "Network" section of the settings menu.  Upstream builds it
    -- from a set of conditional entries; on this device three of them are
    -- wrong and one of them is dangerous:
    --   * network_powersave ("Disable Wi-Fi connection when inactive") would
    --     ask upstream to turn the radio off after a period of inactivity --
    --     that is a link teardown, i.e. the end of the only command channel;
    --   * network_before_wifi_action / network_after_wifi_action drive the
    --     same on/off machinery through the beforeWifiAction framework;
    --   * network_dismiss_scan is a scan-menu option (no scan menu here);
    --   * network_restore needs hasWifiRestore (off on this device).
    -- We therefore build the section ourselves: the connection page, the
    -- stock proxy settings, and the network info page (which shows our own
    -- truthful state, see Device:retrieveNetworkInfo).
    NetworkMgr.getMenuTable = function(self, common_settings)
        common_settings.network_wifi = menu_table()
        -- Upstream's own two entries, kept as they are.  They are called as
        -- methods (self), which is how upstream calls them.
        common_settings.network_proxy = self:getProxyMenuTable()
        common_settings.network_info = self:getInfoMenuTable()
    end
end

return network
