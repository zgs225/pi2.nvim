-- Integration tests for the timed-loop feature wiring:
-- config defaults/highlights, statusline component, Chat submit/history label,
-- `/loop` local interception, open_with_chat and the public pi.loop_* API.
-- Hermetic: fake agents/sessions and temp paths only.

local Config = require("pi.config")
local Highlights = require("pi.ui.highlights")
local Loop = require("pi.loop")
local Loops = require("pi.ui.loops")
local Sidebar = require("pi.ui.sidebar")
local Layout = require("pi.ui.chat.layout")
local StatusLine = require("pi.ui.chat.statusline")
local Chat = require("pi.ui.chat")
local Manager = require("pi.sessions.manager")

local TAB = 2401
local ns = vim.api.nvim_create_namespace("pi-statusline")

local function pump(ms)
    vim.wait(ms or 60)
end

local function wait_for(pred, message)
    local ok = vim.wait(2000, pred, 5)
    assert.is_true(ok, message or "condition not met")
end

local function buffer_text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function teardown_chat(chat)
    pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
end

local function fake_agent(sent, send_result)
    return {
        send = function(cmd, cb)
            sent[#sent + 1] = { cmd = cmd, cb = cb }
            if send_result == false then
                return false
            end
            return true
        end,
    }
end

local function fake_session(opts)
    opts = opts or {}
    local session = {
        _detached_busy = opts.busy == true,
        rpc = {
            is_running = function()
                return opts.rpc_running ~= false
            end,
        },
        submits = 0,
        summaries = {},
    }
    session.chat = {
        is_streaming = function()
            return false
        end,
        is_compacting = function()
            return false
        end,
        is_retrying = function()
            return false
        end,
        set_loop_summary = function(_, summary)
            session.summaries[#session.summaries + 1] = summary
        end,
        submit_loop_prompt = function(_, text, meta)
            session.submits = session.submits + 1
            session.last_submit = { text = text, meta = meta }
            return true
        end,
    }
    return session
end

describe("loop integration", function()
    local saved_loop_cfg

    before_each(function()
        saved_loop_cfg = vim.deepcopy(Config.options.loop)
        Loop._reset()
    end)

    after_each(function()
        Loop._reset()
        Config.options.loop = saved_loop_cfg
    end)

    describe("config defaults and highlights", function()
        it("ships loop config, label, statusline slot and panel defaults", function()
            local cfg = Config.options.loop
            assert.is_table(cfg)
            assert.are.equal(600000, cfg.default_interval_ms)
            assert.are.equal(3, cfg.max_consecutive_failures)
            assert.is_true(cfg.persist)
            assert.is_nil(cfg.persist_dir)
            assert.are.same({
                position = "right",
                width = 0.2,
                height = 0.35,
                order = 1,
                auto_open = true,
                open_with_chat = false,
            }, cfg.panel)
            assert.are.equal("↻", Config.options.labels.loop_message)
            local left = Config.options.statusline.layout.left
            local loop_index, queue_index, compaction_index
            for i, item in ipairs(left) do
                if item == "loop" then
                    loop_index = i
                elseif item == "queue" then
                    queue_index = i
                elseif item == "compaction" then
                    compaction_index = i
                end
            end
            assert.is_not_nil(loop_index)
            assert.is_true(loop_index > queue_index)
            assert.is_true(loop_index < compaction_index)
        end)

        it("defines all frozen loop highlight groups", function()
            Highlights.setup()
            local groups = {
                "PiLoopStatus",
                "PiLoopStatusPaused",
                "PiLoopMessageLabel",
                "PiLoopsListRunning",
                "PiLoopsListWaiting",
                "PiLoopsListPaused",
                "PiLoopsListFailure",
                "PiLoopsListDotDim",
                "PiLoopsListCurrent",
                "PiLoopsListFloatTitle",
                "PiLoopsPreviewMeta",
            }
            for _, name in ipairs(groups) do
                assert.are.equal(1, vim.fn.hlexists(name), "missing highlight group " .. name)
            end
        end)
    end)

    describe("statusline loop component", function()
        local buf
        local sl
        local saved_statusline

        local function status_row()
            local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
            assert.are.equal(1, #marks, "expected one statusline extmark")
            local virt_lines = marks[1][4].virt_lines
            assert.is_table(virt_lines)
            local text = ""
            for _, chunk in ipairs(virt_lines[#virt_lines]) do
                text = text .. chunk[1]
            end
            return text
        end

        before_each(function()
            saved_statusline = Config.options.statusline
            buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_win_set_buf(0, buf)
            sl = StatusLine.new(buf, TAB, function()
                return 0
            end)
        end)

        after_each(function()
            Config.options.statusline = saved_statusline
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end)

        it("shows the summary for running, waiting/paused and all-paused loops", function()
            assert.is_nil(status_row():find("↻", 1, true))
            assert.is_nil(status_row():find("⏸", 1, true))

            sl:set_loop_summary({ total = 2, waiting = 1, running = 1, paused = 0 })
            local text = status_row()
            assert.is_truthy(text:find("↻ 2 active · running", 1, true))

            sl:set_loop_summary({ total = 2, waiting = 1, running = 0, paused = 1 })
            text = status_row()
            assert.is_truthy(text:find("↻ 2 active · 1 paused", 1, true))

            sl:set_loop_summary({ total = 2, waiting = 0, running = 0, paused = 2 })
            text = status_row()
            assert.is_truthy(text:find("⏸ 2 paused", 1, true))

            sl:set_loop_summary(nil)
            text = status_row()
            assert.is_nil(text:find("↻", 1, true))
            assert.is_nil(text:find("⏸", 1, true))
        end)

        it("uses the configured labels.loop_message glyph", function()
            local saved = Config.options.labels.loop_message
            Config.options.labels.loop_message = "L"
            sl:set_loop_summary({ total = 1, waiting = 1, running = 0, paused = 0 })
            assert.is_truthy(status_row():find("L 1 active", 1, true))
            Config.options.labels.loop_message = saved
        end)
    end)

    describe("Chat loop submission and history label", function()
        local chat
        local sent

        before_each(function()
            sent = {}
            chat = Chat.new(TAB, "side", fake_agent(sent))
            vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "keep my draft" })
        end)

        after_each(function()
            teardown_chat(chat)
        end)

        it("submits a prompt without touching the draft or attachments and tags the history message", function()
            local got
            local result = chat:submit_loop_prompt(
                "check deploy",
                { loop_id = "ab12cd34", iteration = 2 },
                function(res)
                    got = res
                end
            )
            assert.is_true(result)
            assert.are.equal(1, #sent)
            assert.are.equal("prompt", sent[1].cmd.type)
            assert.are.equal("check deploy", sent[1].cmd.message)
            assert.are.equal("keep my draft", chat._prompt:text())
            assert.are.equal(0, chat._attachments:count())

            wait_for(function()
                return buffer_text(chat._history:buf()):find("check deploy", 1, true) ~= nil
            end, "loop user message was not rendered")
            local text = buffer_text(chat._history:buf())
            assert.is_truthy(text:find("loop ab12cd34 · #2", 1, true), "missing loop tag in history")

            sent[1].cb({ success = true, data = { disposition = "started" } })
            wait_for(function()
                return got ~= nil
            end, "loop submission callback did not run")
            assert.are.equal("started", got.data.disposition)
        end)

        it("returns false when the agent cannot send", function()
            teardown_chat(chat)
            sent = {}
            chat = Chat.new(TAB, "side", fake_agent(sent, false))
            local called = false
            local ok = chat:submit_loop_prompt("check", { loop_id = "deadbeef", iteration = 1 }, function()
                called = true
            end)
            assert.is_false(ok)
            assert.is_false(called)
        end)

        it("pushes loop summary to the prompt statusline", function()
            local captured = "unset"
            chat._prompt.statusline = function()
                return {
                    set_loop_summary = function(_, summary)
                        captured = summary
                    end,
                }
            end
            local summary = { total = 1, waiting = 1, running = 0, paused = 0 }
            chat:set_loop_summary(summary)
            assert.are.same(summary, captured)
            chat:set_loop_summary(nil)
            assert.is_nil(captured)
        end)
    end)

    describe("/loop local interception", function()
        local chat
        local sent
        local saved_manager, saved_loop
        local captured

        before_each(function()
            sent = {}
            chat = Chat.new(TAB, "side", fake_agent(sent))
            saved_manager = package.loaded["pi.sessions.manager"]
            saved_loop = package.loaded["pi.loop"]
            captured = {}
            local fake = fake_session()
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return fake
                end,
                get_for_tab = function()
                    return fake
                end,
                list_all = function()
                    return {}
                end,
                list = function()
                    return {}
                end,
            }
            package.loaded["pi.loop"] = {
                handle_slash = function(session, text)
                    captured[#captured + 1] = { session = session, text = text }
                    return true
                end,
            }
        end)

        after_each(function()
            package.loaded["pi.sessions.manager"] = saved_manager
            package.loaded["pi.loop"] = saved_loop
            teardown_chat(chat)
        end)

        it("intercepts /loop locally, clears the prompt and never sends a prompt", function()
            vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "  /loop 5m check" })
            chat:_send_message(nil)
            pump()
            assert.are.equal("", chat._prompt:text())
            assert.are.equal(0, #sent)
            assert.are.equal(1, #captured)
            assert.are.equal("/loop 5m check", captured[1].text)
            assert.is_not_nil(captured[1].session)
        end)

        it("intercepts a bare /loop locally and clears the prompt", function()
            vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "/loop" })
            chat:_send_message(nil)
            pump()
            assert.are.equal("", chat._prompt:text())
            assert.are.equal(0, #sent)
            assert.are.equal(1, #captured)
            assert.are.equal("/loop", captured[1].text)
        end)

        it("still sends a prompt that merely starts with /loopx", function()
            vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "/loopx check" })
            chat:_send_message(nil)
            pump()
            assert.are.equal(1, #sent)
            assert.are.equal("prompt", sent[1].cmd.type)
            assert.are.equal("/loopx check", sent[1].cmd.message)
            assert.are.equal(0, #captured)
        end)
    end)

    describe("open_with_chat wiring", function()
        local saved_tasks, saved_todo, saved_loop

        before_each(function()
            saved_tasks = Config.options.tasks_panel.open_with_chat
            saved_todo = Config.options.todo.panel.open_with_chat
            saved_loop = Config.options.loop.panel.open_with_chat
            Config.options.tasks_panel.open_with_chat = false
            Config.options.todo.panel.open_with_chat = false
            Loops._reset()
            Sidebar._reset()
        end)

        after_each(function()
            Loops._reset()
            Sidebar._reset()
            Config.options.tasks_panel.open_with_chat = saved_tasks
            Config.options.todo.panel.open_with_chat = saved_todo
            Config.options.loop.panel.open_with_chat = saved_loop
        end)

        it("opens the Loops panel only when loop.panel.open_with_chat is enabled", function()
            Config.options.loop.panel.open_with_chat = false
            assert.is_false(Layout._open_with_chat_panels())
            assert.is_nil(Loops.win(vim.api.nvim_get_current_tabpage()))

            Config.options.loop.panel.open_with_chat = true
            assert.is_true(Layout._open_with_chat_panels())
            local win = Loops.win(vim.api.nvim_get_current_tabpage())
            assert.is_not_nil(win)
            assert.is_true(Layout._open_with_chat_panels())
            assert.are.equal(win, Loops.win(vim.api.nvim_get_current_tabpage()))
        end)
    end)

    describe("public pi.loop_* API", function()
        local Pi
        local saved_manager, saved_panel
        local current_session
        local panel_toggle_calls

        before_each(function()
            Pi = require("pi")
            saved_manager = package.loaded["pi.sessions.manager"]
            saved_panel = package.loaded["pi.ui.loops"]
            current_session = fake_session({ busy = true })
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return current_session
                end,
                get_for_tab = function()
                    return current_session
                end,
            }
            panel_toggle_calls = 0
            package.loaded["pi.ui.loops"] = {
                toggle = function()
                    panel_toggle_calls = panel_toggle_calls + 1
                end,
            }
        end)

        after_each(function()
            package.loaded["pi.sessions.manager"] = saved_manager
            package.loaded["pi.ui.loops"] = saved_panel
        end)

        it("wraps start/list/status/pause/resume/run/stop and panel toggle", function()
            local id, err = Pi.loop_start({ prompt = "check", interval = "5m" })
            assert.is_nil(err)
            assert.is_truthy(id:match("^%x%x%x%x%x%x%x%x$"))
            assert.are.equal(1, #Pi.loop_list())

            local one = Pi.loop_status(id)
            assert.are.equal(id, one.id)
            assert.are.equal("waiting", one.state)
            assert.are.equal("literal", one.prompt_source)
            local all = Pi.loop_status()
            assert.are.equal(id, all.id)

            assert.is_true(Pi.loop_pause(id))
            assert.are.equal("paused", Pi.loop_status(id).state)
            assert.is_true(Pi.loop_resume(id))
            assert.are.equal("waiting", Pi.loop_status(id).state)
            assert.is_true(Pi.loop_run(id))
            assert.is_true(Pi.loop_stop(id))
            assert.are.equal(0, #Pi.loop_list())
            assert.is_nil(Pi.loop_status())

            Pi.loops()
            assert.are.equal(1, panel_toggle_calls)
        end)

        it("starts a default-prompt loop with pi.loop_start({}) and returns snapshot fields", function()
            local LoopPrompt = require("pi.loop_prompt")
            local agent_dir = vim.fn.tempname()
            vim.fn.mkdir(agent_dir, "p")
            LoopPrompt._set_agent_dir(agent_dir)
            local id, err = Pi.loop_start({ interval = "5m" })
            LoopPrompt._reset()
            vim.fn.delete(agent_dir, "rf")
            assert.is_nil(err)
            assert.is_not_nil(id)
            local one = Pi.loop_status(id)
            assert.are.equal(LoopPrompt.BUILTIN, one.prompt)
            assert.are.equal("builtin", one.prompt_source)
            assert.is_nil(one.prompt_path)
            assert.is_nil(one.prompt_truncated)
            assert.are.equal("builtin", Pi.loop_list()[1].prompt_source)
        end)

        it("sends :PiLoop with no args to the panel toggle and :PiLoop start to run_command", function()
            local saved_loops = package.loaded["pi.ui.loops"]
            local saved_loop = package.loaded["pi.loop"]
            local toggles = 0
            local calls = {}
            package.loaded["pi.ui.loops"] = {
                toggle = function()
                    toggles = toggles + 1
                end,
            }
            package.loaded["pi.loop"] = {
                run_command = function(session, args)
                    calls[#calls + 1] = { session = session, args = args }
                    return true
                end,
            }
            require("pi.commands").setup()
            vim.cmd("PiLoop")
            assert.are.equal(1, toggles)
            assert.are.equal(0, #calls)
            vim.cmd("PiLoop start")
            assert.are.equal(1, toggles, ":PiLoop start must not toggle the panel")
            assert.are.equal(1, #calls)
            assert.are.equal(current_session, calls[1].session)
            assert.are.equal("start", calls[1].args)
            vim.cmd("PiLoop start 5m")
            assert.are.equal(2, #calls)
            assert.are.equal("start 5m", calls[2].args)
            package.loaded["pi.ui.loops"] = saved_loops
            package.loaded["pi.loop"] = saved_loop
            package.loaded["pi.sessions.manager"] = saved_manager
        end)

        it("returns explicit errors and empty list without an active session", function()
            current_session = nil
            local id, err = Pi.loop_start({ prompt = "check" })
            assert.is_nil(id)
            assert.are.equal("No active session", err)
            assert.are.same({}, Pi.loop_list())
            local status, status_err = Pi.loop_status()
            assert.is_nil(status)
            assert.are.equal("No active session", status_err)
            local ok, pause_err = Pi.loop_pause()
            assert.is_nil(ok)
            assert.are.equal("No active session", pause_err)
            local stop, stop_err = Pi.loop_stop()
            assert.is_nil(stop)
            assert.are.equal("No active session", stop_err)
        end)
    end)

    describe("manager run-in-flight probe and idle handoff", function()
        local CompactionSettings
        local saved_compaction_resolve
        local saved_sessions_ui
        local saved_terminal_status

        before_each(function()
            saved_terminal_status = package.loaded["pi.terminal_status"]
            package.loaded["pi.terminal_status"] = {
                schedule = function() end,
                on_run_start = function() end,
                on_run_settle = function() end,
            }
            saved_sessions_ui = package.loaded["pi.ui.sessions"]
            package.loaded["pi.ui.sessions"] = {
                request_refresh = function() end,
                mark_error = function() end,
            }
            CompactionSettings = require("pi.compaction.settings")
            saved_compaction_resolve = CompactionSettings.resolve
            CompactionSettings.resolve = function()
                return { reserve = 16384, keep = 20000, enabled = true, source = "settings" }
            end
        end)

        after_each(function()
            if CompactionSettings and saved_compaction_resolve then
                CompactionSettings.resolve = saved_compaction_resolve
            end
            package.loaded["pi.ui.sessions"] = saved_sessions_ui
            package.loaded["pi.terminal_status"] = saved_terminal_status
        end)

        ---@param flags table
        ---@return table
        local function fake_chat(flags)
            return {
                is_streaming = function()
                    return flags.streaming == true
                end,
                is_compacting = function()
                    return flags.compacting == true
                end,
                is_retrying = function()
                    return flags.retrying == true
                end,
            }
        end

        ---@param fields? table
        ---@return table session
        ---@return table[] submitted
        local function make_loop_session(fields)
            local submitted = {}
            local session = {
                id = "fake-loop-session",
                rpc = {
                    is_running = function()
                        return true
                    end,
                },
                chat = {
                    set_retrying = function() end,
                    set_compacting = function() end,
                    set_status = function() end,
                    active_verb = function()
                        return nil
                    end,
                    flush_compaction_queue = function() end,
                    submit_loop_prompt = function(_, text, meta)
                        submitted[#submitted + 1] = { text = text, meta = meta }
                        return true
                    end,
                },
            }
            for key, value in pairs(fields or {}) do
                session[key] = value
            end
            return session, submitted
        end

        it("classifies chat compacting, retrying and streaming as busy with the matching what", function()
            local active, what = Manager.is_run_in_flight({
                chat = fake_chat({ compacting = true, retrying = true, streaming = true }),
            })
            assert.is_true(active)
            assert.are.equal("compacting", what)

            active, what = Manager.is_run_in_flight({
                chat = fake_chat({ retrying = true, streaming = true }),
            })
            assert.is_true(active)
            assert.are.equal("retrying", what)

            active, what = Manager.is_run_in_flight({ chat = fake_chat({ streaming = true }) })
            assert.is_true(active)
            assert.are.equal("working", what)

            active, what = Manager.is_run_in_flight({ chat = fake_chat({}) })
            assert.is_false(active)
            assert.is_nil(what)
        end)

        it("falls back to detached flags when chat is nil or lacks the probe methods", function()
            local cases = {
                { field = "_detached_compacting", what = "compacting" },
                { field = "_detached_retrying", what = "retrying" },
                { field = "_detached_busy", what = "working" },
            }
            for _, case in ipairs(cases) do
                local nil_chat = { [case.field] = true }
                local active, what = Manager.is_run_in_flight(nil_chat)
                assert.is_true(active, case.field .. " with chat=nil must be busy")
                assert.are.equal(case.what, what)

                local partial_chat = { chat = {}, [case.field] = true }
                active, what = Manager.is_run_in_flight(partial_chat)
                assert.is_true(active, case.field .. " with a method-less chat must be busy")
                assert.are.equal(case.what, what)
            end

            local active, what = Manager.is_run_in_flight({
                chat = fake_chat({}),
                _detached_busy = true,
            })
            assert.is_true(active)
            assert.are.equal("working", what)
        end)

        it("reports idle when nothing is in flight", function()
            local active, what = Manager.is_run_in_flight({})
            assert.is_false(active)
            assert.is_nil(what)
            active, what = Manager.is_run_in_flight({ chat = {} })
            assert.is_false(active)
            assert.is_nil(what)
            active, what = Manager.is_run_in_flight(false)
            assert.is_false(active)
            assert.is_nil(what)
        end)

        it("starts a due loop from manager auto_retry_end without a timer tick", function()
            local clock = 1000000
            Loop._set_clock(function()
                return clock
            end)
            local session, submitted = make_loop_session({ _detached_retrying = true })
            local loop = assert(Loop.start(session, { prompt = "retry loop", interval = "1m" }))
            assert.are.equal("waiting", Loop.status(session, loop.id).state)
            assert.are.equal(0, #submitted)

            clock = clock + 60000
            Manager.handle_event(session, { type = "auto_retry_end", success = true, attempt = 1 })
            assert.is_false(session._detached_retrying)
            assert.are.equal(0, #submitted, "on_session_idle must be scheduled, not re-entrant")
            assert.is_true(
                vim.wait(1000, function()
                    return #submitted == 1
                end, 5),
                "scheduled on_session_idle did not start the due loop"
            )
            assert.are.equal("running", Loop.status(session, loop.id).state)
            assert.are.equal("retry loop", submitted[1].text)
            assert.are.equal(loop.id, submitted[1].meta.loop_id)
            assert.are.equal(1, submitted[1].meta.iteration)
        end)

        it("starts a due loop from manager compaction_end without a timer tick", function()
            local clock = 2000000
            Loop._set_clock(function()
                return clock
            end)
            local session, submitted = make_loop_session({ _detached_compacting = true })
            local loop = assert(Loop.start(session, { prompt = "compaction loop", interval = "1m" }))
            assert.are.equal("waiting", Loop.status(session, loop.id).state)
            assert.are.equal(0, #submitted)

            clock = clock + 120000
            Manager.handle_event(session, { type = "compaction_end", reason = "threshold" })
            assert.is_false(session._detached_compacting)
            assert.are.equal(0, #submitted, "on_session_idle must be scheduled, not re-entrant")
            assert.is_true(
                vim.wait(1000, function()
                    return #submitted == 1
                end, 5),
                "scheduled on_session_idle did not start the due loop"
            )
            assert.are.equal("running", Loop.status(session, loop.id).state)
            assert.are.equal("compaction loop", submitted[1].text)
            assert.are.equal(loop.id, submitted[1].meta.loop_id)
            assert.are.equal(1, submitted[1].meta.iteration)
        end)
    end)

    describe("manager assistant text capture and loop settle handoff", function()
        local saved_sessions_ui
        local saved_terminal_status
        local saved_loop
        local settled

        before_each(function()
            saved_sessions_ui = package.loaded["pi.ui.sessions"]
            saved_terminal_status = package.loaded["pi.terminal_status"]
            saved_loop = package.loaded["pi.loop"]
            settled = nil
            package.loaded["pi.ui.sessions"] = {
                request_refresh = function() end,
                on_agent_start = function() end,
                on_agent_end = function() end,
                on_message_end = function() end,
                mark_error = function() end,
            }
            package.loaded["pi.terminal_status"] = {
                schedule = function() end,
                on_run_start = function() end,
                on_run_settle = function() end,
            }
        end)

        after_each(function()
            package.loaded["pi.ui.sessions"] = saved_sessions_ui
            package.loaded["pi.terminal_status"] = saved_terminal_status
            package.loaded["pi.loop"] = saved_loop
        end)

        ---@param fields? table
        ---@return table
        local function make_session(fields)
            local session = {
                id = "loop-text-session",
                rpc = {
                    is_running = function()
                        return true
                    end,
                },
            }
            for key, value in pairs(fields or {}) do
                session[key] = value
            end
            return session
        end

        it("captures visible assistant text from string and block content", function()
            local session = make_session()
            Manager.handle_event(session, {
                type = "message_end",
                message = {
                    role = "assistant",
                    content = "deploy finished",
                    stopReason = "stop",
                    usage = {},
                },
            })
            assert.are.equal("deploy finished", session._last_assistant_text)

            Manager.handle_event(session, {
                type = "message_end",
                message = {
                    role = "assistant",
                    stopReason = "stop",
                    usage = {},
                    content = {
                        { type = "thinking", thinking = "hidden reasoning" },
                        { type = "text", text = "first" },
                        { type = "toolCall", name = "bash", arguments = { command = "false" } },
                        { type = "text", text = "second" },
                    },
                },
            })
            assert.are.equal("first\nsecond", session._last_assistant_text)
        end)

        it("resets captured text on agent_start and clears empty assistant turns", function()
            local session = make_session({ _last_assistant_text = "older" })
            Manager.handle_event(session, {
                type = "message_end",
                message = {
                    role = "assistant",
                    content = { { type = "thinking", thinking = "only thought" } },
                    stopReason = "stop",
                    usage = {},
                },
            })
            assert.are.equal("", session._last_assistant_text, "no visible text must clear the previous turn")

            session._last_assistant_text = "keep"
            Manager.handle_event(session, {
                type = "message_end",
                message = { role = "user", content = "user text" },
            })
            assert.are.equal("keep", session._last_assistant_text, "non-assistant message_end must not touch it")

            Manager.handle_event(session, { type = "agent_start" })
            assert.is_nil(session._last_assistant_text)
        end)

        it("passes final_text to the loop on agent_settled with the existing settle flags", function()
            package.loaded["pi.loop"] = {
                on_session_settled = function(session, info)
                    settled = { session = session, info = info }
                end,
            }
            local session = make_session()
            Manager.handle_event(session, {
                type = "message_end",
                message = {
                    role = "assistant",
                    content = "ALL_DONE",
                    stopReason = "stop",
                    usage = {},
                },
            })
            Manager.handle_event(session, { type = "agent_settled" })
            wait_for(function()
                return settled ~= nil
            end, "loop on_session_settled was not called")
            assert.are.equal(session, settled.session)
            assert.are.equal("ALL_DONE", settled.info.final_text)
            assert.is_false(settled.info.aborted)
            assert.is_false(settled.info.error)
            assert.is_nil(settled.info.error_message)
        end)

        it("keeps error settle fields while forwarding final_text", function()
            package.loaded["pi.loop"] = {
                on_session_settled = function(session, info)
                    settled = { session = session, info = info }
                end,
            }
            local session = make_session()
            Manager.handle_event(session, {
                type = "message_end",
                message = {
                    role = "assistant",
                    content = { { type = "text", text = "partial output" } },
                    stopReason = "error",
                    errorMessage = "provider exploded",
                    usage = {},
                },
            })
            Manager.handle_event(session, { type = "agent_settled" })
            wait_for(function()
                return settled ~= nil
            end, "loop on_session_settled was not called")
            assert.are.equal("partial output", settled.info.final_text)
            assert.is_true(settled.info.error)
            assert.are.equal("provider exploded", settled.info.error_message)
            assert.is_false(settled.info.aborted)
        end)
    end)
end)
