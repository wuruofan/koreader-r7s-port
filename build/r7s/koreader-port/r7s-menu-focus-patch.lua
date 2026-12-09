-- r7s-menu-focus-patch.lua -- the menu's focused row must not drift on every rebuild.
--
-- Install: copy into KOReader's patch directory as a "2-" priority patch:
--     /user/koreader/patches/2-r7s-menu-focus.lua
-- (apply.sh does this.)
--
-- The bug (upstream, v2026.07.1)
-- --------------------------------
-- frontend/ui/widget/menu.lua:
--     function Menu:updateItems(select_number, no_recalculate_dimen)
--         self.layout = {}                       -- the grid is rebuilt from scratch
--         ... one row per menu item ...
--         self:mergeTitleBarIntoLayout()         -- inserts the title bar rows on top
--     end
--
--     function Menu:mergeTitleBarIntoLayout()
--         local title_bar_layout = self.title_bar:generateVerticalLayout()
--         for i, row in ipairs(title_bar_layout) do
--             table.insert(self.layout, i, row)
--         end
--         self.selected.y = self.selected.y + #title_bar_layout    -- <<< only ever added
--     end
--
-- `self.selected` is the FocusManager's selected cell (x = column, y = row) in the
-- *current* grid -- focusmanager.lua:323-335 reads
-- `self.layout[self.selected.y][self.selected.x]`.
--
-- The adjustment is meant to keep the focus on the same menu item after the title bar
-- rows are inserted above it.  But it is applied on top of the value the *previous*
-- merge already adjusted, and nothing ever resets it => every rebuild pushes the
-- selection further down.
--
-- How it bit us (measured on the device, 2026-11-11)
-- --------------------------------------------------
--     09:45:48  single tap detected @ 397 248
--               FocusManager: Move focus position to: 1 , 3
--               Menu:mergeTitleBarIntoLayout: Adjusted focus position ...: 1 , 5
--     09:45:49  single tap detected @ 879 411
--               Menu:mergeTitleBarIntoLayout: Adjusted focus position ...: 1 , 7
--
-- The highlight lands two rows below the item the user actually tapped, every time.
--
-- Landscape only: mergeTitleBarIntoLayout() returns early when there is no title_bar,
-- and the portrait layout has none -- the merge lines are absent from the portrait log
-- while the focus stayed put at (3, 1).  The 2026-11-10 acceptance ("tap the page-turn
-- area, it turns the page") never exercised a Menu widget -- ReaderView has none --
-- so the file manager's landscape menu was never tapped by a human until now.
--
-- The fix
-- --------
-- Make the compensation idempotent: undo the previous merge's shift before applying
-- the new one.  The guard keeps the title bar's own rows intact -- if the focus is on a
-- title bar row (row <= number of inserted rows), it must stay there, because those
-- rows are back at the top of the rebuilt grid.
--
-- The number of inserted rows is derived from the delta the original adjustment made
-- (it is the only place that knows the count), so this works for any title bar.
local ok, err = pcall(function()
    local Menu = require("ui/widget/menu")

    local orig_merge = Menu.mergeTitleBarIntoLayout

    Menu.mergeTitleBarIntoLayout = function(self)
        local merged = self._r7s_titlebar_rows_merged
        if merged and self.selected and self.selected.y > merged then
            -- Undo the previous merge's shift: the selection is expressed in the grid
            -- that *included* the title bar rows, so take them off again before the
            -- new rows go in.
            self.selected.y = self.selected.y - merged
        end

        local before = self.selected and self.selected.y
        local ret = orig_merge(self)

        if self.selected and before then
            -- The original only ever adds; the delta is exactly the row count.
            self._r7s_titlebar_rows_merged = self.selected.y - before
        end
        return ret
    end
end)

if not ok then
    -- A broken patch must never be the reason KOReader does not start.
    require("logger").warn("r7s menu focus patch: could not install:", err)
end
