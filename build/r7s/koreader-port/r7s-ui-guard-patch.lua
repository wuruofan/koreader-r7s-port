-- r7s-ui-guard-patch.lua -- a tap on a not-yet-painted Button must not kill
-- KOReader.
--
-- Install: copy into KOReader's patch directory as a "late" priority patch:
--     /user/koreader/patches/2-r7s-ui-guard.lua
-- (apply.sh does this.)
--
-- The bug (upstream, fixed on 2026-11-09 by #16327)
-- --------------------------------------------------
-- Upstream merged the fix on 2026-11-09 (koreader/koreader#16327), so current
-- master no longer needs this patch.  It stays as a version-independent
-- fallback: the device runs the v2026.07.1 official package, whose button.lua
-- still has the bug (the port patches that file directly as well), and a
-- KOReader upgrade overwrites the source patch but not this userpatch.
-- frontend/ui/widget/button.lua, Button:_doFeedbackHighlight():
--     UIManager:widgetRepaint(self[1], self[1].dimen.x, self[1].dimen.y)
-- `self[1]` is the button's frame; `self[1].dimen` is that frame's *position*,
-- and a frame only gets a position once the widget has been painted at least
-- once (it is also nil right after Button:setText()/setIcon(), which rebuild
-- the frame).  Upstream knows this -- Button:refresh() has exactly that nil
-- check -- but _doFeedbackHighlight() and _undoFeedbackHighlight() do not.
--
-- How it bit us (measured on the device, 2026-10-29)
-- ---------------------------------------------------
-- The WeRead plugin answered a tap with a dialog (its "no network" notice).
-- The same gesture was still being dispatched, so it landed on the dialog's
-- button -- which had not been painted yet (e-ink is slow, and /user/
-- ko_submit.log has no frame at all between the tap and the crash).  That
-- produced:
--     frontend/ui/widget/button.lua:415: attempt to index field 'dimen'
--     stack traceback: ... uimanager.lua:1585: in function 'run'
--                      ... reader.lua:330: in main chunk
-- The error escaped UIManager:run(), so reader.lua died (rc=137), the e-ink
-- panel kept the last frame -- the reader looked frozen -- and the boot
-- wrapper handed over to the factory.  A dead KOReader also brings the
-- factory's wifidevicecontroller back, which is a step towards cutting the
-- only command channel this device has (AGENTS.md 0.1).
--
-- The fix
-- --------
-- Skip the visual feedback when the frame has no geometry yet.  The tap still
-- works -- the callback still runs -- only the highlight, which could not
-- have been drawn anyway, is skipped.  Both halves are guarded: skipping only
-- the highlight would leave the button inverted with nothing to undo it.
local ok, err = pcall(function()
    local Button = require("ui/widget/button")

    -- A frame has geometry only after it has been painted once.
    local function has_geometry(self)
        return self[1] ~= nil and self[1].dimen ~= nil
    end

    local orig_do = Button._doFeedbackHighlight
    Button._doFeedbackHighlight = function(self)
        if not has_geometry(self) then return end
        return orig_do(self)
    end

    local orig_undo = Button._undoFeedbackHighlight
    Button._undoFeedbackHighlight = function(self, is_translucent)
        if not has_geometry(self) then return end
        return orig_undo(self, is_translucent)
    end
end)

if not ok then
    -- A broken guard must never be the reason KOReader does not start.
    require("logger").warn("r7s ui guard patch: could not install:", err)
end
