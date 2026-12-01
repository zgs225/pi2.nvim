-- Global entry-point keymaps (`keymaps` config → lua/pi/keymaps.lua): setup()
-- registers seven NORMAL-mode mappings by default (`tasks` ships disabled and is
-- opt-in), each entry can be toggled on its own, and `keymaps.global = false`
-- registers nothing at all.
--
-- The assertions read the mapping table (`maparg` / `nvim_get_keymap`), never
-- the handlers: firing `<leader>ap` would spawn the RPC backend.

local Config = require("pi.config")
local Keymaps = require("pi.keymaps")

--- The shipped entry points: config key, default lhs, expected `desc`.
---@type { name: string, lhs: string, desc: string }[]
local ENTRIES = {
    { name = "toggle", lhs = "<leader>ap", desc = "π: toggle" },
    { name = "new_tab", lhs = "<leader>aP", desc = "π: new tab" },
    { name = "model", lhs = "<leader>am", desc = "π: model" },
    { name = "model_all", lhs = "<leader>aM", desc = "π: model (all)" },
    { name = "sessions", lhs = "<leader>as", desc = "π: sessions" },
    { name = "resume", lhs = "<leader>ar", desc = "π: resume" },
    { name = "tree", lhs = "<leader>at", desc = "π: tree" },
}

--- The mapping for `lhs` in `mode`, or nil when it is not mapped.
---@param lhs string
---@param mode? string
---@return table?
local function mapping(lhs, mode)
    local map = vim.fn.maparg(lhs, mode or "n", false, true)
    if map == nil or vim.tbl_isempty(map) then
        return nil
    end
    return map
end

--- Every NORMAL-mode mapping carrying the `π: ` desc prefix.
---@return table[]
local function pi_maps()
    return vim.tbl_filter(function(map)
        return (map.desc or ""):find("π: ", 1, true) == 1
    end, vim.api.nvim_get_keymap("n"))
end

describe("global entry-point keymaps", function()
    after_each(function()
        -- Everything this spec registers carries the `π: ` prefix, including
        -- the custom lhs its cases pick, so one sweep restores a clean editor.
        for _, map in ipairs(pi_maps()) do
            pcall(vim.keymap.del, "n", map.lhs)
        end
        Config.setup({})
    end)

    it("registers all seven in normal mode with the default config", function()
        Config.setup({})
        assert.equals(7, Keymaps.register())

        for _, entry in ipairs(ENTRIES) do
            local map = mapping(entry.lhs)
            assert.is_not_nil(map, entry.lhs .. " must be mapped")
            assert.equals(entry.desc, map.desc)
            assert.equals("n", map.mode)
            assert.equals("function", type(map.callback), entry.lhs .. " must call a Lua handler")
            -- Normal mode only: no visual/insert/operator-pending variant.
            assert.is_nil(mapping(entry.lhs, "v"), entry.lhs .. " must not be a visual mapping")
            assert.is_nil(mapping(entry.lhs, "i"), entry.lhs .. " must not be an insert mapping")
        end
    end)

    it("registers nothing with keymaps.global = false", function()
        Config.setup({ keymaps = { global = false } })
        assert.equals(0, Keymaps.register())
        for _, entry in ipairs(ENTRIES) do
            assert.is_nil(mapping(entry.lhs), entry.lhs .. " must stay unbound")
        end
        assert.equals(0, #pi_maps())
    end)

    it("skips only the entry set to false", function()
        Config.setup({ keymaps = { model = false } })
        assert.equals(6, Keymaps.register())
        for _, entry in ipairs(ENTRIES) do
            local map = mapping(entry.lhs)
            if entry.name == "model" then
                assert.is_nil(map, "the disabled entry must not be registered")
            else
                assert.is_not_nil(map, entry.lhs .. " must still be registered")
                assert.equals(entry.desc, map.desc)
            end
        end
    end)

    it("ships the background-task panel disabled", function()
        Config.setup({})
        Keymaps.register()
        assert.is_false(Config.options.keymaps.tasks)
        for _, map in ipairs(pi_maps()) do
            assert.is_not_equal("π: tasks", map.desc, "no mapping may claim the task panel by default")
        end
    end)

    it("binds the background-task panel when asked to", function()
        Config.setup({ keymaps = { tasks = "<F8>" } })
        assert.equals(8, Keymaps.register())
        assert.equals("π: tasks", (mapping("<F8>") or {}).desc)
    end)

    it("honours a custom lhs", function()
        Config.setup({ keymaps = { toggle = "<F5>" } })
        assert.equals(7, Keymaps.register())

        local custom = mapping("<F5>")
        assert.is_not_nil(custom, "the configured lhs must be the registered one")
        assert.equals("π: toggle", custom.desc)
        assert.is_nil(mapping("<leader>ap"), "the default lhs must not be registered as well")
    end)

    it("registers twice without error or duplicate", function()
        Config.setup({})
        assert.equals(7, Keymaps.register())
        assert.equals(7, Keymaps.register())
        assert.equals(7, #pi_maps())
        for _, entry in ipairs(ENTRIES) do
            assert.equals(entry.desc, mapping(entry.lhs).desc)
        end
    end)

    it("falls back to the defaults when there is no keymaps table", function()
        Config.setup({})
        Config.options.keymaps = nil

        assert.equals(7, Keymaps.register())
        for _, entry in ipairs(ENTRIES) do
            local map = mapping(entry.lhs)
            assert.is_not_nil(map, entry.lhs .. " must fall back to its default")
            assert.equals(entry.desc, map.desc)
        end
    end)

    it("is called by setup() on every call", function()
        -- `setup()` is the only caller; stub the one startup step that reads the
        -- user's real session store so the spec stays hermetic (G17) and fast.
        local original = package.loaded["pi.subsessions"]
        package.loaded["pi.subsessions"] = { rebuild_statuses = function() end }
        local ok, err = pcall(function()
            local pi = require("pi")

            pi.setup({ keymaps = { sessions = "<F6>" } })
            assert.equals("π: sessions", (mapping("<F6>") or {}).desc)

            -- A live re-setup re-registers with the new config.
            pi.setup({ keymaps = { sessions = "<F7>" } })
            assert.equals("π: sessions", (mapping("<F7>") or {}).desc)
        end)
        package.loaded["pi.subsessions"] = original
        assert(ok, err)
    end)
end)
