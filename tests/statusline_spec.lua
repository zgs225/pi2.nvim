-- Unit tests for pi.ui.chat.statusline: center group placement, spinner/queue
-- components, abort priority chain, and the G22 pad-scan gate.

local Config = require("pi.config")
local StatusLine = require("pi.ui.chat.statusline")

local ns = vim.api.nvim_create_namespace("pi-statusline")

describe("statusline", function()
    local buf
    local sl
    local saved_statusline_cfg

    before_each(function()
        saved_statusline_cfg = Config.options.statusline
        buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_win_set_buf(0, buf)
        sl = StatusLine.new(buf, 1, function()
            return 0
        end)
    end)

    after_each(function()
        Config.options.statusline = saved_statusline_cfg
        -- Truncation tests shrink the window via a temporary split; restore
        -- a single full-width window (no-op when nothing was split).
        pcall(vim.cmd.silent, "only")
        vim.api.nvim_win_set_width(0, 80)
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end)

    --- Concatenated text of the status row (last virt_line of the extmark).
    local function status_row()
        local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
        assert.are.equal(1, #marks, "expected exactly one statusline extmark")
        local virt_lines = marks[1][4].virt_lines
        assert.is_table(virt_lines)
        local row = virt_lines[#virt_lines]
        local text = ""
        for _, chunk in ipairs(row) do
            text = text .. chunk[1]
        end
        return text, row
    end

    local function busy_model(overrides)
        local m = { frame = "-", text = "Working…", elapsed = "", thinking = false }
        if overrides then
            for k, v in pairs(overrides) do
                m[k] = v
            end
        end
        return m
    end

    it("exposes extension status values via the getter", function()
        assert.is_nil(sl:extension_status("pi-title"))
        sl:set_extension_status("pi-title", "generating")
        assert.are.equal("generating", sl:extension_status("pi-title"))
        sl:set_extension_status("pi-title", nil)
        assert.is_nil(sl:extension_status("pi-title"))
    end)

    it("hides the spinner component when idle", function()
        local text = status_row()
        assert.is_nil(text:find("Working", 1, true))
    end)

    it("renders the busy spinner centered", function()
        sl:set_busy(busy_model())
        local text = status_row()
        local body = "-  Working…"
        local s = text:find(body, 1, true)
        assert.is_not_nil(s, "spinner text should be present")
        local width = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].width
        local expect = math.floor((width - vim.fn.strdisplaywidth(body)) / 2)
        assert.are.equal(expect, s - 1)
    end)

    it("renders elapsed time and thinking suffix as separate chunks", function()
        sl:set_busy(busy_model({ elapsed = " 12s", thinking = true }))
        local text = status_row()
        assert.is_not_nil(text:find(" 12s", 1, true))
        assert.is_not_nil(text:find(Config.options.labels.thinking, 1, true))
    end)

    it("clears the spinner when busy becomes nil", function()
        sl:set_busy(busy_model())
        sl:set_busy(nil)
        local text = status_row()
        assert.is_nil(text:find("Working", 1, true))
    end)

    it("abort hint replaces the spinner; aborted notice outranks both", function()
        sl:set_busy(busy_model())
        sl:set_abort_hint("Press <Esc> again to abort")
        local text = status_row()
        assert.is_not_nil(text:find("Press <Esc>", 1, true))
        assert.is_nil(text:find("Working", 1, true))

        sl:set_aborted_notice("Aborted")
        text = status_row()
        assert.is_not_nil(text:find("Aborted", 1, true))
        assert.is_nil(text:find("Press <Esc>", 1, true))

        sl:clear_aborted_notice()
        text = status_row()
        assert.is_not_nil(text:find("Press <Esc>", 1, true))

        sl:clear_abort_hint()
        text = status_row()
        assert.is_not_nil(text:find("Working", 1, true))
    end)

    it("shows the queue count only when non-zero", function()
        assert.is_nil(status_row():find("⏵", 1, true))
        sl:set_queue_count(2)
        local text = status_row()
        assert.is_not_nil(text:find("⏵ 2", 1, true))
        sl:set_queue_count(0)
        assert.is_nil(status_row():find("⏵", 1, true))
    end)

    it("attention: a minimized request swaps the icon for the hidden glyph", function()
        local Attention = require("pi.attention")
        local real_count, real_hidden = Attention.count, Attention.hidden_count
        local count, minimized = 1, 0
        Attention.count = function()
            return count
        end
        Attention.hidden_count = function()
            return minimized
        end

        local ok, err = pcall(function()
            local cfg = Config.options.statusline.components.attention
            sl:render()
            assert.is_not_nil(status_row():find(cfg.icon, 1, true), "an unopened request keeps the bell icon")

            -- Every pending request minimized (an ask closed with `q`): nothing
            -- will reopen it on its own, so the glyph says "waiting for you".
            minimized = 1
            sl:render()
            local icon = status_row()
            assert.is_not_nil(icon:find(cfg.hidden_icon, 1, true))
            assert.is_nil(icon:find(cfg.icon, 1, true))

            -- One of two minimized is not "all minimized": the bell stays.
            count, minimized = 2, 1
            sl:render()
            assert.is_not_nil(status_row():find(cfg.icon, 1, true))

            -- counter mode reports the number, whatever the glyph would be.
            Config.options.statusline.components.attention = { counter = true }
            sl:render()
            assert.is_not_nil(status_row():find("2", 1, true))
        end)

        Attention.count, Attention.hidden_count = real_count, real_hidden
        assert.is_true(ok, tostring(err))
    end)

    it("compaction is in the default layout and shows the label icon when auto-compaction is on", function()
        local icon = Config.options.labels.compaction
        assert.is_not_nil(icon)
        -- Default layout (Config.options.statusline untouched by the test).
        assert.is_nil(status_row():find(icon, 1, true))
        sl:update_state({ autoCompactionEnabled = true })
        local text = status_row()
        assert.is_not_nil(text:find(icon, 1, true))
        sl:update_state({ autoCompactionEnabled = false })
        assert.is_nil(status_row():find(icon, 1, true))
    end)

    it("center wins over a wide left group (left is truncated)", function()
        Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
            layout = {
                left = {
                    function()
                        return string.rep("L", 70)
                    end,
                },
            },
        })
        sl:set_busy(busy_model())
        local text = status_row()
        local body = "-  Working…"
        local s = text:find(body, 1, true)
        assert.is_not_nil(s)
        -- Left group must end at least min_gap columns before the center start.
        local left_end = text:find("[^L ]")
        local l_run_end = 0
        for i = 1, #text do
            if text:sub(i, i) == "L" then
                l_run_end = i
            end
        end
        assert.is_true(l_run_end > 0, "some of the left group should remain")
        assert.is_true(l_run_end < s - 1, "left must be truncated before the center group")
        assert(left_end or true)
    end)

    it("skips nvim_win_text_height when prompt lines fill the window (G22)", function()
        local text_rows = vim.api.nvim_win_get_height(0)
        local lines = {}
        for i = 1, text_rows + 10 do
            lines[i] = "line " .. i
        end
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

        local orig = vim.api.nvim_win_text_height
        local calls = 0
        ---@diagnostic disable-next-line: duplicate-set-field
        vim.api.nvim_win_text_height = function(...)
            calls = calls + 1
            return orig(...)
        end
        local ok = pcall(function()
            sl:set_busy(busy_model())
        end)
        vim.api.nvim_win_text_height = orig
        assert.is_true(ok)
        assert.are.equal(0, calls)
    end)

    it("model component: bare id until a matching ambiguity suffix is pushed", function()
        sl:update_state({ model = { provider = "anthropic", id = "claude-x" } })
        local text = status_row()
        assert.is_not_nil(text:find("claude-x", 1, true))
        assert.is_nil(text:find("anthropic", 1, true))

        sl:set_model_ambiguity_for("anthropic", "claude-x", "@anthropic")
        text = status_row()
        assert.is_not_nil(text:find("claude-x@anthropic", 1, true))
    end)

    it("model component: ambiguity push is dropped when the model no longer matches", function()
        sl:update_state({ model = { provider = "anthropic", id = "claude-x" } })
        -- Provider mismatch: push computed for another provider's copy.
        sl:set_model_ambiguity_for("openrouter", "claude-x", "@openrouter")
        assert.is_nil(status_row():find("@openrouter", 1, true))
        -- Model switched while the list fetch was in flight: stale id.
        sl:update_state({ model = { provider = "anthropic", id = "claude-new" } })
        sl:set_model_ambiguity_for("anthropic", "claude-x", "@anthropic")
        local text = status_row()
        assert.is_nil(text:find("@anthropic", 1, true))
        assert.is_not_nil(text:find("claude-new", 1, true))
    end)

    it("model component: update_state clears a stale suffix from the previous model", function()
        sl:update_state({ model = { provider = "anthropic", id = "claude-x" } })
        sl:set_model_ambiguity_for("anthropic", "claude-x", "@anthropic")
        sl:update_state({ model = { provider = "openrouter", id = "claude-x" } })
        local text = status_row()
        assert.is_not_nil(text:find("claude-x", 1, true))
        assert.is_nil(text:find("@anthropic", 1, true))
    end)

    it("default right group renders model@alias · thinking-word without icons", function()
        sl:update_state({
            model = { provider = "cliproxyapi", id = "deepseek-flash", reasoning = true },
            thinkingLevel = "max",
        })
        sl:set_model_ambiguity_for("cliproxyapi", "deepseek-flash", "@cpa")
        local text = status_row()
        assert.is_not_nil(text:find("deepseek-flash@cpa · max", 1, true), text)
        assert.is_nil(text:find("󰚩", 1, true))
        assert.is_nil(text:find("󰌵", 1, true))
    end)

    it("model component: provider=always shows the provider unconditionally", function()
        Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
            components = { model = { provider = "always" } },
        })
        sl:update_state({ model = { provider = "anthropic", id = "claude-x" } })
        local text = status_row()
        assert.is_not_nil(text:find("claude-x@anthropic", 1, true))
    end)

    it("model component: provider=always uses the provider_aliases map", function()
        Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
            components = { model = { provider = "always", provider_aliases = { cliproxyapi = "cpa" } } },
        })
        sl:update_state({ model = { provider = "cliproxyapi", id = "deepseek-flash" } })
        local text = status_row()
        assert.is_not_nil(text:find("deepseek-flash@cpa", 1, true))
    end)

    it("model component: provider=never hides a pushed ambiguity suffix", function()
        Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
            components = { model = { provider = "never" } },
        })
        sl:update_state({ model = { provider = "anthropic", id = "claude-x" } })
        sl:set_model_ambiguity_for("anthropic", "claude-x", "@anthropic")
        local text = status_row()
        assert.is_not_nil(text:find("claude-x", 1, true))
        assert.is_nil(text:find("@anthropic", 1, true))
    end)

    --- Narrow the current window like a small-screen side layout.
    --- nvim_win_set_width silently no-ops on the only window in headless
    --- mode, so a temporary vertical split is required.
    ---@param width integer
    local function narrow_window(width)
        vim.cmd("vsplit")
        vim.api.nvim_win_set_width(0, width)
    end

    it("truncation: narrow window drops the soft provider suffix, thinking stays", function()
        narrow_window(20)
        sl:update_state({
            model = { provider = "anthropic", id = "claude-x", reasoning = true },
            thinkingLevel = "xhigh",
        })
        sl:set_model_ambiguity_for("anthropic", "claude-x", "@anthropic")
        local text = status_row()
        assert.is_not_nil(text:find("claude-x", 1, true))
        assert.is_not_nil(text:find("xhigh", 1, true))
        assert.is_nil(text:find("@anthropic", 1, true))
    end)

    it("truncation: wide window keeps suffix and thinking", function()
        vim.api.nvim_win_set_width(0, 80)
        sl:update_state({
            model = { provider = "anthropic", id = "claude-x", reasoning = true },
            thinkingLevel = "xhigh",
        })
        sl:set_model_ambiguity_for("anthropic", "claude-x", "@anthropic")
        local text = status_row()
        assert.is_not_nil(text:find("claude-x@anthropic", 1, true))
        assert.is_not_nil(text:find("xhigh", 1, true))
    end)

    it("truncation: narrowest window ellipsizes the model id, thinking drops", function()
        narrow_window(8)
        sl:update_state({
            model = { provider = "anthropic", id = "claude-x", reasoning = true },
            thinkingLevel = "xhigh",
        })
        sl:set_model_ambiguity_for("anthropic", "claude-x", "@anthropic")
        local text = status_row()
        assert.is_not_nil(text:find("…", 1, true))
        assert.is_nil(text:find("xhigh", 1, true))
    end)

    it("truncation: separators are skipped, never cut", function()
        narrow_window(30)
        Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
            components = { model = { icon = false, provider = "never" } },
            layout = { right = { "model", string.rep("Z", 22), "thinking" } },
        })
        sl:update_state({
            model = { provider = "anthropic", id = "claude-x", reasoning = true },
            thinkingLevel = "xhigh",
        })
        local text = status_row()
        assert.is_not_nil(text:find("claude-x", 1, true))
        assert.is_not_nil(text:find("xhigh", 1, true))
        assert.is_nil(text:find("Z", 1, true))
    end)

    it("truncation: custom components can mark soft chunks too", function()
        narrow_window(30)
        Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
            layout = {
                left = {
                    function()
                        return { { "ab", nil }, { " [soft]", nil, true } }
                    end,
                },
            },
        })
        sl:set_busy(busy_model({ elapsed = " 12s" }))
        local text = status_row()
        assert.is_not_nil(text:find("ab", 1, true))
        assert.is_nil(text:find("[soft]", 1, true))
    end)

    describe("thinking component", function()
        before_each(function()
            -- The shipped default is colored; the cases below pin the colours
            -- (and the no-icon default) they assert.
            Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
                components = { thinking = { colored = true } },
            })
        end)

        it("hides the model and thinking icons by default", function()
            sl:update_state({
                model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                thinkingLevel = "medium",
            })
            local text = status_row()
            assert.is_not_nil(text:find("claude-sonnet", 1, true))
            assert.is_not_nil(text:find("medium", 1, true))
            assert.is_nil(text:find("󰚩", 1, true))
            assert.is_nil(text:find("󰌵", 1, true))
        end)

        it("hides when the model does not support reasoning", function()
            sl:update_state({
                model = { provider = "anthropic", id = "claude-haiku", reasoning = false },
                thinkingLevel = "high",
            })
            local text = status_row()
            assert.is_nil(text:find("󰌵", 1, true))
            assert.is_nil(text:find("󰹏", 1, true))
        end)

        it("hides an empty thinking level without a dangling separator", function()
            sl:update_state({
                model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                thinkingLevel = "",
            })
            local text = status_row()
            assert.is_not_nil(text:find("claude-sonnet", 1, true))
            assert.is_nil(text:find(" · ", 1, true))
        end)

        it("renders off as the lowercase word with PiThinkingOff highlight", function()
            sl:update_state({
                model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                thinkingLevel = "off",
            })
            local text, row = status_row()
            assert.is_not_nil(text:find("off", 1, true))
            assert.is_nil(text:find("󰹏", 1, true))
            local found = false
            for _, chunk in ipairs(row) do
                if chunk[1]:find("off", 1, true) then
                    assert.are.equal("PiThinkingOff", chunk[2])
                    found = true
                end
            end
            assert.is_true(found)
        end)

        it("renders all active thinking levels as lowercase words with distinct highlights", function()
            local cases = {
                { level = "minimal", expected_text = "minimal", expected_hl = "PiThinkingMinimal" },
                { level = "low", expected_text = "low", expected_hl = "PiThinkingLow" },
                { level = "medium", expected_text = "medium", expected_hl = "PiThinkingMedium" },
                { level = "high", expected_text = "high", expected_hl = "PiThinkingHigh" },
                { level = "xhigh", expected_text = "xhigh", expected_hl = "PiThinkingXhigh" },
                { level = "max", expected_text = "max", expected_hl = "PiThinkingMax" },
            }
            for _, c in ipairs(cases) do
                sl:update_state({
                    model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                    thinkingLevel = c.level,
                })
                local text, row = status_row()
                assert.is_not_nil(text:find(c.expected_text, 1, true), "expected " .. c.expected_text)
                local found = false
                for _, chunk in ipairs(row) do
                    if chunk[1]:find(c.expected_text, 1, true) then
                        assert.are.equal(c.expected_hl, chunk[2])
                        found = true
                    end
                end
                assert.is_true(found, "chunk hl not found for " .. c.level)
            end
        end)

        it("uses PiStatusLine when colored is false", function()
            Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
                components = { thinking = { colored = false } },
            })
            sl:update_state({
                model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                thinkingLevel = "high",
            })
            local text, row = status_row()
            assert.is_not_nil(text:find("high", 1, true))
            local found = false
            for _, chunk in ipairs(row) do
                if chunk[1]:find("high", 1, true) then
                    assert.are.equal("PiStatusLine", chunk[2])
                    found = true
                end
            end
            assert.is_true(found)
        end)

        it("supports custom level overrides for icon, text, and hl", function()
            Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
                components = {
                    thinking = {
                        levels = {
                            high = { icon = "󰟶", text = "HI", hl = "MyHighHl" },
                            off = { icon = "󰒲", text = "Zzz" },
                        },
                    },
                },
            })
            sl:update_state({
                model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                thinkingLevel = "high",
            })
            local text, row = status_row()
            assert.is_not_nil(text:find("󰟶 HI", 1, true))
            for _, chunk in ipairs(row) do
                if chunk[1]:find("󰟶 HI", 1, true) then
                    assert.are.equal("MyHighHl", chunk[2])
                end
            end

            sl:update_state({
                model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                thinkingLevel = "off",
            })
            text, _ = status_row()
            assert.is_not_nil(text:find("󰒲 Zzz", 1, true))
        end)

        it("supports top-level icon override as fallback for active levels without duplicating icon", function()
            Config.options.statusline = vim.tbl_deep_extend("force", {}, saved_statusline_cfg, {
                components = {
                    thinking = {
                        icon = "",
                    },
                },
            })
            sl:update_state({
                model = { provider = "anthropic", id = "claude-sonnet", reasoning = true },
                thinkingLevel = "medium",
            })
            local text = status_row()
            assert.is_not_nil(text:find(" medium", 1, true))
            -- Ensure no duplicate icons
            assert.is_nil(text:find(" ", 1, true))
        end)
    end)
end)
