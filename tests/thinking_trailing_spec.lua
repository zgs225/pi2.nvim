-- Trailing thinking after the final-answer text (grouped render).
--
-- A final assistant message may carry a trailing thinking block after its
-- text (often empty: only a signature). Rendering the text seals the main
-- run; the trailing thinking_start must not open a NEW run at the buffer
-- end (the orphan `1 step · 1 thought` row after the prose). Non-empty
-- trailing thinking counts back into the just-sealed run instead. Driven
-- through the REAL History module, reusing the quiet_render_grouped harness.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local TAB = 9771

local function pump(ms)
    vim.wait(ms or 60, function()
        return false
    end)
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function text_of(h)
    return table.concat(lines_of(h), "\n")
end

--- Rows (0-indexed) whose text contains `sub` (plain match).
local function rows_with(h, sub)
    local out = {}
    for i, l in ipairs(lines_of(h)) do
        if l:find(sub, 1, true) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

--- Rows starting with `prefix` (multi-byte safe, unlike a byte compare).
local function count_prefix(h, prefix)
    local n = 0
    for _, l in ipairs(lines_of(h)) do
        if vim.startswith(l, prefix) then
            n = n + 1
        end
    end
    return n
end

--- Collapsed or expanded run summary rows.
local function summary_count(h)
    return count_prefix(h, Tools.GLYPHS.FOLD_CLOSE) + count_prefix(h, Tools.GLYPHS.FOLD_OPEN)
end

local function first_row_with(h, sub)
    local rows = rows_with(h, sub)
    return rows[1]
end

local function open_window(h)
    local win = vim.api.nvim_open_win(h:buf(), false, {
        relative = "editor",
        row = 1,
        col = 1,
        width = 100,
        height = 40,
        style = "minimal",
    })
    h:set_win(win)
    pump(60)
    return win
end

local function txt(s)
    return { content = { { type = "text", text = s } } }
end

--- One thinking block followed by its end, flushed through the scheduler.
local function thinking(h, text)
    h:on_thinking_start()
    pump()
    if text then
        h:on_thinking_delta(text)
        pump()
    end
    h:on_thinking_end()
    pump()
end

--- The canonical first message: a non-empty thinking block, then prose.
--- The prose flush seals the run it opened.
local function first_message(h, prose)
    h:on_agent_start()
    pump()
    thinking(h, "plan")
    h:on_text_delta(prose)
    pump(100)
end

local function agent_end(h)
    h:on_agent_end("Completed", { rate = { tokens = 10, secs = 1 } })
    pump(120)
end

