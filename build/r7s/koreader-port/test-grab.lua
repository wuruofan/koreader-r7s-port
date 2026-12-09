--[[-- Hold one evdev node open through the real C input library, so that another
process can ask EVIOCGRAB and learn whether the grab is real.

Context (2026-10-20): `koreader-launch.sh` used to export KO_DONT_GRAB_INPUT=true
unconditionally, and that made it look like grab had never been implemented. It
has: libkoreader-input.so grabs every node it opens unless that variable is set.
What was missing was a switch (now R7S_GRAB_INPUT / /user/r7s_grab_input) and a
way to see the result -- the C layer logs nothing when the grab succeeds, and
reading events is not a usable signal because evdev delivers to the grabber only
(another reader just stays silent, indistinguishable from "nobody is touching").

The probe that does work is the ioctl itself: grabbing a node that is already
grabbed fails with EBUSY. So this script holds a node through the shipped .so and
test-grab.sh runs evgrab.lua against it in the other direction.

It deliberately does not boot KOReader and does not touch the framebuffer: the
only state it changes is the grab on one node, for the number of seconds asked.
Load it with package.loadlib -- the library exports luaopen_input, so no
setupkoenv is needed and nothing else from KOReader gets pulled in.

    ./luajit /tmp/ko-port/test-grab.lua /dev/input/event3 8

Lines are timestamped so the shell side can line them up with its probes.
--]]

local node = arg and arg[1] or "/dev/input/event3"
local hold = tonumber(arg and arg[2]) or 8
local lib  = arg and arg[3] or "/user/koreader/libs/libkoreader-input.so"

local function stamp()
    return os.date("%H:%M:%S")
end

local openlib, err = package.loadlib(lib, "luaopen_input")
if not openlib then
    io.write("LOAD_FAIL ", tostring(err), "\n")
    os.exit(1)
end

local input = openlib()
local ok, fd = pcall(input.open, node)
if not ok then
    io.write("OPEN_FAIL ", tostring(fd), "\n")
    os.exit(1)
end

-- The variable is read inside the C open(), so what matters is its state before
-- the call -- print it, otherwise an "off" run and a "no grab" run look alike.
local dont = os.getenv("KO_DONT_GRAB_INPUT")
io.write(string.format("%s OPEN node=%s fd=%s KO_DONT_GRAB_INPUT=%s hold=%ss\n",
    stamp(), node, tostring(fd), dont and ("'" .. dont .. "'") or "unset", hold))
io.flush()

os.execute("sleep " .. tostring(hold))

local cok, cerr = pcall(input.close, fd)
io.write(string.format("%s CLOSE node=%s ok=%s%s\n",
    stamp(), node, tostring(cok), cok and "" or (" err=" .. tostring(cerr))))
io.flush()
