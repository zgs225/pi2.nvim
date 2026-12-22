-- Headless e2e: Gitea #147 plan A fresh-context loop rounds through the real
-- plugin path (pi.show -> manager/Chat/Loop/Subsessions/Manifest/Loops panel).
--
-- Only `Sessions.create_detached` is stubbed (a fake child RPC answering
-- get_state/set_model/set_thinking_level/prompt/abort plus a temp session JSONL),
-- so no model request is ever sent while the real spawn_round -> Manifest ->
-- on_child_settled -> Loop callback -> panel/chat path runs.
--
-- Covers: `/loop context=fresh ...` first-round metadata, parent no-prompt +
-- UI-only notices, manifest loop_round row, panel/preview fields, settle to
-- waiting, clock-driven second round in a new clean child, until=STOP removal,
-- keep_rounds manifest trim with JSONL retention, panel auto-close, discard
-- cancelling an active fresh round and clearing rows, and parent /abort
-- cascading to the child then pausing the loop.
--
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/loop_fresh_e2e.lua
-- Isolated before `require("pi")` (G17/G18): temp PI_CODING_AGENT_DIR,
-- prompt_history, draft, loop_store and project dir; the real sessions dir is
-- counted before/after.

local deps = require("e2e_deps")
deps.require_executable("pi", "the pi binary is required to create the parent session")

-- isolate_env installs a temp PI_CODING_AGENT_DIR before any pi module loads and
-- guards the real agent dir against temp-shaped workspace writes (concurrent
-- real sessions are noted, never failed).
local isolate_env = require("isolate_env")
local iso = isolate_env.setup()
local agent_dir = iso.agent_dir
local project_dir = vim.fn.tempname()
local rounds_dir = project_dir .. "/round-sessions"
vim.fn.mkdir(rounds_dir, "p")

vim.env.PI_OFFLINE = "1"
vim.env.PI_NVIM_BG_TASKS_FILE = nil
require("pi.prompt_history")._set_base_dir(vim.fn.tempname())
require("pi.draft")._set_path(vim.fn.tempname() .. "/draft.txt")
local loop_store_dir = vim.fn.tempname()
require("pi.loop_store")._set_base_dir(loop_store_dir)

local failures = {}

