-- Guarded window resizes (lua/pi/ui/frames.lua).
--
-- `nvim_win_set_height()` on a window that is the TOP-LEVEL frame of a tab (a
-- single-window tab, or the sole window of a side column) makes Neovim hand the
-- rows it cannot take to `'cmdheight'` (`frame_setheight()` →
-- `frame_new_height(..., set_ch = true)`) and pin them in `min_set_ch`, so the
-- command line eats the workspace for good. `'cmdheight'` is tab-local (with a
-- global default), and the write lands on the CURRENT tab even when the resized
-- window lives in another one.
--
-- Read scope, measured rather than assumed: `vim.o.cmdheight` and
-- `nvim_get_option_value("cmdheight", { scope = "global" })` both return the
-- CURRENT tab's effective value — Neovim has no read of the global *value* of
-- this tab-local option (measured: the two forms agreed at every step of a
-- two-tab tab-local experiment — 0/0, 1/1, 2/2). The cases assert through both forms
-- for stability, not for two scopes, and the inherited value in a later tab is
-- the real second-scope effect.
--
-- The first `it` is the sentinel: if a raw frame resize no longer grows
-- `'cmdheight'` in this Neovim, the environment stopped reproducing the mechanism
-- and the rest of the file is a false green — it must fail loudly, not pass
-- quietly.
--
-- Headless note: these children run with no UI attached, so a window frame does
-- not follow `'lines'` reliably — a frame that is larger than the 24-row screen
-- cannot hand rows back at all (the restore is refused), and a frame that is in
-- sync may follow a `'lines'` write down, which collapses a staged shrink into a
-- no-op. The cases therefore stage `'lines'` relative to the rows the window
-- actually owns and, where the environment collapses the staging, say so instead
-- of pretending. Never ask for a redraw here — with no UI attached it crashes.

local Frames = require("pi.ui.frames")
local Sidebar = require("pi.ui.sidebar")
local Workspace = require("pi.ui.workspace")

--- `'cmdheight'` through the scope-explicit read.
---
--- NOT a second scope: for this tab-local option Neovim returns the current
--- tab's effective value from `{ scope = "global" }` too (measured), so this is
--- the same number as `vim.o.cmdheight` read through a second API path — it
--- catches a write that went somewhere unexpected, not a differing global value.
---@return integer
local function global_cmdheight()
    return vim.api.nvim_get_option_value("cmdheight", { scope = "global" })
end

--- Put the option back to 0 (one write resets both the value and the pin).
local function clear_cmdheight()
    vim.o.cmdheight = 0
end

--- Pick a `'lines'` whose column budget for `n` stacked windows is `target`
--- rows. The next sizing pass then asks for FEWER rows than the window owns,
--- i.e. a top-level-frame shrink — the case that grows `'cmdheight'`.
---@param target integer wanted column budget in rows
---@param n integer windows the column will hold (see Sidebar.height_budget)
---@return integer lines
local function lines_for_budget(target, n)
    for lines = target, target + 12 do
        vim.o.lines = lines
        if Sidebar.height_budget(n) == target then
            return lines
        end
    end
    error("no 'lines' yields a " .. target .. "-row budget for " .. n .. " window(s)")
end

---@type {lines: integer, columns: integer, cmdheight: integer, laststatus: integer, showtabline: integer}
local saved

local function reset_geometry()
    Workspace._reset()
    Sidebar._reset()
    pcall(vim.cmd, "silent! tabonly")
    pcall(vim.cmd, "silent! only")
end

