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

---@param ft string
---@return integer?, integer?
local function find_win_buf(ft)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(win) then
            local b = vim.api.nvim_win_get_buf(win)
            if vim.bo[b].filetype == ft then
                return win, b
            end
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

---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@param sec? integer
---@return integer
local function utc_epoch(year, month, day, hour, min, sec)
    local y = year
    if month <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = month > 2 and month - 3 or month + 9
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + hour * 3600 + (min or 0) * 60 + (sec or 0)
end

---@param offset integer
---@return table
local function make_fixed_tz(offset)
    return {
        zone = offset == 0 and "UTC" or "fixed",
        offset_at = function()
            return offset
        end,
        epoch_to_local = function(epoch_sec)
            local dt = os.date("!*t", math.floor(epoch_sec) + offset)
            return {
                year = dt.year,
                month = dt.month,
                day = dt.day,
                hour = dt.hour,
                min = dt.min,
                sec = dt.sec,
            }
        end,
        local_to_epochs = function(year, month, day, hour, min, sec)
            return { utc_epoch(year, month, day, hour, min, sec or 0) - offset }
        end,
    }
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
    local function wide_panel_line()
        for _, row in ipairs(Loops._rows(tab)) do
            if row.view and row.view.loop_id == id then
                return Loops.format_line(row.view, 0, 120, clock)
            end
        end
        return ""
    end
    check(
        "panel renders the waiting loop at narrow width",
        wait_until(function()
            return panel_text():find("waiting", 1, true) ~= nil and wide_panel_line() ~= ""
        end),
        "panel=" .. panel_text()
    )
    check(
        "panel row uses the injected loop clock (next in 5m)",
        wide_panel_line():find("next in 5m", 1, true) ~= nil,
        "line=" .. wide_panel_line()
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
            local rows = Loops._rows(tab)
            local line = ""
            for _, row in ipairs(rows) do
                if row.view and row.view.loop_id == id then
                    line = Loops.format_line(row.view, 0, 120, clock)
                    break
                end
            end
            return line:find("next in 4m", 1, true) ~= nil
        end),
        "line=" .. wide_panel_line()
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

    -- Bare /loop opens the interactive Loop Builder form without submitting or
    -- creating a loop; q cancels it with no side effects.
    local sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop" })
    chat:_send_message(nil)
    check("bare /loop clears the prompt", chat._prompt:text() == "", "got=" .. tostring(chat._prompt:text()))
    local form_win, form_buf
    wait_until(function()
        form_win, form_buf = find_win_buf("pi-loop-form")
        return form_win ~= nil
    end)
    check("bare /loop opens the pi-loop-form float", form_win ~= nil and form_buf ~= nil)
    check("bare /loop submits nothing", #sent == sent_before, "got=" .. (#sent - sent_before) .. " want=0")
    check("bare /loop creates no loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))
    if form_win then
        vim.api.nvim_set_current_win(form_win)
        local key = vim.api.nvim_replace_termcodes("q", true, false, true)
        vim.api.nvim_feedkeys(key, "x", false)
        check(
            "q closes the Loop Builder form",
            wait_until(function()
                return find_win_buf("pi-loop-form") == nil
            end)
        )
    end

    -- Explicit non-interactive `:PiLoop start` uses the builtin default prompt.
    require("pi.commands").setup()
    sent_before = #sent
    vim.cmd("PiLoop start")
    check(
        ":PiLoop start submits the builtin default prompt",
        wait_until(function()
            return #sent == sent_before + 1
        end),
        "got=" .. (#sent - sent_before) .. " want=1"
    )
    if #sent >= sent_before + 1 then
        check(
            ":PiLoop start sent the builtin text",
            sent[sent_before + 1].message == LoopPrompt.BUILTIN,
            "got=" .. tostring(sent[sent_before + 1].message)
        )
        local builtin_loops = Loop.list(session)
        check(":PiLoop start registered one default loop", #builtin_loops == 1, "got=" .. #builtin_loops)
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
                        if row.view and row.view.loop_id == default_loop.id then
                            panel_row = row
                            return true
                        end
                    end
                    return false
                end)
            )
            check(
                "panel row view carries the project prompt",
                panel_row ~= nil and panel_row.view.prompt == "project prompt one",
                "row=" .. tostring(panel_row and panel_row.view and panel_row.view.prompt)
            )
            local formatted = panel_row and Loops.format_line(panel_row.view, 0, 120, clock) or ""
            check(
                "panel row formats the project task title at regular width",
                formatted:find("project prompt", 1, true) ~= nil,
                "line=" .. formatted
            )
            local panel_win = Loops.win(tab)
            if panel_win then
                vim.api.nvim_set_current_win(panel_win)
                vim.api.nvim_win_set_cursor(panel_win, { Loops._header_lines() + 1, 0 })
                local key = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
                vim.api.nvim_feedkeys(key, "x", false)
                local console_buf
                for _, win in ipairs(vim.api.nvim_list_wins()) do
                    if vim.api.nvim_win_is_valid(win) then
                        local b = vim.api.nvim_win_get_buf(win)
                        if vim.bo[b].filetype == "pi-loop-console" then
                            console_buf = b
                        end
                    end
                end
                check("Loop Console opens for default loop", console_buf ~= nil)
                if console_buf then
                    local console_text = buffer_text(console_buf)
                    check(
                        "Loop Console shows the project prompt",
                        console_text:find("project prompt one", 1, true) ~= nil,
                        console_text
                    )
                    pcall(require("pi.ui.loop_console").close)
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

    -- Issue #144 cron/at/tz scenario: deterministic mono + wall clocks and an
    -- injected fixed-offset TZ provider (no network, no real tzdata).
    local utc_provider = make_fixed_tz(0)
    local shanghai_provider = make_fixed_tz(8 * 3600)
    Loop._reset()
    require("pi.loop_store")._set_base_dir(loop_store_dir)
    clock = 5000000
    wall = utc_epoch(2026, 1, 1, 0, 0, 0) * 1000
    Loop._set_clock(function()
        return clock
    end)
    Loop._set_wall_clock(function()
        return wall
    end)
    Loop._set_tz_provider(function(zone)
        if zone == nil or zone == "local" or zone == "UTC" then
            return utc_provider
        end
        if zone == "Asia/Shanghai" then
            return shanghai_provider
        end
        return nil, "unknown zone " .. tostring(zone)
    end)
    Loop._set_random(function()
        return 0
    end)

    local cron_sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { '/loop cron="* * * * *" tz=UTC cron check' })
    chat:_send_message(nil)
    check("cron /loop clears the prompt", chat._prompt:text() == "", "got=" .. tostring(chat._prompt:text()))
    check(
        "cron /loop does not submit immediately",
        #sent == cron_sent_before,
        "got=" .. (#sent - cron_sent_before) .. " want=0"
    )
    vim.wait(80)
    check(
        "cron /loop still idle after an event-loop turn",
        #sent == cron_sent_before,
        "got=" .. (#sent - cron_sent_before) .. " want=0"
    )
    local cron_loops = Loop.list(session)
    check("cron loop registered", #cron_loops == 1, "got=" .. #cron_loops)
    local cron_loop = cron_loops[1]
    if cron_loop then
        local expected_first = utc_epoch(2026, 1, 1, 0, 1, 0) * 1000
        check(
            "cron snapshot fields and next wall",
            cron_loop.cron == "* * * * *"
                and cron_loop.tz == "UTC"
                and cron_loop.prompt == "cron check"
                and cron_loop.interval_ms == nil
                and cron_loop.state == "waiting"
                and cron_loop.next_wall_ms == expected_first,
            ("cron=%s tz=%s prompt=%s next_wall_ms=%s want=%s"):format(
                tostring(cron_loop.cron),
                tostring(cron_loop.tz),
                tostring(cron_loop.prompt),
                tostring(cron_loop.next_wall_ms),
                tostring(expected_first)
            )
        )
        check(
            "cron timer due is ~60000ms from start",
            cron_loop.next_due_at == clock + 60000,
            ("got=%s want=%s"):format(tostring(cron_loop.next_due_at), tostring(clock + 60000))
        )

        -- Advance to the first due minute; exactly one scheduled prompt.
        wall = expected_first
        clock = cron_loop.next_due_at
        Loop._tick(clock)
        check(
            "cron loop submits once at the due minute",
            wait_until(function()
                return #sent == cron_sent_before + 1
            end),
            "got=" .. (#sent - cron_sent_before) .. " want=1"
        )
        if #sent >= cron_sent_before + 1 then
            check(
                "cron scheduled prompt text",
                sent[cron_sent_before + 1].type == "prompt" and sent[cron_sent_before + 1].message == "cron check",
                "got=" .. tostring(sent[cron_sent_before + 1].message)
            )
            callbacks[cron_sent_before + 1]({ success = true, data = { disposition = "started" } })
            vim.wait(50)
            manager.handle_event(session, { type = "agent_settled", aborted = false })
            check(
                "cron settle returns to waiting",
                wait_until(function()
                    local s = Loop.status(session, cron_loop.id)
                    return s ~= nil and s.state == "waiting"
                end)
            )
            local after_first = Loop.status(session, cron_loop.id)
            local expected_second = utc_epoch(2026, 1, 1, 0, 2, 0) * 1000
            check(
                "cron settle advances next wall to 00:02",
                after_first ~= nil
                    and after_first.next_wall_ms == expected_second
                    and after_first.next_due_at == clock + 60000,
                ("next_wall_ms=%s next_due_at=%s want_wall=%s want_due=%s"):format(
                    tostring(after_first and after_first.next_wall_ms),
                    tostring(after_first and after_first.next_due_at),
                    tostring(expected_second),
                    tostring(clock + 60000)
                )
            )

            -- run_now extra must not move the cron schedule.
            local scheduled_next = after_first and after_first.next_wall_ms
            local scheduled_due = after_first and after_first.next_due_at
            local extra_before = #sent
            check("cron run_now extra accepted", Loop.run_now(session, cron_loop.id) ~= nil)
            check(
                "cron run_now extra submits immediately",
                wait_until(function()
                    return #sent == extra_before + 1
                end),
                "got=" .. (#sent - extra_before) .. " want=1"
            )
            local during_extra = Loop.status(session, cron_loop.id)
            check(
                "cron run_now extra keeps next wall/due while running",
                during_extra ~= nil
                    and during_extra.next_wall_ms == scheduled_next
                    and during_extra.next_due_at == scheduled_due,
                ("next_wall=%s next_due=%s"):format(
                    tostring(during_extra and during_extra.next_wall_ms),
                    tostring(during_extra and during_extra.next_due_at)
                )
            )
            if #sent >= extra_before + 1 then
                callbacks[extra_before + 1]({ success = true, data = { disposition = "started" } })
                vim.wait(50)
                manager.handle_event(session, { type = "agent_settled", aborted = false })
                check(
                    "cron run_now extra settles to waiting",
                    wait_until(function()
                        local s = Loop.status(session, cron_loop.id)
                        return s ~= nil and s.state == "waiting"
                    end)
                )
            end
            local after_extra = Loop.status(session, cron_loop.id)
            check(
                "cron run_now extra does not move next wall",
                after_extra ~= nil
                    and after_extra.next_wall_ms == scheduled_next
                    and after_extra.next_due_at == scheduled_due,
                ("next_wall=%s next_due=%s"):format(
                    tostring(after_extra and after_extra.next_wall_ms),
                    tostring(after_extra and after_extra.next_due_at)
                )
            )

            -- Pause/resume must wait for the next occurrence, not submit now.
            local pause_before = #sent
            local paused = Loop.pause(session, cron_loop.id) or {}
            check(
                "cron pause clears schedule fields",
                paused.state == "paused" and paused.next_wall_ms == nil and paused.next_due_at == nil,
                ("state=%s wall=%s due=%s"):format(
                    tostring(paused.state),
                    tostring(paused.next_wall_ms),
                    tostring(paused.next_due_at)
                )
            )
            local resumed = Loop.resume(session, cron_loop.id) or {}
            check(
                "cron resume does not submit immediately",
                #sent == pause_before and resumed.state == "waiting",
                ("sent_delta=%d state=%s"):format(#sent - pause_before, tostring(resumed.state))
            )
            vim.wait(80)
            check(
                "cron resume remains waiting after an event-loop turn",
                #sent == pause_before,
                "got=" .. (#sent - pause_before) .. " want=0"
            )
            check(
                "cron resume schedules the next future wall",
                resumed.next_wall_ms == scheduled_next and resumed.next_due_at == scheduled_due,
                ("next_wall=%s next_due=%s want_wall=%s want_due=%s"):format(
                    tostring(resumed.next_wall_ms),
                    tostring(resumed.next_due_at),
                    tostring(scheduled_next),
                    tostring(scheduled_due)
                )
            )

            -- Wall-clock rollback re-arms the timer without moving next wall or
            -- submitting early.
            local rollback_before = #sent
            clock = clock + 1000
            wall = wall - 30000
            Loop.on_session_idle(session)
            local after_rollback = Loop.status(session, cron_loop.id)
            local expected_rollback_due = clock + (scheduled_next - wall)
            check(
                "cron wall rollback re-arms without moving next wall",
                after_rollback ~= nil
                    and after_rollback.next_wall_ms == scheduled_next
                    and after_rollback.next_due_at == expected_rollback_due
                    and #sent == rollback_before,
                ("next_wall=%s next_due=%s want_wall=%s want_due=%s sent_delta=%d"):format(
                    tostring(after_rollback and after_rollback.next_wall_ms),
                    tostring(after_rollback and after_rollback.next_due_at),
                    tostring(scheduled_next),
                    tostring(expected_rollback_due),
                    #sent - rollback_before
                )
            )
        end

        if cron_loop then
            vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. cron_loop.id })
            chat:_send_message(nil)
            check(
                "stopping cron loop removes it",
                wait_until(function()
                    return #Loop.list(session) == 0
                end),
                "got=" .. #Loop.list(session) .. " want=0"
            )
        end
    end

    -- at=09:00 tz=UTC snapshot through the same /loop command flow.
    clock = 5000000
    wall = utc_epoch(2026, 1, 1, 0, 0, 0) * 1000
    local at_sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop at=09:00 tz=UTC at check" })
    chat:_send_message(nil)
    local at_loops = Loop.list(session)
    check("at loop registered", #at_loops == 1, "got=" .. #at_loops)
    local at_loop = at_loops[1]
    if at_loop then
        local expected_at = utc_epoch(2026, 1, 1, 9, 0, 0) * 1000
        check(
            "at=09:00 tz=UTC snapshot fields",
            at_loop.cron == "0 9 * * *"
                and at_loop.tz == "UTC"
                and at_loop.prompt == "at check"
                and at_loop.interval_ms == nil
                and at_loop.next_wall_ms == expected_at
                and at_loop.next_due_at == clock + (expected_at - wall),
            ("cron=%s tz=%s prompt=%s next_wall=%s want_wall=%s next_due=%s"):format(
                tostring(at_loop.cron),
                tostring(at_loop.tz),
                tostring(at_loop.prompt),
                tostring(at_loop.next_wall_ms),
                tostring(expected_at),
                tostring(at_loop.next_due_at)
            )
        )
        check(
            "at loop does not submit immediately",
            #sent == at_sent_before,
            "got=" .. (#sent - at_sent_before) .. " want=0"
        )
        vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. at_loop.id })
        chat:_send_message(nil)
        check(
            "stopping at loop removes it",
            wait_until(function()
                return #Loop.list(session) == 0
            end),
            "got=" .. #Loop.list(session) .. " want=0"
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

    -- Issue #145 self-paced loops: outbound instruction suffix, marker-hidden
    -- history/copy, marker delay scheduling, fallback clamp/dedupe, extra run
    -- and next=stop, with fixed loops left untouched.
    Loop._reset()
    require("pi.loop_store")._set_base_dir(loop_store_dir)
    clock = 6000000
    wall = utc_epoch(2026, 1, 2, 0, 0, 0) * 1000
    Loop._set_clock(function()
        return clock
    end)
    Loop._set_wall_clock(function()
        return wall
    end)
    local Marker = require("pi.loop_marker")
    local Config = require("pi.config")
    local History = require("pi.ui.chat.history")
    local saved_flush_ms = History._stream_flush_ms
    History._stream_flush_ms = 1
    local saved_self_paced_cfg = vim.deepcopy(Config.options.loop.self_paced)
    local saved_notify = package.loaded["pi.notify"]
    local notify_log = {}
    package.loaded["pi.notify"] = {
        info = function(message)
            notify_log[#notify_log + 1] = { kind = "info", message = message }
        end,
        warn = function(message)
            notify_log[#notify_log + 1] = { kind = "warn", message = message }
        end,
        error = function(message)
            notify_log[#notify_log + 1] = { kind = "error", message = message }
        end,
    }
    local function sp_count_warns(fragment)
        local count = 0
        for _, entry in ipairs(notify_log) do
            if entry.kind == "warn" and entry.message:find(fragment, 1, true) then
                count = count + 1
            end
        end
        return count
    end
    local function sp_has_notification(fragment, kind)
        for _, entry in ipairs(notify_log) do
            if (kind == nil or entry.kind == kind) and entry.message:find(fragment, 1, true) then
                return true
            end
        end
        return false
    end
    local function sp_history_rows()
        if not history_buf or not vim.api.nvim_buf_is_valid(history_buf) then
            return {}
        end
        return vim.api.nvim_buf_get_lines(history_buf, 0, -1, false)
    end
    local function sp_history_row(needle)
        for i, line in ipairs(sp_history_rows()) do
            if line:find(needle, 1, true) then
                return i - 1
            end
        end
        return nil
    end
    local function sp_finish_send(index)
        if callbacks[index] then
            callbacks[index]({ success = true, data = { disposition = "started" } })
            vim.wait(30)
        end
    end

    chat:clear()
    vim.wait(20)
    local sp_sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop 5m pace=auto check pace deploy" })
    chat:_send_message(nil)
    check("self-paced /loop clears the prompt", chat._prompt:text() == "")
    check(
        "self-paced /loop submits round 1 immediately",
        wait_until(function()
            return #sent == sp_sent_before + 1
        end),
        "got=" .. (#sent - sp_sent_before) .. " want=1"
    )
    local sp_send1 = sp_sent_before + 1
    local sp_loops = Loop.list(session)
    local sp_loop = #sp_loops == 1 and sp_loops[1] or nil
    check(
        "self-paced loop registered with pace=auto",
        sp_loop ~= nil and sp_loop.pace == "auto" and sp_loop.self_paced == true,
        "got=" .. tostring(sp_loop and sp_loop.pace)
    )
    if #sent >= sp_send1 and sp_loop then
        local sp_id = sp_loop.id
        check(
            "self-paced outbound contains exact instruction suffix",
            sent[sp_send1].type == "prompt"
                and sent[sp_send1].message == "check pace deploy" .. Marker.INSTRUCTION_SUFFIX
                and sent[sp_send1].message:find(Marker.INSTRUCTION_MARKER, 1, true) ~= nil,
            "got=" .. tostring(sent[sp_send1].message)
        )
        check(
            "self-paced history displays the clean prompt",
            wait_until(function()
                local text = buffer_text(history_buf)
                return text:find("check pace deploy", 1, true) ~= nil
                    and text:find("pi-loop-instruction", 1, true) == nil
            end),
            "buffer=" .. buffer_text(history_buf)
        )
        local sp_user_row, sp_user_target
        wait_until(function()
            sp_user_row = sp_history_row("check pace deploy")
            if not sp_user_row then
                return false
            end
            sp_user_target = chat._history:copy_target_at(sp_user_row)
            return sp_user_target ~= nil and sp_user_target.kind == "user"
        end)
        check(
            "self-paced history user copy source is clean",
            sp_user_target ~= nil and sp_user_target.kind == "user" and sp_user_target.text == "check pace deploy",
            "got=" .. tostring(sp_user_target and sp_user_target.text)
        )

        sp_finish_send(sp_send1)
        clock = clock + 1234
        local marker_settle_clock = clock
        local marker_reply = 'Everything green.\n<!-- pi-loop next=90s reason="waiting" -->'
        manager.handle_event(session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = "Everything green.\n<!-- pi-loop " },
        })
        manager.handle_event(session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = 'next=90s reason="waiting" -->' },
        })
        check(
            "self-paced streamed marker is hidden in the live buffer",
            wait_until(function()
                local text = buffer_text(history_buf)
                return text:find("Everything green.", 1, true) ~= nil
                    and text:find("pi-loop", 1, true) == nil
                    and text:find("next=90s", 1, true) == nil
            end),
            "buffer=" .. buffer_text(history_buf)
        )
        manager.handle_event(session, {
            type = "message_end",
            message = {
                role = "assistant",
                content = marker_reply,
                stopReason = "stop",
                usage = {},
            },
        })
        chat:on_agent_end(nil)
        local sp_assistant_copy
        wait_until(function()
            local lines = sp_history_rows()
            for row = #lines - 1, 0, -1 do
                local target = chat._history:copy_target_at(row)
                if target and target.kind == "assistant" and target.text ~= "" then
                    sp_assistant_copy = target.text
                    return true
                end
            end
            return false
        end)
        check(
            "self-paced assistant copy source excludes marker",
            sp_assistant_copy == "Everything green.",
            "got=" .. tostring(sp_assistant_copy)
        )
        check(
            "self-paced history buffer excludes marker after settle",
            buffer_text(history_buf):find("pi-loop", 1, true) == nil
                and buffer_text(history_buf):find("next=90s", 1, true) == nil
        )
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        check(
            "self-paced settle returns the loop to waiting",
            wait_until(function()
                local s = Loop.status(session, sp_id)
                return s ~= nil and s.state == "waiting"
            end),
            "state=" .. tostring((Loop.status(session, sp_id) or {}).state)
        )
        local sp_waiting = Loop.status(session, sp_id)
        check(
            "self-paced snapshot records marker delay/reason/source/next due",
            sp_waiting ~= nil
                and sp_waiting.last_delay_ms == 90000
                and sp_waiting.last_delay_reason == "waiting"
                and sp_waiting.last_delay_source == "marker"
                and sp_waiting.last_paced_at == marker_settle_clock
                and sp_waiting.next_due_at == marker_settle_clock + 90000,
            ("delay=%s reason=%s source=%s paced=%s due=%s want_due=%s"):format(
                tostring(sp_waiting and sp_waiting.last_delay_ms),
                tostring(sp_waiting and sp_waiting.last_delay_reason),
                tostring(sp_waiting and sp_waiting.last_delay_source),
                tostring(sp_waiting and sp_waiting.last_paced_at),
                tostring(sp_waiting and sp_waiting.next_due_at),
                tostring(marker_settle_clock + 90000)
            )
        )

        clock = marker_settle_clock + 89999
        Loop._tick(clock)
        vim.wait(60)
        check(
            "self-paced does not fire before the marker delay",
            #sent == sp_send1,
            "got=" .. (#sent - sp_send1) .. " want=0"
        )
        clock = marker_settle_clock + 90000
        Loop._tick(clock)
        local sp_send2 = sp_send1 + 1
        check(
            "self-paced second round submits at the marker delay",
            wait_until(function()
                return #sent == sp_send2
            end),
            "got=" .. (#sent - sp_send1) .. " want=1"
        )
        if #sent >= sp_send2 then
            check(
                "self-paced second round keeps the instruction suffix",
                sent[sp_send2].message == "check pace deploy" .. Marker.INSTRUCTION_SUFFIX,
                "got=" .. tostring(sent[sp_send2].message)
            )
            sp_finish_send(sp_send2)

            -- Fallback: missing marker uses the interval, clamped to configured
            -- bounds; a missing/invalid fallback sequence warns only once.
            Config.options.loop.self_paced = { min_interval_ms = 600000, max_interval_ms = 1200000 }
            clock = clock + 500
            local fallback_clock = clock
            local fallback_reply = "No marker this time."
            manager.handle_event(session, {
                type = "message_update",
                assistantMessageEvent = { type = "text_delta", delta = fallback_reply },
            })
            manager.handle_event(session, {
                type = "message_end",
                message = {
                    role = "assistant",
                    content = fallback_reply,
                    stopReason = "stop",
                    usage = {},
                },
            })
            chat:on_agent_end(nil)
            vim.wait(30)
            manager.handle_event(session, { type = "agent_settled", aborted = false })
            check(
                "self-paced fallback returns to waiting",
                wait_until(function()
                    local s = Loop.status(session, sp_id)
                    return s ~= nil and s.state == "waiting"
                end)
            )
            local sp_fallback = Loop.status(session, sp_id)
            check(
                "self-paced fallback uses clamped interval delay",
                sp_fallback ~= nil
                    and sp_fallback.last_delay_ms == 600000
                    and sp_fallback.last_delay_source == "fallback"
                    and sp_fallback.last_delay_reason == nil
                    and sp_fallback.last_paced_at == fallback_clock
                    and sp_fallback.next_due_at == fallback_clock + 600000,
                ("delay=%s source=%s reason=%s due=%s want_due=%s"):format(
                    tostring(sp_fallback and sp_fallback.last_delay_ms),
                    tostring(sp_fallback and sp_fallback.last_delay_source),
                    tostring(sp_fallback and sp_fallback.last_delay_reason),
                    tostring(sp_fallback and sp_fallback.next_due_at),
                    tostring(fallback_clock + 600000)
                )
            )
            local sp_warn_count = sp_count_warns(sp_id)
            check("self-paced fallback warns once", sp_warn_count == 1, "got=" .. sp_warn_count)

            clock = fallback_clock + 600000
            Loop._tick(clock)
            local sp_send3 = sp_send2 + 1
            check(
                "self-paced fallback delay schedules the next round",
                wait_until(function()
                    return #sent == sp_send3
                end),
                "got=" .. (#sent - sp_send2) .. " want=1"
            )
            if #sent >= sp_send3 then
                sp_finish_send(sp_send3)
                clock = clock + 500
                local invalid_clock = clock
                manager.handle_event(session, {
                    type = "message_end",
                    message = {
                        role = "assistant",
                        content = "Done <!-- pi-loop bogus -->",
                        stopReason = "stop",
                        usage = {},
                    },
                })
                chat:on_agent_end(nil)
                vim.wait(30)
                manager.handle_event(session, { type = "agent_settled", aborted = false })
                wait_until(function()
                    local s = Loop.status(session, sp_id)
                    return s ~= nil and s.state == "waiting"
                end)
                local sp_invalid = Loop.status(session, sp_id)
                check(
                    "self-paced invalid marker falls back without duplicate warn",
                    sp_invalid ~= nil
                        and sp_invalid.last_delay_ms == 600000
                        and sp_invalid.last_delay_source == "fallback"
                        and sp_invalid.last_delay_reason == nil
                        and sp_invalid.next_due_at == invalid_clock + 600000
                        and sp_count_warns(sp_id) == sp_warn_count,
                    ("delay=%s source=%s due=%s want_due=%s warns=%d want=%d"):format(
                        tostring(sp_invalid and sp_invalid.last_delay_ms),
                        tostring(sp_invalid and sp_invalid.last_delay_source),
                        tostring(sp_invalid and sp_invalid.next_due_at),
                        tostring(invalid_clock + 600000),
                        sp_count_warns(sp_id),
                        sp_warn_count
                    )
                )

                Config.options.loop.self_paced = vim.deepcopy(saved_self_paced_cfg)
                local due_before_extra = sp_invalid and sp_invalid.next_due_at
                clock = clock + 10000
                local sp_send4 = sp_send3 + 1
                vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop run " .. sp_id })
                chat:_send_message(nil)
                check(
                    "self-paced /loop run submits an extra round immediately",
                    wait_until(function()
                        return #sent == sp_send4
                    end),
                    "got=" .. (#sent - sp_send3) .. " want=1"
                )
                if #sent >= sp_send4 and due_before_extra then
                    check(
                        "self-paced extra outbound contains instruction suffix",
                        sent[sp_send4].message == "check pace deploy" .. Marker.INSTRUCTION_SUFFIX,
                        "got=" .. tostring(sent[sp_send4].message)
                    )
                    sp_finish_send(sp_send4)
                    clock = clock + 500
                    local extra_clock = clock
                    manager.handle_event(session, {
                        type = "message_end",
                        message = {
                            role = "assistant",
                            content = 'Extra done.\n<!-- pi-loop next=90s reason="extra round" -->',
                            stopReason = "stop",
                            usage = {},
                        },
                    })
                    chat:on_agent_end(nil)
                    vim.wait(30)
                    manager.handle_event(session, { type = "agent_settled", aborted = false })
                    wait_until(function()
                        local s = Loop.status(session, sp_id)
                        return s ~= nil and s.state == "waiting"
                    end)
                    local sp_extra = Loop.status(session, sp_id)
                    check(
                        "self-paced extra records source=extra without moving due",
                        sp_extra ~= nil
                            and sp_extra.next_due_at == due_before_extra
                            and sp_extra.last_delay_ms == 90000
                            and sp_extra.last_delay_reason == "extra round"
                            and sp_extra.last_delay_source == "extra"
                            and sp_extra.last_paced_at == extra_clock,
                        ("due=%s want_due=%s delay=%s reason=%s source=%s paced=%s"):format(
                            tostring(sp_extra and sp_extra.next_due_at),
                            tostring(due_before_extra),
                            tostring(sp_extra and sp_extra.last_delay_ms),
                            tostring(sp_extra and sp_extra.last_delay_reason),
                            tostring(sp_extra and sp_extra.last_delay_source),
                            tostring(sp_extra and sp_extra.last_paced_at)
                        )
                    )

                    clock = due_before_extra
                    Loop._tick(clock)
                    local sp_send5 = sp_send4 + 1
                    check(
                        "self-paced scheduled round submits after extra",
                        wait_until(function()
                            return #sent == sp_send5
                        end),
                        "got=" .. (#sent - sp_send4) .. " want=1"
                    )
                    if #sent >= sp_send5 then
                        check(
                            "self-paced scheduled round keeps the instruction suffix",
                            sent[sp_send5].message == "check pace deploy" .. Marker.INSTRUCTION_SUFFIX,
                            "got=" .. tostring(sent[sp_send5].message)
                        )
                        sp_finish_send(sp_send5)
                        clock = clock + 500
                        manager.handle_event(session, {
                            type = "message_end",
                            message = {
                                role = "assistant",
                                content = 'All done <!-- pi-loop next=stop reason="finished" -->',
                                stopReason = "stop",
                                usage = {},
                            },
                        })
                        chat:on_agent_end(nil)
                        vim.wait(30)
                        manager.handle_event(session, { type = "agent_settled", aborted = false })
                        check(
                            "self-paced next=stop removes the loop",
                            wait_until(function()
                                return #Loop.list(session) == 0
                            end),
                            "got=" .. #Loop.list(session) .. " want=0"
                        )
                        check("self-paced next=stop notification", sp_has_notification("self-paced next=stop", "info"))
                    end
                end
            end
        end
    end

    -- Fixed loops remain outbound-clean and interval-scheduled.
    local sp_fixed_send = #sent + 1
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop 5m fixed pace check" })
    chat:_send_message(nil)
    check(
        "fixed loop submits round 1",
        wait_until(function()
            return #sent == sp_fixed_send
        end),
        "got=" .. (#sent - sp_fixed_send + 1) .. " want=1"
    )
    local sp_fixed_loop = Loop.list(session)[1]
    if #sent >= sp_fixed_send and sp_fixed_loop then
        check(
            "fixed loop outbound has no instruction suffix",
            sent[sp_fixed_send].message == "fixed pace check"
                and sent[sp_fixed_send].message:find(Marker.INSTRUCTION_MARKER, 1, true) == nil,
            "got=" .. tostring(sent[sp_fixed_send].message)
        )
        check("fixed loop snapshot stays fixed", sp_fixed_loop.pace == "fixed" and sp_fixed_loop.self_paced == false)
        sp_finish_send(sp_fixed_send)
        clock = clock + 500
        local fixed_clock = clock
        manager.handle_event(session, {
            type = "message_end",
            message = {
                role = "assistant",
                content = "Fixed done <!-- pi-loop next=1m -->",
                stopReason = "stop",
                usage = {},
            },
        })
        chat:on_agent_end(nil)
        vim.wait(30)
        manager.handle_event(session, { type = "agent_settled", aborted = false })
        wait_until(function()
            local s = Loop.status(session, sp_fixed_loop.id)
            return s ~= nil and s.state == "waiting"
        end)
        local sp_fixed_waiting = Loop.status(session, sp_fixed_loop.id)
        check(
            "fixed loop ignores marker and keeps interval",
            sp_fixed_waiting ~= nil
                and sp_fixed_waiting.next_due_at == fixed_clock + 300000
                and sp_fixed_waiting.last_delay_ms == nil
                and sp_fixed_waiting.last_delay_source == nil,
            ("due=%s want_due=%s delay=%s source=%s"):format(
                tostring(sp_fixed_waiting and sp_fixed_waiting.next_due_at),
                tostring(fixed_clock + 300000),
                tostring(sp_fixed_waiting and sp_fixed_waiting.last_delay_ms),
                tostring(sp_fixed_waiting and sp_fixed_waiting.last_delay_source)
            )
        )
        vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. sp_fixed_loop.id })
        chat:_send_message(nil)
        check(
            "stopping fixed loop",
            wait_until(function()
                return #Loop.list(session) == 0
            end)
        )
    end

    Config.options.loop.self_paced = saved_self_paced_cfg
    package.loaded["pi.notify"] = saved_notify
    History._stream_flush_ms = saved_flush_ms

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
