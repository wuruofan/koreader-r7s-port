--[[-- Offline unit test for the R7s gravity classifier.

WHAT THIS IS
------------
`r7s-gsensor.lua` decides which way the screen should be from one raw
accelerometer sample. That decision is a **pure function** of (x, y, z),
so it can be replayed offline -- no device, no sleeping e-reader, no human
in the loop.

That matters here: the readings below are the ones that were measured on
the real device with a human in the loop (2026-11-09, 2026-11-30,
2026-12-01). If the classifier changes, this test says immediately
whether the behaviour on those exact poses is still what the reader
wanted.

THE RULE UNDER TEST (the standard one, 2026-12-01)
-------------------------------------------------
  * the content's "up" is the device's HIGHER end,
  * one continuous in-plane angle, quantised to the four orientations,
  * a +/-30 degree dead zone in the gaps: the screen keeps its direction,
  * flat (Android's X*X + Y*Y < Z*Z/4) means "do not touch the screen".

HOW TO RUN
----------
    luajit build/r7s/koreader-port/gsensor-classify-test.lua

Exit code 0 = all good, 1 = at least one failure.

WHY IT IS A SEPARATE FILE FROM gsensor-tick-test.lua
----------------------------------------------------
The tick test drives the whole module (polling, debouncing, event
dispatch) and therefore needs a fake device, a fake UIManager and
/proc/uptime -- it can only run ON the device. This one only needs the
classifier, so it runs anywhere LuaJIT runs.

--]]

-- The port module requires KOReader's "logger" at load time. Stub it so
-- the file can be loaded outside KOReader.
package.loaded["logger"] = {
    info = function() end,
    warn = function() end,
    err = function() end,
    debug = function() end,
}

local here = (arg and arg[0] and arg[0]:match("^(.*)/[^/]+$")) or "."
local mod_path = here .. "/r7s-gsensor.lua"
local gs = dofile(mod_path)

local failures, checks = 0, 0

local function check(name, cond, detail)
    checks = checks + 1
    if cond then
        print("  ok   - " .. name)
    else
        failures = failures + 1
        print("  FAIL - " .. name .. (detail and ("   [" .. tostring(detail) .. "]") or ""))
    end
end

--- classify and check the mode
--- @param name string
--- @param x,y,z number raw axes
--- @param expect_mode number|nil the mode we expect (nil = no verdict)
local function mode_is(name, x, y, z, expect_mode)
    local mode, dev, plane, flat = gs.classify(x, y, z)
    check(name, mode == expect_mode,
        string.format("mode=%s dev=%.1f plane=%.2f flat=%.2f",
            tostring(mode), dev, plane, flat))
    return mode, dev
end

--- Build a pose whose content-up direction is `dev` degrees clockwise from
--- mode 0, tilted so that `tilt` of the gravity lies in the panel plane.
---
--- The axes are NOT rounded: the dead zone boundary (exactly 30 degrees)
--- has to be testable, and rounding the axes would move the pose by a
--- fraction of a degree.
--- @param dev number 0..360
--- @param tilt number 0..1 (the in-plane fraction of the gravity)
local function pose_at_dev(dev, tilt)
    local mag = 250
    -- The gravity points at the LOWER end, i.e. opposite the content up.
    local gdir = math.rad((540 - dev) % 360)
    local in_plane = mag * tilt
    local x = in_plane * math.cos(gdir)
    local y = in_plane * math.sin(gdir)
    local z = -math.sqrt(mag * mag - in_plane * in_plane)
    return x, y, z
end

--- The same, rounded to the integers the device really reports.
local function pose_at_dev_int(dev, tilt)
    local x, y, z = pose_at_dev(dev, tilt)
    return math.floor(x + 0.5), math.floor(y + 0.5), math.floor(z + 0.5)
end

print("module: " .. mod_path)
print("axes: long=" .. gs.AXES.long .. " short=" .. gs.AXES.short
    .. " normal=" .. gs.AXES.normal)
print("")

-- ---------------------------------------------------------------------
-- 1. The poses measured on the real device, with the human verdicts.
--
--    Source: docs/plans/2026-11-30-auto-rotation-spec.md 1.3 (and the
--    2026-12-01 round). The human verdicts are in the comments.
-- ---------------------------------------------------------------------
print("scenario 1: the real readings (human verdicts)")
do
    -- 2026-11-09 pose A: the panel upright (the close.bmp anchor).
    mode_is("panel upright (11-09 pose A) -> upright", -219, 3, -117, 0)
    -- 2026-11-09 pose C: held upside down, the screen has to follow.
    mode_is("upside down (11-09 pose C) -> inverted", 237, 0, -85, 2)
    -- 2026-11-09 pose P-L: landscape, the original top edge at the left.
    mode_is("landscape, top at left -> mode 3", 36, -247, -53, 3)
    -- The mirror of P-L (never judged by a human -- the rule says mode 1).
    mode_is("landscape, top at right -> mode 1", -36, 247, 53, 1)
    -- 2026-11-30: near vertical, the side keys on the right (the reader's
    -- normal hold).
    mode_is("near vertical, side keys right -> upright", -222, -17, -98, 0)
    -- 2026-12-01 22:37: "I am holding it the way the factory does".
    mode_is("the factory orientation (12-01) -> upright", -250, 23, 17, 0)
    -- 2026-12-01, live: the device lying flat on the desk.
    mode_is("flat on the desk -> no verdict", 7, -16, -248, nil)
    mode_is("flat on the desk (11-09) -> no verdict", -1, -13, -256, nil)
end

-- ---------------------------------------------------------------------
-- 2. The near-flat poses: what the standard rule says about them.
--
--    These three readings are the ones that used to be "the trust band"
--    cases (a device leaned back / lying flat). The trust band was our
--    own invention and it is GONE: the standard rule has one answer for
--    every pose, and it is the answer a phone gives.
--
--    All three have the gravity pointing at the device's TOP edge, i.e.
--    the top edge is the LOWER one => the higher end is the bottom edge
--    => the content is upside down => mode 2. That is the standard.
--    (The old "keep it upright" band is what the reader complained about
--    in the first place: it made the screen jump while reading.)
-- ---------------------------------------------------------------------
print("scenario 2: the near-flat poses (the standard rule)")
do
    mode_is("reclined hold (11-30) -> inverted", 176, -20, -193, 2)
    mode_is("the reader's hold (12-01) -> inverted", 126, -26, -217, 2)
    mode_is("the sample that flipped the screen (12-01) -> inverted", 200, 0, -150, 2)
end

-- ---------------------------------------------------------------------
-- 3. The dead zone: a pose that is more than 30 degrees away from the
--    nearest orientation keeps the direction the screen has.
--
--    Walking the device round a full turn in 15 degree steps, the
--    verdict must be: 0 0 0 - 1 1 1 1 1 - 2 2 2 2 2 - 3 3 3 3 3 - 0 0
--    ("-" = no verdict, the screen keeps its direction).
-- ---------------------------------------------------------------------
print("scenario 3: the dead zone")
do
    local expected = {
        [0] = 0, [15] = 0, [30] = 0, [45] = nil,
        [60] = 1, [75] = 1, [90] = 1, [105] = 1, [120] = 1, [135] = nil,
        [150] = 2, [165] = 2, [180] = 2, [195] = 2, [210] = 2, [225] = nil,
        [240] = 3, [255] = 3, [270] = 3, [285] = 3, [300] = 3, [315] = nil,
        [330] = 0, [345] = 0,
    }
    for dev = 0, 345, 15 do
        local x, y, z = pose_at_dev(dev, 0.95)
        local mode = gs.classify(x, y, z)
        check(string.format("dev %3d deg -> %s", dev,
                expected[dev] and ("mode " .. expected[dev]) or "no verdict"),
            mode == expected[dev],
            string.format("mode=%s (x=%d y=%d z=%d)", tostring(mode), x, y, z))
    end
end

-- ---------------------------------------------------------------------
-- 4. The dead zone must not chatter: the same pose, sampled again and
--    again, always gives the same answer -- and a pose just inside the
--    window keeps giving it.
-- ---------------------------------------------------------------------
print("scenario 4: no chatter")
do
    local x, y, z = pose_at_dev(28, 0.95)
    for _ = 1, 5 do
        check("dev 28 deg -> mode 0, again", gs.classify(x, y, z) == 0)
    end
    -- 32 degrees is in the gap => no verdict, again and again.
    x, y, z = pose_at_dev(32, 0.95)
    for _ = 1, 5 do
        check("dev 32 deg -> no verdict, again", gs.classify(x, y, z) == nil)
    end
    -- The same with the integers the device really reports.
    x, y, z = pose_at_dev_int(29, 0.95)
    mode_is("integer pose at 29 deg -> mode 0", x, y, z, 0)
    x, y, z = pose_at_dev_int(31, 0.95)
    mode_is("integer pose at 31 deg -> no verdict", x, y, z, nil)
    x, y, z = pose_at_dev_int(121, 0.95)
    mode_is("integer pose at 121 deg -> no verdict", x, y, z, nil)
    x, y, z = pose_at_dev_int(119, 0.95)
    mode_is("integer pose at 119 deg -> mode 1", x, y, z, 1)
end

-- ---------------------------------------------------------------------
-- 5. Flat means flat: Android's threshold is X*X + Y*Y < Z*Z/4, i.e.
--    an in-plane fraction below sqrt(1/5) = 0.4472.
-- ---------------------------------------------------------------------
print("scenario 5: flat")
do
    -- Just below the threshold: flat.
    local x, y, z = pose_at_dev(0, 0.44)
    mode_is("in-plane 0.44 -> no verdict", x, y, z, nil)
    -- Just above it: a verdict.
    x, y, z = pose_at_dev(0, 0.46)
    mode_is("in-plane 0.46 -> mode 0", x, y, z, 0)
    -- Exactly flat: nothing to speak of.
    mode_is("perfectly flat -> no verdict", 0, 0, -250, nil)
end

-- ---------------------------------------------------------------------
-- 6. Garbage in, nothing out.
-- ---------------------------------------------------------------------
print("scenario 6: unusable samples")
do
    mode_is("all zeros -> no verdict", 0, 0, 0, nil)
    mode_is("tiny sample -> no verdict", 10, 10, 10, nil)
end

print("")
if failures == 0 then
    print(string.format("CLASSIFIER TEST PASS (%d checks)", checks))
    os.exit(0)
else
    print(string.format("CLASSIFIER TEST FAIL (%d of %d checks failed)", failures, checks))
    os.exit(1)
end