describe("pi.ui.frames", function()
    before_each(function()
        saved = {
            lines = vim.o.lines,
            columns = vim.o.columns,
            cmdheight = vim.o.cmdheight,
            laststatus = vim.o.laststatus,
            showtabline = vim.o.showtabline,
        }
        reset_geometry()
        vim.o.lines = 40
        vim.o.columns = 120
        vim.o.cmdheight = 0
        vim.o.laststatus = 3
    end)

    after_each(function()
        reset_geometry()
        vim.o.lines = saved.lines
        vim.o.columns = saved.columns
        vim.o.laststatus = saved.laststatus
        vim.o.showtabline = saved.showtabline
        vim.o.cmdheight = saved.cmdheight
    end)

    -- Recorded, not asserted: the recipe below is a genuine RED/GREEN pair for
    -- this guard, but only outside the plenary harness. Measured with
    -- `nvim --headless -u NONE -l` on a fresh editor (frame 22 rows, 'lines' 40,
    -- cmdheight 0): `Sidebar.claim` asks for the 39-row budget, the frame grows
    -- 22 -> 38 and the command line takes the rest — cmdheight 1/1 with a bare
    -- `pcall(nvim_win_set_height)`, cmdheight 0/0 through `Frames.set_height`.
    -- It cannot run here: a plenary child honours `'lines'`, so the sole frame
    -- window of the tab is always exactly at the budget (measured h=39,
    -- budget=39 before the claim, and a guarded shrink to 10 rows is a no-op
    -- because a sole frame window cannot be shorter than its tab). The same
    -- precondition IS reachable for a window in a non-current tab, which is what
    -- the cross-tab case below covers.
    pending("keeps 'cmdheight' at 0 for a Sidebar.claim whose budget ran ahead of the frame", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local win = vim.api.nvim_get_current_win()
        -- Headless frames do not follow 'lines', so setting it down and back up
        -- leaves the window taller than the budget the layout math will ask for —
        -- exactly the 'budget arrived before the layout' precondition from the bug.
        vim.o.lines = 60
        vim.o.lines = 40
        clear_cmdheight()
        Sidebar.claim(tab, "left", "sessions", win)
        assert.are.equal(0, vim.o.cmdheight, "tab-local 'cmdheight' stays 0")
        assert.are.equal(0, global_cmdheight(), "global 'cmdheight' stays 0")
        assert.is_true(vim.api.nvim_win_get_height(win) >= 3, "the panel is still usable")
    end)

    it("SENTINEL: a raw top-level-frame resize really grows 'cmdheight' here", function()
        local win = vim.api.nvim_get_current_win()
        assert.are.equal(1, #vim.api.nvim_tabpage_list_wins(0), "the tab must own a single frame window")

        clear_cmdheight()
        vim.api.nvim_win_set_height(win, 5)

        assert.is_true(vim.o.cmdheight > 0, "raw frame shrink must grow 'cmdheight' (the mechanism under test)")
        assert.is_true(global_cmdheight() > 0, "the global scope must grow too")
        clear_cmdheight()
    end)

    it("keeps 'cmdheight' at 0 when a top-level frame is resized", function()
        local win = vim.api.nvim_get_current_win()
        clear_cmdheight()

        assert.is_true(Frames.set_height(win, 5))
        assert.are.equal(0, vim.o.cmdheight, "tab-local 'cmdheight' stays 0")
        assert.are.equal(0, global_cmdheight(), "global 'cmdheight' stays 0")
        assert.is_true(vim.api.nvim_win_is_valid(win), "the window survives the resize")

        assert.is_true(Frames.set_width(win, 60))
        assert.are.equal(0, vim.o.cmdheight, "a width request leaves 'cmdheight' alone")
        assert.are.equal(0, global_cmdheight())
        -- A sole frame window cannot be smaller than the tab, so WHICH size it
        -- ends up with is Neovim's business (the rows/columns the guard hands
        -- back go straight to it). The exact sizes are asserted below, where a
        -- sibling can absorb them.
        assert.is_true(vim.api.nvim_win_get_height(win) >= 5)
        assert.is_true(vim.api.nvim_win_get_width(win) >= 5)
    end)

    it("keeps the user's own nonzero 'cmdheight', and what a later tab inherits", function()
        local win = vim.api.nvim_get_current_win()
        -- A user who runs with a command line of two rows: the raw frame resize
        -- grows it far past that (34 rows on a 39-row frame, measured), and the
        -- pin then makes the growth survive even a later `ch=2`-looking setup.
        vim.o.cmdheight = 2

        assert.is_true(Frames.set_height(win, 5))
        assert.are.equal(2, vim.o.cmdheight, "the user's own 'cmdheight' survives the resize")

        -- The second, real cross-scope effect: the default a later tab inherits.
        vim.cmd("tabnew")
        assert.are.equal(2, vim.o.cmdheight, "a tab opened afterwards inherits the same value")

        pcall(vim.cmd, "silent! tabclose")
        clear_cmdheight()
    end)

    it("applies the requested height exactly when a sibling can absorb the rows", function()
        vim.cmd("split")
        local win = vim.api.nvim_get_current_win()
        clear_cmdheight()

        assert.is_true(Frames.set_height(win, 5))
        assert.are.equal(5, vim.api.nvim_win_get_height(win), "the requested height still applies")
        assert.are.equal(0, vim.o.cmdheight)
        assert.are.equal(0, global_cmdheight())
    end)

    it("applies the requested width exactly when a sibling can absorb the columns", function()
        vim.cmd("vsplit")
        local win = vim.api.nvim_get_current_win()
        clear_cmdheight()

        assert.is_true(Frames.set_width(win, 30))
        assert.are.equal(30, vim.api.nvim_win_get_width(win), "the requested width still applies")
        assert.are.equal(0, vim.o.cmdheight)
        assert.are.equal(0, global_cmdheight())
    end)

    it("keeps 'cmdheight' at 0 for the sole window of a side column (Sidebar.restack)", function()
        -- The user-facing shape: a panel with a winbar owning the whole tab
        -- height, then a restack that asks for fewer rows than it owns. A FRESH
        -- tab is used because rows only stay within the physical screen (24 with
        -- no UI attached) when 'lines' was small before the tab appeared.
        --
        -- Honest limit: a headless frame can resync itself to the 'lines' the
        -- staging writes, in which case the request equals the rows the window
        -- already has and this case degenerates to a smoke check on the real
        -- call site. The RED proof for the SAME call site (Sidebar.restack →
        -- Frames.set_height) is the cross-tab case below, where 'lines' writes
        -- cannot resync the other tab's frame.
        vim.o.lines = 23
        clear_cmdheight()
        vim.cmd("tabnew")
        local tab = vim.api.nvim_get_current_tabpage()
        local win = vim.api.nvim_get_current_win()
        vim.wo[win].winbar = "bar"
        local budget = math.max(3, vim.api.nvim_win_get_height(win) - 5)
        lines_for_budget(budget, 1)
        clear_cmdheight()

        Sidebar.claim(tab, "left", "sessions", win)

        assert.are.equal(0, vim.o.cmdheight, "tab-local 'cmdheight' stays 0")
        assert.are.equal(0, global_cmdheight(), "global 'cmdheight' stays 0")
        local h = vim.api.nvim_win_get_height(win)
        assert.is_true(h >= 3, "the panel window is still usable (got " .. tostring(h) .. ")")
        assert.is_true(h <= budget, "the panel does not exceed its share of the column (" .. budget .. ")")
        pcall(vim.cmd, "silent! tabclose")
    end)

    it("keeps 'cmdheight' at 0 through a Workspace.apply geometry pass", function()
        local tab = vim.api.nvim_get_current_tabpage()
        local center = Workspace.acquire_center(tab, { full_tab = "never", position = "left", width = 40 })
        assert.is_true(vim.api.nvim_win_is_valid(center.win))
        vim.cmd("belowright 5split")
        local prompt = vim.api.nvim_get_current_win()
        clear_cmdheight()

        Workspace.register_chat(tab, {
            history = center.win,
            prompt = prompt,
            prompt_height = function()
                return 5
            end,
        })
        local before = vim.api.nvim_win_get_height(center.win)

        -- Shrink the editor, then run the pass again: every chat window is
        -- re-sized from the smaller budget.
        local budget = math.max(10, before - 10)
        lines_for_budget(budget, 2)
        Workspace.apply(tab)

        assert.are.equal(0, vim.o.cmdheight, "tab-local 'cmdheight' stays 0")
        assert.are.equal(0, global_cmdheight(), "global 'cmdheight' stays 0")
        local hh = vim.api.nvim_win_get_height(center.win)
        assert.is_true(hh < before, "the pass really shrank the history window (" .. before .. " -> " .. hh .. ")")
        assert.is_true(hh >= 3, "history keeps at least three rows (got " .. tostring(hh) .. ")")
        assert.is_true(hh <= budget, "history does not exceed the column budget")
    end)

    it("keeps the CURRENT tab's 'cmdheight' at 0 when the resized window lives in another tab", function()
        vim.cmd("tabnew")
        local other_tab = vim.api.nvim_get_current_tabpage()
        local other_win = vim.api.nvim_get_current_win()
        vim.cmd("tabprevious")
        assert.are_not.equal(vim.api.nvim_get_current_tabpage(), other_tab, "the window must live in another tab")

        -- Two tabpages show the tabline, so the budget is solved for that layout.
        local budget = math.max(3, vim.api.nvim_win_get_height(other_win) - 5)
        lines_for_budget(budget, 1)
        clear_cmdheight()

        Sidebar.claim(other_tab, "left", "sessions", other_win)

        assert.are.equal(0, vim.o.cmdheight, "the current tab's 'cmdheight' stays 0")
        assert.are.equal(0, global_cmdheight(), "the global scope stays 0")

        pcall(vim.cmd, "silent! tabclose")
    end)

    it("resets the pin, so a later raw resize does not bring the growth back", function()
        local win = vim.api.nvim_get_current_win()
        clear_cmdheight()
        assert.is_true(Frames.set_height(win, 5))
        assert.are.equal(0, vim.o.cmdheight)

        -- With `min_set_ch` still pinned, the next plain `:resize` restores the
        -- grown command line; the guard's restore must have reset it.
        vim.cmd("split")
        vim.cmd("resize 10")
        assert.are.equal(0, vim.o.cmdheight, "a plain :resize keeps 'cmdheight' at 0")
        assert.are.equal(0, global_cmdheight())
    end)
end)
