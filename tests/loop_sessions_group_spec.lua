-- Loop groups in :PiSessions: loop_round manifest children collapse into one
-- loop group row per loop (active from pi.loop.list, closed from
-- pi.loop.history), with Loop Console jump and read-only round preview.
--
-- Hermetic: temp agent/workspace paths, stubbed manager/manifest/loop/console/
-- viewer/notify/subsessions modules, no real backend, data or network.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")
local SessionList = require("pi.ui.sessions")
local Sidebar = require("pi.ui.sidebar")

---@param opts? table
---@return table
local function fake_session(opts)
    opts = opts or {}
    local tab = opts.tab or vim.api.nvim_get_current_tabpage()
    local session = {
        id = opts.id or "parent-1",
        tab = tab,
        attached_tab = tab,
        cwd = opts.cwd,
        lineage_id = opts.id or "parent-1",
        conversation_epoch = 0,
        rpc = {
            sent = {},
            is_running = function()
                return opts.running ~= false
            end,
            stop = function() end,
            send = function(self, req, cb)
                self.sent[#self.sent + 1] = req
                if cb then
                    cb({ success = true, data = {} })
                end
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
            layout = function()
                return "side"
            end,
            extension_status = function()
                return nil
            end,
        },
    }
    return session
end

---@param entry table
---@return table
local function manifest_entry(entry)
    return vim.tbl_extend("force", {
        parent_id = "parent-1",
        status = "active",
        reported = false,
        config = {},
        created_at = "2024-01-01T00:00:00Z",
        last_active_at = "2024-01-01T00:00:00Z",
    }, entry)
end

local function press_key(key)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "x", false)
end

