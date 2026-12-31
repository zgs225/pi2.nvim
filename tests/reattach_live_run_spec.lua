-- Live view rebuilds (reattach_view / the sub-session viewer's live replay)
-- must keep an in-flight grouped run live.
--
-- A live chat clears and replays `get_messages` when the tab switches to a
-- sub-session view and back. A transcript captured mid-tool carries the
-- assistant toolCall without a toolResult, so replay rendered it with
-- `replay = true` and sealed the run at the turn boundary, leaving a static
-- `▸ 1 step · dispatch_subagents` (no spinner, no activity row, no duration)
-- while the backend was still executing the call. Both live replay paths revive
-- the unfinished tail run; historical/dormant replay must stay static.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")
local Chat = require("pi.ui.chat")
local Sessions = require("pi.sessions.manager")
local Viewer = require("pi.ui.subsession_viewer")
local Manifest = require("pi.subsessions.manifest")
local Read = require("pi.subsessions.read")

local FOLD = Tools.GLYPHS.FOLD_CLOSE
local DISPATCH = "dispatch_subagents"
local TAB = 3310

local DISPATCH_INPUT = {
    items = {
        { task = "build the parser" },
        { name = "tester", task = "write tests" },
        { task = "check the docs" },
    },
    wait = true,
}

---@param ms integer?
local function pump(ms)
    vim.wait(ms or 60, function()
        return false
    end)
end

---@param pred fun(): boolean
---@param what string
local function wait_for(pred, what)
    assert.is_true(vim.wait(10000, pred, 5), "timed out waiting for " .. what)
    pump(60)
end

---@param text string
---@return table
local function txt(text)
    return { content = { { type = "text", text = text } } }
end

---@param h pi.ChatHistory
---@return string[]
local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

---@param h pi.ChatHistory
---@param row integer 0-indexed
---@return string
local function line_at(h, row)
    return vim.api.nvim_buf_get_lines(h:buf(), row, row + 1, false)[1] or ""
end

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
---@param id integer?
---@return { row: integer, col: integer, details: table }?
local function extmark_by_id(h, id)
    if not id then
        return nil
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(h:buf(), h:ns(), id, { details = true })
    if not pos[1] then
        return nil
    end
    return { row = pos[1], col = pos[2], details = pos[3] or {} }
end

---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return { row: integer, col: integer, details: table }?
local function live_mark(h, run)
    return extmark_by_id(h, run.live_lines)
end

---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return { row: integer, col: integer, details: table }?
local function summary_spin_mark(h, run)
    return extmark_by_id(h, run.summary_spin)
end

---@param chunks { [1]: string, [2]: string }[]
---@return string
local function row_text(chunks)
    local parts = {}
    for _, chunk in ipairs(chunks) do
        parts[#parts + 1] = chunk[1]
    end
    return table.concat(parts)
end

---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return { [1]: string, [2]: string }[][]
local function activity_lines(h, run)
    local m = live_mark(h, run)
    assert.is_truthy(m, "the live run has no activity-row extmark")
    local virt = m.details.virt_lines
    assert.is_truthy(virt and #virt > 0, "the live run's extmark carries no virt_lines")
    return virt
end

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

--- Activity text minus the leading indent and the elapsed suffix.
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

---@param h pi.ChatHistory
---@param run pi.HistoryRun
---@return string
local function frame_of(h, run)
    local m = summary_spin_mark(h, run)
    assert.is_truthy(m, "the live run has no summary spinner extmark")
    assert.are.equal(#FOLD, m.col, "the spinner follows the fold glyph")
    local virt = m.details.virt_text
    assert.is_truthy(virt and #virt > 0, "the summary spinner extmark carries no virt_text")
    return (virt[1][1]:gsub("%s+$", ""))
end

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

---@param text string
---@return boolean
local function has_duration(text)
    return text:find("%d+ms") ~= nil or text:find("%d+%.%ds") ~= nil or text:find("%d+s") ~= nil
end

--- Expected live-activity strings for `tool_name` + `input`, derived from the
--- same Tools helpers the renderer uses (language-independent).
---@param tool_name string
---@param input table
---@return string display_name
---@return string? detail
local function expected_activity(tool_name, input)
    return Tools.flatten_line(Tools.tool_display_name(tool_name, input)), Tools.tool_row_detail(tool_name, input)
end

--- Mid-tool transcript: prose then an assistant toolCall with no toolResult.
---@param base integer epoch ms
---@param tool_name string
---@param tool_call_id string
---@param input table
---@return table[]
local function mid_tool_messages(base, tool_name, tool_call_id, input)
    return {
        { role = "user", content = "Delegate the work.", timestamp = base - 5000 },
        {
            role = "assistant",
            timestamp = base,
            content = {
                { type = "text", text = "Delegating now." },
                {
                    type = "toolCall",
                    toolCallId = tool_call_id,
                    toolName = tool_name,
                    arguments = input,
                },
            },
        },
    }
end

--- Replay a mid-tool transcript into a History and seal the tail run, exactly
--- like replay_messages' final pending_agent_end flush.
---@param h pi.ChatHistory
---@param base integer epoch ms
---@param tool_name string
---@param tool_call_id string
---@param input table
local function replay_mid_tool(h, base, tool_name, tool_call_id, input)
    h._replaying = true
    h:add_user_message("Delegate the work.", base - 5000, 0, nil)
    h:on_agent_start(base)
    h:on_text_delta("Delegating now.")
    h:on_tool_start(tool_name, tool_call_id, input, { replay = true, started_at = base })
    h:on_agent_end()
    pump(150)
    h._replaying = false
end

describe("live view rebuild: revive the in-flight grouped run", function()
    local saved ---@type table<string, any>
    local created_histories ---@type pi.ChatHistory[]
    local created_chats ---@type pi.Chat[]
    local created_wins ---@type integer[]
    local temp_files ---@type string[]
    local orig_manifest_load ---@type any
    local orig_get_by_id ---@type any
    local orig_find_path ---@type any

    ---@param h pi.ChatHistory
    ---@return integer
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
        created_wins[#created_wins + 1] = win
        pump(40)
        return win
    end

    ---@param tab pi.TabId
    ---@return pi.ChatHistory
    local function new_history(tab)
        local h = History.new(tab)
        created_histories[#created_histories + 1] = h
        open_window(h)
        return h
    end

    ---@param tab pi.TabId
    ---@return pi.Chat
    local function new_chat(tab)
        local chat = Chat.new(tab, "side", {
            send = function()
                return true
            end,
        })
        created_chats[#created_chats + 1] = chat
        open_window(chat._history)
        return chat
    end

    before_each(function()
        created_histories = {}
        created_chats = {}
        created_wins = {}
        temp_files = {}
        orig_manifest_load = Manifest.load
        orig_get_by_id = Sessions.get_by_id
        orig_find_path = Read.find_path
        saved = {
            render = Config.options.render,
            assistant_render = Config.options.assistant_render,
            show_thinking = Config.options.show_thinking,
            turn_separator = Config.options.turn_separator,
            turn_stats = Config.options.turn_stats,
            spinner = Config.options.spinner,
            title = Config.options.title and vim.deepcopy(Config.options.title) or nil,
        }
        Config.options.render = { engine = "builtin" }
        Config.options.show_thinking = true
        Config.options.turn_separator = true
        Config.options.turn_stats = true
        Config.options.assistant_render = "grouped"
        Config.options.spinner = "classic"
        Config.options.title = { lang = "en" }
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    after_each(function()
        Viewer.close()
        for _, win in ipairs(created_wins) do
            if vim.api.nvim_win_is_valid(win) then
                pcall(vim.api.nvim_win_close, win, true)
            end
        end
        for _, chat in ipairs(created_chats) do
            pcall(function()
                chat:clear()
            end)
            pcall(chat.dispose, chat)
            pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
            pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
        end
        for _, h in ipairs(created_histories) do
            pcall(function()
                h:clear()
            end)
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end
        Manifest.load = orig_manifest_load
        Sessions.get_by_id = orig_get_by_id
        Read.find_path = orig_find_path
        Sessions._reset()
        for _, path in ipairs(temp_files) do
            os.remove(path)
        end
        Config.options.title = saved.title
        Config.options.render = saved.render
        Config.options.assistant_render = saved.assistant_render
        Config.options.show_thinking = saved.show_thinking
        Config.options.turn_separator = saved.turn_separator
        Config.options.turn_stats = saved.turn_stats
        Config.options.spinner = saved.spinner
        pcall(function()
            require("pi.ui.render")._reset()
        end)
    end)

    -- (a) History-level: the reported bug — mid-tool replay + seal + revive.
    it("revives an unfinished tail run after a mid-tool replay and keeps one run on the live end", function()
        local h = new_history(TAB)
        local base = os.time() * 1000 - 2000

        -- A live grouped turn with prose and thinking before the dispatch run.
        h:on_agent_start(base)
        pump()
        h:on_thinking_start()
        h:on_thinking_delta("planning the delegation")
        h:on_thinking_end()
        pump(60)
        h:on_text_delta("Delegating now.")
        pump(60)
        h:on_tool_start(DISPATCH, "call_dispatch", DISPATCH_INPUT)
        wait_for(function()
            return h._run ~= nil and h._run.live_lines ~= nil
        end, "the live dispatch activity row")
        local live_run = h._run
        assert.is_true(h:_run_is_live(live_run), "the live dispatch run animates")
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH, line_at(h, h:_run_summary_row(live_run)))

        -- Simulate the mid-tool replay + seal done by a live view rebuild.
        h:clear()
        replay_mid_tool(h, base, DISPATCH, "call_dispatch", DISPATCH_INPUT)

        assert.are.equal(1, #h._runs, "the prose+tool replay produces one grouped run")
        local run = h._runs[1]
        assert.is_nil(h._run, "the replay flush leaves no run open")
        assert.is_true(run.sealed, "the replay flush seals the run before revive")
        assert.is_true(run.replay, "the replayed run is marked replay")
        local before_row = h:_run_summary_row(run)
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH, line_at(h, before_row))
        assert.is_nil(run.live_lines)
        assert.is_nil(run.summary_spin)
        assert.is_false(any_virt_lines(h))

        local display_name, detail = expected_activity(DISPATCH, DISPATCH_INPUT)
        assert.is_true(h:revive_inflight_run(), "the unfinished tail run revives")

        assert.are.equal(run, h._run, "revive reopens the tail run")
        assert.is_true(h:_run_is_live(run), "the revived run is live")
        assert.is_false(run.sealed)
        assert.is_true(not run.replay, "revive clears replay")
        assert.is_nil(run.aborted, "a normal revived run stays unaborted")
        assert.is_nil(run.active_thinking)

        local active = run.active_tools["call_dispatch"]
        assert.is_not_nil(active, "the unfinished call is live activity again")
        assert.are.equal(DISPATCH, active.name)
        assert.are.equal(display_name, active.display_name)
        assert.are.equal(detail, active.detail)
        assert.are.equal(type(run.members[1].seq), "number")
        assert.are.equal(run.members[1].seq, active.seq, "the activity entry keeps the member's seq")
        assert.is_true(run.elapsed_ms >= 1000, "elapsed continues from the recorded start, got " .. run.elapsed_ms)

        local row = h:_run_summary_row(run)
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH, line_at(h, row), "summary keeps its live text")
        assert.is_false(has_duration(line_at(h, row)), "a live run omits the duration in its summary row")
        assert.are.equal(row, summary_spin_mark(h, run).row, "the spinner sits on the summary row")
        assert.are.equal(row, live_mark(h, run).row, "the activity row sits on the summary row")
        local shown = activity_text(h, run)
        assert.is_truthy(has_duration(shown), "the activity row shows a live duration, got " .. shown)
        local body = activity_body(h, run)
        assert.is_truthy(body:find(display_name, 1, true), "the activity row names the dispatch label: " .. body)
        assert.is_truthy(body:find(detail, 1, true), "the activity row shows the dispatch detail: " .. body)

        -- Spinner ticks and elapsed grows without touching buffer text.
        local frame_before = frame_of(h, run)
        local activity_before = activity_text(h, run)
        local hrtime_before = vim.uv.hrtime() / 1e9 - run.t0
        local lines_before = lines_of(h)
        pump(450)
        assert.is_true(frame_before ~= frame_of(h, run), "the revived spinner ticks")
        assert.is_true(activity_before ~= activity_text(h, run), "the elapsed clock ticks in the activity row")
        assert.is_true((vim.uv.hrtime() / 1e9 - run.t0) - hrtime_before >= 0.2, "live elapsed keeps advancing")
        assert.are.same(lines_before, lines_of(h), "a tick never rewrites buffer text")

        -- The live end lands on the revived run: activity clears, duration is real.
        local result = txt("done")
        result.durationMs = 250
        h:on_tool_end(DISPATCH, "call_dispatch", result, false)
        pump(150)

        assert.are.equal(1, #h._runs, "the live end does not synthesize a second run")
        assert.are.equal(run, h._runs[1])
        assert.are.equal(nil, next(run.active_tools), "the finished call leaves active_tools")
        assert.is_true(run.members[1].finished, "the member is marked finished on the revived run")
        assert.are.equal(250, run.members[1].duration_ms)
        assert.is_true(run.elapsed_ms > 0, "a live end records the run's elapsed time from t0")
        assert.is_truthy(activity_body(h, run):find("working…", 1, true), "no executing call -> working…")

        h:on_agent_end("Completed")
        wait_for(function()
            return run.sealed and run.live_lines == nil
        end, "the revived run to seal")
        pump(120)
        assert.is_nil(run.summary_spin, "sealing drops the summary spinner")
        assert.are.equal(nil, live_mark(h, run), "sealing drops the activity row")
        assert.is_false(any_virt_lines(h), "no virt_lines survive the seal")
        local sealed_text = line_at(h, row)
        assert.are.equal(h:_run_summary_text(run), sealed_text, "the sealed row is the canonical static summary")
        assert.is_true(has_duration(sealed_text), "the sealed summary has a duration, got " .. sealed_text)
        assert.is_nil(sealed_text:find("0ms", 1, true), "the duration is not 0ms")
        assert.is_true(sealed_text:find(DISPATCH, 1, true) ~= nil)
        assert.are.equal(1, #rows_with(h, "1 step · " .. DISPATCH), "exactly one summary row")
    end)

    -- (b) Finished tool / idle turn must not revive.
    it("does not revive a replayed tail whose tool is finished and keeps historical replay static", function()
        local h = new_history(TAB + 1)
        local base = os.time() * 1000 - 5000
        h._replaying = true
        h:add_user_message("Run the command.", base - 5000, 0, nil)
        h:on_agent_start(base)
        h:on_tool_start("bash", "done-1", { command = "git status" }, { replay = true, started_at = base })
        h:on_tool_end("bash", "done-1", txt("ok"), false, {
            replay = true,
            started_at = base,
            ended_at = base + 1200,
        })
        h:on_agent_end()
        pump(150)
        h._replaying = false

        assert.are.equal(1, #h._runs)
        local run = h._runs[1]
        assert.is_true(run.sealed)
        assert.is_true(run.replay)
        assert.is_false(h:revive_inflight_run(), "a finished tool cannot revive the run")
        assert.is_nil(h._run, "no run is open")
        assert.is_nil(run.live_lines)
        assert.is_nil(run.summary_spin)
        assert.is_false(any_virt_lines(h))
        local text = line_at(h, h:_run_summary_row(run))
        assert.is_truthy(text:find("1 step · bash", 1, true))
        assert.is_true(has_duration(text), "historical replay keeps its recorded duration")

        -- An idle completed live turn does not revive either.
        local h2 = new_history(TAB + 2)
        h2:on_agent_start(base)
        pump()
        h2:on_tool_start("bash", "live-done", { command = "true" })
        pump(80)
        h2:on_tool_end("bash", "live-done", txt("ok"), false)
        h2:on_agent_end("Completed")
        wait_for(function()
            return h2._runs[1] ~= nil and h2._runs[1].sealed
        end, "the live turn to seal")
        assert.is_false(h2:revive_inflight_run(), "an idle completed turn never revives")
        assert.is_nil(h2._run)
        assert.is_false(any_virt_lines(h2))
    end)

    -- (c) Parallel batch: only unfinished members are active, ordered by seq.
    it("rebuilds every unfinished parallel call in seq order and ignores finished ones", function()
        local h = new_history(TAB + 3)
        local base = os.time() * 1000 - 2000
        local bash_input = { command = "git status --short" }
        local read_input = { path = "README.md" }
        h._replaying = true
        h:add_user_message("Run both.", base - 5000, 0, nil)
        h:on_agent_start(base)
        h:on_tool_start("bash", "par-1", bash_input, { replay = true, started_at = base })
        h:on_tool_start("read", "par-2", read_input, { replay = true, started_at = base })
        h:on_agent_end()
        pump(150)
        h._replaying = false

        local run = h._runs[1]
        assert.is_true(h:revive_inflight_run())
        assert.are.equal(run, h._run)
        local bash_active = run.active_tools["par-1"]
        local read_active = run.active_tools["par-2"]
        assert.is_not_nil(bash_active)
        assert.is_not_nil(read_active)
        assert.is_true(bash_active.seq < read_active.seq, "seq follows emission order")
        local bash_name, bash_detail = expected_activity("bash", bash_input)
        local read_name, read_detail = expected_activity("read", read_input)
        assert.are.equal(bash_name, bash_active.display_name)
        assert.are.equal(bash_detail, bash_active.detail)
        assert.are.equal(read_name, read_active.display_name)
        assert.are.equal(read_detail, read_active.detail)
        local lines = activity_lines(h, run)
        assert.are.equal(2, #lines, "both unfinished calls are activity rows")
        assert.is_truthy(row_text(lines[1]):find(bash_name, 1, true))
        assert.is_truthy(row_text(lines[2]):find(read_name, 1, true))

        -- Mixed: one finished, one still running -> only the running one is active.
        local h2 = new_history(TAB + 4)
        local dispatch_input = DISPATCH_INPUT
        h2._replaying = true
        h2:add_user_message("Mixed.", base - 5000, 0, nil)
        h2:on_agent_start(base)
        h2:on_tool_start("bash", "mix-1", { command = "finished command" }, { replay = true, started_at = base })
        h2:on_tool_start(DISPATCH, "mix-2", dispatch_input, { replay = true, started_at = base })
        h2:on_tool_end("bash", "mix-1", txt("ok"), false, { replay = true, ended_at = base + 500 })
        h2:on_agent_end()
        pump(150)
        h2._replaying = false

        local run2 = h2._runs[1]
        assert.is_true(h2:revive_inflight_run())
        assert.are.equal(run2, h2._run)
        assert.is_nil(run2.active_tools["mix-1"], "a finished call is not live activity")
        assert.is_not_nil(run2.active_tools["mix-2"], "only the unfinished call is live activity")
        local dispatch_name, dispatch_detail = expected_activity(DISPATCH, dispatch_input)
        local body = activity_body(h2, run2)
        assert.is_truthy(body:find(dispatch_name, 1, true))
        assert.is_truthy(body:find(dispatch_detail, 1, true))
        assert.is_nil(body:find("finished command", 1, true), "the finished sibling left the activity row")
    end)

    -- D1: a stale/non-tail run must not revive when non-blank content follows it.
    it("refuses to revive an unfinished run when non-blank content follows it", function()
        local h = new_history(TAB + 7)
        local base = os.time() * 1000 - 2000
        h._replaying = true
        h:add_user_message("Start the work.", base - 5000, 0, nil)
        h:on_agent_start(base)
        h:on_tool_start(DISPATCH, "stale-call", DISPATCH_INPUT, { replay = true, started_at = base })
        -- Mid-turn replay flush before the trailing user message, as in
        -- replay_messages' pending_agent_end branch for role == "user".
        h:on_agent_end()
        h:add_user_message("Follow up while the tool is still unfinished.", base + 1000, 0, nil)
        pump(150)
        h._replaying = false

        assert.are.equal(1, #h._runs)
        local run = h._runs[1]
        assert.is_true(run.sealed)
        assert.is_true(run.replay)
        assert.is_true(h:_content_end_row() > (h:_run_end_row(run) or 0), "the user message follows the run")
        assert.is_false(h:revive_inflight_run(), "a run with trailing content must not revive")
        assert.is_nil(h._run, "no run is open")
        assert.is_nil(run.live_lines)
        assert.is_nil(run.summary_spin)
        assert.is_false(any_virt_lines(h))
        assert.is_true(run.sealed, "the run stays sealed")
        assert.are.equal(nil, next(run.active_tools), "no live activity is rebuilt")
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH, line_at(h, h:_run_summary_row(run)))
    end)

    -- D2: the elapsed clock keeps the earlier span of finished members in the same run.
    it("seeds the revived elapsed clock from earlier finished members in the same run", function()
        local h = new_history(TAB + 8)
        local run_start = os.time() * 1000 - 4000
        local later_start = run_start + 2000
        h._replaying = true
        h:add_user_message("Run a two-step continuation.", run_start - 5000, 0, nil)
        h:on_agent_start(run_start)
        h:on_tool_start("bash", "age-1", { command = "first" }, { replay = true, started_at = run_start })
        h:on_tool_end("bash", "age-1", txt("ok"), false, {
            replay = true,
            started_at = run_start,
            ended_at = run_start + 1000,
        })
        -- Tool-only continuation joins the same run at a later start timestamp.
        h:on_tool_start("bash", "age-2", { command = "second" }, { replay = true, started_at = later_start })
        h:on_agent_end()
        pump(150)
        h._replaying = false

        assert.are.equal(1, #h._runs)
        local run = h._runs[1]
        assert.are.equal(run_start, run.start_ms, "the run records the earlier member start")
        assert.is_true(h:revive_inflight_run())
        assert.are.equal(run, h._run)
        assert.is_true(run.elapsed_ms >= 3000, "revive keeps the earlier span, got " .. run.elapsed_ms)
        local live_text = activity_text(h, run)
        assert.is_true(has_duration(live_text), "the activity row shows the full elapsed age, got " .. live_text)
        local shown = live_text:match(" · ([%d%.]+ms)$") or live_text:match(" · ([%d%.]+s)$")
        assert.is_not_nil(shown, "the activity row carries an elapsed suffix")
        local seconds = shown:find("ms", 1, true) and (tonumber(shown:match("^([%d%.]+)ms$")) / 1000)
            or tonumber(shown:match("^([%d%.]+)s$"))
        assert.is_true(seconds >= 3, "the rendered live elapsed includes the earlier member, got " .. tostring(shown))

        local result = txt("done")
        result.durationMs = 1200
        h:on_tool_end("bash", "age-2", result, false)
        pump(150)
        assert.is_nil(next(run.active_tools))
        assert.is_true(run.elapsed_ms >= 3000, "the live end keeps the full duration, got " .. run.elapsed_ms)

        h:on_agent_end("Completed")
        wait_for(function()
            return run.sealed and run.live_lines == nil
        end, "the aged run to seal")
        local sealed = line_at(h, h:_run_summary_row(run))
        local sealed_dur = sealed:match(" · ([%d%.]+)s$")
        assert.is_not_nil(sealed_dur, "the sealed summary shows the duration, got " .. sealed)
        assert.is_true(tonumber(sealed_dur) >= 3, "the sealed summary keeps the full span, got " .. sealed)
    end)

    -- An abort/error landing before the scheduled revive must win: the aborted
    -- run stays aborted and static and is never reopened.
    it("refuses to revive a tail run marked aborted before the revive runs", function()
        local h = new_history(TAB + 9)
        local base = os.time() * 1000 - 2000
        replay_mid_tool(h, base, DISPATCH, "call_dispatch", DISPATCH_INPUT)

        assert.are.equal(1, #h._runs)
        local run = h._runs[1]
        assert.is_true(run.sealed)
        assert.is_true(run.replay)
        assert.is_true(not run.aborted)

        -- Mirror the viewer/manager boundary: the revive is already scheduled,
        -- then a queued abort/error event marks the run aborted synchronously
        -- before that scheduled revive runs.
        local revived ---@type boolean?
        local member_unfinished_at_revive ---@type boolean?
        vim.schedule(function()
            member_unfinished_at_revive = not run.members[1].finished
            revived = h:revive_inflight_run()
        end)
        h:mark_pending_tools_errored("[aborted] Operation aborted")
        assert.is_true(run.aborted, "the abort marks the replayed tail run aborted immediately")

        pump(200)
        assert.is_false(revived, "an aborted run must not revive")
        assert.is_true(member_unfinished_at_revive, "the revive ran while the call was still unfinished")
        assert.is_true(run.aborted, "the aborted state is preserved")
        assert.is_true(run.sealed, "the aborted run stays sealed")
        assert.is_nil(h._run, "no run is open after the refused revive")
        assert.is_nil(run.live_lines, "no activity row is painted for an aborted run")
        assert.is_nil(run.summary_spin, "no spinner is painted for an aborted run")
        assert.is_false(any_virt_lines(h), "an aborted run has no live virt_lines")
        assert.are.equal(nil, next(run.active_tools or {}), "no live activity is rebuilt")
        local summary = line_at(h, h:_run_summary_row(run))
        assert.are.equal(h:_run_summary_text(run), summary, "the summary stays static")
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH .. " · aborted · 1 failed", summary)
        assert.is_false(has_duration(summary), "an aborted summary renders no duration")

        -- Later attempts never reopen it either.
        assert.is_false(h:revive_inflight_run(), "a later revive attempt still refuses")
        pump(120)
        assert.is_nil(h._run)
        assert.is_true(run.aborted)
        assert.is_true(run.sealed)
        assert.is_nil(run.live_lines)
        assert.is_nil(run.summary_spin)
        assert.is_false(any_virt_lines(h))
    end)

    -- An expanded (visible) tail run revives too, keeping its open fold state.
    it("revives an expanded unfinished tail run after a mid-tool replay", function()
        local h = new_history(TAB + 10)
        h:set_blocks_expanded(true)
        local base = os.time() * 1000 - 2000
        replay_mid_tool(h, base, DISPATCH, "call_dispatch", DISPATCH_INPUT)

        assert.are.equal(1, #h._runs)
        local run = h._runs[1]
        assert.is_true(run.sealed)
        assert.is_true(run.replay)
        assert.is_false(run.hidden, "the replayed run is expanded")
        assert.is_true(run.expanded)

        assert.is_true(h:revive_inflight_run())
        assert.are.equal(run, h._run)
        assert.is_true(h:_run_is_live(run))
        assert.is_false(run.sealed)
        assert.is_false(run.hidden, "revive keeps the run expanded")
        assert.is_true(run.expanded)
        assert.is_not_nil(run.active_tools["call_dispatch"])
        assert.is_not_nil(live_mark(h, run))
        assert.is_not_nil(summary_spin_mark(h, run))
        local summary = line_at(h, h:_run_summary_row(run))
        assert.are.equal(Tools.GLYPHS.FOLD_OPEN, summary:sub(1, #Tools.GLYPHS.FOLD_OPEN))
        assert.is_truthy(summary:find("1 step · " .. DISPATCH, 1, true))
        assert.is_false(has_duration(summary))
        local body = activity_body(h, run)
        local display_name, detail = expected_activity(DISPATCH, DISPATCH_INPUT)
        assert.is_truthy(body:find(display_name, 1, true))
        assert.is_truthy(body:find(detail, 1, true))
    end)

    -- (d) Manager-level: reattach_view revives a live chat's tail run.
    it("reattach_view keeps the in-flight dispatch run live after a mid-tool replay", function()
        local chat = new_chat(TAB + 5)
        chat.ensure_shown_and_focus_prompt = function() end
        local h = chat._history
        local base = os.time() * 1000 - 2000

        chat:on_agent_start(base)
        pump()
        chat:on_text_delta("Delegating now.")
        pump(60)
        chat:on_tool_start(DISPATCH, "call_dispatch", DISPATCH_INPUT)
        wait_for(function()
            return h._run ~= nil and h._run.live_lines ~= nil
        end, "the live dispatch run before reattach")

        local pending = {}
        local sent = {}
        local rpc = {}
        rpc.sent = sent
        rpc.is_running = function()
            return true
        end
        rpc.stop = function() end
        rpc.send = function(_, cmd, cb)
            sent[#sent + 1] = cmd.type
            if cmd.type == "get_messages" then
                pending.get_messages = cb
                return true
            end
            if cmd.type == "get_state" and cb then
                cb({ success = false })
                return true
            end
            return true
        end
        local session = {
            id = "parent-reattach-live",
            conversation_epoch = 1,
            lineage_id = "lineage",
            rpc = rpc,
            attention = { pending = {} },
            startup_announcements = {},
            system_errors = {},
            changed_files = {},
            cwd = vim.fn.getcwd(),
            _detached_busy = true,
            _busy_verb = "Working",
            _busy_started_at = math.floor(vim.uv.hrtime() / 1e9),
        }
        Sessions._register_for_test(session)
        Sessions.bind_chat(session, chat, vim.api.nvim_get_current_tabpage())

        local done
        Sessions.reattach_view(session, function(ok)
            done = ok
        end)
        assert.truthy(pending.get_messages, "reattach_view requested get_messages")
        local cb = pending.get_messages
        pending.get_messages = nil
        cb({ success = true, data = { messages = mid_tool_messages(base, DISPATCH, "call_dispatch", DISPATCH_INPUT) } })
        wait_for(function()
            return done == true and session._view_rebuilding ~= true
        end, "reattach_view to finish")
        pump(150)

        local run = h._runs[#h._runs]
        assert.is_not_nil(run, "the replayed tail run exists")
        assert.are.equal(run, h._run, "the tail run is the open run again")
        assert.is_true(h:_run_is_live(run), "the revived run is live")
        assert.is_false(run.sealed)
        assert.is_true(not run.replay)
        assert.is_not_nil(run.active_tools["call_dispatch"], "the in-flight dispatch is active")
        assert.is_not_nil(live_mark(h, run), "the activity row is visible after reattach")
        assert.is_not_nil(summary_spin_mark(h, run), "the summary spinner is visible after reattach")
        local display_name, detail = expected_activity(DISPATCH, DISPATCH_INPUT)
        local body = activity_body(h, run)
        assert.is_truthy(body:find(display_name, 1, true), "activity names dispatch: " .. body)
        assert.is_truthy(body:find(detail, 1, true), "activity shows the dispatch detail: " .. body)
        local text = line_at(h, h:_run_summary_row(run))
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH, text)
        assert.is_false(has_duration(text))
    end)

    it("flushes a tool_execution_end queued during a view rebuild onto the revived run", function()
        local chat = new_chat(TAB + 6)
        chat.ensure_shown_and_focus_prompt = function() end
        local h = chat._history
        local base = os.time() * 1000 - 2000

        chat:on_agent_start(base)
        pump()
        chat:on_tool_start(DISPATCH, "call_dispatch", DISPATCH_INPUT)
        wait_for(function()
            return h._run ~= nil and h._run.live_lines ~= nil
        end, "the live dispatch run before reattach")

        local pending = {}
        local sent = {}
        local rpc = {}
        rpc.sent = sent
        rpc.is_running = function()
            return true
        end
        rpc.stop = function() end
        rpc.send = function(_, cmd, cb)
            sent[#sent + 1] = cmd.type
            if cmd.type == "get_messages" then
                pending.get_messages = cb
                return true
            end
            if cmd.type == "get_state" and cb then
                cb({ success = false })
                return true
            end
            return true
        end
        local session = {
            id = "parent-reattach-queued",
            conversation_epoch = 1,
            lineage_id = "lineage",
            rpc = rpc,
            attention = { pending = {} },
            startup_announcements = {},
            system_errors = {},
            changed_files = {},
            cwd = vim.fn.getcwd(),
            _detached_busy = true,
            _busy_verb = "Working",
            _busy_started_at = math.floor(vim.uv.hrtime() / 1e9),
        }
        Sessions._register_for_test(session)
        Sessions.bind_chat(session, chat, vim.api.nvim_get_current_tabpage())

        local done
        Sessions.reattach_view(session, function(ok)
            done = ok
        end)
        local cb = assert(pending.get_messages, "reattach_view requested get_messages")
        pending.get_messages = nil

        -- The end lands before get_messages answers: it must queue, then flush
        -- onto the revived run in finish_view_rebuild.
        Sessions.handle_event(session, {
            type = "tool_execution_end",
            toolName = DISPATCH,
            toolCallId = "call_dispatch",
            result = txt("done"),
            durationMs = 321,
            isError = false,
        })
        assert.are.equal(1, #(session._view_event_queue or {}), "the end event is queued during rebuild")

        cb({ success = true, data = { messages = mid_tool_messages(base, DISPATCH, "call_dispatch", DISPATCH_INPUT) } })
        wait_for(function()
            return done == true and session._view_rebuilding ~= true
        end, "reattach_view + queued event to finish")
        pump(150)

        local run = h._runs[#h._runs]
        assert.is_not_nil(run)
        assert.are.equal(1, #h._runs, "one run, no synthesized duplicate")
        assert.are.equal(run, h._run)
        assert.is_true(h:_run_is_live(run))
        assert.are.equal(nil, next(run.active_tools), "the flush removes the call from active_tools")
        local member = run.members[#run.members]
        assert.is_true(member.finished, "the flushed end marks the member finished")
        assert.are.equal(321, member.duration_ms)
        assert.is_true(run.elapsed_ms > 0, "the flushed end keeps the run's elapsed time")
        local display_name = expected_activity(DISPATCH, DISPATCH_INPUT)
        local body = activity_body(h, run)
        assert.is_truthy(body:find("working…", 1, true), "no executing call -> working…")
        assert.is_nil(body:find(display_name, 1, true), "the finished dispatch left the activity row")

        h:on_agent_end("Completed")
        wait_for(function()
            return run.sealed and run.live_lines == nil
        end, "the revived run to seal")
        local text = line_at(h, h:_run_summary_row(run))
        assert.is_true(has_duration(text), "the sealed summary carries a duration, got " .. text)
        assert.is_nil(text:find("0ms", 1, true))
    end)

    -- (e) Viewer: live viewed session revives; dormant replay stays static.
    it("revives the in-flight run when the viewer replays a live viewed session", function()
        local child_id = "child-live-reattach-1"
        local rpc_cb
        local mock_session = {
            id = child_id,
            _detached_busy = true,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(_, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }
        Manifest.load = function()
            return {
                [child_id] = {
                    name = "Live Worker",
                    status = "active",
                    task_prompt = "run live",
                    parent_id = "p-1",
                    config = {},
                    reported = false,
                    created_at = "now",
                    last_active_at = "now",
                },
            }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())
        assert.is_not_nil(rpc_cb, "Viewer.open requested get_messages")
        local base = os.time() * 1000 - 2000
        rpc_cb({
            success = true,
            data = { messages = mid_tool_messages(base, DISPATCH, "call_dispatch", DISPATCH_INPUT) },
        })
        wait_for(function()
            local h = Viewer._history()
            return h ~= nil and h._run ~= nil and h._run.live_lines ~= nil
        end, "the viewer's live tail run to revive")
        pump(100)

        local h = Viewer._history()
        local run = h._runs[#h._runs]
        assert.are.equal(run, h._run)
        assert.is_true(h:_run_is_live(run), "the viewed live run animates")
        assert.is_false(run.sealed)
        assert.is_true(not run.replay)
        assert.is_not_nil(run.active_tools["call_dispatch"])
        assert.is_not_nil(live_mark(h, run))
        assert.is_not_nil(summary_spin_mark(h, run))
        local display_name, detail = expected_activity(DISPATCH, DISPATCH_INPUT)
        local body = activity_body(h, run)
        assert.is_truthy(body:find(display_name, 1, true), "viewer activity names dispatch: " .. body)
        assert.is_truthy(body:find(detail, 1, true), "viewer activity shows dispatch detail: " .. body)
        local text = line_at(h, h:_run_summary_row(run))
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH, text)
        assert.is_false(has_duration(text))

        -- A later live event resolves the revived run, in the real RPC shape:
        -- the duration sits on the event top level, not inside `result`.
        Viewer.on_session_event(mock_session, {
            type = "tool_execution_end",
            toolName = DISPATCH,
            toolCallId = "call_dispatch",
            durationMs = 180,
            result = { content = { { type = "text", text = "done" } } },
            isError = false,
        })
        wait_for(function()
            return run.active_tools["call_dispatch"] == nil
        end, "the viewer's live end to reach the revived run")
        pump(100)
        assert.is_true(run.members[#run.members].finished)
        assert.are.equal(180, run.members[#run.members].duration_ms)
        assert.is_true(run.elapsed_ms > 0, "the viewer's live end keeps the run's elapsed time")
        assert.is_truthy(activity_body(h, run):find("working…", 1, true))
        Viewer.close()
    end)

    it("applies a queued abort event after the viewer's live replay lands and keeps the run static", function()
        local child_id = "child-live-reattach-aborted"
        local rpc_cb
        local mock_session = {
            id = child_id,
            _detached_busy = true,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(_, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }
        Manifest.load = function()
            return {
                [child_id] = {
                    name = "Live Worker",
                    status = "active",
                    task_prompt = "run live",
                    parent_id = "p-1",
                    config = {},
                    reported = false,
                    created_at = "now",
                    last_active_at = "now",
                },
            }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())
        assert.is_true(Viewer._loading(), "the viewer is loading get_messages")
        assert.is_not_nil(rpc_cb, "Viewer.open requested get_messages")
        Viewer.on_session_event(mock_session, {
            type = "message_end",
            message = { role = "assistant", stopReason = "aborted", content = {} },
        })
        -- A real abort stream also delivers agent_end after message_end; queue
        -- it too so the turn boundary closes the run.
        Viewer.on_session_event(mock_session, { type = "agent_end" })
        assert.are.equal(2, #(Viewer._event_queue() or {}), "the abort events queue during loading")

        local base = os.time() * 1000 - 2000
        rpc_cb({
            success = true,
            data = { messages = mid_tool_messages(base, DISPATCH, "call_dispatch", DISPATCH_INPUT) },
        })
        wait_for(function()
            return Viewer._loading() == false and Viewer._event_queue() == nil
        end, "the viewer's delayed queue flush")
        pump(200)

        local h = Viewer._history()
        assert.is_not_nil(h)
        assert.are.equal(1, #h._runs, "the replayed transcript produces one run")
        local run = h._runs[1]
        assert.is_true(run.aborted, "the queued abort marks the replayed run aborted")
        assert.is_true(run.sealed, "the aborted run stays sealed")
        assert.is_nil(h._run, "no run is open after the abort")
        assert.is_nil(run.live_lines, "an aborted run paints no activity row")
        assert.is_nil(run.summary_spin, "an aborted run paints no spinner")
        assert.is_false(any_virt_lines(h), "an aborted run has no live virt_lines")
        assert.are.equal(nil, next(run.active_tools or {}), "no live activity survives the abort")
        local member = run.members[1]
        assert.is_not_nil(member)
        assert.is_true(member.finished, "the queued abort finishes the pending member")
        assert.is_true(member.is_error, "the aborted member is marked errored")
        local summary = line_at(h, h:_run_summary_row(run))
        assert.are.equal(h:_run_summary_text(run), summary, "the summary is static")
        assert.is_false(has_duration(summary), "the aborted summary carries no duration")
        assert.is_truthy(summary:find("1 failed", 1, true), "the summary reports the failed call: " .. summary)
        Viewer.close()
    end)

    it("keeps a dormant viewer replay static (no spinner or activity row)", function()
        local child_id = "child-dormant-reattach-1"
        local file_path = vim.fn.tempname() .. "-dormant.jsonl"
        temp_files[#temp_files + 1] = file_path
        local base = os.time() * 1000 - 2000
        local lines = {
            vim.json.encode({
                type = "message",
                message = { role = "user", content = "Delegate the work.", timestamp = base - 5000 },
            }),
            vim.json.encode({
                type = "message",
                message = {
                    role = "assistant",
                    timestamp = base,
                    content = {
                        { type = "text", text = "Delegating now." },
                        {
                            type = "toolCall",
                            toolCallId = "call_dispatch",
                            toolName = DISPATCH,
                            arguments = DISPATCH_INPUT,
                        },
                    },
                },
            }),
        }
        local f = assert(io.open(file_path, "w"))
        f:write(table.concat(lines, "\n"))
        f:close()

        Manifest.load = function()
            return { [child_id] = { name = "Dormant Worker", status = "dormant", parent_id = "p-1" } }
        end
        Read.find_path = function(id)
            if id == child_id then
                return file_path
            end
            return nil
        end
        Sessions.get_by_id = function()
            return nil
        end

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())
        pump(250)

        local h = Viewer._history()
        assert.is_not_nil(h)
        assert.is_nil(h._run, "dormant replay never opens a live run")
        assert.are.equal(1, #h._runs)
        local run = h._runs[1]
        assert.is_true(run.sealed)
        assert.is_true(run.replay)
        assert.is_nil(run.live_lines, "dormant replay paints no activity row")
        assert.is_nil(run.summary_spin, "dormant replay paints no spinner")
        assert.is_false(any_virt_lines(h), "dormant replay has no virt_lines")
        local text = line_at(h, h:_run_summary_row(run))
        assert.are.equal(FOLD .. "1 step · " .. DISPATCH, text, "dormant summary is the static replay row")
        assert.is_nil(run.active_tools and next(run.active_tools), "dormant replay records no live activity")
        Viewer.close()
    end)
end)
