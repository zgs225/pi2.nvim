-- Grouped render of REPLAYED runs: consecutive assistant messages within one
-- turn merge into a single run, and replay timing derives the run duration
-- from persisted assistant-message bounds (start timestamp + max toolResult
-- timestamp) instead of wall-clock hrtime.
--
-- Before replay carried timing/`seal_run = false`, each replayed assistant
-- message sealed its own run at the mid-turn `on_agent_end()` boundary, so two
-- adjacent thinking+bash assistant messages rendered as two undated runs
-- instead of one `4 steps · 2 bash · 2 thoughts · 35.4s` run.
--
-- Fixture: direct History replay calls mirroring manager.replay_messages:
-- `on_thinking_start({ unmeasured = true, replay = true, started_at,
-- ended_at })`, `on_tool_start(..., { replay = true, started_at })`,
-- `on_tool_end(..., { replay = true, ended_at })`, and the mid-turn
-- `on_agent_end(nil, { seal_run = false })` before the next assistant message.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local BASE = 1750000000000
local T1 = BASE
local D1 = 12000
local E1 = BASE + 14000 -- toolResult 1 timestamp
local T2 = BASE + 20000
local D2 = 8000
local E2 = BASE + 35400 -- toolResult 2 timestamp; max(E1, E2) - T1 = 35400ms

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

