-- `Sidebar.height_budget(n)` must equal the rows the tab really gives a column
-- of n stacked windows: no more (a request above the real budget is silently
-- clipped by Neovim, so one panel ends up a row short) and no less (a wasted
-- row). Measured on Neovim v0.12.6 (this headless harness agrees with a tmux
-- 80x24 TUI, `cmdheight=0`, `showtabline=0`):
--   laststatus 0: n=1 -> 0 rows, n>=2 -> n-1 rows
--   laststatus 1: n=1 -> 0 rows, n>=2 -> n rows
--   laststatus 2: n rows
--   laststatus 3: n rows (n-1 split boundaries + the one global statusline)
local Sidebar = require("pi.ui.sidebar")

local function reset()
    Sidebar._reset()
    pcall(vim.cmd, "silent! tabonly")
    pcall(vim.cmd, "silent! only")
end

--- Rows the n windows stacked in the current tab actually occupy.
---@param n integer
---@return integer
local function stacked_rows(n)
    local wins = vim.api.nvim_tabpage_list_wins(0)
    assert.equals(n, #wins, "the tab holds exactly the n stacked windows")
    local sum = 0
    for _, win in ipairs(wins) do
        sum = sum + vim.api.nvim_win_get_height(win)
    end
    return sum
end

describe("pi.ui.sidebar height budget", function()
    local saved

    before_each(function()
        saved = {
            lines = vim.o.lines,
            columns = vim.o.columns,
            cmdheight = vim.o.cmdheight,
            laststatus = vim.o.laststatus,
            showtabline = vim.o.showtabline,
        }
        reset()
        vim.o.lines = 40
        vim.o.columns = 120
        vim.o.cmdheight = 0
        vim.o.showtabline = 0 -- no tabline row in the equation
    end)

    after_each(function()
        reset()
        vim.o.lines = saved.lines
        vim.o.columns = saved.columns
        vim.o.cmdheight = saved.cmdheight
        vim.o.laststatus = saved.laststatus
        vim.o.showtabline = saved.showtabline
    end)

    for _, laststatus in ipairs({ 0, 1, 2, 3 }) do
        for _, n in ipairs({ 1, 2, 3 }) do
            it(("laststatus=%d n=%d: the budget is the rows the column occupies"):format(laststatus, n), function()
                -- BEFORE the splits: the option decides how many rows the column
                -- spends on statuslines, so it must be set first.
                vim.o.laststatus = laststatus
                for _ = 2, n do
                    vim.cmd("split")
                end
                assert.are.equal(stacked_rows(n), Sidebar.height_budget(n))
            end)
        end
    end
end)
