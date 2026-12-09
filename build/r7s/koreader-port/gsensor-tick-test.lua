#!/usr/bin/env luajit
--[[--
Gravity-rotation tick test (2026-11-10).

Why this file exists: the first on-device run of the gravity rotation showed
two real bugs that a classifier-only test cannot see --

  1. a tap-to-unlock left `Device.r7s_screen_off` set, so the sampler stayed
     gated off for hours (fixed in device-r7s.lua), and
  2. the "SetRotationMode" event was delivered with `UIManager:sendEvent`,
     which the topmost widget may swallow. The screen then did not turn,
     the module assumed it had, and re-asked every 1.5 s: the panel flashed
     over and over (15:10:08/10/11/13 -- four turns in five seconds).

This test drives the *tick* (the state machine, the debounce, the pending
bookkeeping and the retry cap) against a fake device and a fake sensor, so
both the "the event lands" and the "the event is swallowed" paths are
covered without a human holding a device.

Run it on the device (it needs /proc/uptime for the clock):

    cd /user/koreader && R7S_GSENSOR_DIR=/tmp/fake-gsensor ./luajit -e "package.path='/user/koreader/?.lua;/user/koreader/frontend/?.lua;'..package.path; dofile('/tmp/ko-port/gsensor-tick-test.lua')"

Expected output: "TICK TEST PASS".

It also runs OFF the device (2026-11-30): without /proc/uptime the module
is handed a virtual clock and the waits are advanced by hand instead of
sleeping, so the same assertions run on a laptop in a second:

    R7S_GSENSOR_DIR=/tmp/fake-gsensor R7S_TEST_STAGE_DIR=build/r7s/koreader-port \
        luajit build/r7s/koreader-port/gsensor-tick-test.lua
--]]

local KO = os.getenv("R7S_TEST_KO_DIR") or "/user/koreader"
-- The module under test comes first: the staged copy in /tmp/ko-port is the
-- one we just pushed, not whatever is installed under /user/koreader.
local STAGE = os.getenv("R7S_TEST_STAGE_DIR") or "/tmp/ko-port"
package.path = STAGE .. "/?.lua;" .. KO .. "/?.lua;" .. KO .. "/frontend/?.lua;" .. package.path

-- Is there a real clock? On the device yes (/proc/uptime); on a laptop no,
-- and then the test hands the module a virtual one.
local has_uptime = (io.open("/proc/uptime", "r")) ~= nil
if not has_uptime then
    -- Off-device: stub KOReader's logger, so the module can be loaded here.
    package.loaded["logger"] = {
        info = function() end,
        warn = function() end,
        err = function() end,
        debug = function() end,
    }
end

---------------------------------------------------------------- fake sensor

-- A directory that looks like the bma250 sysfs entry. The reading is the one
-- measured on 2026-11-09 for "held landscape, top edge at the right"
-- (-5 -225 -106) => the classifier must answer mode 3.
local FAKE_DIR = "/tmp/fake-gsensor"
local function write_fake_sensor(x, y, z)
    os.execute(string.format("mkdir -p %s", FAKE_DIR))
    local f = io.open(FAKE_DIR .. "/value", "w")
    f:write(string.format("%d %d %d\n", x, y, z)); f:close()
    f = io.open(FAKE_DIR .. "/enable", "w"); f:write("1\n"); f:close()
    f = io.open(FAKE_DIR .. "/orientation", "w"); f:write("2\n"); f:close()
end
write_fake_sensor(-5, -225, -106)

-- The module reads the directory from the environment at start-up, so the
-- variable has to be exported before luajit starts (see the header).
local real_env = os.getenv("R7S_GSENSOR_DIR")
if not real_env or real_env == "" then
    print("SKIP: R7S_GSENSOR_DIR is not set -- run it as in the header")
    os.exit(2)
end

local gs = require(os.getenv("R7S_TEST_MODULE") or "r7s-gsensor")

---------------------------------------------------------------- the clock

-- The module measures its debounce windows on /proc/uptime (CLOCK_BOOTTIME).
-- On the device that is the real clock and the test really sleeps; on a
-- laptop there is no /proc at all, so we hand the module a virtual clock
-- and advance it by hand. Same assertions either way, just faster.
local virtual_cs = 0
if not has_uptime then
    gs.set_clock(function() return virtual_cs end)
end

--- Let `seconds` pass.
local function advance(seconds)
    if has_uptime then
        os.execute("sleep " .. seconds)
    else
        virtual_cs = virtual_cs + seconds * 100
    end
end

---------------------------------------------------------------- fake device

-- The fake screen is the only thing that really "turns"; the fake input
-- returns the event upstream's handleMiscGyroEv would return.
local function make_device(swallow)
    local screen = {
        mode = 0,
        getRotationMode = function(self) return self.mode end,
        setRotationMode = function(self, m) self.mode = m end,
    }
    local asks = 0
    local device = {
        screen = screen,
        input = {
            handleGyroEv = function(self, ev)
                asks = asks + 1
                -- upstream's unlocked branch returns a SetRotationMode event
                return { value = ev.value, __event = true }
            end,
        },
    }
    local uimgr = {
        -- The scheduler hands us the next callback; the test drives it.
        scheduleIn = function(self, delay, fn) self.next = fn end,
        broadcastEvent = function(self, ev)
            if swallow then return end          -- the bug we are testing
            screen.mode = ev.value
        end,
        sendEvent = function(self, ev)
            if not swallow then screen.mode = ev.value end
        end,
    }
    return device, uimgr, screen, function() return asks end
