-- r7s-chooser-patch.lua -- wire the boot chooser into KOReader via userpatch.
--
-- Install: copy into KOReader's patch directory as a "late" priority patch:
--     /user/koreader/patches/2-r7s-chooser.lua
--
-- Two facts about this KOReader build, both measured on the real device:
--   * The patch directory is <install dir>/patches, NOT data/patches.
--     DataStorage:getPatchesDir() is getDataDir().."/patches", and with KO_HOME
--     unset getDataDir() returns "." -- the install dir itself.  The reader's
--     log shows the real path: "Applying patch: ./patches/2-r7s-flash-clear.lua".
--   * The only priorities reader.lua applies are "0", "1", "2", "8", "9", and
--     the matcher is `entry:match("^" .. priority .. "%d*%-")`.  A file named
--     "3-..." is never executed -- silently, forever.  Hence "2-".
--
-- Why a userpatch and not an edit to reader.lua
-- ---------------------------------------------
-- reader.lua is the one file whose breakage means "KOReader does not start at
-- all" -- the device would boot into a black screen.  AGENTS.md §3.4 calls this
-- out explicitly: it is the only step that can make the device unbootable, and
-- it must be done where a revert is one command away.
--
-- A userpatch gets us the same effect with a much smaller blast radius:
--   * reader.lua stays byte-identical to the vendor file (no risk of a bad
--     merge, no risk of clobbering an OTA update);
--   * removing the patch file is a complete revert -- no backup, no restore;
--   * a failure inside the patch is caught by userpatch's own pcall and only
--     shows an InfoMessage, it does not take the process down.
--
-- Why "late" priority
-- --------------------
-- reader.lua applies patches at these points:
--     line  26  early_once   (before the device is even probed)
--     line  27  early        (before Device:init())
--     line 190  late         (after Device:init(), after UIManager is ready)
--     line 320  before_exit
--     line 325  on_exit
--
-- "late" (line 190) is the first point where all three things the chooser
-- needs are true at once:
--   * Device:init() has run, so the screen and the touch pipeline exist
--     (the chooser draws with Device.screen and needs the input thread);
--   * UIManager is loaded, so UIManager:show/runOnce work;
--   * the app itself has not started yet, so we can still decide whether to
--     go into ReaderUI or bail out to the factory.
--
-- What it does
-- ------------
-- The chooser is only interesting when KOReader was started with
-- --r7s-chooser.  The wrapper passes that flag when it wants the user to be
-- asked.  Without the flag KOReader starts normally and this patch does
-- nothing at all.
--
-- The chooser module itself lives next to this file, as
-- "device/r7s/chooser" -- that is, <install dir>/frontend/device/r7s/chooser.lua
-- -- because "frontend/?.lua" is on package.path (setupkoenv.lua).  Requiring
-- it by that path means we do not have to guess KOReader's data directory.

local arg = arg or {}
local want_chooser = false
for _, a in ipairs(arg) do
    if a == "--r7s-chooser" then
        want_chooser = true
        break
    end
end

if not want_chooser then
    return
end

local ok, chooser = pcall(require, "device/r7s/chooser")
if not ok then
    -- Cannot load the chooser: log it and carry on into KOReader normally.
    -- Starting the reader is the safe default here -- the wrapper's fuse
    -- counts a boot that never reached the shelf, so a broken chooser
    -- disables itself after three attempts instead of locking the device.
    local logger = require("logger")
    logger.warn("r7s chooser patch: cannot load device/r7s/chooser:", chooser)
    return
end

-- The module is the same one the P0 work produced; it owns the dialog, the
-- timeout, the ok marker and the remembered choice.
--
-- chooser.run() exits the process by itself when the factory is chosen
-- (os.exit(0)), so the wrapper takes over from there.  When KOReader is
-- chosen, run() returns and we simply continue into the app.
local ok2, err = pcall(chooser.run, Device)
if not ok2 then
    local logger = require("logger")
    logger.warn("r7s chooser patch: chooser.run failed:", err)
    -- Fall through into the app rather than dying: a broken dialog must not
    -- be able to prevent the device from reaching a usable state.
end