describe("loop group rows in the sessions list", function()
    local tmp_root
    local workspace
    local wrapped
    local children_by_lineage
    local sessions
    local loop_state
    local loop_calls
    local manager_calls
    local console_calls
    local viewer_calls
    local subsessions_calls
    local notify_calls
    local saved_modules
    local orig_children_of

    local function install_loop_stub()
        package.loaded["pi.loop"] = {
            list = function()
                loop_calls.list = loop_calls.list + 1
                if loop_state.fail then
                    error("loop list failed")
                end
                return loop_state.active
            end,
            history = function()
                loop_calls.history = loop_calls.history + 1
                if loop_state.fail then
                    error("loop history failed")
                end
                return loop_state.history
            end,
            rounds = function(_, loop_id)
                loop_calls.rounds = loop_calls.rounds + 1
                if loop_state.fail then
                    error("loop rounds failed")
                end
                return loop_state.rounds[loop_id] or {}
            end,
        }
    end

    local function reset_calls()
        loop_calls = { list = 0, history = 0, rounds = 0 }
        manager_calls = { close = 0 }
        console_calls = {}
        viewer_calls = { open = {}, open_round = {} }
        subsessions_calls = { switch_to = 0, revive = 0, close = 0, preview = 0 }
        notify_calls = { info = {}, warn = {}, error = {} }
    end

    local function build_rows(list)
        return SessionList.build_rows(list or sessions, function()
            return 0
        end, function(session)
            return session.id or "parent"
        end)
    end

    ---@param rows pi.SessionsListRow[]
    ---@return pi.SessionsListRow?
    local function find_row(rows, predicate)
        for _, row in ipairs(rows) do
            if predicate(row) then
                return row
            end
        end
        return nil
    end

    before_each(function()
        tmp_root = vim.fn.tempname() .. "-loop-groups"
        workspace = tmp_root .. "/workspace"
        vim.fn.mkdir(workspace, "p")
        Config.setup({ sessions_list = { collapse_subsessions = false } })
        Config.options.agent_dir = tmp_root .. "/agent"
        require("pi.draft")._set_path(vim.fn.tempname() .. "-draft.txt")
        require("pi.prompt_history")._set_base_dir(vim.fn.tempname())
        Manifest._reset()
        SessionList._reset()
        Sidebar._reset()
        require("pi.sessions.tab_order").reset()

        saved_modules = {
            loop = package.loaded["pi.loop"],
            loop_console = package.loaded["pi.ui.loop_console"],
            viewer = package.loaded["pi.ui.subsession_viewer"],
            subsessions = package.loaded["pi.subsessions"],
            manager = package.loaded["pi.sessions.manager"],
            notify = package.loaded["pi.notify"],
            worktree = package.loaded["pi.worktree"],
        }
        orig_children_of = Manifest.children_of
        children_by_lineage = {}
        Manifest.children_of = function(lineage)
            return children_by_lineage[lineage] or {}
        end

        sessions = {}
        wrapped = fake_session({ id = "parent-1", cwd = workspace })
        sessions = { wrapped }
        loop_state = {
            active = {},
            history = { loops = {}, rounds = {}, events = {} },
            rounds = {},
            fail = false,
        }
        reset_calls()
        install_loop_stub()

        package.loaded["pi.sessions.manager"] = {
            list = function()
                return sessions
            end,
            get = function()
                return sessions[1]
            end,
            get_by_id = function(id)
                for _, session in ipairs(sessions) do
                    if session.id == id then
                        return session
                    end
                end
                return nil
            end,
            get_for_tab = function(tab)
                for _, session in ipairs(sessions) do
                    if session.tab == tab then
                        return session
                    end
                end
                return nil
            end,
            close_session = function()
                manager_calls.close = manager_calls.close + 1
            end,
        }
        package.loaded["pi.ui.loop_console"] = {
            open = function(session, opts)
                console_calls[#console_calls + 1] = { session = session, opts = opts }
            end,
        }
        package.loaded["pi.ui.subsession_viewer"] = {
            open = function(id, opts)
                viewer_calls.open[#viewer_calls.open + 1] = { id = id, opts = opts }
            end,
            open_round = function(round, opts)
                viewer_calls.open_round[#viewer_calls.open_round + 1] = { round = round, opts = opts }
            end,
            close = function() end,
        }
        package.loaded["pi.subsessions"] = {
            switch_to = function()
                subsessions_calls.switch_to = subsessions_calls.switch_to + 1
            end,
            revive = function()
                subsessions_calls.revive = subsessions_calls.revive + 1
            end,
            close = function()
                subsessions_calls.close = subsessions_calls.close + 1
            end,
            preview = function()
                subsessions_calls.preview = subsessions_calls.preview + 1
            end,
        }
        package.loaded["pi.notify"] = {
            info = function(msg)
                notify_calls.info[#notify_calls.info + 1] = tostring(msg)
            end,
            warn = function(msg)
                notify_calls.warn[#notify_calls.warn + 1] = tostring(msg)
            end,
            error = function(msg)
                notify_calls.error[#notify_calls.error + 1] = tostring(msg)
            end,
        }
        package.loaded["pi.worktree"] = {
            detect = function()
                return nil
            end,
        }
    end)

    after_each(function()
        pcall(SessionList.close)
        SessionList._reset()
        Sidebar._reset()
        Manifest.children_of = orig_children_of
        package.loaded["pi.loop"] = saved_modules.loop
        package.loaded["pi.ui.loop_console"] = saved_modules.loop_console
        package.loaded["pi.ui.subsession_viewer"] = saved_modules.viewer
        package.loaded["pi.subsessions"] = saved_modules.subsessions
        package.loaded["pi.sessions.manager"] = saved_modules.manager
        package.loaded["pi.notify"] = saved_modules.notify
        package.loaded["pi.worktree"] = saved_modules.worktree
        Config.setup({})
        if tmp_root and vim.fn.isdirectory(tmp_root) == 1 then
            vim.fn.delete(tmp_root, "rf")
        end
    end)

    it("replaces loop_round rows with grouped loop rows and keeps normal children", function()
        local tab = vim.api.nvim_get_current_tabpage()
        wrapped.tab = tab
        children_by_lineage["parent-1"] = {
            manifest_entry({
                _id = "round-1",
                kind = "loop_round",
                loop_id = "loop-a",
                iteration = 23,
                name = "loop_round a",
            }),
            manifest_entry({
                _id = "round-2",
                kind = "loop_round",
                loop_id = "loop-b",
                iteration = 1,
                name = "loop_round b",
            }),
            manifest_entry({ _id = "child-1", name = "Worker A" }),
            manifest_entry({ _id = "child-2", name = "Worker B" }),
        }
        loop_state.active = {
            {
                id = "loop-a",
                title = "Deploy watch",
                state = "running",
                iterations = 23,
                round_status = "running",
                created_at = 100,
                round_session_id = "round-a-23",
                round_session_file = "/tmp/round-a-23.jsonl",
            },
        }
        loop_state.history = {
            loops = {
                ["loop-a"] = { id = "loop-a", title = "Deploy watch", closed_at = 10 },
                c1 = { id = "c1", title = "Closed 1", closed_at = 100 },
                c2 = { id = "c2", title = "Closed 2", closed_at = 200 },
                c3 = { id = "c3", title = "Closed 3", closed_at = 300 },
                c4 = { id = "c4", title = "Closed 4", closed_at = 400 },
                c5 = { id = "c5", title = "Closed 5", closed_at = 500 },
                c6 = { id = "c6", title = "Closed 6", closed_at = 600 },
            },
            rounds = {
                c1 = { { iteration = 1 } },
                c2 = { { iteration = 2 } },
                c3 = { { iteration = 3 } },
                c4 = { { iteration = 4 } },
                c5 = { { iteration = 5 } },
                c6 = { { iteration = 9 } },
            },
            events = {},
        }

        local rows = build_rows()
        local parent = rows[1]
        assert.is_true(parent.has_children)
        assert.is_false(parent.collapsed)
        -- 1 active loop + 5 newest closed loops + 2 normal children.
        assert.are.equal(8, parent.child_count)

        assert.is_nil(find_row(rows, function(row)
            return row.child_id == "round-1" or row.child_id == "round-2" or row.kind == "loop_round"
        end))

        local loop_rows = {}
        for _, row in ipairs(rows) do
            if row.loop_group then
                loop_rows[#loop_rows + 1] = row
            end
        end
        assert.are.equal(6, #loop_rows)

        local active = loop_rows[1]
        assert.are.equal("loop_group", active.kind)
        assert.is_nil(active.child_id)
        assert.are.equal(1, active.depth)
        assert.are.equal("loop-a", active.loop_id)
        assert.are.equal("Deploy watch", active.loop_title)
        assert.are.equal("running", active.loop_state)
        assert.are.equal(23, active.loop_iterations)
        assert.are.equal("running", active.loop_round_status)

        -- Closed loops: newest 5 by closed_at descending, oldest dropped.
        assert.are.equal("Closed 6", loop_rows[2].loop_title)
        assert.are.equal(9, loop_rows[2].loop_iterations)
        assert.is_true(loop_rows[2].loop_closed)
        assert.are.equal("Closed 2", loop_rows[6].loop_title)
        assert.is_nil(find_row(rows, function(row)
            return row.loop_title == "Closed 1"
        end))

        local child_rows = {}
        for _, row in ipairs(rows) do
            if row.child_id == "child-1" or row.child_id == "child-2" then
                child_rows[#child_rows + 1] = row
            end
        end
        assert.are.equal(2, #child_rows)
        assert.are.equal("Worker A", child_rows[1].name)
        assert.are.equal("Worker B", child_rows[2].name)

        local active_line = SessionList.format_line(active, 0)
        assert.is_truthy(active_line:find("↻", 1, true))
        assert.is_truthy(active_line:find("Deploy watch", 1, true))
        assert.is_truthy(active_line:find("R23 running", 1, true))
        assert.is_truthy(active_line:find("23 轮", 1, true))
        local closed_line = SessionList.format_line(loop_rows[2], 0)
        assert.is_truthy(closed_line:find("finished", 1, true))
        assert.is_truthy(closed_line:find("9 轮", 1, true))

        local narrow, narrow_chunks = SessionList.format_line(active, 0, 42)
        assert.is_true(vim.fn.strdisplaywidth(narrow) <= 42)
        assert.is_truthy(narrow:find("↻", 1, true))
        assert.is_table(narrow_chunks)
    end)

    it("keeps loop rows visible regardless of subagent visibility filters", function()
        Config.setup({ subagent = { sessions_list = { show_dormant = false, show_completed = "none" } } })
        children_by_lineage["parent-1"] = {
            manifest_entry({ _id = "child-dormant", name = "Dormant", status = "dormant" }),
        }
        loop_state.active = {
            { id = "loop-a", title = "Visible loop", state = "waiting", iterations = 2, created_at = 1 },
        }

        local rows = build_rows()
        assert.are.equal(2, #rows)
        assert.is_true(rows[2].loop_group)
        assert.are.equal("Visible loop", rows[2].loop_title)
    end)

    it("jumps a loop row to the Loop Console without switching or reviving", function()
        children_by_lineage["parent-1"] = {
            manifest_entry({
                _id = "round-1",
                kind = "loop_round",
                loop_id = "loop-a",
                iteration = 5,
                name = "loop_round",
            }),
        }
        loop_state.active = {
            {
                id = "loop-a",
                title = "Deploy watch",
                state = "running",
                iterations = 5,
                round_status = "running",
                created_at = 1,
                round_session_id = "round-a-5",
                round_session_file = "/tmp/round-a-5.jsonl",
            },
        }
        SessionList.on_session_info_changed(wrapped, "Parent task")
        SessionList.open()
        assert.is_truthy(vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]:find("Parent task", 1, true))
        vim.api.nvim_win_set_cursor(0, { 2, 0 })

        for _, key in ipairs({ "<CR>", "a", "i" }) do
            local handler = vim.fn.maparg(key, "n", false, true).callback
            assert.is_function(handler)
            local ok, err = pcall(handler)
            assert.is_true(ok, tostring(err))
        end
        assert.are.equal(3, #console_calls)
        for _, call in ipairs(console_calls) do
            assert.are.equal(wrapped, call.session)
            assert.are.equal("loop-a", call.opts.loop_id)
        end
        -- o / p preview the current/latest round read-only instead of leaving
        -- the list; neither never touches sub-session switch/revive.
        for _, key in ipairs({ "o", "p" }) do
            local handler = vim.fn.maparg(key, "n", false, true).callback
            assert.is_function(handler)
            local ok, err = pcall(handler)
            assert.is_true(ok, tostring(err))
        end
        assert.are.equal(2, #viewer_calls.open_round)
        assert.are.equal(0, #viewer_calls.open)
        for _, call in ipairs(viewer_calls.open_round) do
            assert.are.equal("round-a-5", call.round.round_session_id)
            assert.are.equal("/tmp/round-a-5.jsonl", call.round.round_session_file)
        end
        assert.are.equal(0, subsessions_calls.switch_to)
        assert.are.equal(0, subsessions_calls.revive)
        assert.are.equal(0, subsessions_calls.close)

        -- Missing console module / open function degrades to a warning.
        package.loaded["pi.ui.loop_console"] = {}
        local ok = pcall(vim.fn.maparg("<CR>", "n", false, true).callback)
        assert.is_true(ok)
        assert.is_truthy(#notify_calls.warn > 0)
        assert.is_truthy(notify_calls.warn[#notify_calls.warn]:find("Loop Console", 1, true))

        -- x / r are safe no-ops on a loop group row and never touch loop data.
        local ok_x = pcall(vim.fn.maparg("x", "n", false, true).callback)
        assert.is_true(ok_x)
        assert.are.equal(0, subsessions_calls.close)
        assert.are.equal(0, manager_calls.close)
        assert.is_truthy(#notify_calls.info > 0)
        local ok_r = pcall(vim.fn.maparg("r", "n", false, true).callback)
        assert.is_true(ok_r)
        assert.is_nil(find_row(wrapped.rpc.sent, function(req)
            return req.type == "set_session_name"
        end))
    end)

    it("previews a loop row's latest round through open_round with fallbacks", function()
        children_by_lineage["parent-1"] = {
            manifest_entry({
                _id = "round-1",
                kind = "loop_round",
                loop_id = "loop-a",
                iteration = 23,
                name = "loop_round",
            }),
        }
        loop_state.active = {
            {
                id = "loop-a",
                title = "Deploy watch",
                state = "completed",
                iterations = 23,
                round_status = "completed",
                created_at = 1,
                round_session_id = "snap-round-id",
                round_session_file = "/tmp/snap-round.jsonl",
            },
        }
        loop_state.rounds["loop-a"] = {
            {
                loop_id = "loop-a",
                iteration = 23,
                title = "Deploy watch",
                status = "completed",
                round_session_id = "round-a-23",
                round_session_file = "/tmp/round-a-23.jsonl",
            },
        }
        SessionList.on_session_info_changed(wrapped, "Parent task")
        SessionList.open()
        vim.api.nvim_win_set_cursor(0, { 2, 0 })

        local ok = pcall(vim.fn.maparg("p", "n", false, true).callback)
        assert.is_true(ok)
        assert.are.equal(0, #viewer_calls.open)
        assert.are.equal(1, #viewer_calls.open_round)
        local first = viewer_calls.open_round[1]
        assert.are.equal("round-a-23", first.round.round_session_id)
        assert.are.equal("/tmp/round-a-23.jsonl", first.round.round_session_file)
        assert.are.equal(workspace, first.opts.cwd)
        assert.are.equal(0, subsessions_calls.switch_to)
        assert.are.equal(0, subsessions_calls.revive)

        -- No recorded rounds: construct the descriptor from the loop snapshot.
        viewer_calls.open_round = {}
        loop_state.rounds["loop-a"] = {}
        local ok_fallback = pcall(vim.fn.maparg("p", "n", false, true).callback)
        assert.is_true(ok_fallback)
        assert.are.equal(1, #viewer_calls.open_round)
        local fallback = viewer_calls.open_round[1].round
        assert.are.equal("loop-a", fallback.loop_id)
        assert.are.equal("Deploy watch", fallback.title)
        assert.are.equal(23, fallback.iteration)
        assert.are.equal("snap-round-id", fallback.round_session_id)
        assert.are.equal("/tmp/snap-round.jsonl", fallback.round_session_file)
        assert.are.equal("completed", fallback.status)

        -- No transcript anywhere: no viewer call, info notice, no crash.
        viewer_calls.open_round = {}
        loop_state.rounds["loop-a"] = {}
        loop_state.active[1].round_session_id = nil
        loop_state.active[1].round_session_file = nil
        SessionList._render()
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        local ok_empty = pcall(vim.fn.maparg("p", "n", false, true).callback)
        assert.is_true(ok_empty)
        assert.are.equal(0, #viewer_calls.open_round)
        assert.is_truthy(#notify_calls.info > 0)
        assert.is_truthy(notify_calls.info[#notify_calls.info]:find("No round transcript", 1, true))
    end)

    it("renders projected R/M rows, summary priority, 42-column fit and no ghost running", function()
        local tab = vim.api.nvim_get_current_tabpage()
        wrapped.tab = tab
        children_by_lineage["parent-1"] = {
            manifest_entry({
                _id = "round-1",
                kind = "loop_round",
                loop_id = "loop-a",
                iteration = 2,
                name = "loop_round",
            }),
        }
        loop_state.active = {
            {
                id = "loop-a",
                title = "Deploy watch",
                state = "running",
                iterations = 2,
                max_iterations = 7,
                round_status = "running",
                created_at = 1,
                round_session_id = "round-a-2",
                round_session_file = "/tmp/round-a-2.jsonl",
                workspace = workspace,
                model = "anthropic/claude-loop",
                thinking_level = "high",
            },
        }
        local rows = build_rows()
        local active = find_row(rows, function(row)
            return row.loop_group
        end)
        assert.is_not_nil(active)
        assert.are.equal(7, active.loop_max_iterations)
        assert.are.equal("running", active.loop_round_status)
        local line, chunks = SessionList.format_line(active, 0)
        assert.is_truthy(line:find("Deploy watch", 1, true), line)
        assert.is_truthy(line:find("R2/7 running", 1, true), line)
        assert.is_nil(line:find("loop-a", 1, true), line)
        local allowed = {
            PiLoopCardTitle = true,
            PiLoopCardMeta = true,
            PiLoopCardResult = true,
            PiLoopCardError = true,
            PiLoopCardWarn = true,
            PiLoopCardMuted = true,
            PiLoopRoundRunning = true,
            PiLoopRoundSuccess = true,
            PiLoopRoundFailed = true,
            PiLoopRoundAborted = true,
            PiLoopRoundInterrupted = true,
        }
        for _, chunk in ipairs(chunks) do
            assert.is_true(allowed[chunk[3]] == true, "unexpected highlight " .. tostring(chunk[3]))
        end
        local narrow, narrow_chunks = SessionList.format_line(active, 0, 42)
        assert.is_true(vim.fn.strdisplaywidth(narrow) <= 42)
        assert.is_truthy(narrow:find("Deploy watch", 1, true), narrow)
        assert.is_table(narrow_chunks)

        -- History-only closed loop with a stale `running` ledger round must be
        -- projected as not running.
        loop_state.active = {}
        loop_state.history = {
            loops = {
                old = {
                    id = "old",
                    title = "Old task",
                    max_iterations = 5,
                    closed_at = 500,
                    close_reason = "finished",
                },
            },
            rounds = {
                old = {
                    {
                        loop_id = "old",
                        iteration = 3,
                        status = "running",
                        title = "Old task",
                        headline = "All green",
                        excerpt = "ignored excerpt",
                        round_session_file = "/tmp/old-3.jsonl",
                    },
                },
            },
            events = {},
        }
        local closed_rows = build_rows()
        local closed = find_row(closed_rows, function(row)
            return row.loop_group and row.loop_id == "old"
        end)
        assert.is_not_nil(closed)
        assert.is_true(closed.loop_closed)
        assert.are.not_equal("busy", closed.status)
        assert.are.not_equal("running", closed.loop_round_status)
        local closed_line = SessionList.format_line(closed, 0)
        assert.is_truthy(closed_line:find("Old task", 1, true), closed_line)
        assert.is_truthy(closed_line:find("R3/5 finished", 1, true), closed_line)
        assert.is_nil(closed_line:find("running", 1, true), closed_line)
        -- Existing round summary wins (headline over excerpt) when present.
        assert.is_truthy(closed_line:find("All green", 1, true), closed_line)
        assert.is_nil(closed_line:find("ignored excerpt", 1, true), closed_line)
    end)

    it("previews a loop row through the projected current/latest round descriptor", function()
        children_by_lineage["parent-1"] = {
            manifest_entry({
                _id = "round-1",
                kind = "loop_round",
                loop_id = "loop-a",
                iteration = 6,
                name = "loop_round",
            }),
        }
        loop_state.active = {
            {
                id = "loop-a",
                title = "Deploy watch",
                state = "running",
                iterations = 6,
                max_iterations = 9,
                round_status = "running",
                created_at = 1,
                workspace = workspace,
                model = "anthropic/claude-loop",
                thinking_level = "high",
            },
        }
        package.loaded["pi.loop"].view = function()
            return {
                loop_id = "loop-a",
                current_round = {
                    loop_id = "loop-a",
                    iteration = 6,
                    title = "Deploy watch",
                    status = "running",
                    session_id = "round-a-6",
                    session_file = "/tmp/round-a-6.jsonl",
                    workspace = workspace,
                    model = "anthropic/claude-loop",
                    thinking_level = "high",
                },
                latest_round = {
                    loop_id = "loop-a",
                    iteration = 5,
                    title = "Deploy watch",
                    status = "completed",
                    session_id = "round-a-5",
                    session_file = "/tmp/round-a-5.jsonl",
                },
            }
        end
        SessionList.on_session_info_changed(wrapped, "Parent task")
        SessionList.open()
        vim.api.nvim_win_set_cursor(0, { 2, 0 })
        local ok_o = pcall(vim.fn.maparg("o", "n", false, true).callback)
        local ok_p = pcall(vim.fn.maparg("p", "n", false, true).callback)
        assert.is_true(ok_o)
        assert.is_true(ok_p)
        assert.are.equal(2, #viewer_calls.open_round)
        for _, call in ipairs(viewer_calls.open_round) do
            assert.are.equal("loop-a", call.round.loop_id)
            assert.are.equal(6, call.round.iteration)
            assert.are.equal("Deploy watch", call.round.title)
            assert.are.equal("round-a-6", call.round.session_id)
            assert.are.equal("/tmp/round-a-6.jsonl", call.round.session_file)
            assert.are.equal(workspace, call.round.workspace)
            assert.are.equal("anthropic/claude-loop", call.round.model)
            assert.are.equal("high", call.round.thinking_level)
        end
        assert.are.equal(0, subsessions_calls.switch_to)
        assert.are.equal(0, subsessions_calls.revive)
    end)

    it("leaves sessions without loops unchanged and degrades when pi.loop is missing", function()
        children_by_lineage["parent-1"] = {
            manifest_entry({ _id = "child-1", name = "Worker A" }),
        }
        local plain = build_rows()
        assert.are.equal(2, #plain)
        assert.is_true(plain[1].has_children)
        assert.are.equal(1, plain[1].child_count)
        assert.are.equal("child-1", plain[2].child_id)
        assert.are.equal("  └─ ● Worker A", SessionList.format_line(plain[2], 0))
        assert.is_nil(plain[2].loop_group)

        -- Missing module: loop_round children still filtered, normal child kept,
        -- no loop row and no error.
        children_by_lineage["parent-1"] = {
            manifest_entry({
                _id = "round-1",
                kind = "loop_round",
                loop_id = "loop-a",
                iteration = 1,
                name = "loop_round",
            }),
            manifest_entry({ _id = "child-1", name = "Worker A" }),
        }
        package.loaded["pi.loop"] = "missing"
        local missing = build_rows()
        assert.are.equal(2, #missing)
        assert.is_nil(missing[2].loop_group)
        assert.are.equal("child-1", missing[2].child_id)

        -- Erroring loop module functions are caught as well.
        package.loaded["pi.loop"] = {
            list = function()
                error("boom")
            end,
            history = function()
                error("boom")
            end,
            rounds = function()
                error("boom")
            end,
        }
        local ok = pcall(build_rows)
        assert.is_true(ok)
    end)
end)
