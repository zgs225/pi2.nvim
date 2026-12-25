-- Integration tests for the session-goal feature wiring:
-- config defaults/highlights, :PiGoal/pi.goal_* API, manager entry/message
-- routing, replay, Chat interception, statusline, startup budget and loop
-- deferral.
--
-- Hermetic: isolate_env redirects the agent dir to a temp root, the goal
-- runtime file is redirected to a temp path, and RPC/sessions are fakes.

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local Goal = require("pi.goal")
local Highlights = require("pi.ui.highlights")
local Compat = require("pi.compat")
local Cli = require("pi.cli")
local StatusLine = require("pi.ui.chat.statusline")
local Chat = require("pi.ui.chat")
local Manager = require("pi.sessions.manager")
local Layout = require("pi.ui.chat.layout")

local TAB = 2401
local ns = vim.api.nvim_create_namespace("pi-statusline")

local function pump(ms)
    vim.wait(ms or 60)
end

local function wait_for(pred, message)
    local ok = vim.wait(3000, pred, 5)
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

local function fake_agent(sent)
    return {
        send = function(cmd, cb)
            sent[#sent + 1] = { cmd = cmd, cb = cb }
            return true
        end,
    }
end

local function make_goal(overrides)
    local goal = {
        v = 1,
        id = "goal0001",
        objective = "make the test suite pass",
        done_when = "exit 0",
        verify = "",
        max_turns = 100,
        turns_used = 3,
        no_progress_streak = 0,
        evaluator_failures = 0,
        status = "active",
        created_at = 1000,
        updated_at = 2000,
        history = {},
        evaluator_usage = { input_tokens = 10, output_tokens = 20, cost = 0.001 },
    }
    if overrides then
        for k, v in pairs(overrides) do
            goal[k] = v
        end
    end
    if goal.status ~= "paused" then
        goal.paused_reason = nil
    end
    return goal
end

local function goal_entry(goal, seq)
    return {
        type = "custom",
        customType = "pi2_goal_state",
        data = { v = 1, seq = seq or 1, goal = goal },
    }
end

local function fake_manager_session(id)
    local s = {
        id = id or "goal-mgr-session",
        summaries = {},
        summary_calls = {},
        notes = {},
    }
    s.chat = {
        set_goal_summary = function(self, summary)
            s.summary_calls[#s.summary_calls + 1] = { summary = summary }
            s.last_summary = summary
            if summary ~= nil then
                s.summaries[#s.summaries + 1] = summary
            end
        end,
        append_system_note = function(self, chunks, opts)
            s.notes[#s.notes + 1] = chunks
            s.note_opts = s.note_opts or {}
            s.note_opts[#s.note_opts + 1] = opts
        end,
    }
    return s
end

describe("goal integration", function()
    local goal_dir

    before_each(function()
        -- A failed nested test must not leave a stubbed pi.goal module behind
        -- for Config.setup's live publish step.
        package.loaded["pi.goal"] = Goal
        goal_dir = vim.fn.tempname()
        vim.fn.mkdir(goal_dir, "p")
        Goal._set_path(goal_dir .. "/goal-config.json")
        Config.setup({})
    end)

    after_each(function()
        package.loaded["pi.goal"] = Goal
        Goal._set_path(goal_dir .. "/goal-config.json")
        Config.setup({})
        Goal._reset()
        vim.fn.delete(goal_dir, "rf")
        isolate_env.check(iso)
    end)

    describe("config defaults and highlights", function()
        it("ships the goal config defaults, label and statusline slot order", function()
            local cfg = Config.options.goal
            assert.is_table(cfg)
            assert.is_true(cfg.enabled)
            assert.are.equal(100, cfg.default_turns)
            assert.are.equal(0, cfg.max_tokens)
            assert.are.equal(0, cfg.max_cost)
            assert.are.equal(0, cfg.max_wall_ms)
            assert.are.equal(3, cfg.no_progress_limit)
            assert.are.equal("low", cfg.evaluator.thinking_level)
            assert.is_nil(cfg.evaluator.model)
            assert.are.equal(20000, cfg.evaluator_max_chars)
            assert.are.equal(120000, cfg.evaluator_timeout_ms)
            assert.are.equal(120000, cfg.verify_timeout_ms)
            assert.are.equal(8192, cfg.verify_max_output_bytes)
            -- The three spend budgets ship unlimited (0) and reach the extension
            -- through the published runtime file like every other goal option.
            local published = assert(Goal.published())
            assert.are.equal(0, published.max_tokens)
            assert.are.equal(0, published.max_cost)
            assert.are.equal(0, published.max_wall_ms)
            assert.are.same({
                position = "right",
                width = 0.2,
                height = 0.4,
                order = 2,
                auto_open = true,
                open_with_chat = false,
            }, cfg.panel)
            assert.are.equal("◎", Config.options.labels.goal_message)

            local left = Config.options.statusline.layout.left
            local positions = {}
            for i, item in ipairs(left) do
                positions[item] = i
            end
            assert.is_not_nil(positions.queue)
            assert.is_not_nil(positions.goal)
            assert.is_not_nil(positions.loop)
            assert.is_not_nil(positions.compaction)
            assert.is_true(positions.queue < positions.goal)
            assert.is_true(positions.goal < positions.loop)
            assert.is_true(positions.loop < positions.compaction)
        end)

        it("defines every frozen goal highlight group and the compat floor", function()
            Highlights.setup()
            local groups = {
                "PiGoalStatus",
                "PiGoalStatusPaused",
                "PiGoalMessageLabel",
                "PiGoalAchieved",
                "PiGoalBlocked",
                "PiGoalSection",
            }
            for _, name in ipairs(groups) do
                assert.are.equal(1, vim.fn.hlexists(name), "missing highlight group " .. name)
            end
            assert.are.equal("1.10.0", Compat.goal_min_supported)
            local path = Cli.goal_extension_path()
            assert.is_truthy(path:match("extensions/goal%.ts$"))
            assert.are.equal(1, vim.fn.filereadable(path))
        end)

        it("opens the Goal panel with the chat only when goal.panel.open_with_chat is enabled", function()
            local saved_ui = package.loaded["pi.ui.goal"]
            local opened = 0
            package.loaded["pi.ui.goal"] = {
                open = function()
                    opened = opened + 1
                end,
            }
            local saved_tasks = Config.options.tasks_panel.open_with_chat
            local saved_todo = Config.options.todo.panel.open_with_chat
            local saved_loop = Config.options.loop.panel.open_with_chat
            Config.options.tasks_panel.open_with_chat = false
            Config.options.todo.panel.open_with_chat = false
            Config.options.loop.panel.open_with_chat = false
            Config.options.goal.panel.open_with_chat = false
            local ok, err = pcall(function()
                assert.is_false(Layout._open_with_chat_panels())
                assert.are.equal(0, opened)

                Config.options.goal.panel.open_with_chat = true
                assert.is_true(Layout._open_with_chat_panels())
                assert.are.equal(1, opened)
            end)
            Config.options.tasks_panel.open_with_chat = saved_tasks
            Config.options.todo.panel.open_with_chat = saved_todo
            Config.options.loop.panel.open_with_chat = saved_loop
            package.loaded["pi.ui.goal"] = saved_ui
            assert.is_true(ok, tostring(err))
        end)
    end)

    describe(":PiGoal command and public API", function()
        local saved_manager
        local saved_goal_mod
        local saved_ui_goal
        local saved_notify

        before_each(function()
            saved_manager = package.loaded["pi.sessions.manager"]
            saved_goal_mod = package.loaded["pi.goal"]
            saved_ui_goal = package.loaded["pi.ui.goal"]
            saved_notify = package.loaded["pi.notify"]
        end)

        after_each(function()
            package.loaded["pi.sessions.manager"] = saved_manager
            package.loaded["pi.goal"] = saved_goal_mod
            package.loaded["pi.ui.goal"] = saved_ui_goal
            package.loaded["pi.notify"] = saved_notify
        end)

        it("registers :PiGoal, toggles the panel with no args, and forwards args to run_command", function()
            local toggles = 0
            local calls = {}
            local fake = { id = "cmd-session" }
            package.loaded["pi.ui.goal"] = {
                toggle = function()
                    toggles = toggles + 1
                end,
            }
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return fake
                end,
            }
            package.loaded["pi.goal"] = {
                run_command = function(session, args)
                    calls[#calls + 1] = { session = session, args = args }
                    return true
                end,
            }
            require("pi.commands").setup()
            local commands = vim.api.nvim_get_commands({})
            assert.is_not_nil(commands.PiGoal)
            assert.are.equal("*", commands.PiGoal.nargs)

            vim.cmd("PiGoal")
            assert.are.equal(1, toggles)
            assert.are.equal(0, #calls)

            vim.cmd("PiGoal status")
            assert.are.equal(1, toggles)
            assert.are.equal(1, #calls)
            assert.are.equal(fake, calls[1].session)
            assert.are.equal("status", calls[1].args)
        end)

        it("warns when :PiGoal gets args without an active session", function()
            local warnings = {}
            package.loaded["pi.notify"] = {
                warn = function(msg)
                    warnings[#warnings + 1] = msg
                end,
                error = function() end,
                info = function() end,
            }
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return nil
                end,
            }
            require("pi.commands").setup()
            vim.cmd("PiGoal status")
            assert.are.equal(1, #warnings)
            assert.are.equal("No active session", warnings[1])
        end)

        it("exports pi.goal_* with nil guards and forwards to the current session", function()
            local Pi = require("pi")
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return nil
                end,
            }
            assert.is_false(Pi.goal_start("objective"))
            assert.is_nil(Pi.goal_status())
            assert.is_false(Pi.goal_pause())
            assert.is_false(Pi.goal_resume())
            assert.is_false(Pi.goal_clear())
            assert.is_false(Pi.goal_edit())

            local session = { id = "api-session" }
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return session
                end,
            }
            local calls = {}
            package.loaded["pi.goal"] = {
                start = function(opts)
                    calls[#calls + 1] = { name = "start", opts = opts }
                    return true
                end,
                status = function()
                    return { id = "goal-api" }
                end,
                pause = function()
                    calls[#calls + 1] = { name = "pause" }
                    return true
                end,
                resume = function()
                    calls[#calls + 1] = { name = "resume" }
                    return true
                end,
                clear = function()
                    calls[#calls + 1] = { name = "clear" }
                    return true
                end,
                edit = function()
                    calls[#calls + 1] = { name = "edit" }
                    return true
                end,
            }
            assert.is_true(Pi.goal_start("objective"))
            assert.are.same({ objective = "objective" }, calls[1].opts)
            assert.is_true(Pi.goal_start({ objective = "table", turns = 0 }))
            assert.are.same({ objective = "table", turns = 0 }, calls[2].opts)
            assert.are.same({ id = "goal-api" }, Pi.goal_status())
            assert.is_true(Pi.goal_pause())
            assert.is_true(Pi.goal_resume())
            assert.is_true(Pi.goal_clear())
            assert.is_true(Pi.goal_edit())
            assert.are.same("edit", calls[#calls].name)

            local toggles = 0
            package.loaded["pi.ui.goal"] = {
                toggle = function()
                    toggles = toggles + 1
                end,
            }
            Pi.goals()
            assert.are.equal(1, toggles)

            package.loaded["pi.goal"] = {
                start = function()
                    error("boom")
                end,
                status = function()
                    error("boom")
                end,
                pause = function()
                    error("boom")
                end,
            }
            assert.is_false(Pi.goal_start("x"))
            assert.is_nil(Pi.goal_status())
            assert.is_false(Pi.goal_pause())
        end)
    end)

    describe("manager routing and replay", function()
        local saved_ui_goal
        local saved_loop
        local saved_sessions_ui
        local saved_terminal
        local saved_todo
        local saved_commands_fetch
        local saved_rpc_send

        before_each(function()
            saved_ui_goal = package.loaded["pi.ui.goal"]
            saved_loop = package.loaded["pi.loop"]
            saved_sessions_ui = package.loaded["pi.ui.sessions"]
            saved_terminal = package.loaded["pi.terminal_status"]
            saved_todo = package.loaded["pi.todo"]
            package.loaded["pi.ui.sessions"] = {
                request_refresh = function() end,
                invalidate = function() end,
                clear_flags = function() end,
            }
            package.loaded["pi.terminal_status"] = {
                schedule = function() end,
                on_run_start = function() end,
                on_run_settle = function() end,
            }
            package.loaded["pi.todo"] = {
                on_session_closed = function() end,
                on_conversation_replaced = function() end,
            }
        end)

        after_each(function()
            package.loaded["pi.ui.goal"] = saved_ui_goal
            package.loaded["pi.loop"] = saved_loop
            package.loaded["pi.ui.sessions"] = saved_sessions_ui
            package.loaded["pi.terminal_status"] = saved_terminal
            package.loaded["pi.todo"] = saved_todo
            if saved_commands_fetch ~= nil then
                require("pi.cache.commands").fetch = saved_commands_fetch
            end
            if saved_rpc_send ~= nil then
                require("pi.rpc").send = saved_rpc_send
            end
        end)

        it("routes pi2_goal_state entries through on_entry to the mirror, summary and UI", function()
            local ui_states = {}
            local loop_hooks = {}
            package.loaded["pi.ui.goal"] = {
                on_state_change = function(session, goal)
                    ui_states[#ui_states + 1] = { session = session, goal = goal }
                end,
                close_for_session = function() end,
            }
            package.loaded["pi.loop"] = {
                on_goal_state_change = function(session)
                    loop_hooks[#loop_hooks + 1] = session
                end,
            }
            local session = fake_manager_session("mgr-entry")
            local goal = make_goal({ status = "active", turns_used = 2 })
            Manager.handle_event(session, { type = "entry_appended", entry = goal_entry(goal, 1) })
            wait_for(function()
                return #ui_states >= 1 and #session.summary_calls >= 1
            end, "entry_appended did not reach goal summary/UI")
            assert.are.equal("goal0001", Goal.get(session).id)
            assert.are.equal("goal0001", ui_states[1].goal.id)
            assert.are.equal(session, ui_states[1].session)
            assert.are.equal("active", session.last_summary.status)
            assert.are.equal(2, session.last_summary.turns_used)
            assert.are.equal(100, session.last_summary.max_turns)
            assert.is_true(#loop_hooks >= 1, "goal state sync should notify the loop deferral hook")

            -- Clearing via a digest entry removes the mirror and pushes nil.
            local clear = {
                type = "custom",
                customType = "pi2_goal_digest",
                data = { v = 1, seq = 2, goal = vim.NIL },
            }
            Manager.handle_event(session, { type = "entry_appended", entry = clear })
            wait_for(function()
                return Goal.get(session) == nil and session.last_summary == nil
            end, "digest null did not clear the goal")
        end)

        it("routes pi2_goal_turn message_start to on_turn_message and dedupes replays", function()
            package.loaded["pi.ui.goal"] = { on_state_change = function() end }
            package.loaded["pi.loop"] = { on_goal_state_change = function() end }
            local session = fake_manager_session("mgr-turn")
            local message = {
                role = "custom",
                customType = "pi2_goal_turn",
                details = { goal_id = "goal-turn", turn = 4, max_turns = 10 },
            }
            Manager.handle_event(session, { type = "message_start", message = message })
            assert.are.equal(1, #session.notes)
            assert.are.same({ { "◎ Goal · turn 4/10", "PiGoalMessageLabel" } }, session.notes[1])
            assert.are.same({ gap_above = true, tight_below = true }, session.note_opts[1])

            Manager.handle_event(session, { type = "message_start", message = message })
            assert.are.equal(1, #session.notes, "duplicate goal-turn label must be deduped")
        end)

        it("handles old pi2_goal_turn details without max_turns via the mirror or no budget", function()
            package.loaded["pi.ui.goal"] = { on_state_change = function() end }
            package.loaded["pi.loop"] = { on_goal_state_change = function() end }
            local session = fake_manager_session("mgr-turn-old")
            local message = {
                role = "custom",
                customType = "pi2_goal_turn",
                details = { goal_id = "goal-old", turn = 7 },
            }
            Manager.handle_event(session, { type = "message_start", message = message })
            assert.are.same({ { "◎ Goal · turn 7", "PiGoalMessageLabel" } }, session.notes[1])

            local mirrored = fake_manager_session("mgr-turn-mirror")
            Goal.on_entry(mirrored, goal_entry(make_goal({ max_turns = 40 }), 1))
            Manager.handle_event(mirrored, { type = "message_start", message = message })
            assert.are.same({ { "◎ Goal · turn 7/40", "PiGoalMessageLabel" } }, mirrored.notes[1])
        end)

        it("clears the mirror and notifies the UI on close_session", function()
            local ui_states = {}
            local closed_for
            package.loaded["pi.ui.goal"] = {
                on_state_change = function(session, goal)
                    ui_states[#ui_states + 1] = { session = session, goal = goal }
                end,
                close_for_session = function(session)
                    closed_for = session
                end,
            }
            package.loaded["pi.loop"] = { on_goal_state_change = function() end }
            local session = fake_manager_session("mgr-close")
            session.rpc = {
                stop = function()
                    session.stopped = true
                end,
                is_running = function()
                    return true
                end,
            }
            Goal.on_entry(session, goal_entry(make_goal(), 1))
            wait_for(function()
                return Goal.get(session) ~= nil and #session.summary_calls >= 1
            end)
            local before_states = #ui_states

            Manager.close_session(session)
            wait_for(function()
                return Goal.get(session) == nil and closed_for == session and session.last_summary == nil
            end, "close_session did not clear the goal mirror")
            assert.is_true(session.stopped)
            assert.is_true(#ui_states > before_states)
            assert.is_nil(ui_states[#ui_states].goal)
        end)

        it("re-renders a persisted pi2_goal_turn note after reload_messages clears the history", function()
            package.loaded["pi.ui.goal"] = { on_state_change = function() end }
            package.loaded["pi.loop"] = { on_goal_state_change = function() end }
            local CommandsCache = require("pi.cache.commands")
            saved_commands_fetch = CommandsCache.fetch
            CommandsCache.fetch = function(_, callback)
                callback({})
            end
            local saved_tasks_absorb = require("pi.tasks").absorb_entry
            require("pi.tasks").absorb_entry = function()
                return false
            end

            local notes = {}
            local note_opts = {}
            local replay_flags = {}
            local clear_count = 0
            local chat = {
                clear = function()
                    notes = {}
                    clear_count = clear_count + 1
                end,
                show_loading = function() end,
                clear_placeholder = function() end,
                show_startup_block = function() end,
                ensure_shown_and_focus_prompt = function() end,
                set_replaying = function(_, value)
                    replay_flags[#replay_flags + 1] = value
                end,
                append_system_note = function(_, chunks, opts)
                    notes[#notes + 1] = chunks
                    note_opts[#note_opts + 1] = opts
                end,
            }
            local session = {
                id = "replay-goal",
                chat = chat,
                startup_announcements = {},
                system_errors = {},
                changed_files = {},
            }
            session.rpc = {
                send = function(_, cmd, cb)
                    if cmd.type == "get_messages" then
                        vim.schedule(function()
                            cb({
                                success = true,
                                data = {
                                    messages = {
                                        {
                                            role = "custom",
                                            customType = "pi2_goal_turn",
                                            content = "[pi2-goal] goal turn",
                                            display = true,
                                            timestamp = 1,
                                            details = { goal_id = "goal-replay", turn = 7, max_turns = 20 },
                                        },
                                    },
                                },
                            })
                        end)
                    elseif cmd.type == "get_state" then
                        if cb then
                            cb({ success = false })
                        end
                    end
                    return true
                end,
            }
            -- Render the turn before the reload so the dedupe is armed; the
            -- reload clears the chat, so only a re-armed dedupe renders it again.
            local prior = {
                role = "custom",
                customType = "pi2_goal_turn",
                content = "[pi2-goal] goal turn",
                display = true,
                timestamp = 1,
                details = { goal_id = "goal-replay", turn = 7, max_turns = 20 },
            }
            Goal.on_turn_message(session, prior)
            assert.are.equal(1, #notes, "pre-reload goal turn note rendered")

            local ok, err = pcall(Manager.reload_messages, session)
            if ok then
                wait_for(function()
                    return clear_count >= 1 and #notes == 1 and replay_flags[#replay_flags] == false
                end, "replayed goal-turn label was not rendered after reload")
            end
            require("pi.tasks").absorb_entry = saved_tasks_absorb
            assert.is_true(ok, tostring(err))
            assert.are.equal(1, clear_count, "reload_messages cleared the history once")
            assert.are.same({ { "◎ Goal · turn 7/20", "PiGoalMessageLabel" } }, notes[1])
            assert.are.same({ gap_above = true, tight_below = true }, note_opts[#note_opts])
        end)

        it("reload_messages clears a stale mirror without a digest and keeps a new-epoch digest", function()
            package.loaded["pi.ui.goal"] = { on_state_change = function() end }
            package.loaded["pi.loop"] = nil
            local CommandsCache = require("pi.cache.commands")
            saved_commands_fetch = CommandsCache.fetch
            CommandsCache.fetch = function(_, callback)
                callback({})
            end
            local tasks = require("pi.tasks")
            local saved_tasks_absorb = tasks.absorb_entry
            tasks.absorb_entry = function()
                return false
            end

            local function make_reload_session(id)
                local state = { cleared = 0, last_summary = nil }
                local chat = {
                    clear = function()
                        state.cleared = state.cleared + 1
                    end,
                    show_loading = function() end,
                    clear_placeholder = function() end,
                    show_startup_block = function() end,
                    ensure_shown_and_focus_prompt = function() end,
                    append_system_note = function() end,
                    set_goal_summary = function(_, summary)
                        state.last_summary = summary
                    end,
                }
                local session = {
                    id = id,
                    chat = chat,
                    startup_announcements = {},
                    system_errors = {},
                    changed_files = {},
                }
                session.rpc = {
                    send = function(_, cmd, cb)
                        if cmd.type == "get_messages" then
                            vim.schedule(function()
                                cb({ success = true, data = { messages = {} } })
                            end)
                        elseif cmd.type == "get_state" and cb then
                            vim.schedule(function()
                                cb({ success = false })
                            end)
                        end
                        return true
                    end,
                }
                return session, state
            end

            local ok, err = pcall(function()
                -- Case 1: only ever mirrored from on_entry; no digest follows.
                local stale, stale_state = make_reload_session("reload-no-digest")
                Goal.on_entry(stale, goal_entry(make_goal({ id = "stale-goal" }), 1))
                wait_for(function()
                    return Goal.get(stale) ~= nil
                end, "initial mirror was not populated")
                -- Branch-changing flow bumps the epoch before the request; no
                -- digest arrives for the new conversation (extension disabled).
                Goal.on_conversation_started(stale)
                Manager.reload_messages(stale)
                wait_for(function()
                    return stale_state.cleared >= 1 and Goal.get(stale) == nil
                end, "stale mirror survived reload without a digest")

                -- Case 2: digest arrives after the bump (before reload).
                local fresh, fresh_state = make_reload_session("reload-with-digest")
                Goal.on_conversation_started(fresh)
                Goal.on_entry(fresh, goal_entry(make_goal({ id = "fresh-goal" }), 1))
                wait_for(function()
                    return Goal.get(fresh) ~= nil
                end, "fresh mirror was not populated")
                Manager.reload_messages(fresh)
                wait_for(function()
                    return fresh_state.cleared >= 1
                end, "reload did not clear the chat")
                pump()
                assert.are.equal("fresh-goal", assert(Goal.get(fresh)).id, "new-epoch digest must survive reload")
            end)
            tasks.absorb_entry = saved_tasks_absorb
            CommandsCache.fetch = saved_commands_fetch
            assert.is_true(ok, tostring(err))
        end)
    end)

    describe("Chat interception and statusline", function()
        local saved_manager
        local saved_loop
        local saved_ui_goal

        before_each(function()
            saved_manager = package.loaded["pi.sessions.manager"]
            saved_loop = package.loaded["pi.loop"]
            saved_ui_goal = package.loaded["pi.ui.goal"]
        end)

        after_each(function()
            package.loaded["pi.sessions.manager"] = saved_manager
            package.loaded["pi.loop"] = saved_loop
            package.loaded["pi.ui.goal"] = saved_ui_goal
        end)

        it("intercepts /goal presentation and management commands without a normal prompt", function()
            local sent = {}
            local chat = Chat.new(TAB, "side", fake_agent(sent))
            local ui = {}
            package.loaded["pi.ui.goal"] = {
                open = function()
                    ui.open = (ui.open or 0) + 1
                end,
                open_form = function(session)
                    ui.open_form = (ui.open_form or 0) + 1
                    ui.form_session = session
                end,
            }
            local session = {
                id = "chat-goal",
                rpc_sent = {},
            }
            session.rpc = {
                send = function(_, cmd)
                    session.rpc_sent[#session.rpc_sent + 1] = cmd
                    return true
                end,
            }
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return session
                end,
                get_for_tab = function()
                    return session
                end,
                list_all = function()
                    return {}
                end,
                list = function()
                    return {}
                end,
                get_by_id = function()
                    return nil
                end,
            }
            local user_msgs = 0
            local orig_add = chat._history.add_user_message
            chat._history.add_user_message = function(self, ...)
                user_msgs = user_msgs + 1
                return orig_add(self, ...)
            end

            local function submit(line)
                vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { line })
                chat:_send_message(nil)
                pump()
                assert.are.equal("", chat._prompt:text(), "prompt should be cleared for " .. line)
                assert.are.equal(0, #sent, "no normal prompt may be sent for " .. line)
                assert.are.equal(0, user_msgs, "no user message may be rendered for " .. line)
            end

            local ok, err = pcall(function()
                submit("/goal")
                assert.are.equal(1, ui.open)
                submit("/goal history")
                assert.are.equal(2, ui.open)
                submit("/goal edit")
                assert.are.equal(1, ui.open_form)
                assert.are.equal(session, ui.form_session)

                submit("/goal pause")
                assert.are.equal(1, #session.rpc_sent)
                assert.are.same({ type = "prompt", message = "/goal pause" }, session.rpc_sent[1])

                local start_text = '/goal 把 X 做了 --done "npm test exits 0" --turns 5'
                submit(start_text)
                assert.are.equal(2, #session.rpc_sent)
                assert.are.same({ type = "prompt", message = start_text }, session.rpc_sent[2])
            end)
            teardown_chat(chat)
            assert.is_true(ok, tostring(err))
        end)

        it("leaves /loop interception untouched and clears the prompt without a session", function()
            local sent = {}
            local chat = Chat.new(TAB, "side", fake_agent(sent))
            local loop_calls = {}
            package.loaded["pi.loop"] = {
                handle_slash = function(session, text)
                    loop_calls[#loop_calls + 1] = { session = session, text = text }
                    return true
                end,
            }
            package.loaded["pi.ui.goal"] = {
                open = function()
                    error("goal UI must not open for /loop")
                end,
            }
            local session = { id = "loop-session", rpc = { send = function() end } }
            package.loaded["pi.sessions.manager"] = {
                get = function()
                    return session
                end,
                list_all = function()
                    return {}
                end,
                list = function()
                    return {}
                end,
                get_by_id = function()
                    return nil
                end,
            }
            local ok, err = pcall(function()
                vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "/loop 5m check" })
                chat:_send_message(nil)
                pump()
                assert.are.equal(1, #loop_calls)
                assert.are.same({ session = session, text = "/loop 5m check" }, loop_calls[1])
                assert.are.equal(0, #sent)
                assert.are.equal("", chat._prompt:text())

                package.loaded["pi.sessions.manager"] = {
                    get = function()
                        return nil
                    end,
                    list_all = function()
                        return {}
                    end,
                    list = function()
                        return {}
                    end,
                    get_by_id = function()
                        return nil
                    end,
                }
                vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "/goal pause" })
                chat:_send_message(nil)
                pump()
                assert.are.equal(0, #sent)
                assert.are.equal("", chat._prompt:text())
            end)
            teardown_chat(chat)
            assert.is_true(ok, tostring(err))
        end)

        it("pushes the goal summary to the prompt statusline", function()
            local sent = {}
            local chat = Chat.new(TAB, "side", fake_agent(sent))
            local captured = "unset"
            chat._prompt.statusline = function()
                return {
                    set_goal_summary = function(_, summary)
                        captured = summary
                    end,
                }
            end
            local summary = { id = "g1", status = "active", turns_used = 3, max_turns = 100 }
            local ok, err = pcall(function()
                chat:set_goal_summary(summary)
                assert.are.same(summary, captured)
                chat:set_goal_summary(nil)
                assert.is_nil(captured)
            end)
            teardown_chat(chat)
            assert.is_true(ok, tostring(err))
        end)

        describe("statusline goal component", function()
            local buf
            local sl
            local saved_statusline

            local function status_row()
                local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
                assert.are.equal(1, #marks, "expected one statusline extmark")
                local virt_lines = marks[1][4].virt_lines
                assert.is_table(virt_lines)
                local row = virt_lines[#virt_lines]
                local text = ""
                local hls = {}
                for _, chunk in ipairs(row) do
                    text = text .. chunk[1]
                    if chunk[2] and chunk[2] ~= "" and chunk[2] ~= "PiStatusLine" then
                        hls[chunk[2]] = true
                    end
                end
                return text, hls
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
                Config.options.labels.goal_message = "◎"
                pcall(vim.api.nvim_buf_delete, buf, { force = true })
            end)

            it("renders active, unlimited, paused, achieved and blocked summaries with highlights", function()
                local text, hls = status_row()
                assert.is_nil(text:find("◎", 1, true))

                sl:set_goal_summary({ status = "active", turns_used = 3, max_turns = 100 })
                text, hls = status_row()
                assert.is_truthy(text:find("◎ 3/100", 1, true))
                assert.is_true(hls.PiGoalStatus)

                sl:set_goal_summary({ status = "active", turns_used = 3, max_turns = 0 })
                text = status_row()
                assert.is_truthy(text:find("◎ 3", 1, true))
                assert.is_nil(text:find("3/", 1, true))

                sl:set_goal_summary({ status = "paused", turns_used = 4, max_turns = 10 })
                text, hls = status_row()
                assert.is_truthy(text:find("◎ 4/10 ⏸", 1, true))
                assert.is_true(hls.PiGoalStatusPaused)

                sl:set_goal_summary({ status = "achieved", turns_used = 5, max_turns = 10 })
                text, hls = status_row()
                assert.is_truthy(text:find("◎ done", 1, true))
                assert.is_true(hls.PiGoalAchieved)

                sl:set_goal_summary({ status = "blocked", turns_used = 5, max_turns = 10 })
                text, hls = status_row()
                assert.is_truthy(text:find("◎ blocked", 1, true))
                assert.is_true(hls.PiGoalBlocked)

                sl:set_goal_summary({ status = "unknown", turns_used = 1, max_turns = 10 })
                text = status_row()
                assert.is_nil(text:find("◎", 1, true))
                sl:set_goal_summary(nil)
                text = status_row()
                assert.is_nil(text:find("◎", 1, true))
            end)

            it("uses labels.goal_message and coarsely dedupes summary renders", function()
                Config.options.labels.goal_message = "G"
                local renders = 0
                local orig_render = sl.render
                sl.render = function(self)
                    renders = renders + 1
                    return orig_render(self)
                end
                sl:set_goal_summary({ status = "active", turns_used = 2, max_turns = 5 })
                assert.are.equal(1, renders)
                local text = status_row()
                assert.is_truthy(text:find("G 2/5", 1, true))

                sl:set_goal_summary({ status = "active", turns_used = 2, max_turns = 5, id = "g1" })
                assert.are.equal(1, renders)
                sl:set_goal_summary({ status = "active", turns_used = 2, max_turns = 5, id = "g2", objective = "x" })
                assert.are.equal(1, renders, "unchanged displayed fields must not re-render")
                sl:set_goal_summary({ status = "paused", turns_used = 2, max_turns = 5 })
                assert.are.equal(2, renders)
                sl:set_goal_summary(nil)
                assert.are.equal(3, renders)
            end)

            it("re-renders on paused_reason and budget_hit changes but not id/objective", function()
                local renders = 0
                local orig_render = sl.render
                sl.render = function(self)
                    renders = renders + 1
                    return orig_render(self)
                end
                sl:set_goal_summary({
                    status = "paused",
                    turns_used = 3,
                    max_turns = 100,
                    paused_reason = "user",
                })
                assert.are.equal(1, renders)

                sl:set_goal_summary({
                    status = "paused",
                    turns_used = 3,
                    max_turns = 100,
                    paused_reason = "no_progress",
                })
                assert.are.equal(2, renders, "paused_reason-only change must re-render")

                sl:set_goal_summary({
                    status = "paused",
                    turns_used = 3,
                    max_turns = 100,
                    paused_reason = "no_progress",
                    id = "g2",
                    objective = "changed only",
                })
                assert.are.equal(2, renders, "id/objective-only change must not re-render")

                sl:set_goal_summary({
                    status = "paused",
                    turns_used = 3,
                    max_turns = 100,
                    paused_reason = "no_progress",
                    budget_hit = "tokens",
                })
                assert.are.equal(3, renders, "budget_hit appearing must re-render")
                local text = status_row()
                assert.is_truthy(text:find("◎ 3/100 ⏸ tokens", 1, true))

                sl:set_goal_summary({
                    status = "paused",
                    turns_used = 3,
                    max_turns = 100,
                    paused_reason = "no_progress",
                    budget_hit = "turns",
                })
                assert.are.equal(4, renders, "budget_hit changing must re-render")
                assert.is_truthy(status_row():find("◎ 3/100 ⏸ turns", 1, true))

                sl:set_goal_summary({
                    status = "paused",
                    turns_used = 3,
                    max_turns = 100,
                    paused_reason = "no_progress",
                })
                assert.are.equal(5, renders, "budget_hit clearing must re-render")
                assert.is_nil(status_row():find("⏸ tokens", 1, true))
            end)
        end)

        describe("achieved statusline dismiss", function()
            local function row_text(buf)
                local ok, marks = pcall(vim.api.nvim_buf_get_extmarks, buf, ns, 0, -1, { details = true })
                if not ok or type(marks) ~= "table" or #marks ~= 1 then
                    return ""
                end
                local virt_lines = marks[1][4].virt_lines
                if type(virt_lines) ~= "table" then
                    return ""
                end
                local text = ""
                for _, chunk in ipairs(virt_lines[#virt_lines] or {}) do
                    text = text .. chunk[1]
                end
                return text
            end

            local function install_manager(session)
                package.loaded["pi.sessions.manager"] = {
                    get_for_tab = function()
                        return session
                    end,
                    get = function()
                        return session
                    end,
                    list_all = function()
                        return {}
                    end,
                    list = function()
                        return {}
                    end,
                    get_by_id = function()
                        return nil
                    end,
                }
            end

            local function install_panel(calls)
                package.loaded["pi.ui.goal"] = {
                    on_state_change = function(_, goal)
                        calls[#calls + 1] = goal
                    end,
                }
            end

            it("hides only the statusline summary on submit and keeps the mirror and panel state", function()
                local panel_calls = {}
                install_panel(panel_calls)
                local session = fake_manager_session("achieved-dismiss-session")
                Goal.on_entry(session, goal_entry(make_goal({ status = "achieved" }), 1))
                wait_for(function()
                    return session.last_summary ~= nil and session.last_summary.status == "achieved"
                end, "achieved summary was not pushed")
                local ok, err = pcall(function()
                    assert.is_true(Goal.on_prompt_submitted(session))
                    assert.is_nil(session.last_summary, "dismissed achieved summary must be hidden")
                    assert.are.equal("achieved", Goal.get(session).status)
                    local summary = Goal.summary(session)
                    assert.is_table(summary)
                    assert.are.equal("achieved", summary.status)
                    assert.are.equal("goal0001", summary.id)
                    for _, goal in ipairs(panel_calls) do
                        assert.is_not_nil(goal, "dismiss must not broadcast a nil panel state change")
                        assert.are.equal("achieved", goal.status)
                    end
                    assert.is_false(Goal.on_prompt_submitted(session), "second dismiss must be a no-op")
                end)
                assert.is_true(ok, tostring(err))
            end)

            it("does not dismiss active, paused or blocked goals", function()
                install_panel({})
                local cases = {
                    { status = "active" },
                    { status = "paused", paused_reason = "user" },
                    { status = "blocked" },
                }
                for i, overrides in ipairs(cases) do
                    local session = fake_manager_session("non-achieved-dismiss-" .. i)
                    Goal.on_entry(session, goal_entry(make_goal(overrides), i))
                    wait_for(function()
                        return session.last_summary ~= nil and session.last_summary.status == overrides.status
                    end, "summary was not pushed for " .. overrides.status)
                    assert.is_false(Goal.on_prompt_submitted(session), overrides.status .. " must not dismiss")
                    assert.is_not_nil(session.last_summary)
                    assert.are.equal(overrides.status, session.last_summary.status)
                    assert.are.equal(overrides.status, Goal.get(session).status)
                end
                assert.is_false(Goal.on_prompt_submitted(nil))
                assert.is_false(Goal.on_prompt_submitted({}))
            end)

            it("hides achieved after a real Chat submits an ordinary prompt", function()
                local panel_calls = {}
                install_panel(panel_calls)
                local sent = {}
                local chat = Chat.new(TAB, "side", fake_agent(sent))
                local session = { id = "achieved-chat-session", chat = chat }
                install_manager(session)
                local ok, err = pcall(function()
                    Goal.on_entry(session, goal_entry(make_goal({ status = "achieved" }), 1))
                    wait_for(function()
                        return row_text(chat._prompt:buf()):find("◎ done", 1, true) ~= nil
                    end, "achieved summary was not rendered")
                    vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "hello next" })
                    chat:_send_message(nil)
                    pump()
                    assert.are.equal(1, #sent)
                    assert.are.same({ type = "prompt", message = "hello next" }, sent[1].cmd)
                    assert.is_nil(
                        row_text(chat._prompt:buf()):find("◎ done", 1, true),
                        "submitted prompt must hide achieved"
                    )
                    assert.are.equal("achieved", Goal.get(session).status)
                end)
                teardown_chat(chat)
                assert.is_true(ok, tostring(err))
            end)

            it("keeps achieved on an empty submit and on a failed dispatch", function()
                install_panel({})
                local sent = {}
                local failing_agent = {
                    send = function(cmd, cb)
                        sent[#sent + 1] = { cmd = cmd, cb = cb }
                        return false
                    end,
                }
                local chat = Chat.new(TAB, "side", failing_agent)
                local session = { id = "achieved-failed-chat-session", chat = chat }
                install_manager(session)
                local ok, err = pcall(function()
                    Goal.on_entry(session, goal_entry(make_goal({ status = "achieved" }), 1))
                    wait_for(function()
                        return row_text(chat._prompt:buf()):find("◎ done", 1, true) ~= nil
                    end, "achieved summary was not rendered")
                    chat:_send_message(nil)
                    pump()
                    assert.are.equal(0, #sent, "empty submit must not dispatch")
                    assert.is_truthy(
                        row_text(chat._prompt:buf()):find("◎ done", 1, true),
                        "empty submit must not dismiss"
                    )
                    vim.api.nvim_buf_set_lines(chat._prompt:buf(), 0, -1, false, { "will fail" })
                    chat:_send_message(nil)
                    pump()
                    assert.are.equal(1, #sent)
                    assert.are.equal("will fail", chat._prompt:text(), "failed dispatch restores the prompt text")
                    assert.is_truthy(
                        row_text(chat._prompt:buf()):find("◎ done", 1, true),
                        "failed dispatch must not dismiss achieved"
                    )
                    assert.are.equal("achieved", Goal.get(session).status)
                end)
                teardown_chat(chat)
                assert.is_true(ok, tostring(err))
            end)

            it("does not revive a dismissed achieved goal and reshows a new goal's achieved state", function()
                install_panel({})
                local session = fake_manager_session("achieved-revive-session")
                Goal.on_entry(session, goal_entry(make_goal({ status = "achieved" }), 1))
                wait_for(function()
                    return session.last_summary ~= nil and session.last_summary.status == "achieved"
                end, "achieved summary was not pushed")
                assert.is_true(Goal.on_prompt_submitted(session))
                assert.is_nil(session.last_summary)
                local calls_after_dismiss = #session.summary_calls
                Goal.on_entry(session, goal_entry(make_goal({ status = "achieved" }), 2))
                pump()
                assert.are.equal(
                    calls_after_dismiss,
                    #session.summary_calls,
                    "identical digest must not revive achieved"
                )
                assert.is_nil(session.last_summary)
                Goal.on_entry(session, goal_entry(make_goal({ status = "achieved", turns_used = 4 }), 3))
                pump()
                assert.is_nil(session.last_summary, "same-id successor digest must stay hidden")
                assert.are.equal("achieved", Goal.get(session).status)
                Goal.on_entry(session, goal_entry(make_goal({ id = "goal0002", status = "active", turns_used = 1 }), 4))
                wait_for(function()
                    return session.last_summary ~= nil and session.last_summary.status == "active"
                end, "new active goal was not pushed")
                assert.are.equal("goal0002", session.last_summary.id)
                Goal.on_entry(
                    session,
                    goal_entry(make_goal({ id = "goal0002", status = "achieved", turns_used = 2 }), 5)
                )
                wait_for(function()
                    return session.last_summary ~= nil and session.last_summary.status == "achieved"
                end, "new achieved goal was not reshown")
                assert.are.equal("goal0002", session.last_summary.id)
                assert.is_true(Goal.on_prompt_submitted(session))
                assert.is_nil(session.last_summary)
                assert.are.equal("achieved", Goal.get(session).status)
            end)
        end)
    end)

    describe("startup budget", function()
        local saved_ui_goal
        local saved_goal_mod

        before_each(function()
            saved_ui_goal = package.loaded["pi.ui.goal"]
            saved_goal_mod = package.loaded["pi.goal"]
        end)

        after_each(function()
            package.loaded["pi.ui.goal"] = saved_ui_goal
            package.loaded["pi.goal"] = saved_goal_mod
        end)

        it("require('pi.goal') does not load the goal UI or loop modules", function()
            package.loaded["pi.goal"] = nil
            package.loaded["pi.ui.goal"] = nil
            local saved_loop = package.loaded["pi.loop"]
            package.loaded["pi.loop"] = nil
            local fresh = require("pi.goal")
            assert.is_table(fresh)
            assert.is_nil(package.loaded["pi.ui.goal"])
            assert.is_nil(package.loaded["pi.loop"])
            package.loaded["pi.loop"] = saved_loop
        end)

        it("pi.setup never loads the goal UI, reads sessions, or sends RPC commands", function()
            local Pi = require("pi")
            local Rpc = require("pi.rpc")
            local commands = require("pi.commands")
            local manager = require("pi.sessions.manager")
            -- Ensure no earlier test in this file loaded the real goal panel.
            package.loaded["pi.ui.goal"] = nil

            local original_send = Rpc.send
            local original_commands_setup = commands.setup
            local original_get = manager.get
            local original_get_for_tab = manager.get_for_tab
            local original_get_or_create = manager.get_or_create
            local original_handle = manager.handle_event
            local original_list_all = manager.list_all
            local sends = {}
            local calls = { get = 0, get_for_tab = 0, get_or_create = 0, handle = 0, list_all = 0 }
            Rpc.send = function(self, cmd, cb)
                sends[#sends + 1] = cmd
                return original_send(self, cmd, cb)
            end
            manager.get = function(...)
                calls.get = calls.get + 1
                return original_get(...)
            end
            manager.get_for_tab = function(...)
                calls.get_for_tab = calls.get_for_tab + 1
                return original_get_for_tab(...)
            end
            manager.get_or_create = function(...)
                calls.get_or_create = calls.get_or_create + 1
                return original_get_or_create(...)
            end
            manager.handle_event = function(...)
                calls.handle = calls.handle + 1
                return original_handle(...)
            end
            manager.list_all = function()
                calls.list_all = calls.list_all + 1
                return {}
            end

            local ok, err = pcall(function()
                Pi.setup({})
            end)
            Rpc.send = original_send
            manager.get = original_get
            manager.get_for_tab = original_get_for_tab
            manager.get_or_create = original_get_or_create
            manager.handle_event = original_handle
            manager.list_all = original_list_all
            assert.is_true(ok, tostring(err))
            assert.is_nil(package.loaded["pi.ui.goal"], "pi.setup must not require pi.ui.goal")
            assert.are.equal(0, calls.get)
            assert.are.equal(0, calls.get_for_tab)
            assert.are.equal(0, calls.get_or_create)
            assert.are.equal(0, calls.handle)
            assert.are.equal(0, #sends, "pi.setup must not issue RPC commands (e.g. get_entries)")
            for _, cmd in ipairs(sends) do
                assert.are_not.equal("get_entries", cmd.type)
            end
            -- Config.setup inside pi.setup still published the goal runtime file.
            local published = assert(Goal.published())
            assert.is_true(published.enabled)
        end)
    end)

    describe("conversation replacement goal hook wiring", function()
        local saved_goal
        local saved_goal_ui
        local saved_loop
        local saved_sessions_ui
        local saved_terminal
        local saved_todo
        local saved_notify
        local saved_attention
        local saved_commands_fetch

        ---@param handlers? table
        ---@return table
        local function make_rpc(handlers)
            local rpc = {
                _running = true,
                _sent = {},
            }
            function rpc:is_running()
                return self._running
            end
            function rpc:stop()
                self._running = false
            end
            function rpc:send(msg, cb)
                self._sent[#self._sent + 1] = msg.type
                local handler = handlers and handlers[msg.type]
                local res = type(handler) == "function" and handler(msg) or handler or { success = true, data = {} }
                if cb then
                    cb(res)
                end
                return true
            end
            return rpc
        end

        ---@param id string
        ---@param handlers? table
        ---@return table
        local function make_session(id, handlers)
            local chat = setmetatable({
                is_streaming = function()
                    return false
                end,
                is_compacting = function()
                    return false
                end,
                is_retrying = function()
                    return false
                end,
                clear = function() end,
                show_loading = function() end,
                clear_placeholder = function() end,
                ensure_shown_and_focus_prompt = function() end,
                on_error = function() end,
                set_cwd = function() end,
                show_startup_block = function() end,
            }, {
                __index = function()
                    return function() end
                end,
            })
            return {
                id = id,
                cwd = goal_dir,
                rpc = make_rpc(handlers),
                chat = chat,
                attention = { pending = {} },
                startup_announcements = {},
                system_errors = {},
                changed_files = {},
            }
        end

        before_each(function()
            saved_goal = package.loaded["pi.goal"]
            saved_goal_ui = package.loaded["pi.ui.goal"]
            saved_loop = package.loaded["pi.loop"]
            saved_sessions_ui = package.loaded["pi.ui.sessions"]
            saved_terminal = package.loaded["pi.terminal_status"]
            saved_todo = package.loaded["pi.todo"]
            saved_notify = package.loaded["pi.notify"]
            saved_attention = package.loaded["pi.attention"]
            saved_commands_fetch = require("pi.cache.commands").fetch
            require("pi.cache.commands").fetch = function(_, callback)
                callback({})
            end
            package.loaded["pi.ui.sessions"] = {
                request_refresh = function() end,
                invalidate = function() end,
                clear_flags = function() end,
                mark_error = function() end,
            }
            package.loaded["pi.terminal_status"] = {
                schedule = function() end,
                on_run_start = function() end,
                on_run_settle = function() end,
            }
            package.loaded["pi.todo"] = {
                on_session_closed = function() end,
                on_conversation_replaced = function() end,
            }
            package.loaded["pi.ui.goal"] = { on_state_change = function() end }
            package.loaded["pi.loop"] = nil
            Manager._reset()
        end)

        after_each(function()
            Manager._reset()
            package.loaded["pi.goal"] = saved_goal
            package.loaded["pi.ui.goal"] = saved_goal_ui
            package.loaded["pi.loop"] = saved_loop
            package.loaded["pi.ui.sessions"] = saved_sessions_ui
            package.loaded["pi.terminal_status"] = saved_terminal
            package.loaded["pi.todo"] = saved_todo
            package.loaded["pi.notify"] = saved_notify
            package.loaded["pi.attention"] = saved_attention
            require("pi.cache.commands").fetch = saved_commands_fetch
        end)

        it("calls on_conversation_started before new_session and on_conversation_replaced on success", function()
            local events = {}
            local session
            package.loaded["pi.goal"] = {
                on_conversation_started = function(s)
                    events[#events + 1] = { "started", s }
                end,
                on_conversation_replaced = function(s)
                    events[#events + 1] = { "replaced", s }
                end,
            }
            session = make_session("goal-hook-new", {
                abort = function()
                    events[#events + 1] = { "send_abort" }
                    return { success = true, data = {} }
                end,
                new_session = function()
                    events[#events + 1] = { "send_new_session" }
                    return { success = true, data = {} }
                end,
                get_state = { success = true, data = { sessionId = "goal-hook-new" } },
            })
            local tab = vim.api.nvim_get_current_tabpage()
            Manager._register_for_test(session)
            Manager._bind_shim_for_test(session, tab)
            Manager.new_session()
            wait_for(function()
                for _, ev in ipairs(events) do
                    if ev[1] == "replaced" then
                        return true
                    end
                end
                return false
            end, "new_session did not call the goal replacement hook")

            local started_idx, send_idx, replaced_idx
            for i, ev in ipairs(events) do
                if ev[1] == "started" and started_idx == nil then
                    started_idx = i
                    assert.are.equal(session, ev[2])
                elseif ev[1] == "send_new_session" and send_idx == nil then
                    send_idx = i
                elseif ev[1] == "replaced" and replaced_idx == nil then
                    replaced_idx = i
                    assert.are.equal(session, ev[2])
                end
            end
            assert.is_not_nil(started_idx)
            assert.is_not_nil(send_idx)
            assert.is_not_nil(replaced_idx)
            assert.is_true(started_idx < send_idx, "watermark must be bumped before new_session is sent")
            assert.is_true(send_idx < replaced_idx, "reset must run on the new_session success callback")
        end)

        it("calls on_conversation_started before switch_session and on_conversation_replaced on success", function()
            local events = {}
            local session
            package.loaded["pi.goal"] = {
                on_conversation_started = function(s)
                    events[#events + 1] = { "started", s }
                end,
                on_conversation_replaced = function(s)
                    events[#events + 1] = { "replaced", s }
                end,
            }
            session = make_session("goal-hook-load", {
                switch_session = function()
                    events[#events + 1] = { "send_switch_session" }
                    return { success = true, data = {} }
                end,
                get_state = { success = true, data = { sessionId = "goal-hook-load" } },
                get_messages = { success = true, data = { messages = {} } },
            })
            local done
            Manager.load_session_path(session, goal_dir .. "/resumed.jsonl", function(ok)
                done = ok
            end, { rebind_parent_context = false })
            wait_for(function()
                return done ~= nil
            end, "load_session_path did not settle")
            assert.is_true(done)
            wait_for(function()
                for _, ev in ipairs(events) do
                    if ev[1] == "replaced" then
                        return true
                    end
                end
                return false
            end, "load_session_path did not call the goal replacement hook")

            local started_idx, send_idx, replaced_idx
            for i, ev in ipairs(events) do
                if ev[1] == "started" and started_idx == nil then
                    started_idx = i
                    assert.are.equal(session, ev[2])
                elseif ev[1] == "send_switch_session" and send_idx == nil then
                    send_idx = i
                elseif ev[1] == "replaced" and replaced_idx == nil then
                    replaced_idx = i
                    assert.are.equal(session, ev[2])
                end
            end
            assert.is_not_nil(started_idx)
            assert.is_not_nil(send_idx)
            assert.is_not_nil(replaced_idx)
            assert.is_true(started_idx < send_idx, "watermark must be bumped before switch_session is sent")
            assert.is_true(send_idx < replaced_idx, "reset must run on the switch_session success callback")
        end)
    end)

    describe("loop deferral while a goal is active", function()
        local Loop = require("pi.loop")
        local saved_ui_goal
        local saved_ui_loops
        local saved_loop_config
        local now = 1000000

        before_each(function()
            saved_ui_goal = package.loaded["pi.ui.goal"]
            saved_ui_loops = package.loaded["pi.ui.loops"]
            saved_loop_config = Config.options.loop
            package.loaded["pi.ui.goal"] = { on_state_change = function() end }
            package.loaded["pi.ui.loops"] = { on_loop_change = function() end }
            Config.options.loop = vim.tbl_deep_extend("force", {}, saved_loop_config or {}, {
                persist = false,
            })
            Loop._reset()
            Loop._set_clock(function()
                return now
            end)
        end)

        after_each(function()
            Loop._reset()
            Config.options.loop = saved_loop_config
            package.loaded["pi.ui.goal"] = saved_ui_goal
            package.loaded["pi.ui.loops"] = saved_ui_loops
        end)

        it("defers due loops while the goal is active and resumes on a non-active transition", function()
            assert.are.equal("function", type(Loop.on_goal_state_change))
            local summaries = {}
            local submissions = {}
            local session = {
                id = "loop-goal-session",
                cwd = goal_dir,
                rpc = {
                    is_running = function()
                        return true
                    end,
                },
                chat = {
                    is_streaming = function()
                        return false
                    end,
                    is_compacting = function()
                        return false
                    end,
                    is_retrying = function()
                        return false
                    end,
                    set_goal_summary = function(_, summary)
                        summaries[#summaries + 1] = summary
                    end,
                    set_loop_summary = function(_, summary)
                        summaries[#summaries + 1] = summary
                    end,
                    submit_loop_prompt = function(_, text, meta)
                        submissions[#submissions + 1] = { text = text, meta = meta }
                        return true
                    end,
                },
            }

            Goal.on_entry(session, goal_entry(make_goal({ status = "active" }), 1))
            wait_for(function()
                return #summaries >= 1
            end, "initial goal sync did not complete")

            local loop = assert(Loop.start(session, { prompt = "loop check", interval = "1m" }))
            assert.are.equal(0, #submissions, "a due loop must not start while the goal is active")
            assert.are.equal("waiting", Loop.status(session, loop.id).state)
            assert.are.equal(now, Loop.status(session, loop.id).next_due_at)

            now = now + 120000
            Loop._tick()
            assert.are.equal(0, #submissions, "the timer tick must not start a deferred loop")
            assert.are.equal(now - 120000, Loop.status(session, loop.id).next_due_at)
            Loop.on_goal_state_change(session)
            assert.are.equal(0, #submissions, "hook is a no-op while the goal is still active")

            Goal.on_entry(session, goal_entry(make_goal({ status = "paused", paused_reason = "user" }), 2))
            wait_for(function()
                return #submissions == 1
            end, "the due loop did not resume after the goal paused")
            assert.are.equal("loop check", submissions[1].text)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)
    end)
end)
