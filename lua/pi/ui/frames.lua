--- Guarded window resizes: the only place that calls `nvim_win_set_height`
--- / `nvim_win_set_width`.
---
--- Why a guard at all: resizing a window that is the *top-level frame* of a
--- tab (a single-window tab, or the sole window of a side column) goes through
--- Neovim's `frame_setheight()` -> `frame_new_height(..., set_ch = true)`. A
--- top-level frame has no sibling to take the freed rows, so `command_height()`
--- hands them to the command line and remembers the result in its internal
--- `min_set_ch`, which pins `'cmdheight'` at the grown value: the command line
--- eats the workspace and never shrinks back. `'cmdheight'` is also tab-local,
--- and the write lands on the CURRENT tab even when the resized window lives in
--- another tab.
---
--- The guard records `vim.o.cmdheight` before the call and writes it back when
--- it moved. One value is the whole contract, and what that single write does is
--- worth stating precisely:
---   * reading `vim.o.cmdheight` and writing it back both address the current
---     tab's value;
---   * the write re-runs `command_height()`, which resets the internal
---     `min_set_ch` — the pin that made the growth permanent;
---   * it also sets the value a tab opened *afterwards* inherits (measured:
---     growing a 39-row frame raw leaves the command line at 34 rows, the guarded
---     call puts it back, and a fresh `:tabnew` starts at the restored value
---     instead of the grown one — pinned by the "nonzero 'cmdheight'" spec case).
---
--- There is deliberately no per-scope bookkeeping: Neovim exposes no read of the
--- *global value* of this tab-local option. `nvim_get_option_value("cmdheight",
--- { scope = "global" })` returns the current tab's EFFECTIVE value — the same
--- number `vim.o.cmdheight` gives (measured: the two forms agreed at every step
--- of a two-tab tab-local experiment — 0/0, 1/1, 2/2) — so a separate
--- "global" slot would be a fiction that can never differ from the local one.
---
--- Cost: one option read per call, and one write only when the value moved —
--- `Prompt:resize()` runs on every keystroke, so this stays deliberately lean.

local M = {}

---@param win integer?
---@return boolean
local function win_valid(win)
    return type(win) == "number" and vim.api.nvim_win_is_valid(win)
end

--- Put `'cmdheight'` back if the resize moved it. Never errors: a refused
--- restore must not turn a successful resize into an exception. It is still worth
--- one DEBUG line — once per session, never once per keystroke — because the
--- command line then stays grown until something else puts it back.
---@param before integer value `'cmdheight'` had before the resize
local function restore(before)
    if vim.o.cmdheight == before then
        return
    end
    local ok = pcall(function()
        vim.o.cmdheight = before
    end)
    if ok and vim.o.cmdheight == before then
        return
    end
    -- E36 "Not enough room": every neighbour of the frame is pinned, so the rows
    -- cannot be handed back right now.
    vim.notify_once(
        "pi: could not restore 'cmdheight' after a window resize (the command line may stay grown)",
        vim.log.levels.DEBUG
    )
end

--- Set a window's height without letting a top-level-frame shrink hijack
--- `'cmdheight'`. Returns `false` (instead of erroring) for a dead window.
---@param win integer? window handle
---@param height number desired height in rows
---@return boolean ok whether Neovim accepted the resize
function M.set_height(win, height)
    if not win_valid(win) then
        return false
    end
    ---@cast win integer
    ---@type integer
    local h = math.max(1, math.floor(height))
    local before = vim.o.cmdheight
    local ok = pcall(vim.api.nvim_win_set_height, win, h)
    restore(before)
    return ok
end

--- Set a window's width, guarded for uniformity with `set_height`.
---
--- Honest scope of the guard here: a width write does not reach
--- `command_height()` today (measured: a top-level frame's width can change with
--- `'cmdheight'` untouched), so the restore is a no-op on this path. The guard
--- stays so that a future frame path which does move rows is already covered, and
--- so every size write in `lua/` goes through one place.
---@param win integer? window handle
---@param width number desired width in columns
---@return boolean ok whether Neovim accepted the resize
function M.set_width(win, width)
    if not win_valid(win) then
        return false
    end
    ---@cast win integer
    ---@type integer
    local w = math.max(1, math.floor(width))
    local before = vim.o.cmdheight
    local ok = pcall(vim.api.nvim_win_set_width, win, w)
    restore(before)
    return ok
end

return M