--- Rows of a rendered tool block header, whichever fold glyph it carries.
local function header_rows(h, tool_name)
    local open_prefix = Tools.GLYPHS.FOLD_OPEN .. Tools.get_tool_icon(tool_name)
    local close_prefix = Tools.GLYPHS.FOLD_CLOSE .. Tools.get_tool_icon(tool_name)
    local out = {}
    for i, l in ipairs(lines_of(h)) do
        if vim.startswith(l, open_prefix) or vim.startswith(l, close_prefix) then
            out[#out + 1] = i - 1
        end
    end
    return out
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

local function replay_thinking(h, started_at, duration_ms, text)
    if duration_ms ~= nil then
        h:on_thinking_start({
            unmeasured = true,
            replay = true,
            started_at = started_at,
            ended_at = started_at + duration_ms,
        })
    else
        -- Legacy record: replay flag without timing bounds (no started_at/ended_at).
        h:on_thinking_start({ unmeasured = true, replay = true })
    end
    h:on_thinking_delta(text)
    h:on_thinking_end()
end

--- Two consecutive assistant messages, each thinking + one bash call, with a
--- toolResult after each. All calls are synchronous, exactly like
--- replay_messages. `timed = true` carries the new replay timing bounds;
--- `timed = false` simulates a legacy session record (replay flag, no timing
--- data) replayed by the current replay caller.
---@param h pi.ChatHistory
---@param timed boolean
---@param cmd1 string
---@param cmd2 string
local function replay_two_messages(h, timed, cmd1, cmd2)
    h._replaying = true
    h:add_user_message("Run the checks.", BASE - 5000, 0, nil)

    -- assistant message 1: thinking + bash tool call
    h:on_agent_start(T1)
    replay_thinking(h, T1, timed and D1 or nil, "first thought")
    if timed then
        h:on_tool_start("bash", "bash-1", { command = cmd1 }, { replay = true, started_at = T1 })
    else
        h:on_tool_start("bash", "bash-1", { command = cmd1 }, { replay = true })
    end
    -- toolResult 1
    if timed then
        h:on_tool_end("bash", "bash-1", txt("ok one"), false, { replay = true, ended_at = E1 })
    else
        h:on_tool_end("bash", "bash-1", txt("ok one"), false, { replay = true })
    end

    -- mid-turn assistant-message boundary: must NOT seal the grouped run
    h:on_agent_end(nil, { seal_run = false })

    -- assistant message 2: thinking + bash tool call
    h:on_agent_start(T2)
    replay_thinking(h, T2, timed and D2 or nil, "second thought")
    if timed then
        h:on_tool_start("bash", "bash-2", { command = cmd2 }, { replay = true, started_at = T2 })
    else
        h:on_tool_start("bash", "bash-2", { command = cmd2 }, { replay = true })
    end
    -- toolResult 2
    if timed then
        h:on_tool_end("bash", "bash-2", txt("ok two"), false, { replay = true, ended_at = E2 })
    else
        h:on_tool_end("bash", "bash-2", txt("ok two"), false, { replay = true })
    end

    -- true turn end: default seal
    h:on_agent_end()
    h._replaying = false
    pump(250)
end

local function summary_line(h, sub)
    local row = rows_with(h, sub)[1]
    assert.is_truthy(row, "summary row containing '" .. sub .. "' present:\n" .. text_of(h))
    return lines_of(h)[row + 1]
end

describe("grouped render: replayed runs", function()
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

    it("merges adjacent replayed assistant messages and derives the duration", function()
        local h = History.new(981)
        open_window(h)
        replay_two_messages(h, true, "first command --one", "second command --two")

        assert.are.equal(1, #h._runs, "adjacent replayed assistant messages form ONE run")
        local text = text_of(h)
        assert.is_truthy(
            text:find("4 steps · 2 bash · 2 thoughts · 35.4s", 1, true),
            "merged summary carries stats and derived duration, got:\n" .. text
        )
        assert.is_nil(text:find("0ms", 1, true), "derived duration never renders 0ms")

        h:clear()
    end)

    it("legacy replay record without timing bounds merges but omits the duration", function()
        local h = History.new(982)
        open_window(h)
        replay_two_messages(h, false, "first command --one", "second command --two")

        assert.are.equal(1, #h._runs, "legacy replay still merges into one run")
        local expected = Tools.GLYPHS.FOLD_CLOSE .. Config.options.labels.thinking .. " 4 steps · 2 bash · 2 thoughts"
        local line = summary_line(h, "4 steps")
        assert.are.equal(expected, line, "legacy replay summary has no duration part")
        assert.is_nil(text_of(h):find("0ms", 1, true), "never renders 0ms")
        assert.is_nil(line:find("35.4s", 1, true), "no fabricated replay duration")

        h:clear()
    end)

    it("keeps prose and breaker boundaries while a true agent_end seals the run", function()
        local h = History.new(983)
        open_window(h)
        h._replaying = true
        h:add_user_message("Do the thing.", BASE - 5000, 0, nil)
        h:on_agent_start(T1)
        -- thinking opens run 1
        h:on_thinking_start({
            unmeasured = true,
            replay = true,
            started_at = T1,
            ended_at = T1 + 1000,
        })
        h:on_thinking_delta("thought before prose")
        h:on_thinking_end()
        -- prose splits run 1
        h:on_text_delta("Here is some prose between runs.")
        pump(120)

        -- thinking opens run 2; todo_write renders standalone and seals it
        h:on_thinking_start({
            unmeasured = true,
            replay = true,
            started_at = T1 + 2000,
            ended_at = T1 + 3000,
        })
        h:on_thinking_delta("plan the todos")
        h:on_thinking_end()
        h:on_tool_start("todo_write", "todo-1", {
            todos = {
                { content = "first task", status = "in_progress" },
                { content = "second task", status = "pending" },
            },
        }, { replay = true, started_at = T1 + 3000 })
        h:on_tool_end("todo_write", "todo-1", {
            content = { { type = "text", text = "Todos updated (0/2 completed)." } },
            details = {
                todos = {
                    { content = "first task", status = "in_progress" },
                    { content = "second task", status = "pending" },
                },
                completed = 0,
                total = 2,
            },
        }, false, { replay = true, ended_at = T1 + 3500 })
        pump(120)

        -- following bash opens run 3
        h:on_tool_start("bash", "bash-1", { command = "echo after todo" }, { replay = true, started_at = T1 + 4000 })
        h:on_tool_end("bash", "bash-1", txt("after todo"), false, { replay = true, ended_at = T1 + 5000 })

        -- true turn end: default seal closes run 3
        h:on_agent_end()
        h._replaying = false
        pump(250)

        assert.are.equal(3, #h._runs, "thinking|prose splits, then todo_write seals, then bash opens a new run")
        assert.is_truthy(h._runs[1].sealed, "first run sealed before prose")
        assert.is_truthy(h._runs[2].sealed, "second run sealed by todo_write")
        assert.is_truthy(h._runs[3].sealed, "final default on_agent_end seals the last run")
        assert.is_not_nil(h._tool_blocks["todo-1"], "todo_write block rendered standalone")
        local text = text_of(h)
        assert.is_truthy(text:find("first task", 1, true), "todo_write checklist is visible while runs are collapsed")
        assert.is_truthy(
            text:find("echo after todo", 1, true) or #rows_with(h, "1 step") >= 1,
            "bash run summary present"
        )
        assert.is_truthy(text:find("Here is some prose between runs.", 1, true), "prose stays rendered")

        h:clear()
    end)

    it("derives a thinking-only replayed run's duration from its messages bounds", function()
        local h = History.new(984)
        open_window(h)
        h._replaying = true
        h:add_user_message("Think only.", BASE - 5000, 0, nil)
        h:on_agent_start(BASE)
        h:on_thinking_start({
            unmeasured = true,
            replay = true,
            started_at = BASE,
            ended_at = BASE + 7232,
        })
        h:on_thinking_delta("a single thought")
        h:on_thinking_end()
        h:on_agent_end()
        h._replaying = false
        pump(200)

        assert.are.equal(1, #h._runs, "one thinking-only run")
        local expected = Tools.GLYPHS.FOLD_CLOSE .. Config.options.labels.thinking .. " 1 step · 1 thought · 7.2s"
        assert.are.equal(expected, summary_line(h, "1 step"))
        assert.is_nil(text_of(h):find("0ms", 1, true), "never renders 0ms")

        h:clear()
    end)

    it("omits a zero/sub-millisecond replayed span instead of rendering 0ms", function()
        local h = History.new(985)
        open_window(h)
        h._replaying = true
        h:add_user_message("Zero span.", BASE - 5000, 0, nil)
        h:on_agent_start(BASE)
        h:on_thinking_start({
            unmeasured = true,
            replay = true,
            started_at = BASE,
            ended_at = BASE,
        })
        h:on_thinking_delta("instant thought")
        h:on_thinking_end()
        h:on_agent_end()
        h._replaying = false
        pump(200)

        assert.are.equal(1, #h._runs, "one thinking-only run")
        local expected = Tools.GLYPHS.FOLD_CLOSE .. Config.options.labels.thinking .. " 1 step · 1 thought"
        assert.are.equal(expected, summary_line(h, "1 step"), "zero span renders no duration token")
        assert.is_nil(text_of(h):find("0ms", 1, true), "never renders 0ms")

        h:clear()
    end)

    it("omits a positive sub-millisecond span (0.4ms) instead of flooring to 0ms", function()
        local h = History.new(988)
        open_window(h)
        h._replaying = true
        h:add_user_message("Sub-millisecond span.", BASE - 5000, 0, nil)
        h:on_agent_start(BASE)
        h:on_thinking_start({
            unmeasured = true,
            replay = true,
            started_at = BASE,
            ended_at = BASE + 0.4,
        })
        h:on_thinking_delta("instant thought")
        h:on_thinking_end()
        h:on_agent_end()
        h._replaying = false
        pump(200)

        assert.are.equal(1, #h._runs, "one thinking-only run")
        local elapsed = h._runs[1].elapsed_ms
        assert.is_true(
            elapsed > 0 and elapsed < 1,
            "sub-ms elapsed is recorded as a positive number, got " .. tostring(elapsed)
        )
        local expected = Tools.GLYPHS.FOLD_CLOSE .. Config.options.labels.thinking .. " 1 step · 1 thought"
        assert.are.equal(expected, summary_line(h, "1 step"), "sub-ms span renders no duration token")
        assert.is_nil(text_of(h):find("0ms", 1, true), "never renders 0ms")

        h:clear()
    end)

    it("expands a merged replay run to both messages' blocks and restores collapsed view", function()
        local h = History.new(986)
        local win = open_window(h)
        replay_two_messages(h, true, "first command --one", "second command --two")

        local collapsed = lines_of(h)
        local summary_row = rows_with(h, "4 steps")[1]
        assert.is_truthy(summary_row, "merged summary row present")

        -- Copy target on the summary includes both member commands.
        local target = h:copy_target_at(summary_row)
        assert.is_truthy(target, "summary row has a copy target")
        assert.are.equal("run", target.kind)
        assert.is_truthy(target.text:find("first command --one", 1, true), "first member command copied")
        assert.is_truthy(target.text:find("second command --two", 1, true), "second member command copied")

        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "<Tab> expands the merged replay run")
        assert.are.equal(2, #header_rows(h, "bash"), "both assistant messages' bash headers restored")
        assert.are.equal(
            2,
            #rows_with(h, Config.options.labels.thinking .. " Thought"),
            "both assistant messages' thinking headers restored"
        )

        vim.api.nvim_win_set_cursor(win, { summary_row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "second <Tab> collapses the run")
        assert.are.same(collapsed, lines_of(h), "collapse restores the summary byte for byte")

        h:clear()
    end)

    it("classic mode opens no runs for the same replay calls and renders normally", function()
        Config.options.assistant_render = "classic"
        local h = History.new(987)
        open_window(h)
        replay_two_messages(h, true, "first command --one", "second command --two")

        assert.are.equal(0, #h._runs, "classic mode creates no grouped runs")
        local text = text_of(h)
        assert.is_truthy(text:find("first command --one", 1, true), "first bash block renders normally")
        assert.is_truthy(text:find("second command --two", 1, true), "second bash block renders normally")
        assert.are.equal(
            0,
            #rows_with(h, Tools.GLYPHS.FOLD_CLOSE .. Config.options.labels.thinking),
            "no run summary rows in classic mode"
        )
        assert.is_nil(text:find("35.4s", 1, true), "classic mode shows no grouped run duration")

        h:clear()
    end)
end)
