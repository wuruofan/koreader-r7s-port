--[[-- Gravity rotation for the Guowen R7s: read the bma250 accelerometer over
     sysfs and turn the screen to match the pose the device is in.

WHY THIS FILE EXISTS AT ALL
---------------------------
The board does carry a Bosch bma250 (i2c 0-0018, kernel module "bma250",
registered as a *virtual* input device: input5). KOReader's generic device
layer has a whole GSensor skeleton (hasGSensor / isGSensorLocked /
toggleGSensor / lockGSensor plus the "input_ignore_gsensor" and
"input_lock_gsensor" settings), and upstream Kindle even ships a HAL that
turns the accelerometer into EV_MSC:MSC_GYRO events -- but on this board
that path can never fire: the driver reports EV_ABS X/Y/Z only, never
EV_MSC (uevent EV=9 == EV_SYN|EV_ABS), and the generic layer has no code
that reads an accelerometer itself. So the framework is there and the
sensor is there, but nothing connects them.

We connect them the boring way: poll one sysfs attribute, work out the
pose, and hand the result to upstream's own gyro handler. No evdev node
is opened (the port only opens event0/2/3, so enabling the accelerometer
cannot inject phantom touches into KOReader's input pipeline), no daemon
is spawned, and the boot chain is not touched.

WHAT THE DRIVER GIVES US (measured on the device, 2026-11-09)
----------------------------------------------------------------
  /sys/class/input/input5/value        "x y z", refreshed every ~209 ms
                                         (the driver's "delay" attribute)
                                         while "enable" is 1.
  /sys/class/input/input5/enable        writable; 1 = the sensor reports.
  /sys/class/input/input5/orientation   the driver's own 8-valued
                                         orientation. It does update while
                                         the sensor is enabled, but its
                                         numbering is NOT KOReader's mode
                                         numbering (the vendor table maps
                                         orientation=4 to "rotateScreen1(3)"
                                         while that pose is KOReader mode 2)
                                         => we read it for diagnostics only,
                                         never for the decision.

  Two traps measured the hard way:
    * "value" and "orientation" FREEZE at their last reading when the
      sensor is disabled -- they do NOT go back to 0. So "value == 0" is
      NOT a way to detect a dead sensor; only our own "enable" state is.
    * The sensor is off by default because our boot wrapper replaced the
      vendor startqpe, which was the thing that called
      gsensor_enable.sh. We enable it ourselves and we write it back to 0
      when we are done.

THE CONSTANTS BELOW COME FROM A MEASUREMENT, NOT FROM A GUESS
--------------------------------------------------------------
See docs/plans/2026-11-09-gravity-rotation-plan.md 3.2/3.3 for the raw
readings and how they were derived (a human held the device in four
poses while we sampled). Every one of the four readings was fed back
through M.classify() and matched what the panel and the human eye said:

  A  portrait, text up      (-219,   3, -117)  -> mode 0  (panel upright)
  C  portrait, upside down  ( 237,   0,  -85)  -> mode 2
  P-L landscape, top at left(  36, -247,  -53)  -> mode 3
  D  flat on the desk       (   0,  -9, -250)  -> no rotation

NOTE ON TILT: the person reading the device held it at a ~28 degree
reading angle, i.e. the gravity vector was NOT along the long edge. That
is why the classifier projects gravity onto the panel plane and looks at
the in-plane angle instead of thresholding the normalised components: the
latter would have failed to recognise "portrait" on a tilted device.

THE 2026-12-01 REVISION: THE STANDARD RULE
---------------------------------------
The first version classified a pose in two steps: "portrait or landscape"
(a 45 degree boundary on the in-plane angle) and then "which end is
lower" (the sign of the long-axis component), with a TRUST BAND that let
the sign decide only while the device stood up. That band was our own
invention -- neither Android nor KOReader has anything like it -- and on
the real device it made the screen flip in the middle of reading
(2026-12-01 22:09:58).

So this file now implements the rule that both of them use:

  * THE CONTENT'S "UP" IS THE DEVICE'S HIGHER END. Gravity points at the
    lower end, so the direction of the higher end is the direction the
    text has to point. (Android's accelerometer-only rotation; KOReader's
    own Kindle HAL does the same thing through MSC_GYRO.)

  * ONE CONTINUOUS ANGLE, NOT TWO AXES. The gravity is projected into the
    panel plane and its angle there is taken. That single number covers
    portrait, landscape, upside down and every tilt in between -- there is
    no "family" and no sign that can disagree with the other one.

  * A +/-30 DEGREE DEAD ZONE. The angle is quantised to the four
    orientations; if it lands in the gap between two of them, the screen
    keeps the direction it has. That is what stops the screen from
    flickering while the device is held at an angle.

  * FLAT MEANS "DO NOT TOUCH IT". If the gravity is mostly along the panel
    normal there is no "higher end" to speak of, so nothing moves. The
    threshold is Android's: X*X + Y*Y < Z*Z/4.

The calibration below is the measured one (2026-11-09, human in the loop),
and every reading a human has ever judged on this device still gives the
same answer -- gsensor-classify-test.lua replays all of them offline.

Full spec: docs/plans/2026-11-30-auto-rotation-spec.md
--]]

local logger = require("logger")

local M = {}

--- Measured on the device (2026-11-09, human in the loop). Do not guess
--- these: they are the whole point of the exercise.
---
---   normal -- the axis perpendicular to the panel (z)
---   long   -- the axis along the panel's long edge (x)
---   short  -- the axis along the panel's short edge (y)
---
--- The frame is the sensor's own frame: +x and +y are the positive sensor
--- axes. The calibration (the four readings in the header, judged by a
--- human) pins the rotation down completely:
---
---   mode 0 (the content upright) => the device's HIGHER end points +x
---   mode 3                       => the device's higher end points +y
---
--- and therefore mode 1 => -y, mode 2 => -x.
M.AXES = {
    normal     = "z",
    long       = "x",
    short      = "y",
}

-- The gravity inside the panel plane vs. the total: how "flat" the device
-- is. 0 = the panel is perpendicular to gravity (the device stands up),
-- 1 = it lies flat.
--
-- FLAT_LIMIT is Android's own threshold, X*X + Y*Y < Z*Z/4, which is the
-- same thing as "the in-plane part of the gravity is less than half of the
-- total": sqrt(1/5) = 0.44721. Below it the device is flat: there is no
-- "higher end" and the screen must not move.
local FLAT_LIMIT = 0.44721

-- The dead zone: the angle is quantised to the four orientations, and a
-- pose that is further than this from the nearest one keeps the direction
-- the screen already has. Android uses the same 30 degrees.
local DEADZONE_DEG = 30

local STABLE_N      = 3      -- consecutive identical verdicts before we turn
local MIN_SWITCH_CS = 150   -- >= 1.5 s between two turns
local COOLDOWN_CS   = 100   -- >= 1 s of quiet after a turn
local POLL_SEC      = 0.2    -- sensor refreshes every ~209 ms
local MIN_MAG       = 60     -- below this the sample is garbage (1 g ~= 250)

-- How long we wait for the screen to actually reach the mode we asked for,
-- and how many times we may re-ask.
--
-- Why (2026-11-10, real device): turning the screen is an **event**, and the
-- event only rotates the screen if some widget in the window stack handles
-- "SetRotationMode". With `UIManager:sendEvent` the topmost widget gets it
-- first and may swallow it (a dialog, a menu or a toast returns true and
-- stops the propagation) => the screen stays where it was => our old code
-- assumed "emitted == rotated" and re-emitted every 1.5 s => the panel
-- flashed over and over (2026-11-10 15:10:08/10/11/13, four turns in five
-- seconds). So we now
--   * broadcast the event instead of sending it (the same thing the upstream
--     "Rotation" menu does, screen_rotation_menu_table.lua:18), and
--   * remember what we asked for, verify that it landed, and re-ask a
--     bounded number of times instead of spinning forever.
local PENDING_TIMEOUT_CS = 400  -- 4 s: after this we consider it lost
local MAX_RETRY          = 2    -- ... and we re-ask at most this often

-- How long we wait for a widget that could actually act on the rotation
-- before we stop believing our own probe (see rotation_handler() below).
local HANDLER_WAIT_CS = 3000    -- 30 s

local LOG_FILE = "/tmp/r7s_gsensor.log"
local DEBUG = os.getenv("R7S_GSENSOR_DEBUG") == "1"

local st = {
    device = nil,
    uimgr = nil,
    dir = nil,
    running = false,
    enabled = false,
    candidate = nil,     -- verdict we are collecting evidence for
    count = 0,
    last_switch_cs = nil,
    cooldown_until_cs = nil,
    pending = nil,       -- { mode = <asked>, cs = <when> } not landed yet
    retry = 0,           -- how many times we re-asked for st.pending
    suppressed = nil,    -- a verdict we gave up on: do not ask for it again
    waiting_since_cs = nil, -- since when we have been waiting for a handler
}

-- ---------------------------------------------------------------- helpers

local function log(fmt, ...)
    local msg = string.format(fmt, ...)
    pcall(function()
        local f = io.open(LOG_FILE, "a")
        if f then
            f:write(os.date("%H:%M:%S"), " ", msg, "\n")
            f:close()
        end
    end)
    logger.info("r7s gsensor:", msg)
end

--- Centiseconds since boot, from /proc/uptime (CLOCK_BOOTTIME).
--- We need sub-second resolution (the debounce window is 1.5 s) and a
--- monotonic source (the wall clock has been set forward before, see
--- SPEC 10.3), so /proc/uptime it is. The port's r7s_uptime() only
--- returns whole seconds, which is not enough here.
---
--- Test seam: M.set_clock(fn) replaces the source. That is what lets the
--- tick test run on a laptop (no /proc/uptime there) with a virtual clock.
local clock_cs = nil

local function now_cs()
    if clock_cs then return clock_cs() end
    local f = io.open("/proc/uptime", "r")
    if not f then return nil end
    local s = f:read("*all")
    f:close()
    local a, b = s:match("^(%d+)%.(%d+)")
    if not a then return nil end
    return tonumber(a) * 100 + tonumber(b)
end

--- Replace the clock (centiseconds, monotonic). @param fn function|nil
function M.set_clock(fn)
    clock_cs = fn
end

--- Find the bma250 sysfs directory. The input number is not hardcoded:
--- the driver registers a virtual device and the numbering depends on the
--- probe order, so we look it up by name (once, then cache it).
---
--- `R7S_GSENSOR_DIR` overrides the lookup. That is the seam the tick test
--- uses (it needs a *known* reading, and a real device is not holding still),
--- and it is the first thing to try when the sensor misbehaves on a device
--- whose input numbering differs. The directory must have the same layout as
--- the sysfs one: value / enable / orientation.
local function find_dir()
    local forced = os.getenv("R7S_GSENSOR_DIR")
    if forced and forced ~= "" then return forced end
    for i = 0, 20 do
        local p = "/sys/class/input/input" .. i .. "/name"
        local f = io.open(p, "r")
        if f then
            local n = f:read("*all") or ""
            f:close()
            if n:find("bma250", 1, true) then
                return "/sys/class/input/input" .. i
            end
        end
    end
    return nil
end

local function read_enable(dir)
    local f = io.open(dir .. "/enable", "r")
    if not f then return nil end
    local v = tonumber((f:read("*all") or ""):match("%d+"))
    f:close()
    return v
end

local function write_enable(dir, on)
    local path = dir .. "/enable"
    local ok = pcall(function()
        local f = io.open(path, "w")
        if not f then error("open " .. path .. " failed") end
        f:write(on and "1\n" or "0\n")
        f:close()
    end)
    if not ok then
        -- Fallback for the case where io.open on a sysfs attribute is
        -- refused. This is the ONLY place we shell out.
        os.execute("echo " .. (on and "1" or "0") .. " > " .. path)
    end
    return read_enable(dir) == (on and 1 or 0)
end

local function read_value(dir)
    local f = io.open(dir .. "/value", "r")
    if not f then return nil end
    local s = f:read("*all")
    f:close()
    local x, y, z = s:match("(%-?%d+)%s+(%-?%d+)%s+(%-?%d+)")
    if not x then return nil end
    return tonumber(x), tonumber(y), tonumber(z)
end

local function read_orientation(dir)
    local f = io.open(dir .. "/orientation", "r")
    if not f then return nil end
    local v = tonumber((f:read("*all") or ""):match("%-?%d+"))
    f:close()
    return v
end

local function axes_ok()
    local a = M.AXES
    local function axis(v) return v == "x" or v == "y" or v == "z" end
    return axis(a.normal) and axis(a.long) and axis(a.short)
        and a.long ~= a.short and a.long ~= a.normal and a.short ~= a.normal
end

-- ------------------------------------------------------------- classifier

--- Work out which way the screen should be, from the raw axes.
--- Pure function (no I/O, no state) so it can be replayed offline.
---
--- THE RULE (see the header): the content's "up" is the device's HIGHER
--- end. The gravity points at the lower end, so:
---
---   1. project the gravity into the panel plane (long axis, short axis)
---   2. take its angle there  -> the direction of the LOWER end
---   3. the higher end is the opposite direction
---   4. the screen has to be rotated so that the content's up points at
---      the higher end; that rotation, in degrees clockwise, is `dev`
---   5. quantise `dev` to the four orientations; a pose that lands in
---      the gap between two of them keeps the direction the screen has
---
--- @param x,y,z number raw axis values
--- @return mode number|nil 0..3 (KOReader rotation modes) or nil
---         (nil = no verdict: the device is flat, or the pose is in the
---          dead zone -> keep the direction the screen has)
--- @return dev number the rotation the screen would need, in degrees
--- @return plane number gravity fraction inside the panel plane
--- @return flat number gravity fraction along the panel normal
function M.classify(x, y, z)
    local mag = math.sqrt(x * x + y * y + z * z)
    if mag < MIN_MAG then return nil, 0, 0, 0 end
    local gl = (M.AXES.long == "x") and x or y
    local gs = (M.AXES.short == "x") and x or y
    local gn = (M.AXES.normal == "x") and x or ((M.AXES.normal == "y") and y or z)
    local plane = math.sqrt(gl * gl + gs * gs) / mag
    local flat = math.abs(gn) / mag        -- 0 = standing up, 1 = lying flat

    -- Flat (or nearly): there is no "higher end" to speak of -> the
    -- screen keeps the direction it has.
    if plane < FLAT_LIMIT then return nil, 0, plane, flat end

    -- The direction of the LOWER end, in the (long, short) frame ...
    local ang = math.deg(math.atan2(gs, gl))
    -- ... so the higher end is the opposite one.
    local up = (ang + 180) % 360
    -- The rotation the screen needs, clockwise. Mode 0 wants the content's
    -- up along +x, mode 3 along +y, mode 1 along -y, mode 2 along -x
    -- (that is the calibration in M.AXES).
    local dev = (360 - up) % 360

    -- Quantise, with the dead zone in the gaps.
    -- (The epsilon keeps a pose exactly on the 30 degree boundary inside
    -- the window -- the rounding above is not exact in binary floating
    -- point.)
    local nearest = math.floor(dev / 90 + 0.5)
    if math.abs(dev - nearest * 90) > DEADZONE_DEG + 1e-6 then
        return nil, dev, plane, flat
    end
    return nearest % 4, dev, plane, flat
end

-- --------------------------------------------------------------- runtime

--- Is the accelerometer there at all?
function M.available()
    return find_dir() ~= nil
end

--- How long we wait for a widget that could act on the rotation before we
--- stop believing our own probe and ask anyway (see the gate in tick()).
--- Exposed as a seam: the tick test has to cover both the "wait" and the
--- "our probe is wrong" paths, and they need different thresholds.
--- @param cs number|nil timeout in centiseconds (nil = 30 s)
function M.set_handler_wait_cs(cs)
    HANDLER_WAIT_CS = cs or 3000
end

--- Should we not turn the screen right now?
--- The flags below are the port's own; note that r7s_power_press_time is
--- deliberately NOT in the list: it is set on every press and never
--- cleared, so gating on it would disable the feature for the rest of
--- the session.
local function blocked(device)
    if not device then return true end
    if device.r7s_screen_off then return true end       -- locked
    if device.r7s_lock then return true end             -- lock widget on the stack
    if device.r7s_shutdown then return true end         -- "shutting down" screen up
    if device.r7s_power_committed then return true end  -- shutdown committed
    if device.r7s_power_long then return true end       -- long-press window
    -- The upstream screensaver temporarily turns the screen to portrait
    -- and remembers the old direction in Device.orig_rotation_mode.
    if device.orig_rotation_mode ~= nil then return true end
    return false
end

--- Can this widget act on a rotation event?
---
--- The window stack holds the top-level widgets: the FileManager, a Menu,
--- an InputDialog -- all of which implement `onSetRotationMode` themselves.
---
--- **The reader is different**: the stack holds the **ReaderUI**, and the
--- widget that implements `onSetRotationMode` (the ReaderView) is one of
--- its **children** -- upstream's `readerui.lua` does
--- `table.insert(self, module)` in `registerModule()`, i.e. the reader's
--- modules ARE the widget's own array elements.
---
--- 2026-11-30, real device: the probe only looked at the widget itself,
--- so **in a book it found nobody** => the module waited for a handler
--- that it would never "find" (30 s) => during that whole time the screen
--- did not follow the device, however the device was turned. The user
--- only got out of it by putting the device flat on the desk and picking
--- it up again (that is when the "ask anyway" fallback fired).
---
--- => look one level into the widget's own children as well.
local function widget_can_rotate(widget)
    if type(widget) ~= "table" then return false end
    if type(widget.onSetRotationMode) == "function" then return true end
    for _, child in ipairs(widget) do
        if type(child) == "table" and type(child.onSetRotationMode) == "function" then
            return true
        end
    end
    return false
end

--- Is there a widget on the window stack that could act on a
--- "SetRotationMode" event?
---
--- Upstream turns the screen through an *event*, and only the widgets that
--- implement `onSetRotationMode` really turn it: the FileManager, the
--- ReaderView, a Menu, a text-editor InputDialog. If none of them is on the
--- stack, the event is broadcast into the void and the screen stays put.
---
--- WHY THIS MATTERS AT BOOT (real device, 2026-11-13):
--- Our sampler starts in `setEventHandlers`, i.e. the moment the UIManager is
--- ready -- but the FileManager does not exist yet at that point. The device
--- log says it all:
---     15:11:41  r7s gsensor: started
---     15:11:43  broadcast did not land: cur=0 wanted=2   <- nobody could answer
---     15:11:49  broadcast did not land: cur=0 wanted=2   <- still no FileManager
---     15:11:50  Spinning up new FileManager instance      <- now it exists
---     15:11:53  giving up on mode 2 (cur=0, 4 tries)    <- gave up anyway
--- The old code read "the ask did not land" as "the rotation failed", retried
--- twice and then suppressed that pose for the rest of the session. So a
--- device that boots upside down never turned its screen -- until the user
--- tapped the rotation menu once, which picked a different mode and cleared
--- the suppression.
---
--- So: **"nobody can handle it yet" is not a failure, it is "not yet".**
---
--- @return widget|nil  a widget that can handle it (nil = none)
--- @return boolean known  whether we could tell at all (no window stack =>
---         known = false, and we keep the old behaviour rather than going mute)
local function rotation_handler()
    local stack = st.uimgr and st.uimgr._window_stack
    if not stack then return nil, false end
    for i = 1, #stack do
        local entry = stack[i]
        local widget = nil
        if type(entry) == "table" then
            widget = entry.widget or entry
        end
        if widget_can_rotate(widget) then
            return widget, true
        end
    end
    -- Nothing recognised. Name what IS on the stack: if this line ever
    -- shows up in the log, the probe is wrong again (2026-11-30 taught
    -- us that a wrong probe costs the user half a minute of "the screen
    -- does not follow the device").
    local names = {}
    for i = 1, #stack do
        local entry = stack[i]
        local widget = (type(entry) == "table") and (entry.widget or entry) or nil
        local nm = type(widget) == "table" and (widget.name or "?") or "?"
        names[#names + 1] = tostring(nm)
    end
    log("no rotation handler among %d window(s): %s", #stack, table.concat(names, ","))
    return nil, true
end

--- Ask the screen to turn.
--- @return boolean asked  -- did we manage to ask at all?
--- @return boolean landed -- did the screen actually reach that mode?
local function emit(mode)
    local inp = st.device and st.device.input
    if not inp then return false, false end
    -- handleGyroEv is the slot upstream keeps for "is the accelerometer
    -- honoured right now": generic/device.lua points it at
    -- handleMiscGyroEv, and the toggle replaces it with voidEv when the
    -- user turns the accelerometer off. Feeding it (rather than
    -- handleMiscGyroEv directly) is what makes the menu switch work.
    local ok, ev = pcall(function() return inp:handleGyroEv({ value = mode }) end)
    if not ok then
        log("emit failed: %s", tostring(ev))
        return false, false
    end
    if not ev then
        -- Upstream declined (no event): the accelerometer is switched off.
        return false, false
    end
    -- The unlocked branch of handleMiscGyroEv returns a
    -- "SetRotationMode" event; upstream's own main loop would send it,
    -- we are not in that loop, so we do it ourselves.
    --
    -- ⛔ **broadcastEvent, not sendEvent** (2026-11-10 真机实录):
    --    `UIManager:sendEvent` walks the window stack from the top and
    --    stops at the first widget that consumes the event. A dialog, a
    --    menu or a toast does exactly that => the event never reaches
    --    the ReaderView / FileManager => **the screen does not turn**,
    --    and our old code kept re-sending every 1.5 s => the panel
    --    flashed repeatedly (15:10:08/10/11/13, four turns in 5 s).
    --    `UIManager:broadcastEvent` sends to *all* window-level widgets
    --    without stopping => the rotation always lands. This is also
    --    what upstream's own "Rotation" menu does
    --    (screen_rotation_menu_table.lua:18).
    pcall(function() st.uimgr:broadcastEvent(ev) end)
    -- broadcastEvent is synchronous, so by now the screen has either
    -- turned or it did not.
    local cur = st.device.screen and st.device.screen:getRotationMode() or nil
    if cur ~= mode then
        log("broadcast did not land: cur=%s wanted=%s",
            tostring(cur), tostring(mode))
        return true, false
    end
    return true, true
end

local tick

tick = function()
    if not st.running then return end
    local ok, err = pcall(function()
        local x, y, z = read_value(st.dir)
        if not x then return end
        local mode, dev, plane, flat = M.classify(x, y, z)
        if DEBUG then
            log("sample %d %d %d -> dev=%.1f plane=%.2f flat=%.2f mode=%s orient=%s",
                x, y, z, dev, plane, flat, tostring(mode),
                tostring(read_orientation(st.dir)))
        end
        if not mode then
            -- Flat, or a pose in the dead zone: no verdict, so the screen
            -- keeps the direction it has. Forget the pending verdict but
            -- keep the debounce counters' meaning: the next clear verdict
            -- has to be stable again before anything moves.
            st.candidate, st.count = nil, 0
            return
        end
        if mode == st.candidate then
            st.count = st.count + 1
        else
            st.candidate, st.count = mode, 1
        end
        if st.count < STABLE_N then return end

        local cs = now_cs()
        if not cs then return end
        local cur = st.device.screen and st.device.screen:getRotationMode() or nil

        -- ① Did the turn we asked for actually land?
        --
        -- The screen is turned by an *event*, and an event only turns it if
        -- some widget handles it. So "we asked" is not "it turned" -- until
        -- 2026-11-10 we believed it was, and re-asked every 1.5 s whenever
        -- the answer was "no" => the panel flashed over and over.
        if st.pending then
            if cur == st.pending.mode then
                st.pending = nil
                st.retry = 0
            elseif (cs - st.pending.cs) < PENDING_TIMEOUT_CS then
                return                          -- still waiting: do nothing
            else
                -- The ask was lost (nobody handled the event).
                if st.retry >= MAX_RETRY then
                    log("giving up on mode %s (cur=%s, %d tries)",
                        tostring(st.pending.mode), tostring(cur), st.retry + 1)
                    st.suppressed = st.pending.mode
                    st.pending = nil
                    st.retry = 0
                    st.candidate, st.count = nil, 0
                    return
                end
                st.retry = st.retry + 1
                log("retry %d of %d: mode %s did not land (cur=%s)",
                    st.retry, MAX_RETRY, tostring(st.pending.mode), tostring(cur))
                st.pending = nil
                st.candidate, st.count = nil, 0   -- want a fresh stable window
                return
            end
        end

        -- ② The app (or the user) may have set a direction of its own; we do
        -- not fight a verdict we have already given up on.
        if st.suppressed ~= nil then
            if mode == st.suppressed then return end
            st.suppressed = nil
        end

        if mode == cur then
            st.candidate, st.count = nil, 0
            return
        end
        if st.last_switch_cs and (cs - st.last_switch_cs) < MIN_SWITCH_CS then return end
        if st.cooldown_until_cs and cs < st.cooldown_until_cs then return end
        if blocked(st.device) then return end

        -- ⑦ Is anybody able to act on the event yet?
        --
        -- At boot there is nobody: the FileManager is created a couple of
        -- seconds after the UIManager is ready, and our sampler starts with
        -- the UIManager (see rotation_handler()). Asking in that window is
        -- pointless -- the event has no receiver -- and treating it as a
        -- failure is what made an upside-down boot never rotate (the ask was
        -- retried twice and then the pose was suppressed for the session).
        --
        -- So: wait. Not a failure, not a retry, no suppression -- and we keep
        -- the debounce counters (st.candidate / st.count), so the moment the
        -- UI is up we ask right away instead of waiting for a fresh window.
        local handler, known = rotation_handler()
        if known and not handler then
            st.waiting_since_cs = st.waiting_since_cs or cs
            if (cs - st.waiting_since_cs) < HANDLER_WAIT_CS then
                return
            end
            -- We have been looking for a receiver for half a minute: most
            -- likely our probe is wrong (upstream changed its internals).
            -- Ask anyway so the feature stays alive in a degraded form
            -- instead of going mute for the rest of the session.
            log("no rotation handler for %d ms -- asking anyway",
                (cs - st.waiting_since_cs) * 10)
        else
            st.waiting_since_cs = nil
        end

        local asked, landed = emit(mode)
        if asked then
            log("turn: mode %s -> %s (dev=%.1f plane=%.2f flat=%.2f)",
                tostring(cur), tostring(mode), dev, plane, flat)
            st.pending = { mode = mode, cs = cs }
            st.last_switch_cs = cs
            st.cooldown_until_cs = cs + COOLDOWN_CS
            if not landed then
                st.retry = st.retry + 1
            end
        end
        st.candidate, st.count = nil, 0
    end)
    if not ok then
        log("tick error: %s", tostring(err))
    end
    if st.running and st.uimgr then
        pcall(function() st.uimgr:scheduleIn(POLL_SEC, tick) end)
    end
end

--- Start sampling.
--- @param device table the KOReader Device
--- @param uimgr table the UIManager. We take it as an argument on
---        purpose: requiring "ui/uimanager" from inside Device:init would
---        load UIManager before reader.lua does (line 157 vs 187) and
---        re-enter Device:setEventHandlers.
--- @return boolean ok, string|nil err
function M.start(device, uimgr)
    if st.running then return true end
    if not device or not uimgr then return false, "no device/uimgr" end
    if not axes_ok() then
        local err = "AXES are incomplete or inconsistent: refusing to start"
        logger.warn("r7s gsensor:", err)
        return false, err
    end
    local dir = find_dir()
    if not dir then
        logger.warn("r7s gsensor: no bma250 input device found")
        return false, "bma250 not found"
    end
    local ok, err = pcall(function()
        st.device, st.uimgr, st.dir = device, uimgr, dir
        st.candidate, st.count = nil, 0
        st.last_switch_cs, st.cooldown_until_cs = nil, nil
        st.pending, st.retry, st.suppressed = nil, 0, nil
        st.waiting_since_cs = nil
        if not write_enable(dir, true) then
            error("could not enable the accelerometer")
        end
        st.running = true
        st.enabled = true
        uimgr:scheduleIn(POLL_SEC, tick)
    end)
    if not ok then
        st.running = false
        logger.warn("r7s gsensor: start failed:", tostring(err))
        return false, tostring(err)
    end
    log("started (dir=%s long=%s short=%s normal=%s flat_limit=%.3f deadzone=%d)",
        dir, M.AXES.long, M.AXES.short, M.AXES.normal, FLAT_LIMIT, DEADZONE_DEG)
    return true
end

--- Stop sampling and put the sensor back the way we found it.
function M.stop()
    if st.running then
        st.running = false
        st.candidate, st.count = nil, 0
        st.pending, st.retry, st.suppressed = nil, 0, nil
        st.waiting_since_cs = nil
        if st.dir then
            pcall(function() write_enable(st.dir, false) end)
        end
        log("stopped")
    end
    st.enabled = false
    return true
end

--- Runtime switch, used by Device:toggleGSensor.
---
--- The device/uimgr may be passed in, because the module might never have
--- been started: when auto rotation is OFF at boot we do not even enable
--- the sensor, and the user may turn it on later -- at that point
--- st.device/st.uimgr are still nil and M.start would refuse to run.
--- @param on boolean turn the sampling on/off
--- @param device table|nil the KOReader Device (defaults to the known one)
--- @param uimgr table|nil the UIManager (defaults to the known one)
function M.set_enabled(on, device, uimgr)
    if on then
        device = device or st.device
        uimgr = uimgr or st.uimgr
        if not device or not uimgr then return false, "no device/uimgr" end
        return M.start(device, uimgr)
    end
    return M.stop()
end

--- Is it running right now?
function M.is_running()
    return st.running
end

return M