describe("grouped render: trailing thinking after text", function()
    before_each(function()
        Config.options.render = { engine = "builtin" }
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        Config.options.assistant_render = "grouped"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    after_each(function()
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    it("suppresses_trailing_empty_thinking_run_after_text", function()
        local h = History.new(TAB)
        open_window(h)
        first_message(h, "Done.")
        local before = #lines_of(h)

        -- Trailing empty thinking of the SAME message: no delta at all.
        thinking(h, nil)
        agent_end(h)

        assert.are.equal(1, summary_count(h), "exactly one summary row")
        assert.are.equal(1, #rows_with(h, "1 step · 1 thought"), "no orphan 1/1 row")
        assert.are.equal(1, #h._runs, "exactly one run")
        local summary_row = first_row_with(h, "1 step · 1 thought")
        local prose_row = first_row_with(h, "Done.")
        assert.is_true(summary_row < prose_row, "summary precedes the prose")
        assert.are.equal(before, #lines_of(h), "trailing empty thinking adds no buffer rows")
        h:clear()
    end)

    it("opens_new_run_for_next_message_thinking", function()
        local h = History.new(TAB + 1)
        open_window(h)
        first_message(h, "First.")

        -- Next assistant message: on_agent_start must clear any backfill
        -- pointer so this thinking opens its own run.
        h:on_agent_start()
        pump()
        thinking(h, "second plan")
        h:on_text_delta("Second.")
        pump(100)
        agent_end(h)

        assert.are.equal(2, summary_count(h), "one summary row per message run")
        assert.are.equal(2, #h._runs, "two runs")
        local summaries = {}
        for i, l in ipairs(lines_of(h)) do
            if vim.startswith(l, Tools.GLYPHS.FOLD_CLOSE) or vim.startswith(l, Tools.GLYPHS.FOLD_OPEN) then
                summaries[#summaries + 1] = i - 1
            end
        end
        local first_row = first_row_with(h, "First.")
        local second_row = first_row_with(h, "Second.")
        assert.is_true(summaries[1] < first_row, "first summary precedes first prose")
        assert.is_true(first_row < summaries[2], "second summary follows first prose")
        assert.is_true(summaries[2] < second_row, "second summary precedes second prose")
        assert.is_truthy(text_of(h):find("1 thought", 1, true), "second thinking counted in its run")
        h:clear()
    end)

    it("keeps_mid_message_thinking_before_tool_counted", function()
        local h = History.new(TAB + 2)
        open_window(h)
        h:on_agent_start()
        pump()
        thinking(h, "initial")

        -- Mid-message: queue prose WITHOUT pumping, then start thinking.
        -- The thinking callback pops the text batch first (sealing the
        -- first run), so the mid thinking must count into that run; the
        -- following tool opens its own run after the prose.
        h:on_text_delta("Middle prose.")
        h:on_thinking_start()
        pump(100)
        h:on_thinking_delta("mid thought")
        pump()
        h:on_thinking_end()
        pump()
        h:on_tool_start("read", "read-mid", { path = "x.lua" })
        pump()
        h:on_tool_end("read", "read-mid", txt("file body"), false)
        pump()
        agent_end(h)

        assert.are.equal(2, summary_count(h), "prose splits thinking run and tool run")
        assert.are.equal(2, #h._runs, "two runs")
        local summaries = {}
        for i, l in ipairs(lines_of(h)) do
            if vim.startswith(l, Tools.GLYPHS.FOLD_CLOSE) or vim.startswith(l, Tools.GLYPHS.FOLD_OPEN) then
                summaries[#summaries + 1] = i - 1
            end
        end
        local prose_row = first_row_with(h, "Middle prose.")
        local lines = lines_of(h)
        assert.is_true(summaries[1] < prose_row, "first summary precedes the prose")
        assert.is_true(prose_row < summaries[2], "tool summary follows the prose")
        assert.is_truthy(
            lines[summaries[1] + 1]:find("2 thoughts", 1, true),
            "mid thinking counted in the pre-prose run, got: " .. lines[summaries[1] + 1]
        )
        assert.is_truthy(lines[summaries[2] + 1]:find("read", 1, true), "tool run names the tool")
        assert.is_nil(
            lines[summaries[2] + 1]:find("thought", 1, true),
            "tool run carries no thought count, got: " .. lines[summaries[2] + 1]
        )
        h:clear()
    end)

    it("backfills_nonempty_trailing_thinking", function()
        local h = History.new(TAB + 3)
        open_window(h)
        first_message(h, "Done.")
        local before = #lines_of(h)

        thinking(h, "late thought")
        agent_end(h)

        assert.are.equal(1, summary_count(h), "no orphan summary row")
        assert.are.equal(1, #h._runs, "still exactly one run")
        assert.is_truthy(text_of(h):find("2 thoughts", 1, true), "trailing thought backfilled into main run")
        local summary_row = first_row_with(h, "2 thoughts")
        local prose_row = first_row_with(h, "Done.")
        assert.is_true(summary_row < prose_row, "backfilled summary still precedes the prose")
        assert.are.equal(before, #lines_of(h), "backfilled thinking adds no buffer rows")
        h:clear()
    end)

    it("replay_unchanged", function()
        local h = History.new(TAB + 4)
        open_window(h)
        first_message(h, "Done.")

        -- A replayed trailing thinking block keeps the old behavior: it
        -- opens a new run row and never backfills the sealed main run.
        h:on_thinking_start({ replay = true, unmeasured = true })
        pump()
        h:on_thinking_delta("replayed thought")
        pump()
        h:on_thinking_end()
        pump()
        agent_end(h)

        assert.are.equal(2, summary_count(h), "replay opens its own summary row")
        assert.are.equal(2, #h._runs, "replay run recorded separately")
        local rows = rows_with(h, "1 step · 1 thought")
        assert.are.equal(2, #rows, "main and replay rows both read 1/1")
        local prose_row = first_row_with(h, "Done.")
        assert.is_true(rows[1] < prose_row, "main summary precedes the prose")
        assert.is_true(rows[2] > prose_row, "replay summary follows the prose on replay")
        h:clear()
    end)

    it("classic_mode_unaffected", function()
        Config.options.assistant_render = "classic"
        local h = History.new(TAB + 5)
        open_window(h)
        first_message(h, "Done.")
        thinking(h, nil)
        agent_end(h)

        assert.are.equal(0, summary_count(h), "classic mode has no summary rows")
        assert.are.equal(0, #h._runs, "classic mode opens no runs")
        assert.is_nil(text_of(h):find("1 step", 1, true), "no summary text in classic mode")
        h:clear()
    end)

    -- No pre-existing spec locked the empty-thinking-only grouped turn
    -- (grep of tests/ found only a classic dead-anchor block test and a
    -- statusline level test), so the new contract applies: a turn whose
    -- only thinking is empty renders no run row at all.
    it("empty_thinking_only_turn_renders_no_run", function()
        local h = History.new(TAB + 6)
        open_window(h)
        h:on_agent_start()
        pump()
        thinking(h, nil)
        agent_end(h)

        assert.are.equal(0, summary_count(h), "empty-only thinking opens no summary row")
        assert.are.equal(0, #h._runs, "empty-only thinking records no run")
        assert.is_nil(text_of(h):find("1 step", 1, true), "no summary text")
        h:clear()
    end)
end)
