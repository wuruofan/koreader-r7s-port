-- r7s-chooser.lua -- R7s boot chooser UI (P0, offline, not yet deployed)
--
-- Purpose: show two buttons at power-on and let the user pick KOReader or the
-- factory reader. The wrapper (/opt/script/startqpe) launches KOReader with
-- --r7s-chooser; this module draws the box, waits for a tap, and then either
-- returns normally (KOReader continues into the book shelf) or exits the
-- process (the wrapper hands over to the factory).
--
-- Why the UI is Lua rather than a shell script:
--   fb0 is not the canvas on this machine. It reads back as all zeros while
--   Qtopia is on screen, and FBIOPAN_DISPLAY is accepted but never reaches the
--   panel, so the fbink route the old chooser.sh took cannot produce pixels.
--   KOReader already drives the panel correctly through framebuffer_ion and
--   DISP_EINK_UPDATE2, and its touch pipeline is the one that handles this
--   digitizer's constant TRACKING_ID. Reusing both here means the chooser has
--   no drawing or touch code of its own.
--
-- Contract with the wrapper:
--   return normally  -> continue into ReaderUI (user picked KOReader)
--   os.exit(0)       -> wrapper falls through to the factory (user picked the
--                       factory reader, or the 20 s timer expired)
--
-- Nothing here touches fb0, fbink, or /dev/input directly.
--
-- Install: this file is not wired into reader.lua yet. See
-- docs/06-<wechat-reading>/2026-10-19-<chooser-route>.md step P0.

local _ = require("gettext")

local chooser = {}

-- Tunables. The timeout is deliberately short: an unattended boot should land
-- in the factory rather than sit on a dialog nobody knows how to dismiss.
chooser.TIMEOUT = tonumber(os.getenv("R7S_CHOOSER_TIMEOUT") or "") or 20
chooser.WORKING  = "/user/r7s_ko_alive"
-- Written when the user actually got into the book shelf. The wrapper reads it
-- to decide whether this boot succeeded, and clears chooser_attempt when it
-- sees it. Without it the fuse would count every boot as a failure and disable
-- the chooser on the third one, including boots where the user is happy.
chooser.OK_MARK  = "/user/r7s_chooser_ok"
-- Which reader the user picked last time ("koreader" or "factory").
--
-- This is the "remember my last choice" feature, and it is deliberately a
-- *separate* file from the two markers above:
--   * r7s_chooser_on   = "the chooser exists"  (a switch, a yes/no)
--   * r7s_last_reader  = "what the user chose"  (a value, one of two)
-- Keeping them apart is what makes "ask every time" and "remember" the same
-- switch in two positions instead of two switches:
--   marker + no last_reader  -> show the dialog, then remember
--   marker + last_reader     -> skip the dialog, go straight to that reader
--   no marker                -> factory, as before
-- Deleting this one file is therefore the way to say "ask me again from now on".
chooser.LAST     = "/user/r7s_last_reader"
chooser.LAST_KOREADER = "koreader"
chooser.LAST_FACTORY  = "factory"

