-- Grouped (quiet) render: the LIVE animation of an open run.
--
-- A grouped run that is still open is the only summary row that animates. It
-- keeps its own buffer text (`_run_summary_text`, no duration while live):
-- fold glyph, then the parts (`▸ 2 bash · ...`), with the spinner frame
-- drawn inline after the fold through a `pi-chat` extmark, re-set on every
-- spinner tick. Below it, ONE extmark carries the live activity `virt_lines`
-- (`virt_lines_above = false`), re-set on the same tick:
--
--   `▸ <frame> 2 bash · ...`                         (the summary row)
--   `  <icon> <name>  <detail> · <elapsed>`           (an executing call)
--   `  <thinking icon> <preview>`                     (a streaming thought)
--   `  working… · <elapsed>`                          (nothing executing)
--
-- Rows are ordered oldest-first by emission `seq`, the streaming thought comes
-- last, at most 3 rows render and the rest collapse into ` (+N)` on the third,
-- and the elapsed time is appended to the FIRST row only.
--
-- Because a tick only touches extmarks, the buffer text never changes: no
-- undo entry, no `changedtick` bump, no cursor displacement. Sealing (agent
-- end, abort) and replaying freeze the row: the marks are dropped and the
-- duration returns to the summary text; neither a sealed nor a replayed summary
-- row carries a thinking icon. Classic mode never opens a run at all.
--
-- Fixture: direct History calls (no backend, no RPC) driving one live turn.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")

local TAB = 977

local FOLD = Tools.GLYPHS.FOLD_CLOSE
local INDENT = Tools.GLYPHS.INDENT

--- Flush the event loop: scheduled callbacks plus the stream-flush timer.
---@param ms integer?
local function pump(ms)
    vim.wait(ms or 60, function()
        return false
    end)
end

---@param h pi.ChatHistory
---@return string[]
local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

--- Rows (0-indexed) whose text contains `sub` (plain match).
---@param h pi.ChatHistory
---@param sub string
---@return integer[]
local function rows_with(h, sub)
    local out = {}
    for i, l in ipairs(lines_of(h)) do
        if l:find(sub, 1, true) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

---@param h pi.ChatHistory
---@param row integer 0-indexed
---@return string
local function line_at(h, row)
    return vim.api.nvim_buf_get_lines(h:buf(), row, row + 1, false)[1] or ""
end

--- A tool result carrying `text` as its output.
---@param text string
---@return table
local function txt(text)
    return { content = { { type = "text", text = text } } }
end

---@param h pi.ChatHistory
---@return integer win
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

--- The run's live activity extmark: its resolved row and details, or nil when
--- the run carries no live activity row.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return { row: integer, col: integer, details: table }?
local function live_mark(h, run)
    if not run.live_lines then
        return nil
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(h:buf(), h:ns(), run.live_lines, { details = true })
    if not pos[1] then
        return nil
    end
    return { row = pos[1], col = pos[2], details = pos[3] or {} }
end

--- The run's inline spinner extmark on its summary row: resolved row/col and
--- details, or nil when the run carries no summary spinner.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return { row: integer, col: integer, details: table }?
local function summary_spin_mark(h, run)
    if not run.summary_spin then
        return nil
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(h:buf(), h:ns(), run.summary_spin, { details = true })
    if not pos[1] then
        return nil
    end
    return { row = pos[1], col = pos[2], details = pos[3] or {} }
end

