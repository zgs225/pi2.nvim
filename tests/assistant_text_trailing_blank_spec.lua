-- Assistant text trailing whitespace must not leave extra blank rows before
-- a grouped tool run. The reference TUI trims assistant text
-- (content.text.trim()), so trailing newlines/spaces in streamed prose are
-- held until the next visible characters (internal paragraph breaks still
-- render) and discarded at turn/structural boundaries. Regression for
-- "...\n\n\n\n" rendering four blank rows before the group summary.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")

local TAB = 1920

local function pump(ms)
    vim.wait(ms or 60, function()
        return false
    end)
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

--- 1-based index of the first line containing `sub`, or nil.
local function find_row(h, sub)
    for i, l in ipairs(lines_of(h)) do
        if l:find(sub, 1, true) then
            return i
        end
    end
    return nil
end

local function wait_for(pred, what)
    assert.is_true(vim.wait(5000, pred, 5), "timed out waiting for " .. what)
    pump(40)
end

local function count_blank_between(h, first_row, second_row)
    local lines = lines_of(h)
    local n = 0
    for i = first_row + 1, second_row - 1 do
        if lines[i] == "" then
            n = n + 1
        end
    end
    return n
end

local ts = os.time({ year = 2026, month = 8, day = 4, hour = 16, min = 49, sec = 0 }) * 1000

describe("assistant text trailing blank trimming", function()
    local saved_flush_ms
    local created

    before_each(function()
        created = {}
        saved_flush_ms = History._stream_flush_ms
        History._stream_flush_ms = 1
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        require("pi.ui.render")._reset()
    end)

    after_each(function()
        for _, h in ipairs(created) do
            pcall(function()
                h:clear()
            end)
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end
        History._stream_flush_ms = saved_flush_ms
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        require("pi.ui.render")._reset()
    end)

    ---@param tab integer
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        created[#created + 1] = h
        return h
    end

    local function start_turn(h)
        h:on_agent_start(ts)
        wait_for(function()
            return h._agent_label_rendered == true
        end, "assistant turn start")
    end

    local function start_bash(h, id, command)
        h:on_tool_start("bash", id, { command = command })
        wait_for(function()
            local block = h._tool_blocks[id]
            return block ~= nil and block.run ~= nil
        end, "tool " .. id .. " started")
    end

    it("keeps exactly one blank line before a grouped run after trailing newlines", function()
        local h = new_history(TAB)
        start_turn(h)
        h:on_text_delta("...修复。\n\n\n\n")
        wait_for(function()
            return find_row(h, "修复") ~= nil
        end, "prose rendered")
        pump(80)

        for i = 1, 3 do
            h:on_tool_start("bash", "b" .. i, { command = "echo " .. i })
        end
        wait_for(function()
            return find_row(h, "3 steps") ~= nil
        end, "3-step summary rendered")

        local text_row = find_row(h, "修复")
        local summary_row = find_row(h, "3 steps")
        assert.is_not_nil(text_row, "assistant text row present")
        assert.is_not_nil(summary_row, "summary row present")
        assert.are.equal(1, count_blank_between(h, text_row, summary_row), "exactly one blank line before the run")
        assert.are.equal(text_row + 2, summary_row, "summary row is two rows (one blank) below the prose")
    end)

    it("preserves internal paragraph breaks across split chunks", function()
        local h = new_history(TAB + 1)
        start_turn(h)
        h:on_text_delta("para one\n")
        pump(80)
        h:on_text_delta("\n")
        pump(80)
        h:on_text_delta("para two\n\n\n")
        pump(80)

        local p1 = find_row(h, "para one")
        local p2 = find_row(h, "para two")
        assert.is_not_nil(p1, "first paragraph rendered")
        assert.is_not_nil(p2, "second paragraph rendered")
        assert.are.equal(p1 + 2, p2, "one blank line between internal paragraphs")
        assert.are.equal(1, count_blank_between(h, p1, p2), "internal paragraph blank preserved")

        h:on_tool_start("bash", "t1", { command = "echo internal" })
        wait_for(function()
            return find_row(h, "1 step") ~= nil
        end, "group summary rendered")
        local summary = find_row(h, "1 step")
        assert.are.equal(1, count_blank_between(h, p2, summary), "exactly one blank line before the group summary")
        assert.are.equal(p2 + 2, summary, "summary row is two rows below the second paragraph")
    end)

    it("drops trailing newlines at turn end without leaving buffer tail blanks", function()
        local h = new_history(TAB + 2)
        start_turn(h)
        h:on_text_delta("answer\n\n\n\n")
        wait_for(function()
            return find_row(h, "answer") ~= nil
        end, "answer rendered")
        h:on_agent_end("Completed", { force_completion = true })
        wait_for(function()
            return h._agent_start_time == nil
        end, "agent end callback")
        pump(80)

        local row = find_row(h, "answer")
        local lines = lines_of(h)
        assert.is_not_nil(row, "text exists")
        local trailing_blanks = 0
        for i = #lines, row + 1, -1 do
            if lines[i] == "" then
                trailing_blanks = trailing_blanks + 1
            end
        end
        assert.are.equal(0, trailing_blanks, "no trailing blank rows after the final prose")
    end)

    it("does not seal an open run on a whitespace-only delta (P3 style)", function()
        local h = new_history(TAB + 3)
        start_turn(h)
        start_bash(h, "a", "cmd-a")
        local run = h._runs[1]
        assert.are.equal(1, #h._runs, "first tool opened one run")

        h:on_text_delta("\n")
        wait_for(function()
            return h._first_delta == false
        end, "newline-only first delta processed")
        assert.is_false(run.sealed, "newline-only first delta does not seal the run")

        h:on_text_delta("   \n")
        pump(80)
        assert.is_false(run.sealed, "whitespace-only delta does not seal the run")
        assert.are.equal(run, h._run, "run remains the current open run")
        assert.are.equal("   \n", h._prose_tail, "whitespace is withheld as a prose tail")

        start_bash(h, "b", "cmd-b")
        assert.are.equal(1, #h._runs, "second tool joins the same run")
        assert.are.equal(2, run.steps, "both tools counted in the open run")
        assert.are.same({ "bash", "bash" }, run.tool_names, "second tool appended to breakdown")
        assert.is_false(run.sealed, "run still open after the second tool")

        h:on_text_delta("real prose seals the run")
        wait_for(function()
            return find_row(h, "real prose seals the run") ~= nil
        end, "real prose rendered")
        assert.is_true(run.sealed, "real prose seals the run")
        assert.is_nil(h._run, "no run stays open after prose")
        assert.are.equal(1, #h._runs, "prose did not open another run")
    end)
end)