local function log(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then return end
    local f = io.open("/user/r7s_chooser.log", "a")
    if f then
        f:write(os.date("%H:%M:%S ") .. msg .. "\n")
        f:close()
    end
end
chooser.log = log

-- Stamp the heartbeat that the wrapper reads at boot to decide whether the
-- last run ended cleanly. Written before the dialog opens, so a crash inside
-- the dialog is still distinguishable from "user picked the factory".
local function stamp_heartbeat()
    local f = io.open(chooser.WORKING, "w")
    if f then f:write(os.date("%Y-%m-%d %H:%M:%S")); f:close() end
end

local function write_number(path, value)
    local f = io.open(path, "w")
    if f then f:write(tostring(value)); f:close() end
end

-- Read the remembered choice. Returns "koreader", "factory", or nil.
--
-- The file is written by us, so it should hold exactly one of the two words.
-- But a half-written file (power cut mid-write) or a hand-edited one could hold
-- anything, and treating garbage as a valid choice would silently boot into the
-- wrong reader. So anything that is not one of the two known words is treated
-- as "no memory" -- the user then gets the dialog, which is the safe default.
local function read_last_choice()
    local f = io.open(chooser.LAST, "r")
    if not f then return nil end
    local v = f:read("*l")
    f:close()
    if v == chooser.LAST_KOREADER or v == chooser.LAST_FACTORY then
        return v
    end
    return nil
end
chooser.read_last_choice = read_last_choice

-- Remember the choice. Returns true when it was written.
local function write_last_choice(what)
    if what ~= chooser.LAST_KOREADER and what ~= chooser.LAST_FACTORY then
        return false
    end
    local f = io.open(chooser.LAST, "w")
    if not f then return false end
    f:write(what)
    f:close()
    return true
end
chooser.write_last_choice = write_last_choice

local function mark_ok()
    local f = io.open(chooser.OK_MARK, "w")
    if f then f:write(os.date("%Y-%m-%d %H:%M:%S")); f:close() end

    -- The wrapper's two counter cleanups sit *after* `koreader-launch.sh`, and
    -- on this path that call never returns: choosing KOReader falls through to
    -- ReaderUI and runs until the user exits the app. So `chooser_attempt` and
    -- `r7s_ko_reboot_count` would only ever be cleared on a factory/timeout
    -- boot -- exactly the boots where the chooser did not work.
    --
    -- Left alone, the wrapper's "3 consecutive failures" fuse degenerates into
    -- "any failure after 3 successful boots": attempts keep climbing on every
    -- good boot, so the first timeout trips it and the marker gets deleted.
    -- Reset both here, at the one moment we know the chooser actually worked.
    write_number("/user/chooser_attempt", 0)
    write_number("/user/r7s_ko_reboot_count", 0)
end

-- A factory pick is ALSO a working chooser, and it must be marked as such.
--
-- Why this is a separate function and not just "call mark_ok() there too":
-- the ok marker is what the wrapper reads to decide "this boot succeeded".
-- If a factory pick did not write it, the wrapper would count the attempt as
-- a failure -- and after three factory picks (a perfectly normal way to use
-- the device) the fuse would delete the marker and the chooser would vanish.
-- That is the "3 successful factory boots and then one timeout" degeneration
-- the counter comment above describes, just with the roles swapped.
local function mark_asked()
    local f = io.open(chooser.OK_MARK, "w")
    if f then f:write(os.date("%Y-%m-%d %H:%M:%S")); f:close() end
    write_number("/user/chooser_attempt", 0)
end

-- Show the dialog and block until the user picks, or TIMEOUT expires.
-- Returns "koreader" or "factory".
function chooser.show(Device)
    stamp_heartbeat()

    local UIManager = require("ui/uimanager")
    local Button    = require("ui/widget/button")
    local Screen    = Device.screen
    local w, h      = Screen:getWidth(), Screen:getHeight()

    log("chooser: show %dx%d timeout=%d", w, h, chooser.TIMEOUT)

    -- Centre origin keeps the geometry readable regardless of the current
    -- blitbuffer rotation: we position in logical coordinates and let the
    -- driver turn the pixels.
    local dialog_w = math.floor(w * 0.82)
    local dialog_h = math.floor(h * 0.44)
    local x0 = math.floor((w - dialog_w) / 2)
    -- Leave the lower third alone: a tap anywhere in the dialog is a choice,
    -- and the older two-tap-zones layout made a misfire land in one of them.
    local y0 = math.floor((h - dialog_h) / 2)

    local btn_h  = math.floor(dialog_h / 5)
    local gap    = math.floor(dialog_h / 12)
    local btn_w  = math.floor((dialog_w - gap * 3) / 2)
    local label_y = y0 + math.floor(dialog_h / 5)
    local top_y   = y0 + math.floor(dialog_h / 3)
    local bot_y   = top_y + btn_h + math.floor(dialog_h / 8)

    local choice = nil
    local timedout = false
    local buttons = {}
    local root   -- declared here because finish() closes it; built further down

    -- The timeout callback, declared up here because finish() has to cancel it.
    --
    -- ⚠️ `UIManager:scheduleIn()` returns **nothing** (uimanager.lua:333) and
    --    `UIManager:unschedule()` matches on the action function itself
    --    (uimanager.lua:443) -- so the *function* has to be kept, never the
    --    return value.  `unschedule(nil)` trips `assert(action ~= nil)`
    --    (uimanager.lua:451), and that is exactly how the chooser killed
    --    KOReader on the device (2026-11-13): the dialog worked, the tap was
    --    registered, and then the chooser died on the way out.
    local timeout_fn = nil

    local function finish(what)
        if choice then return end -- first tap wins
        choice = what
        log("chooser: chose %s", what)
        -- ⚠️ Cancel the pending timeout **before** closing the dialog.
        --    `runOnce()` is this build's real main loop: it keeps running
        --    while there is a scheduled task, so a timeout left in the queue
        --    means the user stares at a blank panel until it fires -- the
        --    device did exactly that (white screen for the full 20 s).
        if timeout_fn then UIManager:unschedule(timeout_fn) end
        if root then UIManager:close(root) end
    end

    buttons[#buttons + 1] = Button:new{
        text = _("KOReader"),
        x = x0 + gap,
        y = top_y,
        width = btn_w,
        height = btn_h,
        show_sepia_pagination = false,
        text_font_bold = true,
        text_font_size = 22,
        callback = function() finish("koreader") end,
    }
    buttons[#buttons + 1] = Button:new{
        text = _("Factory reader"),
        x = x0 + gap * 2 + btn_w,
        y = top_y,
        width = btn_w,
        height = btn_h,
        show_sepia_pagination = false,
        text_font_bold = true,
        text_font_size = 22,
        callback = function() finish("factory") end,
    }

    -- The hint line sits under the second button row. It is informational
    -- only; the timer below is what actually enforces the default.
    local hint = Button:new{
        text = string.format(_("No choice -> factory in %d s"), chooser.TIMEOUT),
        x = x0 + gap,
        y = bot_y + math.floor(dialog_h / 6),
        width = dialog_w - gap * 2,
        height = math.floor(dialog_h / 10),
        is_borderless = true,
        is_borderless_true = true,
        text_font_size = 14,
        callback = function() finish("factory") end,
    }

    -- A root that clears the panel and paints every child at its own x/y.
    --
    -- This build ships no base `ui/widget/container.lua` (only the container/
    -- directory), WidgetContainer:paintTo forwards to self[1] alone, and there
    -- is no addWidget anywhere. So neither available container can hold several
    -- absolutely positioned widgets; six lines here beat depending on a module
    -- that is not on the device. The geometry below is unchanged.
    local WidgetContainer = require("ui/widget/container/widgetcontainer")
    local Blitbuffer = require("ffi/blitbuffer")  -- already loaded by reader.lua
    local Geom = require("ui/geometry")
    local Root = WidgetContainer:extend{}
    function Root:paintTo(bb, x, y)
        bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_WHITE)
        for _, child in ipairs(self) do
            child:paintTo(bb, x + (child.x or 0), y + (child.y or 0))
        end
    end
    root = Root:new{dimen = Geom:new{x = 0, y = 0, w = w, h = h}}
    for _, b in ipairs(buttons) do root[#root + 1] = b end
    root[#root + 1] = hint

    -- Modal wait. `runOnce` is this build's native "block until the widget is
    -- closed" primitive -- reader.lua uses it for its own ConfirmBoxes -- and
    -- it replaces the earlier runTasks/repaint poll: neither of those methods
    -- exists in this UIManager (checked on the device: only _repaint/_refresh),
    -- so that loop could never have run here. The ticking countdown is gone for
    -- the same reason -- Button has no updateText in this build, and a number
    -- that never ticks is worse than a sentence that stays true.
    UIManager:show(root)
    timeout_fn = function()
        if not choice then
            choice = "factory"
            timedout = true
            log("chooser: timed out -> factory")
        end
        if root then UIManager:close(root) end
    end
    -- ⚠️ Pass the **function**, not the return value of scheduleIn: the
    --    latter is nil (uimanager.lua:333 has no return).
    UIManager:scheduleIn(chooser.TIMEOUT, timeout_fn)
    UIManager:runOnce()
    -- By now the task is gone -- it either fired (timeout) or finish()
    -- cancelled it (the user tapped).  Unscheduling a missing action is a
    -- no-op, but it keeps the queue clean if the dialog was closed some
    -- other way.
    UIManager:unschedule(timeout_fn)

    if not choice then choice = "factory" end
    -- A timeout is not a preference. The caller uses this flag to decide
    -- whether to record the choice; see chooser.run.
    return choice, timedout
end

-- Entry point called from reader.lua (or from the userpatch that wraps it).
--   choice == "factory" -> os.exit(0) so the wrapper starts the factory.
--   otherwise            -> return, and the caller continues into ReaderUI.
--
-- Both real outcomes are remembered, so the next boot can skip the dialog:
--   picked factory -> remember "factory"  (next boot goes to the factory)
--   picked koreader -> remember "koreader" (next boot goes straight to KOReader)
--
-- The one thing that is NOT remembered is a timeout, and that is deliberate:
-- a timeout means nobody was there to choose, so there is no preference to
-- record. Remembering it would make the next unattended boot inherit a
-- decision that was never made -- and, worse, would let a single ignored
-- dialog permanently pin every later boot to the factory.
function chooser.run(Device)
    local ok, res, timedout = pcall(chooser.show, Device)
    if not ok then
        -- Any failure inside the dialog must favour the factory: the wrapper
        -- has no way to tell "chooser crashed" from "user picked factory", and
        -- returning normally here would silently drop the user into KOReader
        -- on a boot where the chooser never actually worked.
        log("chooser: ERROR %s", tostring(res))
        os.exit(0)
    end
    if res == "factory" then
        log("chooser: exiting for factory")
        -- Only a real tap is remembered. A timeout means nobody chose, so
        -- there is no preference to keep -- and recording it would make the
        -- next unattended boot inherit a decision that was never made.
        if not timedout then
            write_last_choice(chooser.LAST_FACTORY)
            -- A deliberate factory pick is a working chooser, so it clears
            -- the attempt counter. Otherwise three factory picks in a row
            -- would trip the fuse and delete the marker.
            mark_asked()
            log("chooser: remembered factory")
        end
        os.exit(0)
    end
    mark_ok()
    write_last_choice(chooser.LAST_KOREADER)
    log("chooser: continuing into koreader (remembered)")
    return "koreader"
end

-- Does the dialog need to be shown at all this boot?
--
-- The wrapper decides this before it even starts KOReader: when a remembered
-- choice exists, it goes straight to that reader and never calls the chooser
-- at all. So this function exists for the case where the wrapper did start
-- KOReader with --r7s-chooser but a choice has since been recorded -- it
-- keeps the two sides consistent instead of showing a dialog whose answer is
-- already known.
function chooser.should_ask()
    return read_last_choice() == nil
end

return chooser