--- The rendered activity rows (`virt_lines` chunk lists) of a live run.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return { [1]: string, [2]: string }[][] lines
local function activity_lines(h, run)
    local m = live_mark(h, run)
    assert.is_truthy(m, "the live run has no activity-row extmark")
    local virt = m.details.virt_lines
    assert.is_truthy(virt and #virt > 0, "the live run's extmark carries no virt_lines")
    return virt
end

--- Plain text of one activity row.
---@param chunks { [1]: string, [2]: string }[]
---@return string
local function row_text(chunks)
    local parts = {}
    for _, chunk in ipairs(chunks) do
        parts[#parts + 1] = chunk[1]
    end
    return table.concat(parts)
end

--- Plain text of every activity row, one per line.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return string
local function activity_text(h, run)
    local out = {}
    for _, chunks in ipairs(activity_lines(h, run)) do
        out[#out + 1] = row_text(chunks)
    end
    return table.concat(out, "\n")
end

--- The activity text of a live run minus the leading indent and the elapsed
--- time: the part that says WHAT is executing.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return string
local function activity_body(h, run)
    local out = {}
    for i, chunks in ipairs(activity_lines(h, run)) do
        local parts = {}
        for j = 2, #chunks do
            parts[#parts + 1] = chunks[j][1]
        end
        local text = table.concat(parts):gsub(" · %d+ms$", ""):gsub(" · %d+%.%ds$", ""):gsub(" · %d+s$", "")
        out[i] = text
    end
    return table.concat(out, "\n")
end

--- The highlight group of the chunk carrying `text`, or nil.
---@param chunks { [1]: string, [2]: string }[]
---@param text string
---@return string?
local function hl_of(chunks, text)
    for _, chunk in ipairs(chunks) do
        if chunk[1] == text then
            return chunk[2]
        end
    end
    return nil
end

--- The spinner glyph drawn inline after the summary row's fold glyph.
---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return string frame
local function frame_of(h, run)
    local m = summary_spin_mark(h, run)
    assert.is_truthy(m, "the live run has no summary spinner extmark")
    assert.are.equal(h:_run_summary_row(run), m.row, "the spinner stays on the summary row")
    assert.are.equal(#FOLD, m.col, "the spinner follows the fold glyph")
    assert.are.equal("inline", m.details.virt_text_pos, "the spinner is inline virtual text")
    local virt = m.details.virt_text
    assert.is_truthy(virt and #virt > 0, "the summary spinner extmark carries no virt_text")
    assert.are.equal("PiToolRunning", virt[1][2], "the spinner token is painted as running")
    return (virt[1][1]:gsub("%s+$", ""))
end

--- Whether any extmark in the whole buffer carries `virt_lines`: the live
--- activity row is the only virt_lines decoration an open grouped run paints.
---@param h pi.ChatHistory
---@return boolean
local function any_virt_lines(h)
    local all = vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), 0, -1, { details = true })
    for _, m in ipairs(all) do
        local details = m[4] or {}
        if details.virt_lines and #details.virt_lines > 0 then
            return true
        end
    end
    return false
end

--- Whether `text` carries a rendered run duration (`812ms`, `1.2s`, `35s`).
---@param text string
---@return boolean
local function has_duration(text)
    return text:find("%d+ms") ~= nil or text:find("%d+%.%ds") ~= nil or text:find("%d+s$") ~= nil
end

--- Wait until `pred` holds, then flush once more so the assertion sees the
--- settled buffer.
---@param pred fun(): boolean
---@param what string
local function wait_for(pred, what)
    assert.is_true(vim.wait(10000, pred, 5), "timed out waiting for " .. what)
    pump(60)
end

describe("grouped render: live run activity row", function()
    local saved ---@type table<string, any>

    --- A grouped history with a real window (the activity row measures it).
    ---@param tab pi.TabId
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        open_window(h)
        return h
    end

    --- Wait until the open run has painted its activity row.
    ---@param h pi.ChatHistory
    ---@param what string
    ---@return pi.HistoryRun run
    local function wait_live(h, what)
        wait_for(function()
            return h._run ~= nil and h._run.live_lines ~= nil
        end, what)
        return h._run
    end

    before_each(function()
        saved = {
            render = Config.options.render,
            assistant_render = Config.options.assistant_render,
            show_thinking = Config.options.show_thinking,
            turn_separator = Config.options.turn_separator,
            turn_stats = Config.options.turn_stats,
            spinner = Config.options.spinner,
        }
        Config.options.render = { engine = "builtin" }
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        Config.options.assistant_render = "grouped"
        -- classic = 80ms frames: a 400ms pump spans several frames.
        Config.options.spinner = "classic"
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    after_each(function()
        for key, value in pairs(saved) do
            Config.options[key] = value
        end
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    it("paints one activity row below the summary row for the open run", function()
        local h = new_history(TAB)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 41, sec = 0 }))
        pump()
        h:on_tool_start("bash", "live-1", { command = "git status" })
        local run = wait_live(h, "the open run's activity row")

        local row = h:_run_summary_row(run)
        assert.is_truthy(row, "the open run has a summary row")

        local m = live_mark(h, run)
        assert.is_truthy(m, "the activity extmark resolves")
        assert.are.equal(row, m.row, "the activity row is anchored on the summary row")
        local above = m.details.virt_lines_above
        assert.is_true(
            above == nil or above == false,
            "the activity row renders BELOW the summary row, got virt_lines_above=" .. vim.inspect(above)
        )
        local lines = m.details.virt_lines
        assert.are.equal(1, #lines, "one executing call is one activity row")

        local chunks = lines[1]
        local frame = frame_of(h, run)
        assert.are.equal(3, #frame, "the classic spinner frame is one 3-byte glyph, got " .. vim.inspect(frame))
        assert.are.equal(1, vim.fn.strdisplaywidth(frame), "the spinner frame is one display cell")
        assert.are.equal(row, summary_spin_mark(h, run).row, "the spinner is painted on the summary row")
        local icon = Tools.get_tool_icon("bash")
        assert.are.equal(6, #chunks, "indent, icon, name, separator, detail and duration")
        assert.are.equal(INDENT, chunks[1][1], "the row is indented")
        assert.are.equal("PiToolStatus", chunks[1][2], "the indent is plain status chrome")
        assert.are.equal(icon .. " ", chunks[2][1], "the tool's own icon names the row")
        assert.are.equal("PiToolHeader", chunks[2][2], "the tool icon uses the tool header hl")
        assert.are.equal("bash", chunks[3][1], "the display name follows the icon")
        assert.are.equal("PiToolHeader", chunks[3][2], "the display name uses the tool header hl")
        assert.are.equal("  ", chunks[4][1], "the detail is separated by two spaces")
        assert.are.equal("PiToolStatus", chunks[4][2], "the separator is plain status chrome")
        assert.are.equal("git status", chunks[5][1], "the argument detail is the inline text")
        assert.are.equal("PiToolCall", chunks[5][2], "the detail uses the tool call hl")
        local dur_chunk = chunks[#chunks]
        assert.are.equal("PiToolStatus", dur_chunk[2], "the elapsed time is plain status chrome")
        assert.is_truthy(
            dur_chunk[1]:find("^ · "),
            "the elapsed time is appended as ' · <dur>', got " .. dur_chunk[1]
        )
        assert.is_truthy(has_duration(dur_chunk[1]), "the appended suffix is a real duration")

        -- The summary row's own text stays the canonical static summary,
        -- WITHOUT a duration and WITHOUT a thinking icon: the inline spinner
        -- and the activity row carry the live state.
        local text = line_at(h, row)
        assert.are.equal(h:_run_summary_text(run), text, "the row text is the run's summary text")
        assert.are.equal(FOLD .. "bash", text, "the canonical summary is fold + parts only")
        assert.is_nil(text:find(Config.options.labels.thinking, 1, true), "no thinking icon on the summary row")
        assert.is_false(has_duration(text), "an open run leaves the duration to the activity row, got: " .. text)
        assert.are.equal(FOLD, text:sub(1, #FOLD), "the row starts with the collapsed fold glyph")
        assert.are.equal(1, #rows_with(h, "▸ bash"), "exactly one summary row")

        h:clear()
    end)

    it("advances the spinner frame on ticks without touching buffer text", function()
        local h = new_history(TAB + 1)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 42, sec = 0 }))
        pump()
        h:on_tool_start("bash", "live-2", { command = "make test" })
        local run = wait_live(h, "the open run's activity row")

        local row = h:_run_summary_row(run)
        local first_id = run.live_lines
        local first_spin_id = run.summary_spin
        local first_frame = frame_of(h, run)
        local first_row = line_at(h, row)
        local first_lines = lines_of(h)

        pump(400)

        local second_frame = frame_of(h, run)
        assert.is_true(
            first_frame ~= second_frame,
            ("the live spinner froze (frame %q after 400ms of an 80ms spinner)"):format(first_frame)
        )
        assert.are.same(first_lines, lines_of(h), "a tick never inserts, removes or rewrites buffer text")
        assert.are.equal(first_row, line_at(h, row), "a tick never rewrites the summary row")
        assert.are.equal(first_id, run.live_lines, "the activity row is redrawn in place under one id")
        assert.are.equal(first_spin_id, run.summary_spin, "the summary spinner updates in place under one id")
        assert.are.equal(row, live_mark(h, run).row, "the activity row stays anchored on the summary row")
        assert.are.equal(row, summary_spin_mark(h, run).row, "the summary spinner stays on the summary row")

        h:clear()
    end)

    it("tracks live activity: thinking, one call, overlapping calls, working", function()
        local h = new_history(TAB + 2)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 43, sec = 0 }))

        -- A streaming thought: its own row, with the streaming preview.
        h:on_thinking_start()
        local run = wait_live(h, "the thinking run's activity row")
        assert.is_true(run.active_thinking, "a streaming thinking block marks the run live")
        h:on_thinking_delta("checking the expiry claim")
        wait_for(function()
            return activity_text(h, run):find("expiry", 1, true) ~= nil
        end, "the thinking preview in the activity row")
        local think_row = activity_lines(h, run)[1]
        assert.are.equal(INDENT, think_row[1][1], "the thinking row is indented")
        assert.are.equal(
            Config.options.labels.thinking .. " ",
            think_row[2][1],
            "the thinking row names itself with the configured thinking label"
        )
        assert.are.equal("PiThinking", think_row[2][2], "the thinking label uses the thinking hl")
        local preview = think_row[3]
        assert.are.equal("PiThinkingPreview", preview[2], "the streaming preview uses the preview hl")
        assert.is_truthy(preview[1]:find("expiry", 1, true), "the preview shows the streaming thought")
        assert.is_truthy(has_duration(think_row[#think_row][1]), "the first row carries the elapsed time")

        h:on_thinking_end()
        pump(120)
        assert.is_true(activity_text(h, run):find("working…", 1, true) ~= nil, "an idle live run shows working…")
        assert.are.equal(1, #activity_lines(h, run), "working… is a single row")

        -- One executing call.
        h:on_tool_start("bash", "tool-1", { command = "git status" })
        pump(120)
        local one = activity_text(h, run)
        assert.are.equal(1, #activity_lines(h, run), "one call is one row")
        assert.is_truthy(one:find("bash", 1, true), "the executing call is named")
        assert.is_truthy(one:find("git status", 1, true), "the executing call's detail is shown")

        -- Two overlapping calls: two rows, oldest (emission order) first.
        h:on_tool_start("read", "tool-2", { path = "README.md" })
        pump(120)
        local lines = activity_lines(h, run)
        assert.are.equal(2, #lines, "two executing calls are two rows")
        local older = row_text(lines[1])
        local younger = row_text(lines[2])
        assert.is_truthy(older:find("bash", 1, true) and older:find("git status", 1, true), "row 1 is the older call")
        assert.is_nil(older:find("README", 1, true), "the older row does not name the younger call")
        assert.is_truthy(younger:find("read", 1, true) and younger:find("README", 1, true), "row 2 is read")
        assert.is_truthy(has_duration(older), "the elapsed time rides the FIRST row only")
        assert.is_nil(younger:find(" · ", 1, true), "later rows carry no elapsed time")

        -- Both calls end while the run stays open.
        h:on_tool_end("bash", "tool-1", txt("clean"), false)
        pump(120)
        lines = activity_lines(h, run)
        assert.are.equal(1, #lines, "the finished call leaves the activity row")
        assert.is_truthy(row_text(lines[1]):find("read", 1, true), "the remaining call is still named")
        h:on_tool_end("read", "tool-2", txt("readme"), false)
        pump(120)
        assert.is_true(activity_text(h, run):find("working…", 1, true) ~= nil, "no executing call -> working…")
        assert.is_false(run.sealed, "ending the last call does not seal the run")
        assert.are.same({}, run.active_tools, "every ended call leaves the live activity map")
        assert.is_truthy(run.live_lines, "the activity row survives a finished call")

        h:clear()
    end)

    it("freezes the row on seal and returns the duration to the summary text", function()
        local h = new_history(TAB + 3)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 44, sec = 0 }))
        pump()
        h:on_tool_start("bash", "live-3", { command = "sleep 1" })
        local run = wait_live(h, "the open run's activity row")
        local row = h:_run_summary_row(run)
        pump(200)
        assert.is_truthy(run.live_lines, "still live before the seal")

        h:on_tool_end("bash", "live-3", txt("done"), false)
        h:on_agent_end("Completed")
        wait_for(function()
            return run.sealed and run.live_lines == nil
        end, "the sealed run to drop its activity row")
        pump(200)

        assert.is_nil(run.live_lines, "a sealed run keeps no activity row")
        assert.is_nil(live_mark(h, run), "the activity extmark is gone")
        assert.is_nil(run.summary_spin, "the seal drops the summary spinner extmark")
        assert.is_nil(summary_spin_mark(h, run), "the summary spinner mark is gone")
        assert.is_false(any_virt_lines(h), "no virt_lines survive the seal")

        local text = line_at(h, row)
        assert.are.equal(h:_run_summary_text(run), text, "the sealed row is the canonical static summary")
        assert.is_nil(text:find(Config.options.labels.thinking, 1, true), "the sealed summary has no thinking icon")
        assert.is_true(has_duration(text), "the sealed summary carries its duration again, got: " .. text)
        assert.are.equal(FOLD, text:sub(1, #FOLD), "the sealed row keeps its fold glyph")

        h:clear()
    end)

    it("never animates a replayed run", function()
        local h = new_history(TAB + 4)
        local base = os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 45, sec = 0 }) * 1000
        h._replaying = true
        h:add_user_message("Run the checks.", base - 5000, 0, nil)
        h:on_agent_start(base)
        h:on_tool_start("bash", "replay-1", { command = "first replay command" }, { replay = true, started_at = base })
        pump(200)

        assert.are.equal(1, #h._runs, "a replayed call opens a grouped run")
        local run = h._runs[1]
        assert.is_true(run.replay, "the run is a replay run")
        assert.is_nil(run.live_lines, "a replayed run never gets an activity row")
        assert.is_nil(live_mark(h, run), "no activity extmark for a replayed run")
        assert.is_nil(run.summary_spin, "a replayed run never gets a summary spinner")
        assert.is_nil(summary_spin_mark(h, run), "no summary spinner mark for a replayed run")
        assert.is_false(any_virt_lines(h), "no activity row is painted for a replayed run")
        local row = h:_run_summary_row(run)
        assert.are.equal(FOLD, line_at(h, row):sub(1, #FOLD), "the replayed summary starts with the fold glyph")
        assert.is_nil(
            line_at(h, row):find(Config.options.labels.thinking, 1, true),
            "the replayed summary row carries no thinking icon"
        )

        pump(400)
        assert.is_nil(run.live_lines, "still no activity row after ticks")
        assert.is_nil(run.summary_spin, "still no summary spinner after ticks")
        assert.is_false(any_virt_lines(h), "still no activity row in the buffer after ticks")

        h:on_tool_end("bash", "replay-1", txt("ok one"), false, { replay = true, ended_at = base + 4000 })
        pump(120)
        h:on_tool_start("bash", "replay-2", { command = "second replay command" }, {
            replay = true,
            started_at = base + 6000,
        })
        pump(200)
        assert.is_nil(run.live_lines, "a second replayed call still animates nothing")
        assert.is_nil(run.active_tools and next(run.active_tools), "replay records no live activity")

        h:on_tool_end("bash", "replay-2", txt("ok two"), false, { replay = true, ended_at = base + 9000 })
        h:on_agent_end()
        h._replaying = false
        pump(200)
        assert.is_true(run.sealed, "the replay run seals at the true turn end")
        assert.is_nil(run.live_lines, "a sealed replayed run has no activity row")
        assert.is_nil(run.summary_spin, "a sealed replayed run has no summary spinner")
        assert.is_false(any_virt_lines(h), "no activity row after the sealed replay")
        local text = line_at(h, row)
        assert.are.equal(h:_run_summary_text(run), text, "the replayed row is the static summary")
        assert.is_nil(text:find(Config.options.labels.thinking, 1, true), "no thinking icon on the replayed row")
        assert.is_true(text:find("2 bash", 1, true) ~= nil, "both replayed calls are counted, got: " .. text)

        h:clear()
    end)

    it("never animates in classic mode", function()
        Config.options.assistant_render = "classic"
        local h = new_history(TAB + 5)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 46, sec = 0 }))
        pump()
        h:on_tool_start("bash", "classic-1", { command = "git log" })
        pump(200)

        assert.is_nil(h._run, "classic mode opens no grouped run")
        assert.are.equal(0, #h._runs, "classic mode records no runs")
        assert.is_false(any_virt_lines(h), "classic mode paints no activity row")
        assert.are.equal(1, #rows_with(h, "git log"), "the bash block renders normally")

        pump(400)
        assert.is_nil(h._run, "still no grouped run after ticks")
        assert.is_false(any_virt_lines(h), "still no activity row after ticks")

        h:on_tool_end("bash", "classic-1", txt("commits"), false)
        h:on_agent_end("Completed")
        pump(200)
        assert.is_nil(h._run, "no run is opened at the turn end either")
        assert.is_false(any_virt_lines(h), "still no activity row at the turn end")
        assert.are.equal(1, #rows_with(h, "commits"), "the block output renders normally")

        h:clear()
    end)

    it("arms the spinner timer for a pure-thinking live run and stops it on the seal", function()
        local h = new_history(TAB + 6)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 47, sec = 0 }))
        pump()
        h:on_thinking_start()
        local run = wait_live(h, "the thinking run's activity row")

        assert.is_nil(h._status_text, "no status text holds the timer")
        assert.are.equal(0, h:running_tool_count(), "no tool block holds the timer")
        assert.is_not_nil(h._spinner_timer, "an open live run arms the spinner timer on its own")

        local first = frame_of(h, run)
        pump(400)
        assert.is_true(first ~= frame_of(h, run), "the armed timer animates the activity row")

        h:on_thinking_end()
        pump(120)
        assert.is_not_nil(h._spinner_timer, "the run is still live after the thinking block ends")

        h:on_agent_end("Completed")
        assert.is_true(
            vim.wait(1000, function()
                return h._spinner_timer == nil
            end),
            "the spinner timer stops once the run is sealed"
        )
        assert.is_nil(h._run, "the seal closes the open run")
        assert.is_nil(run.live_lines, "the seal drops the run's activity-row extmark")
        assert.is_nil(run.summary_spin, "the seal drops the summary spinner extmark")
        assert.is_nil(summary_spin_mark(h, run), "the summary spinner mark is gone")
        assert.is_false(any_virt_lines(h), "the seal drops the activity row")

        h:clear()
    end)

    it("freezes the row on abort: no activity row, no duration, an explicit aborted marker", function()
        local h = new_history(TAB + 7)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 48, sec = 0 }))
        pump()
        h:on_tool_start("bash", "abort-1", { command = "long command" })
        local run = wait_live(h, "the open run's activity row")
        local row = h:_run_summary_row(run)
        pump(200)
        assert.is_truthy(activity_text(h, run):find("long command", 1, true), "the call is named before the abort")

        h:mark_pending_tools_errored("boom")
        wait_for(function()
            return run.aborted
        end, "the aborted run to close")
        pump(200)

        assert.is_true(run.aborted, "the run records the abort")
        assert.is_nil(run.live_lines, "an aborted run keeps no activity row")
        assert.is_nil(live_mark(h, run), "the activity extmark is gone after the abort")
        assert.is_nil(run.summary_spin, "an aborted run keeps no summary spinner")
        assert.is_nil(summary_spin_mark(h, run), "the summary spinner mark is gone after the abort")
        assert.is_false(any_virt_lines(h), "no activity row survives the abort")

        local text = line_at(h, row)
        assert.are.equal(h:_run_summary_text(run), text, "the aborted row is the static summary")
        assert.are.equal(FOLD .. "bash · aborted · 1 failed", text, "aborted summary is fold + parts + aborted")
        assert.is_nil(text:find(Config.options.labels.thinking, 1, true), "the aborted summary has no thinking icon")
        assert.is_false(has_duration(text), "an aborted summary renders no duration, got: " .. text)
        assert.is_truthy(text:find("boom", 1, true) ~= nil or #rows_with(h, "boom") >= 1, "the abort message renders")

        h:clear()
    end)

    it("falls back to N steps only when breakdown and thoughts are both empty", function()
        local h = new_history(TAB + 90)
        local run = {
            expanded = false,
            tool_names = {},
            thoughts = 0,
            steps = 3,
            aborted = false,
            failed = 0,
            elapsed_ms = 4000,
            sealed = true,
        }
        local text = h:_run_summary_text(run)
        assert.is_truthy(text:find("3 steps", 1, true), "pure fallback keeps N steps: " .. text)
        run.tool_names = { "bash" }
        assert.is_nil(h:_run_summary_text(run):find("steps", 1, true), "breakdown present: no steps fallback")
        run.tool_names = {}
        run.thoughts = 2
        assert.is_nil(h:_run_summary_text(run):find("steps", 1, true), "thoughts present: no steps fallback")
        assert.is_truthy(h:_run_summary_text(run):find("2 thoughts", 1, true))
    end)

    it("keeps the activity row anchored to the summary row across <Tab>", function()
        local h = new_history(TAB + 8)
        local win = h:win()
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 49, sec = 0 }))
        pump()
        h:on_tool_start("bash", "tab-1", { command = "git diff --stat" })
        local run = wait_live(h, "the open run's activity row")

        local row = h:_run_summary_row(run)
        assert.are.equal(row, live_mark(h, run).row, "the activity row starts on the summary row")
        assert.are.equal(row, summary_spin_mark(h, run).row, "the summary spinner starts on the summary row")
        local before = activity_body(h, run)

        vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "<Tab> on the summary row expands the live run")
        pump(120)

        assert.is_true(run.expanded, "the live run is expanded")
        assert.are.equal(row, h:_run_summary_row(run), "expanding keeps the summary on its row")
        assert.are.equal(row, live_mark(h, run).row, "the activity row follows the summary row")
        assert.are.equal(row, summary_spin_mark(h, run).row, "the summary spinner follows the summary row")
        assert.are.equal(
            Tools.GLYPHS.FOLD_OPEN,
            line_at(h, row):sub(1, #Tools.GLYPHS.FOLD_OPEN),
            "the summary row shows the open fold glyph"
        )
        assert.are.equal(
            before,
            activity_body(h, run),
            "the activity row still names the executing call after expanding"
        )

        vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
        assert.is_true(h:toggle_run_block(), "second <Tab> collapses the live run")
        pump(120)

        assert.is_false(run.expanded, "the live run is collapsed again")
        assert.are.equal(row, h:_run_summary_row(run), "collapsing keeps the summary on its row")
        assert.are.equal(row, live_mark(h, run).row, "the activity row is still on the summary row")
        assert.are.equal(row, summary_spin_mark(h, run).row, "the summary spinner is still on the summary row")
        assert.are.equal(before, activity_body(h, run), "the activity row is still there after collapsing")

        h:clear()
    end)

    it("run_live_activity: pure helper cases", function()
        -- Nothing executing, nothing thinking.
        assert.are.same({}, Tools.run_live_activity(nil, nil))
        assert.are.same({}, Tools.run_live_activity(false, {}))

        -- A streaming thought: one thinking entry with the configured label as
        -- its icon (and nothing else).
        local thinking = Tools.run_live_activity(true, nil)
        assert.are.equal(1, #thinking, "thinking only is one activity entry")
        assert.are.equal("thinking", thinking[1].kind)
        assert.are.equal(Config.options.labels.thinking, thinking[1].icon, "the thinking icon is the configured label")

        -- One executing call: its own icon, display name and detail.
        local one = Tools.run_live_activity(false, {
            a = { name = "bash", display_name = "bash", detail = "ls -la", seq = 1 },
        })
        assert.are.equal(1, #one)
        assert.are.equal("tool", one[1].kind)
        assert.are.equal(Tools.get_tool_icon("bash"), one[1].icon, "a tool row carries the tool's own icon")
        assert.are.equal("bash", one[1].name)
        assert.are.equal("ls -la", one[1].detail)

        -- The display name wins over the raw tool name (that is what the block
        -- header shows), and a missing display name falls back to the tool name.
        local named = Tools.run_live_activity(false, {
            a = { name = "read", display_name = "afile.lua", detail = "afile.lua", seq = 1 },
        })
        assert.are.equal("afile.lua", named[1].name, "the display name is preferred")
        assert.are.equal(Tools.get_tool_icon("read"), named[1].icon, "the icon still comes from the tool name")
        local bare = Tools.run_live_activity(false, { a = { name = "bash", detail = "true", seq = 1 } })
        assert.are.equal("bash", bare[1].name, "without a display name the tool name is used")

        -- Concurrency: every executing call, OLDEST first by emission seq, and
        -- the streaming thought last.
        local three = Tools.run_live_activity(true, {
            c = { name = "grep", detail = "pattern", seq = 3 },
            a = { name = "bash", detail = "make test", seq = 1 },
            b = { name = "read", detail = "afile.lua", seq = 2 },
        })
        assert.are.equal(4, #three, "three calls + the streaming thought")
        assert.are.same({ "bash", "read", "grep", "thinking" }, {
            three[1].name,
            three[2].name,
            three[3].name,
            three[4].kind,
        }, "entries are ordered oldest-first with thinking last")
        assert.are.equal(Tools.get_tool_icon("grep"), three[3].icon, "each row keeps its own tool icon")
        assert.are.equal(Config.options.labels.thinking, three[4].icon, "the trailing thinking row keeps its icon")

        -- A missing seq sorts last and ties break on the id, so `pairs` order
        -- never decides the row order: `y` < `z` puts `y` first.
        local unsequenced = Tools.run_live_activity(false, {
            z = { name = "read", detail = "afile.lua" },
            y = { name = "bash", detail = "true" },
        })
        assert.are.equal("bash", unsequenced[1].name, "an unsequenced pair still orders deterministically")
        assert.are.equal("read", unsequenced[2].name)

        -- Malformed entries never error and never yield an empty name/icon.
        local ok_bad, bad = pcall(Tools.run_live_activity, false, { a = 5 })
        assert.is_true(ok_bad, "a non-table entry must not error: " .. tostring(bad))
        assert.are.equal(1, #bad, "a malformed entry still yields one row")
        assert.are.equal("tool", bad[1].name, "a malformed entry degrades to a generic name")
        assert.are.equal(Tools.get_tool_icon("tool"), bad[1].icon, "and to the generic tool icon")
        local ok_noname, noname = pcall(Tools.run_live_activity, false, { a = { seq = 1 } })
        assert.is_true(ok_noname, "a missing name must not error: " .. tostring(noname))
        assert.are.equal("tool", noname[1].name, "a missing name degrades to a generic name")
        local ok_odd, odd = pcall(Tools.run_live_activity, true, "not a table")
        assert.is_true(ok_odd, "a non-table activity map must not error: " .. tostring(odd))
        assert.are.equal(1, #odd, "with no usable tools only the thinking entry remains")
        assert.are.equal("thinking", odd[1].kind)

        -- Five executing calls: the renderer shows 3 rows and appends the count
        -- overflow to the third.
        local h = new_history(TAB + 9)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 50, sec = 0 }))
        pump()
        for i = 1, 5 do
            h:on_tool_start("bash", "many-" .. i, { command = "cmd-" .. i })
            pump(20)
        end
        local run = wait_live(h, "the five-call activity row")
        wait_for(function()
            local n = 0
            for _ in pairs(run.active_tools or {}) do
                n = n + 1
            end
            return n == 5
        end, "all five calls to register as executing")
        local rendered = activity_lines(h, run)
        assert.are.equal(3, #rendered, "at most 3 activity rows render")
        assert.is_true(row_text(rendered[3]):find(" (+2)", 1, true) ~= nil, "the overflow collapses into (+N) on row 3")
        assert.is_nil(row_text(rendered[1]):find("(+", 1, true), "earlier rows carry no overflow count")
        assert.is_nil(row_text(rendered[2]):find("(+", 1, true), "earlier rows carry no overflow count")
        assert.is_true(row_text(rendered[1]):find("cmd-1", 1, true) ~= nil, "row 1 names the oldest call")
        assert.is_true(row_text(rendered[3]):find("cmd-3", 1, true) ~= nil, "row 3 names the third call")

        h:clear()
    end)

    it("keeps thinking as the last row and caps tools at 2 while thinking streams", function()
        local h = new_history(TAB + 10)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 51, sec = 0 }))
        pump()
        h:on_thinking_start()
        h:on_thinking_delta("weighing the evidence for the claim")
        local run = wait_live(h, "the thinking run's activity row")
        for i = 1, 4 do
            h:on_tool_start("bash", "tw-" .. i, { command = "cmd-think-" .. i })
            pump(20)
        end
        wait_for(function()
            local n = 0
            for _ in pairs(run.active_tools or {}) do
                n = n + 1
            end
            return n == 4 and run.active_thinking
        end, "four calls and the thought to register as executing")
        wait_for(function()
            return #activity_lines(h, run) == 3
        end, "the activity row to settle at 3 rows")

        local lines = activity_lines(h, run)
        assert.are.equal(3, #lines, "2 tool rows + the thinking row")
        assert.is_true(row_text(lines[1]):find("cmd-think-1", 1, true) ~= nil, "row 1 is the oldest call")
        assert.is_true(row_text(lines[2]):find("cmd-think-2", 1, true) ~= nil, "row 2 is the second call")
        assert.is_true(
            row_text(lines[2]):find(" (+2)", 1, true) ~= nil,
            "the overflow counts only hidden tools, on the last tool row"
        )
        assert.is_nil(row_text(lines[3]):find("cmd-think", 1, true), "the last row is not a tool row")
        assert.is_true(row_text(lines[3]):find("evidence", 1, true) ~= nil, "thinking stays the last row")
        assert.are.same(
            Config.options.labels.thinking .. " ",
            lines[3][2][1],
            "the last row carries the thinking label"
        )

        h:clear()
    end)

    it("middle-elides an over-width tool detail, keeping the tail", function()
        local h = new_history(TAB + 11)
        h:on_agent_start(os.time({ year = 2026, month = 7, day = 24, hour = 21, min = 52, sec = 0 }))
        pump()
        local head = string.rep("h", 60)
        local tail = string.rep("t", 60)
        h:on_tool_start("bash", "wide-1", { command = head .. "MIDDLE" .. tail })
        local run = wait_live(h, "the wide-call activity row")
        wait_for(function()
            return activity_text(h, run):find("…", 1, true) ~= nil
        end, "the detail to elide")

        local text = activity_text(h, run)
        assert.is_true(text:find("MIDDLE", 1, true) == nil, "the middle is elided")
        assert.is_true(text:find(string.rep("t", 40), 1, true) ~= nil, "the detail tail survives the elision")
        assert.is_true(text:find(head:sub(1, 20), 1, true) ~= nil, "the detail head survives (40/60 split)")

        h:clear()
    end)
end)