---@param name string
---@param ok boolean
---@param detail? string
local function check(name, ok, detail)
    print(string.format("[%s] %s%s", ok and "PASS" or "FAIL", name, detail and (" — " .. detail) or ""))
    if not ok then
        failures[#failures + 1] = name
    end
end

---@param ft string
---@return integer?
local function find_buf(ft)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.bo[b].filetype == ft then
            return b
        end
    end
end

---@param buf integer
---@return string
local function buffer_text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

---@param pred fun(): boolean
---@param ms? integer
---@return boolean
local function wait_until(pred, ms)
    return vim.wait(ms or 10000, pred, 20)
end

---@param list string[]
---@param value string
---@return boolean
local function contains(list, value)
    for _, item in ipairs(list) do
        if item == value then
            return true
        end
    end
    return false
end

---@param path string
---@param sid string
local function write_session_header(path, sid)
    local f = assert(io.open(path, "w"))
    f:write(
        vim.json.encode({ type = "session", version = 3, id = sid, timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ") }) .. "\n"
    )
    f:close()
end

---@param path string
---@param text string
---@param stop_reason string
local function append_assistant(path, text, stop_reason)
    local f = assert(io.open(path, "a"))
    f:write(vim.json.encode({
        type = "message",
        message = {
            role = "assistant",
            stopReason = stop_reason,
            content = { { type = "text", text = text } },
        },
        timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
    }) .. "\n")
    f:close()
end

---@param ft string
---@return integer?
local function find_win_buf(ft)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(win) then
            local b = vim.api.nvim_win_get_buf(win)
            if vim.bo[b].filetype == ft then
                return b
            end
        end
    end
end

local ok_body, err = pcall(function()
    -- Headless defaults to 80 columns (a 16-column panel, i.e. the compact
    -- fallback). Use a normal wide terminal so the default 0.2 panel width is
    -- ~42 columns and the fresh row must keep its id and prompt.
    vim.o.columns = 210
    require("pi").show({ layout = "side", cwd = project_dir })
    wait_until(function()
        return find_buf("pi-chat-prompt") ~= nil and find_buf("pi-chat-history") ~= nil
    end)

    local Sessions = require("pi.sessions.manager")
    local session = Sessions.get()
    check("session created", session ~= nil)
    if not session or not session.chat then
        error("no parent session/chat")
    end
    wait_until(function()
        return type(session.id) == "string" and not session.id:match("^tmp%-")
    end)

    local Config = require("pi.config")
    local Manifest = require("pi.subsessions.manifest")
    local Subsessions = require("pi.subsessions")
    local Loop = require("pi.loop")
    local Store = require("pi.loop_store")
    local Loops = require("pi.ui.loops")

    local workspace = Manifest.workspace(session) or project_dir
    local chat = session.chat
    local pbuf = chat._prompt:buf()
    local history_buf = find_buf("pi-chat-history")
    local function history_flat()
        if not history_buf or not vim.api.nvim_buf_is_valid(history_buf) then
            return ""
        end
        return (buffer_text(history_buf):gsub("%s+", " "))
    end
    local function history_compact()
        if not history_buf or not vim.api.nvim_buf_is_valid(history_buf) then
            return ""
        end
        return (buffer_text(history_buf):gsub("%s+", ""))
    end

    Config.options.loop.keep_rounds = 1
    local clock = 5000000
    local wall = 1800000000000
    Loop._reset()
    Store._set_base_dir(loop_store_dir)
    Loop._set_clock(function()
        return clock
    end)
    Loop._set_wall_clock(function()
        return wall
    end)

    -- Seed parent history so the "fresh child prompt excludes parent history"
    -- assertion is meaningful, and stub the parent's model-facing prompt sends
    -- so no real turn can ever fire even if local /loop interception regresses.
    chat:add_user_message("PARENT_HISTORY_SECRET_147")
    check(
        "parent history marker seeded",
        wait_until(function()
            return history_buf ~= nil and buffer_text(history_buf):find("PARENT_HISTORY_SECRET_147", 1, true) ~= nil
        end)
    )

    local parent_chat_prompts = 0
    local parent_rpc_prompts = {}
    chat._agent.send = function(cmd, cb)
        if type(cmd) == "table" and cmd.type == "prompt" then
            parent_chat_prompts = parent_chat_prompts + 1
        end
        if cb then
            cb({ success = true, data = { disposition = "started" } })
        end
        return true
    end
    local real_rpc_send = session.rpc.send
    session.rpc.send = function(rpc, cmd, cb)
        if type(cmd) == "table" and cmd.type == "prompt" then
            parent_rpc_prompts[#parent_rpc_prompts + 1] = tostring(cmd.message)
        end
        return real_rpc_send(rpc, cmd, cb)
    end

    local created = {}
    local closed_ids = {}
    local real_create_detached = Sessions.create_detached
    local real_close_session = Sessions.close_session

    ---@param rec table
    ---@param sid string
    ---@param file string
    ---@return table
    local function make_child_rpc(rec, sid, file)
        local rpc = {}
        function rpc:is_running()
            return not rec.stopped
        end
        function rpc:stop()
            rec.stopped = true
        end
        function rpc:send(cmd, cb)
            if cmd.type == "get_state" then
                if cb then
                    cb({ success = true, data = { sessionId = sid, sessionFile = file } })
                end
            elseif cmd.type == "prompt" then
                rec.prompts[#rec.prompts + 1] = cmd.message
                if cb then
                    cb({ success = true, data = { disposition = "started" } })
                end
            elseif cmd.type == "abort" then
                rec.aborts = rec.aborts + 1
                if cb then
                    cb({ success = true })
                end
            elseif cmd.type == "set_model" or cmd.type == "set_thinking_level" then
                if cb then
                    cb({ success = true })
                end
            elseif cmd.type == "get_available_models" then
                if cb then
                    cb({ success = true, data = { models = {} } })
                end
            else
                if cb then
                    cb({ success = true, data = { disposition = "queued" } })
                end
            end
            return not rec.stopped
        end
        return rpc
    end

    Sessions.create_detached = function(tab, create_opts)
        local n = #created + 1
        local sid = "round-child-" .. n
        local file = rounds_dir .. "/round-" .. n .. ".jsonl"
        local rec = {
            id = sid,
            file = file,
            prompts = {},
            aborts = 0,
            stopped = false,
            tab = tab,
            opts = create_opts,
        }
        local rpc = make_child_rpc(rec, sid, file)
        rec.rpc = rpc
        write_session_header(file, sid)
        local child = {
            id = "tmp-round-" .. n,
            rpc = rpc,
            attention = { pending = {} },
            startup_announcements = {},
            system_errors = {},
            cwd = create_opts and create_opts.cwd or nil,
        }
        rec.session = child
        Sessions._register_for_test(child)
        created[#created + 1] = rec
        return child
    end

    Sessions.close_session = function(target)
        if target and target.id then
            closed_ids[#closed_ids + 1] = target.id
        end
        if target and target.rpc and target.rpc.stop then
            target.rpc:stop()
        end
        if real_close_session then
            return real_close_session(target)
        end
    end

    ---@param loop_id? string
    ---@return { id: string, entry: table }[]
    local function loop_round_rows(loop_id)
        local manifest = Manifest.load(workspace)
        local rows = {}
        for rid, entry in pairs(manifest) do
            if
                type(entry) == "table"
                and entry.kind == "loop_round"
                and (loop_id == nil or entry.loop_id == loop_id)
            then
                rows[#rows + 1] = { id = rid, entry = entry }
            end
        end
        table.sort(rows, function(a, b)
            return (a.entry.iteration or 0) < (b.entry.iteration or 0)
        end)
        return rows
    end

    ---@param text string
    local function submit(text)
        vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { text })
        chat:_send_message(nil)
    end

    local task = "fresh round sentinel task 147"
    submit("/loop context=fresh 5m max=2 until=STOP " .. task)

    check("prompt cleared by local /loop", chat._prompt:text() == "")
    check(
        "first fresh round starts in a child session",
        wait_until(function()
            local l = Loop.list(session)[1]
            return #created == 1
                and created[1].prompts[1] ~= nil
                and l ~= nil
                and l.state == "running"
                and l.round_status == "running"
                and l.round_session_id == "round-child-1"
        end)
    )
    local first = created[1]
    local first_loop = Loop.list(session)[1]
    if not first or not first_loop or not first.prompts[1] then
        error("first fresh round did not start")
    end
    local id = first_loop.id
    local first_prompt = first.prompts[1]

    check("parent chat received no prompt command", parent_chat_prompts == 0, "got=" .. parent_chat_prompts)
    local title_trigger = "__pi2_internal_loop_title__ " .. task
    local unexpected_parent_prompts = {}
    local title_triggers = 0
    for _, message in ipairs(parent_rpc_prompts) do
        if message == title_trigger then
            title_triggers = title_triggers + 1
        else
            unexpected_parent_prompts[#unexpected_parent_prompts + 1] = message
        end
    end
    check(
        "parent RPC received only the private title trigger",
        #unexpected_parent_prompts == 0 and title_triggers == 1,
        string.format("triggers=%d unexpected=%d", title_triggers, #unexpected_parent_prompts)
    )
    check(
        "parent history gained the UI-only started notice",
        wait_until(function()
            return history_compact():find(
                ("Loop " .. id .. " round #1 started in fresh session round-child-1"):gsub("%s+", ""),
                1,
                true
            ) ~= nil
        end),
        history_flat()
    )
    check(
        "parent history never rendered the loop task as a user message",
        history_flat():find(task, 1, true) == nil,
        history_flat()
    )

    check(
        "fresh prompt carries loop metadata and task",
        first_prompt:find(id, 1, true) ~= nil
            and first_prompt:find("iteration 1/2", 1, true) ~= nil
            and first_prompt:find("context=fresh", 1, true) ~= nil
            and first_prompt:find("workspace: " .. tostring(session.cwd), 1, true) ~= nil
            and first_prompt:find("until: STOP", 1, true) ~= nil
            and first_prompt:find(task, 1, true) ~= nil,
        first_prompt
    )
    check(
        "fresh prompt excludes parent conversation history",
        first_prompt:find("PARENT_HISTORY_SECRET_147", 1, true) == nil
    )

    local lineage = Manifest.lineage_for_session(session, workspace)
    local rows1 = loop_round_rows(id)
    check(
        "manifest has kind=loop_round row with loop/iteration/lineage",
        #rows1 == 1
            and rows1[1].id == first.id
            and rows1[1].entry.kind == "loop_round"
            and rows1[1].entry.loop_id == id
            and rows1[1].entry.iteration == 1
            and rows1[1].entry.parent_id == lineage
            and rows1[1].entry.status == "active",
        ("rows=%d id=%s parent=%s lineage=%s"):format(
            #rows1,
            tostring(rows1[1] and rows1[1].id),
            tostring(rows1[1] and rows1[1].entry.parent_id),
            tostring(lineage)
        )
    )

    local tab = vim.api.nvim_get_current_tabpage()
    check(
        "auto-opened Loops panel",
        wait_until(function()
            return Loops.win(tab) ~= nil
        end)
    )
    local panel_row
    check(
        "panel row reflects fresh running round",
        wait_until(function()
            if Loops.win(tab) == nil then
                return false
            end
            for _, row in ipairs(Loops._rows(tab)) do
                if row.loop and row.loop.id == id then
                    panel_row = row
                    return row.loop.round_status == "running" and row.loop.round_session_id == first.id
                end
            end
            return false
        end)
    )
    local panel_win = Loops.win(tab)
    local panel_width = panel_win and vim.api.nvim_win_get_width(panel_win) or 0
    local formatted_real = panel_row and panel_width > 0 and Loops.format_line(panel_row, 0, panel_width, clock) or ""
    check(
        "panel row keeps id and prompt at real panel width",
        panel_width >= 40
            and formatted_real:find(id, 1, true) ~= nil
            and formatted_real:find("fresh round", 1, true) ~= nil,
        ("width=%d line=%s"):format(panel_width, formatted_real)
    )
    local rendered_real = ""
    if panel_win then
        local panel_buf = vim.api.nvim_win_get_buf(panel_win)
        local row_index
        for i, row in ipairs(Loops._rows(tab)) do
            if row.loop and row.loop.id == id then
                row_index = i
                break
            end
        end
        if row_index then
            local lnum = Loops._header_lines() + row_index - 1
            rendered_real = vim.api.nvim_buf_get_lines(panel_buf, lnum, lnum + 1, false)[1] or ""
        end
    end
    check(
        "rendered panel row contains id and prompt at real width",
        rendered_real:find(id, 1, true) ~= nil and rendered_real:find("fresh round", 1, true) ~= nil,
        ("width=%d line=%s"):format(panel_width, rendered_real)
    )
    local formatted = panel_row and Loops.format_line(panel_row, 0, 160, clock) or ""
    check(
        "panel row shows id, prompt and context=fresh/round/round_id at wide width",
        formatted:find(id, 1, true) ~= nil
            and formatted:find("fresh round", 1, true) ~= nil
            and formatted:find("context=fresh", 1, true) ~= nil
            and formatted:find("round=running", 1, true) ~= nil
            and formatted:find("round_id=" .. first.id:sub(1, 8), 1, true) ~= nil,
        formatted
    )
    local prev_win = vim.api.nvim_get_current_win()
    if panel_win then
        vim.api.nvim_set_current_win(panel_win)
        vim.api.nvim_win_set_cursor(panel_win, { Loops._header_lines() + 1, 0 })
        local key = vim.api.nvim_replace_termcodes("p", true, false, true)
        vim.api.nvim_feedkeys(key, "x", false)
        local preview_buf = find_win_buf("pi-loops-preview")
        check("preview opens for the fresh loop", preview_buf ~= nil)
        if preview_buf then
            local preview_text = buffer_text(preview_buf)
            check(
                "preview shows context, full round session and round file",
                preview_text:find("context: fresh", 1, true) ~= nil
                    and preview_text:find("round session: " .. first.id, 1, true) ~= nil
                    and preview_text:find("round file: " .. first.file, 1, true) ~= nil,
                preview_text
            )
            vim.api.nvim_feedkeys(key, "x", false)
        end
        if vim.api.nvim_win_is_valid(prev_win) then
            pcall(vim.api.nvim_set_current_win, prev_win)
        end
    end

    -- Settle round 1 through the real Subsessions -> handler -> Loop path.
    append_assistant(first.file, "ROUND_ONE_RESULT partial work", "stop")
    Subsessions.on_child_settled(first.session, false)
    check(
        "round 1 settle returns loop to waiting/completed",
        wait_until(function()
            local s = Loop.status(session, id)
            return s ~= nil
                and s.state == "waiting"
                and s.round_status == "completed"
                and s.round_session_id == first.id
        end)
    )
    check(
        "round 1 child close_session called",
        wait_until(function()
            return first.stopped and contains(closed_ids, first.id)
        end),
        "closed=" .. table.concat(closed_ids, ",")
    )
    check(
        "round 1 UI-only completed notice appended",
        wait_until(function()
            local compact = history_compact()
            return compact:find(("Loop " .. id .. " round #1 completed"):gsub("%s+", ""), 1, true) ~= nil
                and compact:find("ROUND_ONE_RESULT", 1, true) ~= nil
        end),
        history_flat()
    )

    local waiting = Loop.status(session, id)
    if not waiting or waiting.next_due_at == nil then
        error("round 1 did not schedule a waiting due time")
    end
    check(
        "round 1 next due is one interval later",
        waiting.next_due_at == clock + 300000,
        ("got=%s want=%s"):format(tostring(waiting.next_due_at), tostring(clock + 300000))
    )

    clock = waiting.next_due_at
    Loop._tick(clock)
    check(
        "round 2 starts in a new child session at due time",
        wait_until(function()
            local l = Loop.status(session, id)
            return #created == 2
                and created[2].prompts[1] ~= nil
                and l ~= nil
                and l.state == "running"
                and l.round_status == "running"
                and l.round_session_id == created[2].id
        end)
    )
    local second = created[2]
    if not second or not second.prompts[1] then
        error("second fresh round did not start")
    end
    local second_prompt = second.prompts[1]
    check("round 2 uses a different child session id", second.id ~= first.id, tostring(second.id))
    check("round 2 uses a different JSONL file", second.file ~= first.file, second.file)
    check(
        "round 2 prompt carries fresh metadata and original task",
        second_prompt:find(id, 1, true) ~= nil
            and second_prompt:find("iteration 2/2", 1, true) ~= nil
            and second_prompt:find("context=fresh", 1, true) ~= nil
            and second_prompt:find("workspace: " .. tostring(session.cwd), 1, true) ~= nil
            and second_prompt:find("until: STOP", 1, true) ~= nil
            and second_prompt:find(task, 1, true) ~= nil,
        second_prompt
    )
    check(
        "round 2 prompt excludes round 1 output and parent history",
        second_prompt:find("ROUND_ONE_RESULT", 1, true) == nil
            and second_prompt:find("PARENT_HISTORY_SECRET_147", 1, true) == nil
    )

    append_assistant(second.file, "ROUND_TWO_RESULT all done STOP now", "stop")
    Subsessions.on_child_settled(second.session, false)
    check(
        "until=STOP removes the loop",
        wait_until(function()
            return #Loop.list(session) == 0 and Loop.status(session, id) == nil
        end)
    )
    check(
        "round 2 child close_session called",
        wait_until(function()
            return second.stopped and contains(closed_ids, second.id)
        end),
        "closed=" .. table.concat(closed_ids, ",")
    )
    check(
        "keep_rounds=1 retains only the newest loop_round manifest row",
        wait_until(function()
            local rows = loop_round_rows(id)
            return #rows == 1 and rows[1].id == second.id and rows[1].entry.iteration == 2
        end)
    )
    check(
        "both round JSONL transcripts still exist after manifest trim",
        vim.fn.filereadable(first.file) == 1 and vim.fn.filereadable(second.file) == 1
    )
    check(
        "Loops panel auto-closes after until removal",
        wait_until(function()
            return Loops.win(tab) == nil
        end)
    )

    -- Parent conversation replacement cleanup: an active fresh round is
    -- cancelled/closed and its manifest loop_round rows are cleared.
    submit("/loop context=fresh 5m cleanup sentinel task")
    check(
        "cleanup fresh loop is running",
        wait_until(function()
            local l = Loop.list(session)[1]
            return #created == 3
                and created[3].prompts[1] ~= nil
                and l ~= nil
                and l.state == "running"
                and l.round_status == "running"
                and l.round_session_id == "round-child-3"
        end)
    )
    local third = created[3]
    local cleanup_loop = Loop.list(session)[1]
    if not third or not cleanup_loop then
        error("cleanup fresh loop did not start")
    end
    local cleanup_id = cleanup_loop.id
    check("cleanup loop manifest row exists", #loop_round_rows(cleanup_id) == 1)
    Loop.discard(session)
    check("Loop.discard removes the loop state", #Loop.list(session) == 0)
    check(
        "Loop.discard cancels and closes the active child",
        wait_until(function()
            return third.stopped and contains(closed_ids, third.id)
        end),
        "closed=" .. table.concat(closed_ids, ",")
    )
    check(
        "Loop.discard clears manifest loop_round rows",
        wait_until(function()
            return #loop_round_rows() == 0
        end)
    )

    -- Parent /abort cascades to the active fresh child; the aborted settle
    -- pauses the loop with an aborted reason.
    submit("/loop context=fresh 5m abort sentinel task")
    check(
        "abort-scenario fresh loop is running",
        wait_until(function()
            local l = Loop.list(session)[1]
            return #created == 4
                and created[4].prompts[1] ~= nil
                and l ~= nil
                and l.state == "running"
                and l.round_status == "running"
                and l.round_session_id == "round-child-4"
        end)
    )
    local fourth = created[4]
    local abort_loop = Loop.list(session)[1]
    if not fourth or not abort_loop then
        error("abort-scenario fresh loop did not start")
    end
    local abort_id = abort_loop.id
    check("abort-scenario manifest row is active", #loop_round_rows(abort_id) == 1)
    require("pi").abort()
    check(
        "parent pi.abort() sends abort to active fresh child",
        wait_until(function()
            return fourth.aborts > 0
        end),
        "aborts=" .. tostring(fourth.aborts)
    )
    append_assistant(fourth.file, "ROUND_FOUR_ABORTED partial output", "aborted")
    Subsessions.on_child_settled(fourth.session, true)
    check(
        "aborted fresh settle pauses the loop",
        wait_until(function()
            local s = Loop.status(session, abort_id)
            return s ~= nil
                and s.state == "paused"
                and type(s.paused_reason) == "string"
                and s.paused_reason:find("aborted", 1, true) ~= nil
        end)
    )
    local paused = Loop.status(session, abort_id)
    check(
        "aborted round status recorded",
        paused ~= nil and paused.round_status == "aborted",
        "status=" .. tostring(paused and paused.round_status) .. " reason=" .. tostring(paused and paused.paused_reason)
    )
    check(
        "aborted child is closed",
        wait_until(function()
            return fourth.stopped and contains(closed_ids, fourth.id)
        end)
    )

    Sessions.create_detached = real_create_detached
    Sessions.close_session = real_close_session
end)

if not ok_body then
    check("e2e body completed without error", false, tostring(err))
end

pcall(function()
    require("pi.ui.loops")._reset()
end)
pcall(function()
    require("pi.loop")._reset()
end)
pcall(vim.fn.delete, loop_store_dir, "rf")
pcall(vim.fn.delete, project_dir, "rf")

-- G18: never touch the real sessions tree.
local isolation_ok, isolation_err = pcall(isolate_env.check, iso)
check(
    "G18: no temp workspace written into the real agent dir",
    isolation_ok,
    isolation_ok and nil or tostring(isolation_err)
)

if #failures > 0 then
    print("LOOP FRESH E2E: " .. #failures .. " failed — " .. table.concat(failures, ", "))
    vim.cmd("cq 1")
else
    print("LOOP FRESH E2E: ALL GREEN")
    vim.cmd("cq 0")
end
