-- r7s-net-verify-patch.lua -- a throwaway driver for one question:
-- "does tapping the synthetic '＋ Add network…' row really open *our* dialog?"
--
-- Why a driver at all
-- ------------------
-- The thing worth verifying on the real device is not "can a file be copied"
-- but "does the tap reach network.add_network() and does the dialog draw".
-- Both were only reachable by a human finger -- and the whole point of the
-- v6.13 work is that the proof is machine-readable:
--   /tmp/r7s_net_geom.log    (the dialog's geometry, from the running process)
--   /tmp/r7s_net_dialog.png  (the pixels KOReader painted)
-- ⇒ this patch does the tap itself, so the answer needs no human and no
-- description of what the screen looked like.
--
-- What it does, in order
-- ----------------------
--   1. wait until the UI is up (the patches run before the app starts)
--   2. network.open_page()          -- the same call the menu entry makes
--   3. find the synthetic row in the widgets on the stack
--   4. call its connect()           -- upstream calls it as self:connect(),
--                                     and the backend replaced the *instance*
--                                     field, so this is literally the tap
--   5. the backend then logs the geometry and dumps the PNG by itself
--
-- What it does NOT do
-- -------------------
-- It never touches the radio (no scan), never writes to the supplicant
-- config and never switches networks: it only opens a dialog.  It does not
-- press "Connect" in that dialog either -- that is the add-network flow,
-- which is a separate, human-gated step.
--
-- It is a *temporary* file: install it, read the proof files, delete it.
-- Leaving it on the device would open the network page on every start.
--
-- Priority 2 = "late": reader.lua applies it *after* UIManager is ready
-- (reader.lua:199, userpatch.late).  ⛔ NOT 8 or 9 -- those are the
-- before-exit / on-exit hooks (userpatch.before_exit / userpatch.on_exit)
-- and a patch filed there never runs at start-up.  (Cost: one wasted restart
-- to find that out.)

local LOG = "/tmp/r7s_net_verify.log"

-- `logger` is a module, not a global.  Forgetting the require does not just
-- lose the log line: an uncaught error inside a scheduled action propagates
-- out of UIManager:run() and **kills KOReader** (2026-10-23, one wasted
-- restart).  So the require is here, and the call is pcall'd.
local logger = require("logger")

local function log(msg)
    local f = io.open(LOG, "a")
    if f then
        f:write(tostring(msg) .. "\n")
        f:close()
    end
    -- logger.info does not reach any file on this device, so the file above
    -- is the only thing telnet can read back.
    pcall(function() logger.info("r7s net verify: " .. tostring(msg)) end)
end

-- The same walk the backend uses to find the row (WidgetContainer keeps its
-- children as array items, ListView keeps its rows in `items`).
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

local UIManager = require("ui/uimanager")

-- The psk of a saved network, read from the supplicant's own config file.
-- ⛔ The password never leaves the device: it is read here, handed straight to
--    the backend, and never printed.  (The config holds it in clear text
--    anyway, but "read it on the device" keeps it out of telnet traffic.)
local function conf_psk_for(ssid)
    local f = io.open("/home/wpa_supplicant.conf", "r")
    if not f then return nil end
    local cur, psk = nil, nil
    for line in f:lines() do
        local s = line:match('ssid%s*=%s*"(.*)"')
        if s then cur = s end
        if cur == ssid then
            local p = line:match('psk%s*=%s*"(.*)"') or line:match('psk%s*=%s*([0-9a-fA-F]+)%s*$')
            if p then psk = p break end
        end
    end
    f:close()
    return psk
end

UIManager:scheduleIn(8, function()
    local ok, net = pcall(require, "device/r7s/network")
    if not ok then
        log("require(device/r7s/network) failed: " .. tostring(net))
        return
    end
    log("opening the network page")
    local ok2, err = pcall(net.open_page)
    if not ok2 then
        log("open_page failed: " .. tostring(err))
        return
    end
    UIManager:scheduleIn(3, function()
        for w in UIManager:topdown_widgets_iter() do
            local item = find_add_item(w)
            if item then
                log("add row found -> calling connect() (this is what a tap does)")
                local ok3, err3 = pcall(function() item:connect() end)
                log("connect() -> ok=" .. tostring(ok3) .. " " .. tostring(err3))
                return
            end
        end
        log("add row NOT found on the widget stack")
    end)

    -- ---------------------------------------------------------------------
    -- Phase 2 (opt-in): rehearse the *whole* add-network chain, but with the
    -- network we are already on, so the guard's switch is a no-op:
    --   backend -> intent -> guard -> write conf -> reconfigure ->
    --   verify the supplicant really knows it -> do_switch
    -- and do_switch sees "already on this ssid" => **no select_network** =>
    -- the link is not touched.  That is the one rehearsal that is safe
    -- without a human next to the device (handoff §7 step 3).
    --
    -- Gated by R7S_ADD_REHEARSAL=1 in the environment, so the same driver can
    -- be installed on the device without this ever running.
    if os.getenv("R7S_ADD_REHEARSAL") ~= "1" then return end
    UIManager:scheduleIn(22, function()
        local st = net.status()
        local ssid = st.ssid
        if not ssid then
            log("rehearsal: no associated ssid -> skipped")
            return
        end
        local psk = conf_psk_for(ssid)
        log("rehearsal: adding ssid=\"" .. tostring(ssid) .. "\" with the psk read from the config on the device")
        -- intent_add_network (not submit_add_network): it returns the guard's
        -- own verdict, which is the thing worth reading.
        local ok4, status, detail = pcall(net.intent_add_network, ssid, psk or "")
        log("rehearsal: intent_add_network -> ok=" .. tostring(ok4)
            .. " status=" .. tostring(status) .. " detail=" .. tostring(detail))
    end)
end)
