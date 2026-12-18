--- Window option isolation for plugin windows.
---
--- Problem: windows created from pi windows (split, tabnew) inherit pi's
--- window-local options (nonumber, signcolumn=no, etc.).
---
--- Solution: capture the user's window option defaults at setup time, before
--- any pi windows exist. On BufEnter, detect windows whose buffer is a USER
--- buffer that inherited pi's options via a multi-option fingerprint, and
--- reset them to the captured defaults. Windows showing any pi buffer
--- (filetype "pi-*") are exempt: the pi panels configure their own options.
--- Floating windows are also exempt from the full reset because plugins (such
--- as Telescope) manage their own window options and winhighlight; only
--- leaked Pi* winhighlight entries inherited from a pi float are stripped.

local M = {}

--- Options that pi sets on its windows.
---@type string[]
local OPTION_NAMES = {
    "wrap",
    "linebreak",
    "number",
    "relativenumber",
    "signcolumn",
    "foldcolumn",
    "foldenable",
    "list",
    "conceallevel",
    "concealcursor",
    "cursorline",
    "winfixbuf",
    "winfixheight",
    "winfixwidth",
    "winbar",
    "winhighlight",
    "virtualedit",
}

--- Whether a filetype belongs to a pi buffer. Every filetype in
--- pi.filetypes starts with the "pi-" prefix (pi-chat-history, pi-chat-prompt,
--- pi-chat-attachments, pi-dialog, pi-sessions, pi-diff-review), so the rule is
--- self-maintaining for current and future panels. Windows showing a pi
--- buffer keep pi's options (the panels set them explicitly at creation);
--- only user buffers that inherited pi's window options are reset.
---@param ft string filetype of the buffer being entered
---@return boolean true when the filetype is a pi buffer filetype
local function is_pi_filetype(ft)
    return ft:sub(1, 3) == "pi-"
end

--- User defaults captured at setup time.
---@type table<string, any>
local user_defaults = {}

--- Check whether a window carries pi's option fingerprint.
--- Tests options that set_win_opts always sets for UI reasons.
---@param win integer
---@return boolean
local function has_pi_fingerprint(win)
    return vim.wo[win].concealcursor == "nvic"
        and not vim.wo[win].number
        and not vim.wo[win].relativenumber
        and not vim.wo[win].cursorline
end

--- Whether a window is a floating window.
---@param win integer
---@return boolean
local function is_floating_win(win)
    local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
    return ok and type(cfg) == "table" and (cfg.relative or "") ~= ""
end

--- Strip pi-owned highlight mappings (`*:Pi<Upper>...`) from a `winhighlight`
--- string while preserving any non-pi mappings (such as Telescope's
--- `Normal:TelescopePromptNormal` or `style = "minimal"`'s `EndOfBuffer:`).
---@param winhl string
---@return string cleaned
---@return boolean changed
local function strip_pi_winhighlight(winhl)
    if winhl == "" then
        return winhl, false
    end
    local kept = {}
    local changed = false
    for _, entry in ipairs(vim.split(winhl, ",", { plain = true, trimempty = true })) do
        if entry:match(":Pi%u") then
            changed = true
        else
            kept[#kept + 1] = entry
        end
    end
    if not changed then
        return winhl, false
    end
    if #kept == 0 then
        return user_defaults.winhighlight or "", true
    end
    return table.concat(kept, ","), true
end

--- Capture user defaults and set up the BufEnter autocmd. Must be called
--- once during plugin setup, before any pi windows are opened.
function M.setup()
    for _, name in ipairs(OPTION_NAMES) do
        user_defaults[name] = vim.api.nvim_get_option_value(name, { scope = "global" })
    end

    vim.api.nvim_create_autocmd("BufEnter", {
        callback = function(ev)
            if is_pi_filetype(vim.bo[ev.buf].filetype) then
                return
            end
            local win = vim.api.nvim_get_current_win()
            if not has_pi_fingerprint(win) then
                return
            end
            if is_floating_win(win) then
                local cleaned, changed = strip_pi_winhighlight(vim.wo[win].winhighlight)
                if changed then
                    pcall(vim.api.nvim_set_option_value, "winhighlight", cleaned, { win = win })
                end
                return
            end
            for name, default in pairs(user_defaults) do
                pcall(vim.api.nvim_set_option_value, name, default, { win = win })
            end
        end,
    })
end

--- Restore the user's captured window options on `win`. Used when the
--- workspace hands a borrowed tab window back (full-tab mode): the borrowed
--- window was reconfigured for the π history render, and returning the user's
--- buffer alone would leave π's options (no number, no signcolumn, …) behind.
--- No-op when `setup()` has not captured the defaults (unit tests).
---@param win integer
function M.restore(win)
    if not win or not vim.api.nvim_win_is_valid(win) then
        return
    end
    for name, default in pairs(user_defaults) do
        pcall(vim.api.nvim_set_option_value, name, default, { win = win })
    end
end

return M
