-- Integration tests for the timed-loop feature wiring:
-- config defaults/highlights, statusline component, Chat submit/history label,
-- `/loop` local interception, open_with_chat and the public pi.loop_* API.
-- Hermetic: fake agents/sessions and temp paths only.

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local Highlights = require("pi.ui.highlights")
local Loop = require("pi.loop")
local Marker = require("pi.loop_marker")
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
        isolate_env.check(iso)
    end)

    describe("config defaults and highlights", function()
        it("ships loop config, label, statusline slot and panel defaults", function()
            local cfg = Config.options.loop
            assert.is_table(cfg)
            assert.are.equal(600000, cfg.default_interval_ms)
            assert.are.equal(3, cfg.max_consecutive_failures)
            assert.are.equal("reuse", cfg.context)
            assert.are.equal(5, cfg.keep_rounds)
            assert.is_true(cfg.persist)
            assert.is_nil(cfg.persist_dir)
            assert.is_table(cfg.cron)
            assert.is_nil(cfg.cron.default_tz)
            assert.are.equal(0, cfg.cron.jitter_ms)
            assert.is_table(cfg.self_paced)
            assert.are.equal(60000, cfg.self_paced.min_interval_ms)
            assert.are.equal(3600000, cfg.self_paced.max_interval_ms)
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
            assert.is_truthy(text:find("↻ 2 active · 1 running · 1 waiting", 1, true))

            sl:set_loop_summary({ total = 2, waiting = 1, running = 0, paused = 1 })
            text = status_row()
            assert.is_truthy(text:find("↻ 2 active · 1 waiting · 1 paused", 1, true))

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

        it("keeps fixed outbound clean and appends the exact suffix only for self-paced loops", function()
            local calls = {}
            local orig_add = chat._history.add_user_message
            chat._history.add_user_message = function(self, msg, ts, images, queue_type, meta)
                calls[#calls + 1] = { msg = msg, meta = meta }
                return orig_add(self, msg, ts, images, queue_type, meta)
            end

            local ok = chat:submit_loop_prompt("check deploy", { loop_id = "ab12cd34", iteration = 1 })
            assert.is_true(ok)
            assert.are.equal(1, #sent)
            assert.are.equal("check deploy", sent[1].cmd.message)
            assert.are.equal("check deploy", calls[1].msg)
            assert.are.equal("ab12cd34", calls[1].meta.id)
            assert.are.equal(1, calls[1].meta.iteration)
            assert.is_false(calls[1].meta.self_paced)

            ok = chat:submit_loop_prompt("check deploy", {
                loop_id = "ab12cd34",
                iteration = 2,
                self_paced = true,
            })
            assert.is_true(ok)
            assert.are.equal(2, #sent)
            assert.are.equal("check deploy" .. Marker.INSTRUCTION_SUFFIX, sent[2].cmd.message)
            assert.is_truthy(sent[2].cmd.message:find(Marker.INSTRUCTION_MARKER, 1, true))
            assert.are.equal("check deploy", calls[2].msg)
            assert.are.equal("ab12cd34", calls[2].meta.id)
            assert.are.equal(2, calls[2].meta.iteration)
            assert.is_true(calls[2].meta.self_paced)

            wait_for(function()
                local text = buffer_text(chat._history:buf())
                return text:find("loop ab12cd34 · #2", 1, true) ~= nil
                    and text:find("pi-loop-instruction", 1, true) == nil
            end, "auto loop history message was not rendered cleanly")
            local text = buffer_text(chat._history:buf())
            assert.is_truthy(text:find("check deploy", 1, true))
            assert.is_nil(text:find("pi-loop-instruction", 1, true))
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
        local saved_manager, saved_loop, saved_form
        local captured
        local form_calls
        local fake

        before_each(function()
            sent = {}
            chat = Chat.new(TAB, "side", fake_agent(sent))
            saved_manager = package.loaded["pi.sessions.manager"]
            saved_loop = package.loaded["pi.loop"]
            saved_form = package.loaded["pi.ui.loop_form"]
            captured = {}
            form_calls = {}
            fake = fake_session()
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
            package.loaded["pi.ui.loop_form"] = {
                open = function(opts)
                    form_calls[#form_calls + 1] = opts
                    return true
                end,
            }
        end)

        after_each(function()
            package.loaded["pi.sessions.manager"] = saved_manager
            package.loaded["pi.loop"] = saved_loop
            package.loaded["pi.ui.loop_form"] = saved_form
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
            assert.are.equal(0, #form_calls)
        end)

        it("bare /loop opens the Loop Builder form instead of submitting", function()
            vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "/loop" })
            chat:_send_message(nil)
            pump()
            assert.are.equal("", chat._prompt:text())
            assert.are.equal(0, #sent)
            assert.are.equal(0, #captured)
            assert.are.equal(1, #form_calls)
            assert.are.equal(fake, form_calls[1].session)
        end)

        it("still sends a prompt that merely starts with /loopx", function()
            vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "/loopx check" })
            chat:_send_message(nil)
            pump()
            assert.are.equal(1, #sent)
            assert.are.equal("prompt", sent[1].cmd.type)
            assert.are.equal("/loopx check", sent[1].cmd.message)
            assert.are.equal(0, #captured)
            assert.are.equal(0, #form_calls)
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
            local saved_form = package.loaded["pi.ui.loop_form"]
            local toggles = 0
            local calls = {}
            local form_calls = {}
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
            package.loaded["pi.ui.loop_form"] = {
                open = function(opts)
                    form_calls[#form_calls + 1] = opts
                    return true
                end,
            }
            require("pi.commands").setup()
            vim.cmd("PiLoop")
            assert.are.equal(1, toggles)
            assert.are.equal(0, #calls)
            assert.are.equal(0, #form_calls)
            vim.cmd("PiLoop start")
            assert.are.equal(1, toggles, ":PiLoop start must not toggle the panel")
            assert.are.equal(1, #calls)
            assert.are.equal(current_session, calls[1].session)
            assert.are.equal("start", calls[1].args)
            vim.cmd("PiLoop start 5m")
            assert.are.equal(2, #calls)
            assert.are.equal("start 5m", calls[2].args)
            vim.cmd("PiLoop form")
            assert.are.equal(1, toggles, ":PiLoop form must not toggle the panel")
            assert.are.equal(2, #calls, ":PiLoop form must not call run_command")
            assert.are.equal(1, #form_calls)
            assert.are.equal(current_session, form_calls[1].session)
            package.loaded["pi.ui.loops"] = saved_loops
            package.loaded["pi.loop"] = saved_loop
            package.loaded["pi.ui.loop_form"] = saved_form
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

    describe("self-paced pace=auto integration (#145)", function()
        local notify_log
        local saved_notify
        local saved_manager
        local saved_persist
        local current_session

        local function last_error()
            for i = #notify_log, 1, -1 do
                if notify_log[i].kind == "error" then
                    return notify_log[i].message
                end
            end
            return nil
        end

        before_each(function()
            notify_log = {}
            saved_notify = package.loaded["pi.notify"]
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
            saved_manager = package.loaded["pi.sessions.manager"]
            current_session = fake_session()
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return current_session
                end,
                get_for_tab = function()
                    return current_session
                end,
            }
            saved_persist = Config.options.loop.persist
            Config.options.loop.persist = false
        end)

        after_each(function()
            package.loaded["pi.notify"] = saved_notify
            package.loaded["pi.sessions.manager"] = saved_manager
            Config.options.loop.persist = saved_persist
        end)

        it("parses pace=auto through /loop, :PiLoop start and pi.loop_start", function()
            local session = fake_session()
            assert.is_true(Loop.handle_slash(session, "/loop 5m pace=auto check deploy"))
            local slash_loop = Loop.list(session)[1]
            assert.is_not_nil(slash_loop)
            assert.are.equal("check deploy", slash_loop.prompt)
            assert.are.equal("auto", slash_loop.pace)
            assert.is_true(slash_loop.self_paced)
            assert.are.equal(300000, slash_loop.interval_ms)
            local slash_status = assert(Loop.status(session, slash_loop.id))
            assert.are.equal("auto", slash_status.pace)
            assert.is_true(slash_status.self_paced)
            assert.are.equal(1, session.submits)
            assert.are.equal("check deploy", session.last_submit.text)
            assert.is_true(session.last_submit.meta.self_paced)
            assert.are.equal(slash_loop.id, session.last_submit.meta.loop_id)
            assert.are.equal(1, session.last_submit.meta.iteration)
            Loop.stop(session, slash_loop.id)

            current_session = fake_session()
            require("pi.commands").setup()
            vim.cmd("PiLoop start pace=auto 5m cmd auto check")
            local cmd_loop = Loop.list(current_session)[1]
            assert.is_not_nil(cmd_loop)
            assert.are.equal("cmd auto check", cmd_loop.prompt)
            assert.are.equal("auto", cmd_loop.pace)
            assert.is_true(cmd_loop.self_paced)
            assert.are.equal(1, current_session.submits)
            assert.is_true(current_session.last_submit.meta.self_paced)
            Loop.stop(current_session, cmd_loop.id)

            local Pi = require("pi")
            current_session = fake_session()
            local auto_id, auto_err = Pi.loop_start({ prompt = "api auto", interval = "5m", pace = "auto" })
            assert.is_nil(auto_err)
            assert.is_not_nil(auto_id)
            local auto = assert(Pi.loop_status(auto_id))
            assert.are.equal("auto", auto.pace)
            assert.is_true(auto.self_paced)
            assert.are.equal(1, current_session.submits)
            assert.is_true(current_session.last_submit.meta.self_paced)
            assert.are.equal("api auto", current_session.last_submit.text)

            current_session = fake_session()
            local fixed_id, fixed_err = Pi.loop_start({ prompt = "api fixed", interval = "5m" })
            assert.is_nil(fixed_err)
            assert.is_not_nil(fixed_id)
            local fixed = assert(Pi.loop_status(fixed_id))
            assert.are.equal("fixed", fixed.pace)
            assert.is_false(fixed.self_paced)
            assert.is_nil(fixed.last_delay_ms)
            assert.is_nil(fixed.last_delay_source)
            assert.are.equal(1, current_session.submits)
            assert.is_false(current_session.last_submit.meta.self_paced)
            assert.are.equal("api fixed", current_session.last_submit.text)
        end)

        it("rejects pace conflicts and invalid pace values", function()
            local slash_session = fake_session()
            assert.is_true(Loop.handle_slash(slash_session, "/loop 5m pace=other check"))
            assert.are.equal(0, #Loop.list(slash_session))
            local msg = last_error()
            assert.is_not_nil(msg)
            assert.is_truthy(msg:find("pace must be auto or fixed", 1, true))
            assert.are.equal(0, slash_session.submits)

            local conflict_cases = {
                '/loop pace=auto cron="0 9 * * *" check',
                "/loop pace=auto at=09:00 check",
            }
            for _, text in ipairs(conflict_cases) do
                notify_log = {}
                local session = fake_session()
                assert.is_true(Loop.handle_slash(session, text))
                assert.are.equal(0, #Loop.list(session), text)
                msg = last_error()
                assert.is_not_nil(msg, text)
                assert.is_truthy(msg:find("pace=auto cannot be combined", 1, true), text)
                assert.are.equal(0, session.submits, text)
            end

            local Pi = require("pi")
            current_session = fake_session()
            local id, err = Pi.loop_start({ prompt = "x", pace = "other" })
            assert.is_nil(id)
            assert.are.equal("pace must be auto or fixed", err)
            id, err = Pi.loop_start({ prompt = "x", pace = "", interval = "5m" })
            assert.is_nil(id)
            assert.are.equal("pace must be auto or fixed", err)
            id, err = Pi.loop_start({ prompt = "x", pace = "auto", cron = "0 9 * * *" })
            assert.is_nil(id)
            assert.are.equal("pace=auto cannot be combined with cron or at", err)
            id, err = Pi.loop_start({ prompt = "x", pace = "auto", at = "09:00" })
            assert.is_nil(id)
            assert.are.equal("pace=auto cannot be combined with cron or at", err)
            assert.are.equal(0, #Loop.list(current_session))
            assert.are.equal(0, current_session.submits)

            notify_log = {}
            current_session = fake_session()
            require("pi.commands").setup()
            vim.cmd("PiLoop start pace=invalid 5m nope")
            assert.are.equal(0, #Loop.list(current_session))
            msg = last_error()
            assert.is_not_nil(msg)
            assert.is_truthy(msg:find("pace must be auto or fixed", 1, true))
            assert.are.equal(0, current_session.submits)
        end)
    end)

    describe("cron, at and tz integration", function()
        local wall
        local clock
        local notify_log
        local saved_cron_cfg
        local saved_persist
        local saved_notify
        local saved_manager
        local current_session
        local utc_provider
        local shanghai_provider

        local function days_from_civil(year, month, day)
            local y = year
            if month <= 2 then
                y = y - 1
            end
            local era = math.floor(y / 400)
            local yoe = y - era * 400
            local mp = month > 2 and month - 3 or month + 9
            local doy = math.floor((153 * mp + 2) / 5) + day - 1
            local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
            return era * 146097 + doe - 719468
        end

        local function utc_epoch(year, month, day, hour, min, sec)
            return days_from_civil(year, month, day) * 86400 + hour * 3600 + (min or 0) * 60 + (sec or 0)
        end

        local function fixed_provider(offset)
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

        local function install_provider()
            Loop._set_tz_provider(function(zone)
                if zone == nil or zone == "local" or zone == "UTC" then
                    return utc_provider
                end
                if zone == "Asia/Shanghai" then
                    return shanghai_provider
                end
                return nil, "unknown zone " .. tostring(zone)
            end)
        end

        local function clear_notifications()
            notify_log = {}
        end

        local function has_notification(fragment, kind)
            for _, entry in ipairs(notify_log) do
                if (kind == nil or entry.kind == kind) and entry.message:find(fragment, 1, true) then
                    return true
                end
            end
            return false
        end

        local function last_error()
            for i = #notify_log, 1, -1 do
                if notify_log[i].kind == "error" then
                    return notify_log[i].message
                end
            end
            return nil
        end

        before_each(function()
            wall = utc_epoch(2023, 11, 14, 22, 13, 0) * 1000
            clock = 1000000
            notify_log = {}
            saved_notify = package.loaded["pi.notify"]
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
            saved_manager = package.loaded["pi.sessions.manager"]
            current_session = fake_session()
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return current_session
                end,
                get_for_tab = function()
                    return current_session
                end,
            }
            saved_cron_cfg = vim.deepcopy(Config.options.loop.cron)
            saved_persist = Config.options.loop.persist
            Config.options.loop.cron = { default_tz = nil, jitter_ms = 0 }
            Config.options.loop.persist = false
            utc_provider = fixed_provider(0)
            shanghai_provider = fixed_provider(8 * 3600)
            install_provider()
            Loop._set_clock(function()
                return clock
            end)
            Loop._set_wall_clock(function()
                return wall
            end)
        end)

        after_each(function()
            package.loaded["pi.notify"] = saved_notify
            package.loaded["pi.sessions.manager"] = saved_manager
            Config.options.loop.cron = saved_cron_cfg
            Config.options.loop.persist = saved_persist
            Loop._set_tz_provider(nil)
            Loop._set_wall_clock(nil)
            Loop._set_clock(nil)
        end)

        it("starts /loop cron with a quoted expression and tz without immediate submit", function()
            assert.is_true(Loop.handle_slash(current_session, '/loop cron="0 9 * * 1-5" tz=Asia/Shanghai check deploy'))
            local loops = Loop.list(current_session)
            assert.are.equal(1, #loops)
            local loop = loops[1]
            assert.are.equal("0 9 * * 1,2,3,4,5", loop.cron)
            assert.are.equal("Asia/Shanghai", loop.tz)
            assert.are.equal("check deploy", loop.prompt)
            assert.are.equal("literal", loop.prompt_source)
            assert.are.equal("waiting", loop.state)
            assert.is_nil(loop.interval_ms)
            local expected = utc_epoch(2023, 11, 15, 1, 0, 0) * 1000
            assert.are.equal(expected, loop.next_wall_ms)
            assert.are.equal(clock + (expected - wall), loop.next_due_at)
            assert.are.equal(0, current_session.submits)
            assert.is_true(has_notification("Loop " .. loop.id .. " started", "info"))
            local snap = assert(Loop.status(current_session, loop.id))
            assert.are.equal("0 9 * * 1,2,3,4,5", snap.cron)
            assert.are.equal("Asia/Shanghai", snap.tz)
            assert.are.equal(expected, snap.next_wall_ms)
            assert.is_nil(snap.interval_ms)
        end)

        it("starts /loop at=HH:MM with tz and keeps the literal prompt", function()
            assert.is_true(Loop.handle_slash(current_session, "/loop at=09:00 tz=UTC run daily check"))
            local loop = Loop.list(current_session)[1]
            assert.is_not_nil(loop)
            assert.are.equal("0 9 * * *", loop.cron)
            assert.are.equal("UTC", loop.tz)
            assert.are.equal("run daily check", loop.prompt)
            assert.is_nil(loop.interval_ms)
            local expected = utc_epoch(2023, 11, 15, 9, 0, 0) * 1000
            assert.are.equal(expected, loop.next_wall_ms)
            assert.are.equal(clock + (expected - wall), loop.next_due_at)
            assert.are.equal(0, current_session.submits)
            local listed = Loop.list(current_session)
            assert.are.equal("0 9 * * *", listed[1].cron)
            assert.are.equal("UTC", listed[1].tz)
            assert.are.equal(expected, listed[1].next_wall_ms)
            assert.is_nil(listed[1].interval_ms)
        end)

        it("forwards cron/at/tz through :PiLoop start", function()
            require("pi.commands").setup()
            vim.cmd('PiLoop start cron="0 9 * * *" tz=UTC cmd cron check')
            local first = Loop.list(current_session)[1]
            assert.is_not_nil(first)
            assert.are.equal("0 9 * * *", first.cron)
            assert.are.equal("UTC", first.tz)
            assert.are.equal("cmd cron check", first.prompt)
            assert.are.equal(0, current_session.submits)
            Loop.stop(current_session, first.id)

            vim.cmd("PiLoop start at=09:00 tz=Asia/Shanghai cmd at check")
            local second = Loop.list(current_session)[1]
            assert.is_not_nil(second)
            assert.are.equal("0 9 * * *", second.cron)
            assert.are.equal("Asia/Shanghai", second.tz)
            assert.are.equal("cmd at check", second.prompt)
            assert.are.equal(0, current_session.submits)
            local expected = utc_epoch(2023, 11, 15, 1, 0, 0) * 1000
            assert.are.equal(expected, second.next_wall_ms)
        end)

        it("returns cron/at snapshot fields from pi.loop_start/status/list without interval_ms", function()
            local Pi = require("pi")
            local id, err = Pi.loop_start({ prompt = "api cron", cron = "0 9 * * *", tz = "UTC" })
            assert.is_nil(err)
            assert.is_not_nil(id)
            local expected = utc_epoch(2023, 11, 15, 9, 0, 0) * 1000
            local status = Pi.loop_status(id)
            assert.are.equal(id, status.id)
            assert.are.equal("0 9 * * *", status.cron)
            assert.are.equal("UTC", status.tz)
            assert.are.equal(expected, status.next_wall_ms)
            assert.are.equal(clock + (expected - wall), status.next_due_at)
            assert.is_nil(status.interval_ms)
            local listed = Pi.loop_list()
            assert.are.equal(1, #listed)
            assert.are.equal(id, listed[1].id)
            assert.are.equal("0 9 * * *", listed[1].cron)
            assert.are.equal(expected, listed[1].next_wall_ms)
            assert.is_nil(listed[1].interval_ms)
            assert.are.equal(0, current_session.submits)

            local at_id, at_err = Pi.loop_start({ prompt = "api at", at = "09:05", tz = "Asia/Shanghai" })
            assert.is_nil(at_err)
            assert.is_not_nil(at_id)
            local at_status = Pi.loop_status(at_id)
            assert.are.equal("5 9 * * *", at_status.cron)
            assert.are.equal("Asia/Shanghai", at_status.tz)
            assert.are.equal(utc_epoch(2023, 11, 15, 1, 5, 0) * 1000, at_status.next_wall_ms)
            assert.is_nil(at_status.interval_ms)
            assert.are.equal(0, current_session.submits)
        end)

        it("uses config loop.cron.default_tz when tz is omitted", function()
            Config.options.loop.cron.default_tz = "Asia/Shanghai"
            local Pi = require("pi")
            local id, err = Pi.loop_start({ prompt = "default tz", cron = "0 9 * * *" })
            assert.is_nil(err)
            assert.is_not_nil(id)
            local snap = Pi.loop_status(id)
            assert.are.equal("Asia/Shanghai", snap.tz)
            assert.are.equal(utc_epoch(2023, 11, 15, 1, 0, 0) * 1000, snap.next_wall_ms)
            assert.are.equal(0, current_session.submits)

            local slash_id = nil
            assert.is_true(Loop.handle_slash(current_session, '/loop cron="0 9 * * *" slash default tz'))
            for _, loop in ipairs(Loop.list(current_session)) do
                if loop.prompt == "slash default tz" then
                    slash_id = loop.id
                    assert.are.equal("Asia/Shanghai", loop.tz)
                    assert.are.equal(utc_epoch(2023, 11, 15, 1, 0, 0) * 1000, loop.next_wall_ms)
                end
            end
            assert.is_not_nil(slash_id)

            local explicit_id, explicit_err = Pi.loop_start({ prompt = "explicit tz", cron = "0 9 * * *", tz = "UTC" })
            assert.is_nil(explicit_err)
            assert.are.equal("UTC", Pi.loop_status(explicit_id).tz)

            local local_id, local_err = Pi.loop_start({ prompt = "local tz", cron = "0 9 * * *", tz = "local" })
            assert.is_nil(local_err)
            local local_snap = Pi.loop_status(local_id)
            assert.is_nil(local_snap.tz)
            assert.are.equal(utc_epoch(2023, 11, 15, 9, 0, 0) * 1000, local_snap.next_wall_ms)
        end)

        it("surfaces synchronous errors and notifications for invalid schedules", function()
            local Pi = require("pi")

            clear_notifications()
            assert.is_true(Loop.handle_slash(current_session, '/loop cron="bad" check'))
            assert.are.equal(0, #Loop.list(current_session))
            local msg = last_error()
            assert.is_not_nil(msg)
            assert.is_truthy(msg:find("invalid cron", 1, true))
            assert.are.equal(0, current_session.submits)

            clear_notifications()
            assert.is_true(Loop.handle_slash(current_session, '/loop cron="0 9 * * *" tz=Nowhere check'))
            assert.are.equal(0, #Loop.list(current_session))
            msg = last_error()
            assert.is_not_nil(msg)
            assert.is_truthy(msg:find("invalid timezone", 1, true))

            clear_notifications()
            assert.is_true(Loop.handle_slash(current_session, '/loop 5m cron="0 9 * * *" check'))
            assert.are.equal(0, #Loop.list(current_session))
            msg = last_error()
            assert.is_not_nil(msg)
            assert.is_truthy(msg:find("cannot be combined", 1, true))

            clear_notifications()
            assert.is_true(Loop.handle_slash(current_session, "/loop tz=UTC check"))
            assert.are.equal(0, #Loop.list(current_session))
            msg = last_error()
            assert.is_not_nil(msg)
            assert.is_truthy(msg:find("tz= requires cron= or at=", 1, true))

            require("pi.commands").setup()
            clear_notifications()
            vim.cmd('PiLoop start cron="bad" cmd check')
            assert.are.equal(0, #Loop.list(current_session))
            msg = last_error()
            assert.is_not_nil(msg)
            assert.is_truthy(msg:find("invalid cron", 1, true))

            local id, err = Pi.loop_start({ prompt = "x", cron = "bad" })
            assert.is_nil(id)
            assert.is_truthy(err)
            assert.is_truthy(err:find("cron", 1, true))

            id, err = Pi.loop_start({ prompt = "x", cron = "0 9 * * *", tz = "Nowhere" })
            assert.is_nil(id)
            assert.is_truthy(err)
            assert.is_truthy(err:find("invalid timezone", 1, true))

            id, err = Pi.loop_start({ prompt = "x", cron = "0 9 * * *", interval = "5m" })
            assert.is_nil(id)
            assert.are.equal("cron/at cannot be combined with an interval", err)

            id, err = Pi.loop_start({ prompt = "x", tz = "UTC" })
            assert.is_nil(id)
            assert.are.equal("tz requires cron or at", err)

            id, err = Pi.loop_start({ prompt = "x", cron = "0 9 * * *", at = "09:00" })
            assert.is_nil(id)
            assert.are.equal("cron and at cannot be combined", err)

            assert.are.equal(0, #Loop.list(current_session))
            assert.are.equal(0, current_session.submits)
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

        it("hands manager agent_settled final_text marker to real self-paced loop scheduling", function()
            package.loaded["pi.loop"] = Loop
            local clock = 3000000
            Loop._reset()
            Loop._set_clock(function()
                return clock
            end)
            local submitted = {}
            local session = make_session({
                chat = {
                    set_status = function() end,
                    on_message_end = function() end,
                    submit_loop_prompt = function(_, text, meta)
                        submitted[#submitted + 1] = { text = text, meta = meta }
                        return true
                    end,
                },
            })
            local loop = assert(Loop.start(session, { prompt = "check deploy", interval = "5m", pace = "auto" }))
            assert.are.equal(1, #submitted)
            assert.is_true(submitted[1].meta.self_paced)

            clock = clock + 4321
            Manager.handle_event(session, {
                type = "message_end",
                message = {
                    role = "assistant",
                    content = 'Done.\n<!-- pi-loop next=90s reason="waiting" -->',
                    stopReason = "stop",
                    usage = {},
                },
            })
            Manager.handle_event(session, { type = "agent_settled" })
            wait_for(function()
                local snap = Loop.status(session, loop.id)
                return snap ~= nil and snap.state == "waiting"
            end, "manager agent_settled did not schedule the self-paced loop")
            local snap = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", snap.state)
            assert.are.equal(90000, snap.last_delay_ms)
            assert.are.equal("waiting", snap.last_delay_reason)
            assert.are.equal("marker", snap.last_delay_source)
            assert.are.equal(clock, snap.last_paced_at)
            assert.are.equal(clock + 90000, snap.next_due_at)
        end)
    end)
    describe("fresh context integration (#147)", function()
        local saved_subsessions
        local saved_manager
        local saved_notify
        local current_session
        local spawn_calls
        local trim_calls
        local clear_calls
        local cancel_calls
        local notify_log
        local notices

        local function last_error()
            for i = #notify_log, 1, -1 do
                if notify_log[i].kind == "error" then
                    return notify_log[i].message
                end
            end
            return nil
        end

        local function make_context_session()
            local session = fake_session()
            session.id = "parent-integration"
            session.session_file = "/tmp/parent-integration.jsonl"
            session.cwd = "/tmp/workspace"
            session.chat.add_notice = function(_, text)
                notices[#notices + 1] = text
            end
            return session
        end

        before_each(function()
            saved_subsessions = package.loaded["pi.subsessions"]
            saved_manager = package.loaded["pi.sessions.manager"]
            saved_notify = package.loaded["pi.notify"]
            spawn_calls = {}
            trim_calls = {}
            clear_calls = {}
            cancel_calls = {}
            notify_log = {}
            notices = {}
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
            package.loaded["pi.subsessions"] = {
                spawn_round = function(session, opts, handlers)
                    local call = { session = session, opts = opts, handlers = handlers }
                    spawn_calls[#spawn_calls + 1] = call
                    call.handle = {
                        cancel = function(reason)
                            cancel_calls[#cancel_calls + 1] = { call = call, reason = reason }
                        end,
                    }
                    return call.handle
                end,
                trim_rounds = function(session, loop_id, keep)
                    trim_calls[#trim_calls + 1] = { session = session, loop_id = loop_id, keep = keep }
                end,
                clear_rounds = function(session)
                    clear_calls[#clear_calls + 1] = { session = session }
                end,
            }
            current_session = make_context_session()
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return current_session
                end,
                get_for_tab = function()
                    return current_session
                end,
            }
            Config.options.loop.persist = false
        end)

        after_each(function()
            Loop._reset()
            package.loaded["pi.subsessions"] = saved_subsessions
            package.loaded["pi.sessions.manager"] = saved_manager
            package.loaded["pi.notify"] = saved_notify
        end)

        it("forwards context through /loop and :PiLoop start", function()
            require("pi.commands").setup()
            vim.cmd("PiLoop start context=fresh 5m cmd fresh check")
            local cmd_loop = Loop.list(current_session)[1]
            assert.is_not_nil(cmd_loop)
            assert.are.equal("fresh", cmd_loop.context)
            assert.are.equal(1, #spawn_calls)
            assert.is_truthy(spawn_calls[1].opts.prompt:find("context=fresh", 1, true))
            assert.is_truthy(spawn_calls[1].opts.prompt:find("cmd fresh check", 1, true))
            assert.are.equal("loop " .. cmd_loop.id .. " #1", spawn_calls[1].opts.name)
            assert.are.equal(0, current_session.submits)
            spawn_calls[1].handlers.on_started({ id = "child-cmd", session_file = "/tmp/cmd.jsonl" })
            local cmd_snap = assert(Loop.status(current_session, cmd_loop.id))
            assert.are.equal("child-cmd", cmd_snap.round_session_id)
            assert.are.equal("running", cmd_snap.round_status)
            assert.is_truthy(notices[#notices]:find("Round #1 started", 1, true))

            current_session = make_context_session()
            vim.cmd("PiLoop start context=reuse 5m cmd reuse check")
            local reuse_loop = Loop.list(current_session)[1]
            assert.are.equal("reuse", reuse_loop.context)
            assert.are.equal(1, #spawn_calls)
            assert.are.equal(1, current_session.submits)
            assert.are.equal("running", reuse_loop.round_status)
            assert.are.equal("parent-integration", reuse_loop.round_session_id)

            current_session = make_context_session()
            assert.is_true(Loop.handle_slash(current_session, "/loop context=fresh 5m slash check"))
            local slash_loop = Loop.list(current_session)[1]
            assert.are.equal("fresh", slash_loop.context)
            assert.are.equal(2, #spawn_calls)
            assert.are.equal(0, current_session.submits)
            assert.is_truthy(spawn_calls[2].opts.prompt:find("slash check", 1, true))

            current_session = make_context_session()
            assert.is_true(Loop.handle_slash(current_session, "/loop context=bad 5m nope"))
            assert.are.equal(0, #Loop.list(current_session))
            assert.are.equal("context must be fresh or reuse", last_error())
        end)

        it("honors pi.loop_start context overrides and config fallbacks", function()
            local Pi = require("pi")
            Config.options.loop.context = "fresh"
            current_session = make_context_session()
            local reuse_id, reuse_err = Pi.loop_start({ prompt = "api reuse", interval = "5m", context = "reuse" })
            assert.is_nil(reuse_err)
            assert.is_not_nil(reuse_id)
            local reuse = assert(Pi.loop_status(reuse_id))
            assert.are.equal("reuse", reuse.context)
            assert.are.equal(0, #spawn_calls)
            assert.are.equal(1, current_session.submits)

            Config.options.loop.context = "bogus"
            current_session = make_context_session()
            local fallback_id, fallback_err = Pi.loop_start({ prompt = "api fallback", interval = "5m" })
            assert.is_nil(fallback_err)
            local fallback = assert(Pi.loop_status(fallback_id))
            assert.are.equal("reuse", fallback.context)
            assert.are.equal(0, #spawn_calls)
            assert.are.equal(1, current_session.submits)

            Config.options.loop.context = "fresh"
            current_session = make_context_session()
            local fresh_id, fresh_err = Pi.loop_start({ prompt = "api fresh", interval = "5m" })
            assert.is_nil(fresh_err)
            local fresh = assert(Pi.loop_status(fresh_id))
            assert.are.equal("fresh", fresh.context)
            assert.are.equal(1, #spawn_calls)
            assert.are.equal(0, current_session.submits)

            local bad_id, bad_err = Pi.loop_start({ prompt = "bad", context = "other" })
            assert.is_nil(bad_id)
            assert.are.equal("context must be fresh or reuse", bad_err)
        end)
    end)
end)
