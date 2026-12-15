-- The shipped default configuration.
--
-- Three contracts, all observed through `require("pi.config")` (the defaults'
-- runtime shape) and `require("pi.ui.sidebar")` (the stacking they feed):
--
--   1. the default values a bare `setup({})` hands the user — the "works out of
--      the box" interface promise;
--   2. `models` backward compatibility: the pre-named-domain shorthands
--      (`models = { "a", "b" }` and `models = "a"`) are normalised into
--      `{ cycle = <value> }` once, during the merge, so every reader only sees
--      `pi.ModelsConfig`;
--   3. the side-panel `order` values, and the fact that an explicit order
--      overrides the sidebar ORDER map.
--
-- The structural half (defaults table vs `---@class` vs doc/configuration.md)
-- is not repeated here: `make check`'s G19 two-way walk owns it.

local Config = require("pi.config")
local Sidebar = require("pi.ui.sidebar")

describe("config defaults", function()
    before_each(function()
        Config.setup({})
    end)

    after_each(function()
        Config.setup({})
    end)

    describe("interface defaults", function()
        it("right-aligns user messages", function()
            assert.are.equal("right", Config.options.user_message_align)
            assert.are.equal(0.75, Config.options.user_message_max_width)
            assert.are.equal(24, Config.options.user_message_min_width)
        end)

        it("starts the startup block collapsed", function()
            assert.is_false(Config.options.expand_startup_details)
        end)

        it("cycles the prompt thinking level with <Tab>", function()
            assert.are.equal("<Tab>", Config.options.prompt.keys.cycle_thinking)
        end)

        it("carves the chat column out of the left edge at 55% width", function()
            local side = Config.resolve_side_layout()
            assert.are.equal("left", side.position)
            assert.are.equal(0.55, side.width)
        end)

        it("sizes the float layout in columns with a taller height", function()
            local float = Config.resolve_float_layout()
            assert.are.equal(120, float.width)
            assert.are.equal(0.85, float.height)
        end)

        it("ships the text-first statusline defaults", function()
            local statusline = Config.options.statusline
            local components = statusline.components
            assert.are.same({ "model", " · ", "thinking" }, statusline.layout.right)
            assert.is_true(components.thinking.colored)
            assert.is_false(components.thinking.icon)
            assert.are.equal("off", components.thinking.levels.off.text)
            assert.are.equal("minimal", components.thinking.levels.minimal.text)
            assert.are.equal("low", components.thinking.levels.low.text)
            assert.are.equal("medium", components.thinking.levels.medium.text)
            assert.are.equal("high", components.thinking.levels.high.text)
            assert.are.equal("xhigh", components.thinking.levels.xhigh.text)
            assert.are.equal("max", components.thinking.levels.max.text)
            assert.is_false(components.model.icon)
            assert.are.equal("ambiguous", components.model.provider)
            assert.are.equal("cpa", components.model.provider_aliases.cliproxyapi)
            assert.are.equal("near", components.compaction.countdown)
            -- `near` still starts at 80% of the auto-compaction threshold.
            assert.are.equal(80, components.compaction.near)
        end)

        it("opens the sessions list, the plan and the task panel with the chat", function()
            assert.is_true(Config.options.sessions_list.auto_open)

            local todo_panel = Config.options.todo.panel
            assert.is_true(todo_panel.auto_open)
            assert.is_true(todo_panel.open_with_chat)

            assert.is_true(Config.options.tasks_panel.auto_open)
            assert.is_true(Config.options.tasks_panel.open_with_chat)
        end)

        it("sizes every side column as a fifth of the editor", function()
            assert.are.equal(0.2, Config.options.sessions_list.width)
            assert.are.equal(0.2, Config.options.todo.panel.width)
            assert.are.equal(0.2, Config.options.tasks_panel.width)
        end)

        it("registers the global entry keymaps by default", function()
            local keymaps = Config.options.keymaps
            assert.is_true(keymaps.global)
            assert.are.equal("<leader>ap", keymaps.toggle)
            assert.are.equal("<leader>aP", keymaps.new_tab)
            assert.are.equal("<leader>am", keymaps.model)
            assert.are.equal("<leader>aM", keymaps.model_all)
            assert.are.equal("<leader>as", keymaps.sessions)
            assert.are.equal("<leader>ar", keymaps.resume)
            assert.are.equal("<leader>at", keymaps.tree)
            -- The task panel is a power tool, not an entry point: opt-in.
            assert.is_false(keymaps.tasks)
        end)

        it("stacks the side panels sessions < todo < tasks < compactions", function()
            assert.are.equal(1, Config.options.sessions_list.order)
            assert.are.equal(2, Config.options.todo.panel.order)
            assert.are.equal(3, Config.options.tasks_panel.order)
            assert.are.equal(4, Config.options.compaction.panel.order)
        end)

        it("drops the two personalised verb pairs, keeping the Friday easter egg", function()
            ---@type string[]
            local active = {}
            for _, pair in ipairs(Config.options.verbs.pairs) do
                active[#active + 1] = pair[1]
            end

            assert.are.equal(15, #active)
            assert.is_true(vim.tbl_contains(active, "Deploying on Friday"))
            for _, dropped in ipairs({ "Opening kournikova.jpg", "Making your codebase great again" }) do
                assert.is_false(vim.tbl_contains(active, dropped), "verb pair not dropped: " .. dropped)
            end
        end)
    end)

    describe("models normalisation", function()
        it("defaults to an unset domain (nil = the engine's own lists)", function()
            local models = Config.options.models
            assert.are.equal("table", type(models))
            assert.is_nil(models.cycle)
            assert.is_nil(models.default)
            assert.is_nil(models.thinking)
        end)

        it("lifts the array shorthand into cycle", function()
            Config.setup({ models = { "a", "b" } })
            assert.are.same({ "a", "b" }, Config.options.models.cycle)
            assert.is_nil(Config.options.models.default)
        end)

        it("lifts the bare-string shorthand into a one-entry cycle list", function()
            Config.setup({ models = "a" })
            assert.are.same({ "a" }, Config.options.models.cycle)
        end)

        it("keeps the named-domain shape as written", function()
            Config.setup({ models = { cycle = { "c" }, default = "p/m", thinking = "high" } })
            local models = Config.options.models
            assert.are.same({ "c" }, models.cycle)
            assert.are.equal("p/m", models.default)
            assert.are.equal("high", models.thinking)
        end)

        it("lifts a single table entry and a bare cycle string into lists", function()
            Config.setup({ models = { "a" } })
            assert.are.equal(1, #Config.options.models.cycle)

            Config.setup({ models = { cycle = "c" } })
            assert.are.same({ "c" }, Config.options.models.cycle)
        end)

        it("does not mutate the table the caller passed", function()
            local user = { models = { "a", "b" } }
            Config.setup(user)
            assert.are.same({ "a", "b" }, user.models)
        end)
    end)
end)

-- Real splits, like tests/sidebar_spec.lua: the registry keys panels by window
-- handle, so the panels have to exist before an order can be observed.
describe("side panel order", function()
    ---@return integer
    local function new_left_win()
        vim.cmd("topleft 30vsplit")
        return vim.api.nvim_get_current_win()
    end

    ---@param win integer
    ---@return integer
    local function split_below(win)
        vim.api.nvim_set_current_win(win)
        vim.cmd("split")
        return vim.api.nvim_get_current_win()
    end

    ---@param edge pi.SidebarEdge
    ---@return string[]
    local function keys(edge)
        ---@type string[]
        local out = {}
        for _, panel in ipairs(Sidebar.panels(1, edge)) do
            out[#out + 1] = panel.key
        end
        return out
    end

    local function cleanup()
        Sidebar._reset()
        pcall(vim.cmd, "only")
    end

    before_each(cleanup)
    after_each(cleanup)

    it("stacks todo above tasks without any order override", function()
        local w1 = new_left_win()
        local w2 = split_below(w1)
        local w3 = split_below(w2)
        -- Claim in the least helpful order: tasks first, then todo.
        Sidebar.claim(1, "left", "tasks", w3)
        Sidebar.claim(1, "left", "todo", w2)
        Sidebar.claim(1, "left", "sessions", w1)

        assert.are.same({ "sessions", "todo", "tasks" }, keys("left"))
    end)

    it("honours a configured order over the ORDER map", function()
        local w1 = new_left_win()
        local w2 = split_below(w1)
        -- sessions_list.order = 1 by default; a user order of 9 pushes it below
        -- the tasks panel (3).
        Sidebar.claim(1, "left", "sessions", w1, { order = 9 })
        Sidebar.claim(1, "left", "tasks", w2)

        assert.are.same({ "tasks", "sessions" }, keys("left"))
    end)

    it("resolves the configured order values through Config", function()
        Config.setup({ sessions_list = { order = 3 }, tasks_panel = { order = 1 }, todo = { panel = { order = 2 } } })
        local w1 = new_left_win()
        local w2 = split_below(w1)
        local w3 = split_below(w2)
        Sidebar.claim(1, "left", "sessions", w1, { order = Config.options.sessions_list.order })
        Sidebar.claim(1, "left", "tasks", w2, { order = Config.options.tasks_panel.order })
        Sidebar.claim(1, "left", "todo", w3, { order = Config.options.todo.panel.order })

        assert.are.same({ "tasks", "todo", "sessions" }, keys("left"))
        Config.setup({})
    end)
end)