end

-- Drive the sampler: the module schedules its own next tick, so we call
-- whatever it scheduled, again and again.
local function run_ticks(uimgr, n, sleep_s)
    for _ = 1, n do
        local fn = uimgr.next
        uimgr.next = nil
        if not fn then return end
        fn()
        if sleep_s and sleep_s > 0 then advance(sleep_s) end
    end
end

---------------------------------------------------------------- the tests

local failures = 0
local function check(name, cond, detail)
    if cond then
        print(string.format("  ok   %s", name))
    else
        failures = failures + 1
        print(string.format("  FAIL %s%s", name, detail and (" -- " .. detail) or ""))
    end
end

-- 0. The classifier itself, against real readings.
--
--    2026-11-30, human in the loop, the accelerometer sampled every second
--    while the device was held in the poses below.
--
--    The rule (see docs/plans/2026-11-30-auto-rotation-spec.md and the
--    2026-12-01 revision):
--
--      * the content's "up" is the device's HIGHER end,
--      * one continuous in-plane angle, quantised to the four
--        orientations, with a +/-30 degree dead zone in the gaps,
--      * flat (Android's X*X + Y*Y < Z*Z/4) means "do not move".
--
--    The two "near vertical" checks are the regression net for the 180
--    deg behaviour: the screen has to follow the device upside down.
print("scenario 0: the classifier (real readings, 2026-11-30)")
do
    -- Near vertical, side keys on the right (x = -222): upright.
    local m = gs.classify(-222, -17, -98, nil)
    check("near vertical, x negative -> mode 0", m == 0, "mode=" .. tostring(m))
    -- Near vertical, held upside down (x = +237): the screen follows.
    m = gs.classify(237, 0, -85, nil)
    check("near vertical, x positive -> mode 2 (follows the device)", m == 2, "mode=" .. tostring(m))
    -- The reclined reading hold (x = +176, plane 0.68): the gravity points
    -- at the device's top edge, so the higher end is the bottom edge and
    -- the content is upside down. That is what the standard rule says
    -- (and what a phone does) -- there is no "keep it upright" band any
    -- more, it was our own invention and it made the screen jump.
    m = gs.classify(176, -20, -193, nil)
    check("reclined hold -> mode 2 (the standard rule)", m == 2, "mode=" .. tostring(m))
    -- Flat on the desk: no verdict at all, never rotate.
    m = gs.classify(-1, -13, -256, nil)
    check("flat -> no verdict", m == nil, "mode=" .. tostring(m))
    -- Landscape, top edge at the left (2026-11-09, mode 3 verified by eye).
    m = gs.classify(36, -247, -53, nil)
    check("landscape top-at-left -> mode 3", m == 3, "mode=" .. tostring(m))
end

-- 1. Auto rotation turned ON at runtime, when it was OFF at boot.
--
--    With auto rotation off at boot we do not even enable the sensor, so
--    the module has never been started and knows neither the device nor
--    the UIManager. If the switch could not be turned back on, the user
--    would be stuck with "no auto rotation" for the whole session.
--    (This scenario has to run BEFORE anything else starts the module,
--    otherwise st.device/st.uimgr would already be set and the bug would
--    hide.)
print("scenario 1: turned on at runtime (it was off at boot)")
do
    local device, uimgr, screen, asks = make_device(false)
    local ok, err = gs.set_enabled(true, device, uimgr)
    check("the sampler started", ok == true, tostring(err))
    run_ticks(uimgr, 20)
    check("and it turned the screen", screen.mode == 3, "mode=" .. tostring(screen.mode))
    gs.stop()
end

-- 2. The happy path: the event lands, and the module asks exactly once.
print("scenario 2: the event lands")
do
    local device, uimgr, screen, asks = make_device(false)
    local ok, err = gs.start(device, uimgr)
    check("sampler started", ok, tostring(err))
    run_ticks(uimgr, 12)
    check("screen turned to the landscape mode", screen.mode == 3,
        "mode=" .. tostring(screen.mode))
    local before = screen.mode
    run_ticks(uimgr, 20)
    check("and it stayed there", screen.mode == before,
        "mode=" .. tostring(screen.mode))
    check("asked exactly once", asks() == 1, "asks=" .. tostring(asks()))
    gs.stop()
end

-- 3. The swallowed event: the module must retry a bounded number of times
--    and then give up, instead of spinning forever (that was the flash storm).
print("scenario 3: the event is swallowed")
do
    local device, uimgr, screen, asks = make_device(true)
    gs.start(device, uimgr)
    run_ticks(uimgr, 12)
    check("screen did not turn", screen.mode == 0, "mode=" .. tostring(screen.mode))
    -- The retry path needs the pending timeout (4 s) to expire, twice.
    run_ticks(uimgr, 3, 4)
    run_ticks(uimgr, 3, 4)
    run_ticks(uimgr, 20)
    check("still did not turn", screen.mode == 0, "mode=" .. tostring(screen.mode))
    check("the asking stopped", asks() <= 3, "asks=" .. tostring(asks()))
    gs.stop()
end

-- 4. The lock gate: while the device is locked the sampler must not turn
--    the screen at all (this is the gate that the stale flag used to pin).
print("scenario 4: locked")
do
    local device, uimgr, screen, asks = make_device(false)
    device.r7s_screen_off = true
    gs.start(device, uimgr)
    run_ticks(uimgr, 20)
    check("screen stayed put", screen.mode == 0, "mode=" .. tostring(screen.mode))
    check("nothing was asked", asks() == 0, "asks=" .. tostring(asks()))
    device.r7s_screen_off = nil
    run_ticks(uimgr, 12)
    check("turned once unlocked", screen.mode == 3, "mode=" .. tostring(screen.mode))
    gs.stop()
end

-- 5. The UI is not up yet (real device, 2026-11-13): the FileManager does not
--    exist when the sampler starts, so nobody can act on the rotation event.
--    That is NOT a failure: the module must not ask, must not give up, and
--    must ask as soon as a receiver shows up. (The old code asked into the
--    void, retried twice, then suppressed the pose for the whole session --
--    which is why a device booting upside down never turned its screen.)
print("scenario 5: the UI is not ready yet")
do
    local device, uimgr, screen, asks = make_device(false)
    uimgr._window_stack = {}   -- nobody implements onSetRotationMode yet
    gs.set_handler_wait_cs(3000)  -- 30 s: long enough to stay quiet
    gs.start(device, uimgr)
    run_ticks(uimgr, 12)
    check("nothing was asked", asks() == 0, "asks=" .. tostring(asks()))
    check("screen did not turn", screen.mode == 0, "mode=" .. tostring(screen.mode))
    -- The FileManager shows up (it is the widget that turns the screen).
    uimgr._window_stack = { { widget = { onSetRotationMode = function() end } } }
    run_ticks(uimgr, 12)
    check("asked once the UI was up", asks() == 1, "asks=" .. tostring(asks()))
    check("and the screen turned", screen.mode == 3, "mode=" .. tostring(screen.mode))
    gs.stop()
end

-- 6. The reader (2026-11-30, real device): the window stack holds the
--    **ReaderUI**, and the widget that implements onSetRotationMode (the
--    ReaderView) is one of its CHILDREN -- upstream's readerui.lua does
--    `table.insert(self, module)` in registerModule().
--
--    The probe used to look at the top-level widget only => in a book it
--    found nobody => the module waited 30 s for a handler it would never
--    find => **the screen did not follow the device at all while the book
--    was open** (the user only got out of it by putting the device flat
--    and picking it up again, which is when the "ask anyway" fallback
--    fired).
print("scenario 6: the reader (the handler is a child widget)")
do
    local device, uimgr, screen, asks = make_device(false)
    local readerview = { name = "readerview", onSetRotationMode = function() end }
    local readerui = { name = "ReaderUI" }
    readerui[1] = readerview          -- upstream: table.insert(self, module)
    uimgr._window_stack = { { widget = readerui } }
    gs.set_handler_wait_cs(3000)      -- 30 s: long enough to catch a stall
    gs.start(device, uimgr)
    run_ticks(uimgr, 12)
    check("asked right away", asks() == 1, "asks=" .. tostring(asks()))
    check("and the screen turned", screen.mode == 3, "mode=" .. tostring(screen.mode))
    gs.stop()
end

-- 7. The "our probe is wrong" fallback: if no receiver ever shows up we must
--    still ask eventually (upstream may rename its internals some day) rather
--    than staying mute for the rest of the session.
print("scenario 7: the probe never finds a receiver")
do
    local device, uimgr, screen, asks = make_device(true)  -- nothing ever lands
    uimgr._window_stack = {}
    -- 1 s, not 10 ms: the wait is measured on /proc/uptime, and the twelve
    -- ticks below run back-to-back. With a 10 ms window they sometimes took
    -- longer than the window itself (a busy device) and the module asked
    -- "early" -- a flaky failure that had nothing to do with the module.
    -- The three sleeping ticks after the check expire the window for sure.
    gs.set_handler_wait_cs(100)  -- 1 s
    gs.start(device, uimgr)
    run_ticks(uimgr, 12)
    check("stayed quiet while waiting", asks() == 0, "asks=" .. tostring(asks()))
    -- The wait is measured on /proc/uptime, so the ticks have to sleep for the
    -- clock to move on.
    run_ticks(uimgr, 3, 1)
    check("asked anyway after the wait", asks() > 0, "asks=" .. tostring(asks()))
    gs.stop()
    gs.set_handler_wait_cs(3000)
end

if failures == 0 then
    print("TICK TEST PASS")
    os.exit(0)
end
print(string.format("TICK TEST FAIL (%d)", failures))
os.exit(1)
