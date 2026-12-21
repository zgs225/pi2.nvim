-- Headless e2e: timed loops through the real plugin Chat/session path, with
-- `_agent.send` stubbed (no model call / no transcript) and an injected clock.
--
-- Covers: `/loop` local interception in the prompt, first round submission,
-- loop history label, auto-opened Loops panel, the real manager `agent_settled`
-- hook advancing to the next due round, second submission at the injected due
-- time, `/loop stop` removing the loop and closing an auto-opened panel, and
-- `pi.stop()` clearing loops through the session lifecycle.
--
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/loop_e2e.lua
-- Isolated (G17/G18) before `require("pi")`; the real sessions dir is counted
-- before/after and the temp agent dir must contain no *.jsonl (stubbed send).

local real_sessions_dir = vim.fn.expand("~/.pi/agent/sessions")
--- @param dir string
--- @return integer
local function count_jsonl(dir)
    return #vim.fn.globpath(dir, "**/*.jsonl", false, true)
end

local real_sessions_before = count_jsonl(real_sessions_dir)
local agent_dir = vim.fn.tempname()
local project_dir = vim.fn.tempname()
vim.fn.mkdir(project_dir, "p")

vim.env.PI_CODING_AGENT_DIR = agent_dir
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

local ok_body, err = pcall(function()
    require("pi").show({ layout = "side", cwd = project_dir })
    wait_until(function()
        return find_buf("pi-chat-prompt") ~= nil and find_buf("pi-chat-history") ~= nil
    end)

    local session = require("pi.sessions.manager").get()
    check("session created", session ~= nil)
    if not session or not session.chat then
        return
    end
    local chat = session.chat
    local sent, callbacks = {}, {}
    chat._agent.send = function(cmd, cb)
        sent[#sent + 1] = cmd
        callbacks[#callbacks + 1] = cb
        return true
    end

    local Loop = require("pi.loop")
    local Loops = require("pi.ui.loops")
    local clock = 5000000
    local wall = 1800000000000
    Loop._reset()
    -- Loop._reset clears the store test override too.
    require("pi.loop_store")._set_base_dir(loop_store_dir)
    Loop._set_clock(function()
        return clock
    end)
    Loop._set_wall_clock(function()
        return wall
    end)

    local pbuf = chat._prompt:buf()
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop 5m check deploy" })
    chat:_send_message(nil)

    check(
        "first loop prompt submitted",
        wait_until(function()
            return #sent == 1
        end),
        "got=" .. #sent .. " want=1"
    )
    check("prompt was cleared by the local /loop command", chat._prompt:text() == "")
    if #sent < 1 then
        return
    end
    check("submitted command is a prompt", sent[1].type == "prompt", "got=" .. tostring(sent[1].type))
    check(
        "submitted text matches the loop prompt",
        sent[1].message == "check deploy",
        "got=" .. tostring(sent[1].message)
    )

    local loops = Loop.list(session)
    check("one loop registered", #loops == 1, "got=" .. #loops)
    if #loops ~= 1 then
        return
    end
    local id = loops[1].id
    check("loop is running its first round", loops[1].state == "running", "got=" .. loops[1].state)

    local history_buf = find_buf("pi-chat-history")
    check("history buffer exists", history_buf ~= nil)
    if history_buf then
        check(
            "history renders the loop prompt",
            wait_until(function()
                return buffer_text(history_buf):find("check deploy", 1, true) ~= nil
            end)
        )
        check(
            "history renders the loop tag",
            wait_until(function()
                return buffer_text(history_buf):find("loop " .. id .. " · #1", 1, true) ~= nil
            end),
            "id=" .. id
        )
    end

    local tab = vim.api.nvim_get_current_tabpage()
    check(
        "auto-opened Loops panel",
        wait_until(function()
            return Loops.win(tab) ~= nil
        end)
    )
    local panel_win = Loops.win(tab)
    if panel_win then
        local pfbuf = vim.api.nvim_win_get_buf(panel_win)
        check(
            "panel shows the pi-loops filetype",
            vim.bo[pfbuf].filetype == "pi-loops",
            "got=" .. tostring(vim.bo[pfbuf].filetype)
        )
    end

    ---@return string
    local function panel_text()
        local win = Loops.win(tab)
        if not win or not vim.api.nvim_win_is_valid(win) then
            return ""
        end
        return buffer_text(vim.api.nvim_win_get_buf(win))
    end

    -- Complete the first RPC response and settle through the real manager hook.
    callbacks[1]({ success = true, data = { disposition = "started" } })
    vim.wait(50)
    local manager = require("pi.sessions.manager")
    manager.handle_event(session, { type = "agent_settled", aborted = false })

    check(
        "manager settle returns the loop to waiting",
        wait_until(function()
            local s = Loop.status(session, id)
            return s ~= nil and s.state == "waiting"
        end)
    )
    local waiting = Loop.status(session, id)
    check(
        "next due is interval after settle",
        waiting.next_due_at == clock + 300000,
        ("got=%s want=%s"):format(tostring(waiting.next_due_at), tostring(clock + 300000))
    )
    check(
        "panel row uses the injected loop clock (next in 5m)",
        wait_until(function()
            return panel_text():find("next in 5m", 1, true) ~= nil
        end),
        "panel=" .. panel_text()
    )
    check(
        "panel row does not report the waiting loop as due now",
        panel_text():find("due now", 1, true) == nil,
        "panel=" .. panel_text()
    )

    -- Advance the injected clock without sleeping: the panel countdown must
    -- follow the same clock the core loop uses.
    clock = clock + 60000
    Loops.request_refresh(tab)
    check(
        "panel countdown follows the injected clock after advance",
        wait_until(function()
            return panel_text():find("next in 4m", 1, true) ~= nil
        end),
        "panel=" .. panel_text()
    )

    -- Advance the injected clock to the due time and start round 2.
    clock = waiting.next_due_at
    Loop._tick(clock)
    check(
        "second loop prompt submitted at the due time",
        wait_until(function()
            return #sent == 2
        end),
        "got=" .. #sent .. " want=2"
    )
    if #sent >= 2 then
        check(
            "second submitted iteration is the same loop",
            sent[2].type == "prompt" and sent[2].message == "check deploy"
        )
        if history_buf then
            check(
                "history tags round 2",
                wait_until(function()
                    return buffer_text(history_buf):find("loop " .. id .. " · #2", 1, true) ~= nil
                end)
            )
        end
        callbacks[2]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        check(
            "second settle returns to waiting",
            wait_until(function()
                local s = Loop.status(session, id)
                return s ~= nil and s.state == "waiting"
            end)
        )
    end

    -- Stop from the prompt: removes the loop and auto-closes the panel.
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. id })
    chat:_send_message(nil)
    check(
        "stopping via /loop removes the loop",
        wait_until(function()
            return #Loop.list(session) == 0
        end),
        "got=" .. #Loop.list(session) .. " want=0"
    )
    check(
        "auto-opened panel closes after the last loop is stopped",
        wait_until(function()
            return Loops.win(tab) == nil
        end)
    )

    -- Hermetic default-prompt scenario: temp project cwd `.pi/loop.md` and
    -- temp PI_CODING_AGENT_DIR, with send still stubbed.
    local LoopPrompt = require("pi.loop_prompt")
    local project_file = project_dir .. "/.pi/loop.md"
    local function write_project(body)
        vim.fn.mkdir(project_dir .. "/.pi", "p")
        local f = assert(io.open(project_file, "w"))
        assert(f:write(body))
        assert(f:close())
    end

    -- Bare /loop with no project or user file falls back to the builtin prompt.
    local sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop" })
    chat:_send_message(nil)
    check(
        "bare /loop submits the builtin default prompt",
        wait_until(function()
            return #sent == sent_before + 1
        end),
        "got=" .. (#sent - sent_before) .. " want=1"
    )
    if #sent >= sent_before + 1 then
        check(
            "bare /loop sent the builtin text",
            sent[sent_before + 1].message == LoopPrompt.BUILTIN,
            "got=" .. tostring(sent[sent_before + 1].message)
        )
        local builtin_loops = Loop.list(session)
        check("bare /loop registered one default loop", #builtin_loops == 1, "got=" .. #builtin_loops)
        local builtin_loop = builtin_loops[1]
        if builtin_loop then
            check(
                "builtin loop snapshot fields",
                builtin_loop.prompt_source == "builtin"
                    and builtin_loop.prompt_path == nil
                    and builtin_loop.prompt_truncated == nil,
                "source=" .. tostring(builtin_loop.prompt_source)
            )
            callbacks[sent_before + 1]({ success = true, data = { disposition = "started" } })
            vim.wait(50)
            manager.handle_event(session, { type = "agent_settled", aborted = false })
            check(
                "builtin loop returns to waiting",
                wait_until(function()
                    local s = Loop.status(session, builtin_loop.id)
                    return s ~= nil and s.state == "waiting"
                end)
            )
            vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. builtin_loop.id })
            chat:_send_message(nil)
            check(
                "stopping builtin loop",
                wait_until(function()
                    return #Loop.list(session) == 0
                end)
            )
            check(
                "auto-opened panel closes after stopping builtin loop",
                wait_until(function()
                    return Loops.win(tab) == nil
                end)
            )
        end
    end

    -- Project .pi/loop.md: bare options-only /loop uses it, an edit between
    -- rounds is picked up on the next round, and the panel/preview show fields.
    write_project("project prompt one")
    sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop 5m" })
    chat:_send_message(nil)
    check(
        "options-only /loop submits the project prompt",
        wait_until(function()
            return #sent == sent_before + 1
        end),
        "got=" .. (#sent - sent_before) .. " want=1"
    )
    local default_loop
    if #sent >= sent_before + 1 then
        check(
            "options-only /loop sent project prompt text",
            sent[sent_before + 1].message == "project prompt one",
            "got=" .. tostring(sent[sent_before + 1].message)
        )
        local default_loops = Loop.list(session)
        check("project default loop registered", #default_loops == 1, "got=" .. #default_loops)
        default_loop = default_loops[1]
        if default_loop then
            check(
                "project loop snapshot source/path",
                default_loop.prompt_source == "project" and default_loop.prompt_path == project_file,
                "source=" .. tostring(default_loop.prompt_source) .. " path=" .. tostring(default_loop.prompt_path)
            )
            local panel_row
            check(
                "panel opens for the default loop with source=project row",
                wait_until(function()
                    if Loops.win(tab) == nil then
                        return false
                    end
                    for _, row in ipairs(Loops._rows(tab)) do
                        if row.loop and row.loop.id == default_loop.id then
                            panel_row = row
                            return true
                        end
                    end
                    return false
                end)
            )
            check(
                "panel row carries source=project in the loop snapshot",
                panel_row ~= nil and panel_row.loop.prompt_source == "project",
                "row=" .. tostring(panel_row and panel_row.loop.prompt_source)
            )
            local formatted = panel_row and Loops.format_line(panel_row, 0, 120, clock) or ""
            check(
                "panel row formats source=project at regular width",
                formatted:find("source=project", 1, true) ~= nil,
                "line=" .. formatted
            )
            local panel_win = Loops.win(tab)
            if panel_win then
                vim.api.nvim_set_current_win(panel_win)
                vim.api.nvim_win_set_cursor(panel_win, { Loops._header_lines() + 1, 0 })
                local key = vim.api.nvim_replace_termcodes("p", true, false, true)
                vim.api.nvim_feedkeys(key, "x", false)
                local preview_buf
                for _, win in ipairs(vim.api.nvim_list_wins()) do
                    if vim.api.nvim_win_is_valid(win) then
                        local b = vim.api.nvim_win_get_buf(win)
                        if vim.bo[b].filetype == "pi-loops-preview" then
                            preview_buf = b
                        end
                    end
                end
                check("preview opens for default loop", preview_buf ~= nil)
                if preview_buf then
                    local preview_text = buffer_text(preview_buf)
                    check(
                        "preview reflects source and prompt path",
                        preview_text:find("source: project", 1, true) ~= nil
                            and preview_text:find("prompt path: " .. project_file, 1, true) ~= nil,
                        preview_text
                    )
                    vim.api.nvim_feedkeys(key, "x", false)
                end
            end

            callbacks[sent_before + 1]({ success = true, data = { disposition = "started" } })
            vim.wait(50)
            manager.handle_event(session, { type = "agent_settled", aborted = false })
            check(
                "project loop returns to waiting",
                wait_until(function()
                    local s = Loop.status(session, default_loop.id)
                    return s ~= nil and s.state == "waiting"
                end)
            )
            local project_waiting = Loop.status(session, default_loop.id)
            write_project("project prompt two")
            clock = project_waiting.next_due_at
            Loop._tick(clock)
            check(
                "second round re-resolves the edited project prompt",
                wait_until(function()
                    return #sent == sent_before + 2
                end),
                "got=" .. (#sent - sent_before) .. " want=2"
            )
            if #sent >= sent_before + 2 then
                check(
                    "second round sent edited project text",
                    sent[sent_before + 2].message == "project prompt two",
                    "got=" .. tostring(sent[sent_before + 2].message)
                )
            end
            local edited = Loop.status(session, default_loop.id)
            check(
                "snapshot updated after prompt edit",
                edited ~= nil
                    and edited.prompt == "project prompt two"
                    and edited.prompt_source == "project"
                    and edited.prompt_path == project_file,
                "prompt=" .. tostring(edited and edited.prompt)
            )
            callbacks[sent_before + 2]({ success = true, data = { disposition = "started" } })
            vim.wait(50)
            manager.handle_event(session, { type = "agent_settled", aborted = false })
            check(
                "project loop returns to waiting after edited round",
                wait_until(function()
                    local s = Loop.status(session, default_loop.id)
                    return s ~= nil and s.state == "waiting"
                end)
            )
            vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. default_loop.id })
            chat:_send_message(nil)
            check(
                "stopping project default loop",
                wait_until(function()
                    return #Loop.list(session) == 0
                end)
            )
        end
    end

    -- Explicit literal loop is unaffected by project prompt edits or deletion.
    sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop 5m literal prompt" })
    chat:_send_message(nil)
    check(
        "explicit literal loop submits",
        wait_until(function()
            return #sent == sent_before + 1
        end),
        "got=" .. (#sent - sent_before) .. " want=1"
    )
    local literal_loop = Loop.list(session)[1]
    if #sent >= sent_before + 1 and literal_loop then
        check(
            "explicit loop snapshot is literal",
            literal_loop.prompt == "literal prompt"
                and literal_loop.prompt_source == "literal"
                and literal_loop.prompt_path == nil,
            "source=" .. tostring(literal_loop.prompt_source)
        )
        callbacks[sent_before + 1]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        wait_until(function()
            local s = Loop.status(session, literal_loop.id)
            return s ~= nil and s.state == "waiting"
        end)
        local literal_waiting = Loop.status(session, literal_loop.id)
        write_project("project prompt changed")
        clock = literal_waiting.next_due_at
        Loop._tick(clock)
        check(
            "literal loop round 2 submits despite project edit",
            wait_until(function()
                return #sent == sent_before + 2
            end),
            "got=" .. (#sent - sent_before) .. " want=2"
        )
        if #sent >= sent_before + 2 then
            check(
                "literal loop round 2 keeps literal text",
                sent[sent_before + 2].message == "literal prompt",
                "got=" .. tostring(sent[sent_before + 2].message)
            )
        end
        callbacks[sent_before + 2]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        wait_until(function()
            local s = Loop.status(session, literal_loop.id)
            return s ~= nil and s.state == "waiting"
        end)
        local literal_waiting2 = Loop.status(session, literal_loop.id)
        vim.fn.delete(project_file)
        clock = literal_waiting2.next_due_at
        Loop._tick(clock)
        check(
            "literal loop round 3 submits despite project deletion",
            wait_until(function()
                return #sent == sent_before + 3
            end),
            "got=" .. (#sent - sent_before) .. " want=3"
        )
        if #sent >= sent_before + 3 then
            check(
                "literal loop round 3 keeps literal text",
                sent[sent_before + 3].message == "literal prompt",
                "got=" .. tostring(sent[sent_before + 3].message)
            )
        end
        callbacks[sent_before + 3]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        wait_until(function()
            local s = Loop.status(session, literal_loop.id)
            return s ~= nil and s.state == "waiting"
        end)
        vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. literal_loop.id })
        chat:_send_message(nil)
        check(
            "stopping literal loop",
            wait_until(function()
                return #Loop.list(session) == 0
            end)
        )
    end

    -- Restart/recovery scenario: a suspended loop's record survives in memory
    -- reset, restores on reopening the same session file AFTER replay, catches
    -- up at most one overdue round, and `/new` discards the saved record.
    local Store = require("pi.loop_store")
    local recovery_file = project_dir .. "/recovery-session.jsonl"
    local rf = assert(io.open(recovery_file, "w"))
    local now_iso = os.date("!%Y-%m-%dT%H:%M:%SZ")
    rf:write(vim.json.encode({ type = "session", version = 3, id = session.id, timestamp = now_iso }) .. "\n")
    rf:write(vim.json.encode({
        type = "message",
        id = "recover-m1",
        parentId = vim.NIL,
        timestamp = now_iso,
        message = { role = "user", content = "recover me" },
    }) .. "\n")
    rf:close()
    session.session_file = recovery_file

    local before_recovery = #sent
    local recover_loop = assert(Loop.start(session, { prompt = "recover check", interval = "5m" }))
    check("recovery loop started", recover_loop ~= nil)
    check(
        "recovery loop first prompt submitted",
        wait_until(function()
            return #sent == before_recovery + 1
        end),
        "got=" .. (#sent - before_recovery) .. " want=1"
    )
    if #sent >= before_recovery + 1 then
        callbacks[before_recovery + 1]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        local prev_model_state = session.model_state
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        -- Let the settle-triggered refresh_state land so its sessionFile
        -- capture cannot overwrite the reopen target during suspend below.
        wait_until(function()
            return session.model_state ~= prev_model_state
        end)
    end
    check(
        "recovery loop waiting before suspend",
        wait_until(function()
            local s = Loop.status(session, recover_loop.id)
            return s ~= nil and s.state == "waiting"
        end)
    )
    -- Point at the recovery transcript and suspend: this flushes the current
    -- waiting loop to that file's record, then clears in-memory state.
    session.session_file = recovery_file
    local recovery_key = Store.key_for_session(session)
    Loop.suspend(session)
    check("recovery loop record persisted", recovery_key ~= nil and Store.read(recovery_key) ~= nil)
    check(
        "suspend clears memory while keeping the record",
        #Loop.list(session) == 0 and recovery_key ~= nil and Store.read(recovery_key) ~= nil
    )
    Loop._reset()
    require("pi.loop_store")._set_base_dir(loop_store_dir)
    Loop._set_clock(function()
        return clock
    end)
    Loop._set_wall_clock(function()
        return wall
    end)
    -- Offline for three intervals: restore must catch up at most one round.
    wall = wall + 3 * 300000 + 1000
    local reload_done = nil
    manager.load_session_path(session, recovery_file, function(ok)
        reload_done = ok
    end, { rebind_parent_context = true })
    check(
        "same session file reopened",
        wait_until(function()
            return reload_done == true
        end),
        "done=" .. tostring(reload_done)
    )
    check(
        "restored loop submits one catch-up round",
        wait_until(function()
            return #sent == before_recovery + 2
        end),
        "got=" .. (#sent - before_recovery) .. " want=2"
    )
    Loop._tick(clock + 5 * 300000)
    vim.wait(50)
    check(
        "overdue restore submits at most one catch-up round",
        #sent == before_recovery + 2,
        "got=" .. (#sent - before_recovery) .. " want=2"
    )
    if #sent >= before_recovery + 2 then
        check(
            "catch-up round is the restored loop prompt",
            sent[before_recovery + 2].type == "prompt" and sent[before_recovery + 2].message == "recover check",
            "got=" .. tostring(sent[before_recovery + 2].message)
        )
        callbacks[before_recovery + 2]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        check(
            "restored loop settles to waiting with a fresh interval",
            wait_until(function()
                local s = Loop.status(session, recover_loop.id)
                return s ~= nil and s.state == "waiting" and s.next_due_at == clock + 300000
            end)
        )
    end

    -- `/new` discards the recovered loop's saved record.
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/new" })
    chat:_send_message(nil)
    check(
        "/new discards the saved loop record",
        wait_until(function()
            return recovery_key ~= nil and Store.read(recovery_key) == nil and #Loop.list(session) == 0
        end)
    )

    -- Lifecycle: starting another loop and stopping the session clears loops.
    local extra = assert(Loop.start(session, { prompt = "cleanup", interval = "5m" }))
    check("second loop created for lifecycle check", extra ~= nil and #Loop.list(session) == 1)
    require("pi").stop()
    check(
        "pi.stop() clears the session's loops",
        wait_until(function()
            return #Loop.list(session) == 0
        end),
        "got=" .. #Loop.list(session) .. " want=0"
    )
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

-- G18: stubbed send => no transcript.
local real_sessions_after = count_jsonl(real_sessions_dir)
check(
    "G18: real sessions dir jsonl count unchanged",
    real_sessions_after == real_sessions_before,
    ("got=%d want=%d delta=%+d dir=%s"):format(
        real_sessions_after,
        real_sessions_before,
        real_sessions_after - real_sessions_before,
        real_sessions_dir
    )
)
local temp_jsonl = vim.fn.globpath(agent_dir, "**/*.jsonl", false, true)
check(
    "G18: temp agent dir has no session transcript",
    #temp_jsonl == 0,
    ("got=%d want=0 dir=%s"):format(#temp_jsonl, agent_dir)
)

if #failures > 0 then
    print("LOOP E2E: " .. #failures .. " failed — " .. table.concat(failures, ", "))
    vim.cmd("cq 1")
else
    print("LOOP E2E: ALL GREEN")
    vim.cmd("cq 0")
end
