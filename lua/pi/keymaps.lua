--- Global entry-point keymaps, registered once per `setup()` call.
---
--- The values live in the `keymaps` config block (`lua/pi/config.lua`); this
--- module only reads the merged table at call time and turns each enabled entry
--- into one NORMAL-mode mapping. `setup()` runs on the first π keypress of every
--- Neovim start, so registration is deliberately cheap: no I/O, no RPC, no
--- autocommand, no reading of anything but `Config.options.keymaps`. A second
--- `setup()` call registers again (with the new config) and overwrites the same
--- lhs instead of stacking duplicates.
---
--- Nothing here is buffer-local: these are the six "open π from anywhere"
--- entries. The buffer-local keys inside π windows are bound where those
--- buffers are created (`Chat`), and `doc/keymaps.md` keeps the two documented
--- apart.
local Config = require("pi.config")

---@class pi.KeymapEntry
---@field name string Field name in the `keymaps` config block
---@field label string Short label; the mapping's `desc` is `"π: " .. label`
---@field handler fun() Action run when the mapping fires

local M = {}

--- The shipped entry points, in registration order. `tasks` ships disabled
--- (`keymaps.tasks = false`, opt-in) and stays last so enabling it lands where a
--- reader of `:map` expects it.
--- Handlers reach `require("pi")` lazily so this module never participates in a
--- require cycle with the public API that calls `M.register()`.
---@type pi.KeymapEntry[]
local ENTRIES = {
    {
        name = "toggle",
        label = "toggle",
        handler = function()
            local pi = require("pi")
            pi.toggle({ layout = "side" })
            pi.focus_chat_prompt()
        end,
    },
    {
        name = "new_tab",
        label = "new tab",
        handler = function()
            require("pi").new_tab()
        end,
    },
    {
        name = "model",
        label = "model",
        handler = function()
            require("pi").select_model()
        end,
    },
    {
        name = "model_all",
        label = "model (all)",
        handler = function()
            require("pi").select_model_all()
        end,
    },
    {
        name = "sessions",
        label = "sessions",
        handler = function()
            require("pi").sessions()
        end,
    },
    {
        name = "resume",
        label = "resume",
        handler = function()
            require("pi").resume_session()
        end,
    },
    {
        name = "tree",
        label = "tree",
        handler = function()
            require("pi").tree()
        end,
    },
    {
        name = "tasks",
        label = "tasks",
        handler = function()
            require("pi").tasks()
        end,
    },
}

--- Mirror of the shipped `keymaps` defaults, used only when the merged options
--- table has no `keymaps` table at all (a plugin replacing `pi.config.options`,
--- or a `M.register()` call before `Config.setup()`), so a missing block can
--- never turn registration into an error. `lua/pi/config.lua` stays the
--- authority for the shipped values.
---@type table<string, string|boolean>
local FALLBACK = {
    global = true,
    toggle = "<leader>ap",
    new_tab = "<leader>aP",
    model = "<leader>am",
    model_all = "<leader>aM",
    sessions = "<leader>as",
    resume = "<leader>ar",
    tree = "<leader>at",
    tasks = false,
}

--- The `keymaps` config block to register from. Never nil.
---@return table<string, string|boolean>
local function keymaps_config()
    local options = Config.options
    local cfg = options and options.keymaps
    if type(cfg) ~= "table" then
        return FALLBACK
    end
    return cfg
end

--- Resolve the lhs of one entry.
---
--- `nil` means "not configured" and falls back to the shipped default, so a
--- partial table (a test or a plugin writing `Config.options.keymaps` directly)
--- behaves like an untouched config instead of silently dropping mappings.
---@param cfg table<string, string|boolean>
---@param entry pi.KeymapEntry
---@return string? lhs nil when the entry is disabled with `false`
local function resolve_lhs(cfg, entry)
    local lhs = cfg[entry.name]
    if lhs == nil then
        lhs = FALLBACK[entry.name]
    end
    if lhs == false then
        return nil
    end
    if type(lhs) ~= "string" then
        error(("pi.nvim: keymaps.%s must be a string or false, got %s"):format(entry.name, type(lhs)), 0)
    end
    return lhs
end

--- Register every enabled global entry point.
---
--- Idempotent and side-effect free beyond `vim.keymap.set`: a second call
--- overwrites the same lhs. Returns the number of mappings registered, so
--- callers (and tests) can state the expectation without scanning `:map`.
---@return integer registered
function M.register()
    local cfg = keymaps_config()
    if cfg.global == false then
        return 0
    end

    local registered = 0
    for _, entry in ipairs(ENTRIES) do
        local lhs = resolve_lhs(cfg, entry)
        if lhs then
            vim.keymap.set("n", lhs, entry.handler, { desc = "π: " .. entry.label })
            registered = registered + 1
        end
    end
    return registered
end

return M
