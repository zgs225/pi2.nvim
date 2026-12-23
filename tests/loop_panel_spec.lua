-- Loops panel (:PiLoop) UI — lua/pi/ui/loops.lua.
--
-- Hermetic: session manager and core pi.loop are stubbed, so no RPC process,
-- loop scheduler or user data directory is touched. Covers empty states and
-- metrics, compact task-list rows from the Loop.views projection, row
-- formatting/highlights, buffer-local keymaps and actions, help overlay,
-- pause/resume and preview removal, auto-open/auto-close with focus deferral,
-- shared buffer per-tab windows, sidebar docking, timer lifecycle and _reset.

local Config = require("pi.config")
local Sidebar = require("pi.ui.sidebar")
local LoopView = require("pi.loop_view")

-- Stub session manager + core before the panel is required (the panel itself
-- lazy-requires both, but specs should never reach the real implementations).
local saved_manager = package.loaded["pi.sessions.manager"]
local saved_loop = package.loaded["pi.loop"]
local saved_form = package.loaded["pi.ui.loop_form"]
local sessions_by_tab = {}
local manager_stub = {
    get_for_tab = function(tab)
        return sessions_by_tab[tab]
    end,
}
local loops_by_session = {}
local api_calls = {}
local form_calls = {}
local views_calls = 0
local list_calls = 0
local core_stub = {}
local now = 0

local function install_stubs()
    package.loaded["pi.sessions.manager"] = manager_stub
    package.loaded["pi.loop"] = core_stub
    package.loaded["pi.ui.loop_form"] = {
        open = function(opts)
            form_calls[#form_calls + 1] = opts
            return true
        end,
    }
end

local function restore_stubs()
    package.loaded["pi.sessions.manager"] = saved_manager
    package.loaded["pi.loop"] = saved_loop
    package.loaded["pi.ui.loop_form"] = saved_form
end

local function find_loop(session, id)
    for _, loop in ipairs(loops_by_session[session] or {}) do
        if loop.id == id then
            return loop
        end
    end
    return nil
end

--- Install the default stub core methods (each test starts from these).
local function install_core_defaults()
    core_stub.now_ms = function()
        return now
    end
    core_stub.list = function(session)
        list_calls = list_calls + 1
        return loops_by_session[session] or {}
    end
    core_stub.views = function(session, opts)
        views_calls = views_calls + 1
        local out = {}
        local t = type(opts) == "table" and opts.now or now
        for _, loop in ipairs(loops_by_session[session] or {}) do
            local rounds = type(loop.rounds) == "table" and loop.rounds or {}
            out[#out + 1] = LoopView.build({ live = true, loop = loop, rounds = rounds }, { now = t })
        end
        return out
    end
    core_stub.pause = function(session, id)
        api_calls[#api_calls + 1] = { name = "pause", session = session, id = id }
        local loop = find_loop(session, id)
        if loop then
            loop.state = "paused"
        end
        return loop
    end
    core_stub.resume = function(session, id)
        api_calls[#api_calls + 1] = { name = "resume", session = session, id = id }
        local loop = find_loop(session, id)
        if loop then
            loop.state = "waiting"
            loop.next_due_at = now
        end
        return loop
    end
    core_stub.run_now = function(session, id)
        api_calls[#api_calls + 1] = { name = "run_now", session = session, id = id }
        return find_loop(session, id)
    end
    core_stub.stop = function(session, id)
        api_calls[#api_calls + 1] = { name = "stop", session = session, id = id }
        local list = loops_by_session[session] or {}
        for i, loop in ipairs(list) do
            if loop.id == id then
                table.remove(list, i)
                return loop
            end
        end
        return { id = id }
    end
end

install_stubs()
install_core_defaults()
local Panel = require("pi.ui.loops")

---@type [string, string][] expected help table (the contract's exact lines)
local EXPECTED_HELP = {
    { "<CR>", "Open the Loop Console on the selected loop" },
    { "o", "Open the selected loop's current/latest round (read-only)" },
    { "a, i", "Return to chat and type at the prompt's end" },
    { "p, <Space>", "Pause / resume the loop under the cursor" },
    { "e", "Run the loop under the cursor once now" },
    { "n", "New loop (interactive form)" },
    { "x", "Stop the loop under the cursor (current round continues)" },
    { "R", "Refresh the list" },
    { "q", "Close the list" },
    { "?", "Toggle this help" },
}

describe("loops panel", function()
    local original_loop_config = Config.options.loop
    local original_confirm = vim.fn.confirm
    local original_notify = vim.notify
    local original_set_lines = vim.api.nvim_buf_set_lines
    local original_new_timer = vim.uv.new_timer
    local original_win_get_width = vim.api.nvim_win_get_width
    -- The headless 80x24 test editor caps a configured 60-column panel to 40%
    -- of the screen (32 cells). The existing row assertions expect the legacy
    -- 80-column minimum render width, so mock the panel's window width to 80
    -- by default; narrow-window tests override `test_panel_width`.
    local test_panel_width = 80
    local function install_win_width_mock()
        vim.api.nvim_win_get_width = function(win)
            local ok, b = pcall(vim.api.nvim_win_get_buf, win)
            if ok and test_panel_width and vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "pi-loops" then
                return test_panel_width
            end
            return original_win_get_width(win)
        end
    end

    ---@type pi.TabId
    local tab
    ---@type table fake session
    local session
    ---@type any[]
    local chat_calls = {}

    ---@param id string?
    ---@return table
    local function new_session(id)
        local calls = {}
        local s = {
            id = id or "sess-loops",
            _calls = calls,
        }
        s.chat = {
            ensure_shown_and_focus_prompt = function(self)
                calls[#calls + 1] = { name = "focus_prompt", self = self }
            end,
            ensure_shown_and_focus_prompt_at_end = function(self)
                calls[#calls + 1] = { name = "focus_prompt_at_end", self = self }
            end,
        }
        return s
    end

    ---@param fields table?
    ---@return pi.Loop
    local function make_loop(fields)
        local base = {
            id = "abc12345",
            prompt = "check the build",
            interval_ms = 300000,
            created_at = now - 600000,
            expires_at = now + 30 * 24 * 60 * 60 * 1000,
            iterations = 1,
            state = "waiting",
            next_due_at = now + 300000,
            consecutive_failures = 0,
        }
        return vim.tbl_extend("force", base, fields or {})
    end

    ---@param loop table
    ---@return pi.LoopView
    local function make_view(loop)
        local rounds = type(loop.rounds) == "table" and loop.rounds or {}
        return LoopView.build({ live = true, loop = loop, rounds = rounds }, { now = now })
    end

    ---@return pi.TabId
    local function current_tab()
        return vim.api.nvim_get_current_tabpage()
    end

    ---@return integer?
    local function panel_win()
        return Panel.win(current_tab())
    end

    ---@return integer?
    local function panel_buf()
        local win = panel_win()
        return win and vim.api.nvim_win_get_buf(win) or nil
    end

    ---@return string[]
    local function panel_lines()
        local b = panel_buf()
        if not b then
            return {}
        end
        return vim.api.nvim_buf_get_lines(b, 0, -1, false)
    end

    ---@return string
    local function panel_text()
        return table.concat(panel_lines(), "\n")
    end

    ---@param key string
    local function press(key)
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "x", false)
    end

    ---@param index integer 1-based row index
    local function cursor_on_row(index)
        local win = panel_win()
        assert.is_not_nil(win)
        vim.api.nvim_set_current_win(win)
        vim.api.nvim_win_set_cursor(win, { Panel._header_lines() + index, 0 })
    end

    ---@param ft string
    ---@return integer?, integer?
    local function find_win_by_ft(ft)
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_is_valid(win) then
                local b = vim.api.nvim_win_get_buf(win)
                if vim.bo[b].filetype == ft then
                    return win, b
                end
            end
        end
        return nil, nil
    end

    ---@param lnum integer 1-based line
    ---@param ns_name string?
    ---@return table<string, boolean>
    local function hls_on_line(lnum, ns_name)
        local b = panel_buf()
        local ns = vim.api.nvim_create_namespace(ns_name or "pi-loops-list")
        local groups = {}
        for _, mark in
            ipairs(vim.api.nvim_buf_get_extmarks(b, ns, { lnum - 1, 0 }, { lnum - 1, -1 }, { details = true }))
        do
            local hl = mark[4] and mark[4].hl_group
            if hl then
                groups[hl] = true
            end
        end
        return groups
    end

    before_each(function()
        Panel._reset()
        install_stubs()
        install_core_defaults()
        vim.fn.confirm = original_confirm
        vim.notify = original_notify
        vim.api.nvim_buf_set_lines = original_set_lines
        vim.uv.new_timer = original_new_timer
        test_panel_width = 80
        install_win_width_mock()
        Config.options.loop = {
            default_interval_ms = 600000,
            max_consecutive_failures = 3,
            panel = {
                position = "right",
                width = 60,
                height = 0.35,
                order = 1,
                auto_open = false,
                open_with_chat = false,
            },
        }
        now = 1000000
        tab = current_tab()
        session = new_session("sess-loops")
        sessions_by_tab = { [tab] = session }
        loops_by_session = {}
        api_calls = {}
        form_calls = {}
        views_calls = 0
        list_calls = 0
        chat_calls = session._calls
    end)

    after_each(function()
        Panel._reset()
        vim.fn.confirm = original_confirm
        vim.notify = original_notify
        vim.api.nvim_buf_set_lines = original_set_lines
        vim.uv.new_timer = original_new_timer
        vim.api.nvim_win_get_width = original_win_get_width
        Config.options.loop = original_loop_config
        sessions_by_tab = {}
        loops_by_session = {}
        api_calls = {}
        -- Close leftover panels/floats and extra tabs from a failed test.
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_is_valid(win) then
                local b = vim.api.nvim_win_get_buf(win)
                local ft = vim.bo[b].filetype
                if ft == "pi-loops" or ft == "pi-loops-preview" or ft == "pi-dialog" then
                    pcall(vim.api.nvim_win_close, win, true)
                end
            end
        end
        while vim.fn.tabpagenr("$") > 1 do
            local count = vim.fn.tabpagenr("$")
            pcall(vim.cmd, "tabclose")
            if vim.fn.tabpagenr("$") >= count then
                break
            end
        end
        restore_stubs()
    end)

    describe("rendering and empty state", function()
        it("opens the shared buffer with the no-session empty state", function()
            sessions_by_tab = {}
            Panel.open()
            local win = panel_win()
            assert.is_not_nil(win)
            local b = vim.api.nvim_win_get_buf(win)
            assert.equals("pi://loops", vim.api.nvim_buf_get_name(b))
            assert.equals("pi-loops", vim.bo[b].filetype)
            assert.equals("nofile", vim.bo[b].buftype)
            assert.is_false(vim.bo[b].modifiable)

            local lines = panel_lines()
            assert.equals("", lines[1])
            assert.equals("  Loops", lines[2])
            local text = panel_text()
            assert.is_truthy(text:find("no session in this tab", 1, true))
            assert.is_truthy(text:find("open one from :PiSessions", 1, true))
            assert.is_truthy(text:find("? help · q close", 1, true))
            assert.is_true(hls_on_line(2).PiPanelTitle)
        end)

        it("shows the no-active-loops empty state for a session", function()
            Panel.open()
            assert.equals("  Loops", panel_lines()[2])
            local text = panel_text()
            assert.is_truthy(text:find("no active loops", 1, true))
            assert.is_truthy(text:find("start one with /loop or n", 1, true))
            assert.is_truthy(text:find("? help · q close", 1, true))
        end)

        it("renders the active/paused metric", function()
            loops_by_session[session] = {
                make_loop({ id = "a1", state = "waiting" }),
                make_loop({ id = "a2", state = "running" }),
                make_loop({ id = "p1", state = "paused" }),
            }
            Panel.open()
            assert.equals("  Loops · 2 active · 1 paused", panel_lines()[2])

            loops_by_session[session] = {
                make_loop({ id = "p1", state = "paused" }),
                make_loop({ id = "p2", state = "paused" }),
            }
            Panel._render()
            assert.equals("  Loops · 2 paused", panel_lines()[2])

            loops_by_session[session] = { make_loop({ id = "a1", state = "waiting" }) }
            Panel._render()
            assert.equals("  Loops · 1 active", panel_lines()[2])
        end)

        it("renders compact task rows from the Loop.views projection", function()
            loops_by_session[session] = {
                make_loop({
                    id = "run00001",
                    prompt = "run the test suite\nwith details",
                    state = "running",
                    iterations = 2,
                    max_iterations = 5,
                    last_started_at = now - 5000,
                    next_due_at = nil,
                    rounds = {
                        {
                            loop_id = "run00001",
                            iteration = 1,
                            status = "completed",
                            headline = "All checks green",
                            settled_at = now - 40000,
                            started_at = now - 45000,
                        },
                    },
                }),
                make_loop({
                    id = "wait0002",
                    prompt = string.rep("x", 100),
                    state = "waiting",
                    iterations = 1,
                    next_due_at = now + 90000,
                }),
                make_loop({
                    id = "pause003",
                    prompt = "nightly",
                    state = "paused",
                    iterations = 1,
                    paused_reason = "aborted by user",
                    consecutive_failures = 3,
                }),
            }
            Panel.open()
            local lines = panel_lines()
            local header = Panel._header_lines()
            local running_row = lines[header + 1]
            local waiting_row = lines[header + 2]
            local paused_row = lines[header + 3]

            assert.is_truthy(running_row:find("running", 1, true))
            assert.is_truthy(running_row:find("5s", 1, true))
            assert.is_truthy(running_row:find(Panel.spinner_frame(0), 1, true))
            assert.is_truthy(running_row:find("run the test suite", 1, true))
            assert.is_truthy(running_row:find("R2/5", 1, true))
            assert.is_truthy(running_row:find("All checks green", 1, true))
            assert.is_nil(running_row:find("run00001", 1, true), "rows never show the raw loop id")
            assert.is_nil(running_row:find("with details", 1, true), "rows never show the full prompt")

            assert.is_truthy(waiting_row:find("waiting", 1, true))
            assert.is_truthy(waiting_row:find("next in 1m 30s", 1, true))
            assert.is_truthy(waiting_row:find("R1", 1, true))
            assert.is_truthy(waiting_row:find("…", 1, true), "long title is truncated")
            assert.is_nil(waiting_row:find("wait0002", 1, true))

            assert.is_truthy(paused_row:find("paused", 1, true))
            assert.is_truthy(paused_row:find("aborted by user", 1, true))
            assert.is_truthy(paused_row:find("3 failures", 1, true))
            assert.is_nil(paused_row:find("pause003", 1, true))

            assert.is_true(hls_on_line(header + 1).PiLoopsListRunning)
            assert.is_true(hls_on_line(header + 2).PiLoopsListWaiting)
            assert.is_true(hls_on_line(header + 3).PiLoopsListFailure)
            assert.is_true(hls_on_line(header + 2).PiLoopsListDotDim)

            -- Only the running row gets the PiLoopsListCurrent extmark on its dot.
            local current_ns = vim.api.nvim_create_namespace("pi-loops-current")
            local function current_marks_on(lnum)
                return vim.api.nvim_buf_get_extmarks(
                    panel_buf(),
                    current_ns,
                    { lnum - 1, 0 },
                    { lnum - 1, -1 },
                    { details = true }
                )
            end
            local running_marks = current_marks_on(header + 1)
            assert.equals(1, #running_marks)
            assert.equals("PiLoopsListCurrent", running_marks[1][4].hl_group)
            assert.is_true(running_marks[1][4].end_col > running_marks[1][3])
            assert.equals(0, #current_marks_on(header + 2))
            assert.equals(0, #current_marks_on(header + 3))

            local rows = Panel._rows()
            assert.equals(3, #rows)
            assert.equals("run00001", rows[1].view.loop_id)
            assert.is_nil(rows[1].loop, "rows hold only the projected view")
        end)

        it("truncates UTF-8 and emoji titles by display width with clamped chunks", function()
            local view = make_view(make_loop({
                id = "utf80001",
                prompt = string.rep("你好👩‍💻", 20),
                state = "running",
                last_started_at = now - 3000,
                next_due_at = nil,
            }))
            for _, width in ipairs({ 42, 48, 60 }) do
                local line, chunks = Panel.format_line(view, 0, width, now)
                assert.is_true(
                    vim.fn.strdisplaywidth("  " .. line) <= width,
                    "line exceeds width " .. width .. ": " .. line
                )
                assert.is_truthy(line:find("…", 1, true), "wide title is truncated with an ellipsis")
                for _, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                end
            end
        end)

        it("formats a row within the width budget and animates the spinner", function()
            local view = make_view(make_loop({
                id = "long0001",
                prompt = string.rep("y", 200),
                state = "running",
                iterations = 1,
                last_started_at = now - 1000,
                next_due_at = nil,
            }))
            local line0, chunks0 = Panel.format_line(view, 0, 40, now)
            assert.is_true(vim.fn.strdisplaywidth("  " .. line0) <= 40)
            assert.is_truthy(line0:find("…", 1, true))
            assert.is_truthy(line0:find(Panel.spinner_frame(0), 1, true))
            assert.is_truthy(line0:find("R1", 1, true))
            assert.equals("PiLoopsListRunning", chunks0[1][3])
            assert.equals("PiLoopsListRunning", chunks0[2][3])
            assert.equals("PiLoopsListRunning", chunks0[3][3])
            assert.equals("PiLoopsListDotDim", chunks0[#chunks0][3])

            local line1 = Panel.format_line(view, 1, 40, now)
            assert.is_truthy(line1:find(Panel.spinner_frame(1), 1, true))
            assert.are_not.equal(line0, line1)
        end)

        it("uses the paused/failure dot groups and does not show failures while running", function()
            assert.equals("PiLoopsListPaused", Panel.dot_hl(make_view(make_loop({ state = "paused" }))))
            local failed = make_view(make_loop({ state = "waiting", consecutive_failures = 1 }))
            assert.equals("PiLoopsListFailure", Panel.dot_hl(failed))
            local running = make_view(make_loop({ state = "running", consecutive_failures = 2 }))
            assert.equals("PiLoopsListRunning", Panel.dot_hl(running))
        end)

        it("derives the fixed task title from the prompt or title and sanitizes it", function()
            local from_prompt = make_view(make_loop({ prompt = "check the build\nsecond line" }))
            assert.equals("check the build", from_prompt.title)

            local explicit = make_view(make_loop({ prompt = "raw prompt", title = "Release Watch" }))
            assert.equals("Release Watch", explicit.title)
            local explicit_line = Panel.format_line(explicit, 0, 120, now)
            assert.is_truthy(explicit_line:find("Release Watch", 1, true))
            assert.is_nil(explicit_line:find("raw prompt", 1, true))

            local dirty = make_view(make_loop({
                prompt = "check",
                title = "\27[31mDirty\27[0m\nTitle",
            }))
            local dirty_line = Panel.format_line(dirty, 0, 120, now)
            assert.is_truthy(dirty_line:find("Dirty Title", 1, true))
            assert.is_nil(dirty_line:find("\27", 1, true))

            local blank = make_view(make_loop({ prompt = "" }))
            local blank_line = Panel.format_line(blank, 0, 120, now)
            assert.is_truthy(blank_line:find("Fresh loop", 1, true))
        end)

        it("shows iterations and the latest result summary, dropping detail as the panel narrows", function()
            local loop = make_loop({
                id = "summary01",
                title = "Build Watch",
                prompt = "run the build",
                state = "waiting",
                iterations = 2,
                max_iterations = 5,
                next_due_at = now + 60000,
                rounds = {
                    {
                        loop_id = "summary01",
                        iteration = 1,
                        status = "completed",
                        headline = "All tests pass",
                        settled_at = now - 5000,
                        started_at = now - 10000,
                    },
                },
            })
            local view = make_view(loop)
            local wide, wide_chunks = Panel.format_line(view, 0, 100, now)
            assert.is_true(vim.fn.strdisplaywidth("  " .. wide) <= 100)
            assert.is_truthy(wide:find("Build Watch", 1, true))
            assert.is_truthy(wide:find("R2/5", 1, true))
            assert.is_truthy(wide:find("All tests pass", 1, true))
            assert.equals("PiLoopsListDotDim", wide_chunks[#wide_chunks][3])

            local failed_view = make_view(make_loop({
                id = "failed01",
                title = "Broken Build",
                prompt = "run the build",
                state = "waiting",
                iterations = 2,
                next_due_at = now + 60000,
                rounds = {
                    {
                        loop_id = "failed01",
                        iteration = 2,
                        status = "failed",
                        error = "npm test exited 1",
                        settled_at = now - 5000,
                        started_at = now - 10000,
                    },
                },
            }))
            local failed_line, failed_chunks = Panel.format_line(failed_view, 0, 120, now)
            assert.is_truthy(failed_line:find("npm test exited 1", 1, true))
            assert.is_truthy(failed_line:find("R2", 1, true))
            assert.is_nil(failed_line:find("R2/", 1, true), "no max iterations renders R<n> alone")
            assert.equals("PiLoopsListFailure", failed_chunks[#failed_chunks][3])

            local medium = Panel.format_line(view, 0, 42, now)
            assert.is_true(vim.fn.strdisplaywidth("  " .. medium) <= 42)
            assert.is_truthy(medium:find("Build", 1, true))
            assert.is_truthy(medium:find("…", 1, true))
            assert.is_truthy(medium:find("R2/5", 1, true))
            assert.is_nil(medium:find("All tests pass", 1, true), "summary is dropped before the title")

            local compact = Panel.format_line(view, 0, 20, now)
            assert.is_true(vim.fn.strdisplaywidth("  " .. compact) <= 20)
            assert.is_truthy(compact:find("waiting", 1, true))
            assert.is_nil(compact:find("Build Watch", 1, true))
            assert.is_nil(compact:find("R2/5", 1, true))
        end)

        it("omits raw ids, full prompts and legacy metadata from compact rows", function()
            local loop = make_loop({
                id = "raw00001",
                prompt = "Build Watch\nwith extra details",
                prompt_source = "project",
                prompt_path = ".pi/loop.md",
                prompt_truncated = true,
                cron = "0 9 * * 1-5",
                tz = "Asia/Shanghai",
                self_paced = true,
                last_delay_ms = 180000,
                last_delay_source = "marker",
                last_delay_reason = "waiting for CI",
                context = "fresh",
                round_status = "completed",
                round_session_id = "abcdef1234567890",
                round_session_file = "/tmp/round.jsonl",
                state = "waiting",
                iterations = 1,
                max_iterations = 2,
                next_due_at = now + 300000,
            })
            loop.interval_ms = nil
            local line = Panel.format_line(make_view(loop), 0, 160, now)
            assert.is_truthy(line:find("Build Watch", 1, true))
            assert.is_truthy(line:find("R1/2", 1, true))
            assert.is_truthy(line:find("next in 5m", 1, true))
            for _, needle in ipairs({
                "raw00001",
                "with extra details",
                "source=",
                "prompt path",
                "path=",
                "cron=",
                "tz=",
                "pace=",
                "last_delay=",
                "delay_source=",
                "reason=",
                "context=",
                "round=",
                "round_id=",
                "abcdef1234567890",
                "/tmp/round.jsonl",
            }) do
                assert.is_nil(line:find(needle, 1, true), "unexpected metadata '" .. needle .. "': " .. line)
            end
        end)

        it("caps the wide title at ~40 columns and keeps chunks valid across widths", function()
            local loop = make_loop({
                id = "wide0001",
                title = string.rep("W", 80),
                prompt = "wide title task",
                state = "waiting",
                iterations = 2,
                max_iterations = 5,
                next_due_at = now + 300000,
                rounds = {
                    {
                        loop_id = "wide0001",
                        iteration = 1,
                        status = "completed",
                        headline = string.rep("R", 80),
                        settled_at = now - 1000,
                        started_at = now - 5000,
                    },
                },
            })
            local view = make_view(loop)
            local function max_run(text, ch)
                local best, run = 0, 0
                for i = 1, #text do
                    if text:sub(i, i) == ch then
                        run = run + 1
                        if run > best then
                            best = run
                        end
                    else
                        run = 0
                    end
                end
                return best
            end

            local wide = Panel.format_line(view, 0, 160, now)
            assert.is_true(vim.fn.strdisplaywidth("  " .. wide) <= 160)
            assert.is_truthy(wide:find("R2/5", 1, true))
            assert.is_true(max_run(wide, "W") <= 40, "title stays within the ~40-column cap")
            assert.is_true(max_run(wide, "W") >= 8)
            assert.is_truthy(wide:find("…", 1, true))

            for _, width in ipairs({ 160, 120, 100, 60, 42, 20, 16 }) do
                local line, chunks = Panel.format_line(view, 0, width, now)
                assert.is_true(
                    vim.fn.strdisplaywidth("  " .. line) <= width,
                    "line exceeds width " .. width .. ": " .. line
                )
                for i, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                    if i > 1 then
                        assert.is_true(chunk[1] >= chunks[i - 1][2])
                    end
                end
                assert.equals(Panel.dot_hl(view), chunks[1][3])
            end

            local medium = Panel.format_line(view, 0, 42, now)
            assert.is_truthy(medium:find("W", 1, true))
            assert.is_truthy(medium:find("R2/5", 1, true))
            assert.is_nil(medium:find("RRRR", 1, true), "summary is dropped before the title")

            local compact, compact_chunks = Panel.format_line(view, 0, 16, now)
            assert.is_truthy(compact:find("waiting", 1, true))
            assert.is_truthy(compact:find("…", 1, true))
            assert.is_nil(compact:find("W", 1, true))
            assert.is_nil(compact:find("R2/5", 1, true))
            assert.equals(Panel.dot_hl(view), compact_chunks[#compact_chunks][3])
        end)
    end)

    describe("buffer safety", function()
        it("sets undolevels=-1 on the shared buffer", function()
            Panel.open()
            assert.equals(-1, vim.bo[panel_buf()].undolevels)
        end)

        it("restores modifiable and notifies when rendering fails", function()
            loops_by_session[session] = { make_loop() }
            Panel.open()
            local b = panel_buf()
            assert.is_false(vim.bo[b].modifiable)

            local notified = {}
            vim.notify = function(msg, level, opts)
                notified[#notified + 1] = { msg = msg, level = level, opts = opts }
            end
            vim.api.nvim_buf_set_lines = function()
                error("simulated set_lines failure")
            end
            local ok, err = pcall(Panel._render)
            vim.api.nvim_buf_set_lines = original_set_lines
            vim.notify = original_notify

            assert.is_true(ok, tostring(err))
            assert.is_false(vim.bo[b].modifiable)
            assert.equals(1, #notified)
            assert.equals(vim.log.levels.WARN, notified[1].level)
            assert.is_truthy(notified[1].msg:find("Loops panel render failed", 1, true))
        end)
    end)

    describe("keymaps and actions", function()
        it("binds the approved buffer-local keys with descriptions", function()
            Panel.open()
            local b = panel_buf()
            local expected = {
                ["<CR>"] = "Open the Loop Console on the selected loop",
                o = "Open the selected loop's current/latest round (read-only)",
                a = "Return to chat and type at the prompt's end",
                i = "Return to chat and type at the prompt's end",
                ["<Space>"] = "Pause / resume the loop under the cursor",
                e = "Run the loop under the cursor once now",
                n = "New loop (interactive form)",
                p = "Pause / resume the loop under the cursor",
                x = "Stop the loop under the cursor (current round continues)",
                R = "Refresh the list",
                q = "Close the list",
                ["?"] = "Toggle this help",
            }
            local seen = {}
            for _, map in ipairs(vim.api.nvim_buf_get_keymap(b, "n")) do
                local lhs = map.lhs == " " and "<Space>" or map.lhs
                seen[lhs] = map
            end
            for lhs, desc in pairs(expected) do
                assert.is_not_nil(seen[lhs], "missing keymap " .. lhs)
                assert.equals(desc, seen[lhs].desc)
                local vim_map = vim.fn.maparg(lhs, "n", false, true)
                assert.equals(1, vim_map.buffer, lhs .. " must be buffer-local")
            end
            for lhs in pairs(seen) do
                assert.is_truthy(expected[lhs], "unexpected keymap " .. lhs)
            end
        end)

        it("<CR> opens the Loop Console on the selected loop and o opens its latest round read-only", function()
            local saved_console = package.loaded["pi.ui.loop_console"]
            local saved_viewer = package.loaded["pi.ui.subsession_viewer"]
            local console_calls = {}
            local round_calls = {}
            package.loaded["pi.ui.loop_console"] = {
                open = function(s, opts)
                    console_calls[#console_calls + 1] = { session = s, opts = opts }
                    return 1
                end,
            }
            package.loaded["pi.ui.subsession_viewer"] = {
                open_round = function(round, opts)
                    round_calls[#round_calls + 1] = { round = round, opts = opts }
                    return true
                end,
            }
            local round = {
                loop_id = "roundloop",
                iteration = 2,
                status = "completed",
                round_session_id = "round-sess-2",
                round_session_file = "/tmp/round-2.jsonl",
                started_at = now - 10000,
                ended_at = now - 5000,
                headline = "done",
            }
            loops_by_session[session] = {
                make_loop({ id = "roundloop", iterations = 2, rounds = { round } }),
            }
            Panel.open()
            cursor_on_row(1)
            press("<CR>")
            assert.equals(1, #console_calls)
            assert.equals(session, console_calls[1].session)
            assert.same({ loop_id = "roundloop" }, console_calls[1].opts)
            assert.is_not_nil(panel_win(), "<CR> keeps the panel open")
            cursor_on_row(1)
            press("o")
            assert.equals(1, #round_calls)
            local descriptor = round_calls[1].round
            assert.equals("roundloop", descriptor.loop_id)
            assert.equals(2, descriptor.iteration)
            assert.equals("completed", descriptor.status)
            assert.equals("round-sess-2", descriptor.session_id)
            assert.equals("/tmp/round-2.jsonl", descriptor.session_file)
            assert.equals(session.cwd, round_calls[1].opts.cwd)
            package.loaded["pi.ui.loop_console"] = saved_console
            package.loaded["pi.ui.subsession_viewer"] = saved_viewer
        end)

        it("a and i close the panel and focus the prompt at its end", function()
            loops_by_session[session] = { make_loop() }
            for _, key in ipairs({ "a", "i" }) do
                Panel.open()
                local before = #chat_calls
                press(key)
                assert.is_nil(panel_win(), key .. " closes the panel")
                assert.equals(before + 1, #chat_calls)
                assert.equals("focus_prompt_at_end", chat_calls[#chat_calls].name)
                assert.equals(session.chat, chat_calls[#chat_calls].self)
            end
        end)

        it("<Space> pauses a waiting/running loop and resumes a paused one", function()
            loops_by_session[session] = { make_loop({ id = "loop0001", state = "waiting" }) }
            Panel.open()
            cursor_on_row(1)
            press("<Space>")
            assert.equals(1, #api_calls)
            assert.equals("pause", api_calls[1].name)
            assert.equals(session, api_calls[1].session)
            assert.equals("loop0001", api_calls[1].id)
            assert.equals("paused", loops_by_session[session][1].state)

            vim.wait(1000, function()
                return panel_text():find("paused", 1, true) ~= nil
            end, 5)
            cursor_on_row(1)
            press("<Space>")
            assert.equals(2, #api_calls)
            assert.equals("resume", api_calls[2].name)
            assert.equals("loop0001", api_calls[2].id)
        end)

        it("e runs the loop under the cursor once now", function()
            loops_by_session[session] = { make_loop({ id = "loop0002" }) }
            Panel.open()
            cursor_on_row(1)
            press("e")
            assert.equals(1, #api_calls)
            assert.equals("run_now", api_calls[1].name)
            assert.equals(session, api_calls[1].session)
            assert.equals("loop0002", api_calls[1].id)
        end)

        it("n opens the interactive form for the tab's session and keeps the panel open", function()
            Panel.open()
            press("n")
            assert.equals(1, #form_calls)
            assert.equals(session, form_calls[1].session)
            assert.is_not_nil(panel_win(), "the panel stays open")
        end)

        it("n warns and does not open the form when the tab has no session", function()
            sessions_by_tab = {}
            Panel.open()
            local notified = {}
            vim.notify = function(msg, level)
                notified[#notified + 1] = { msg = msg, level = level }
            end
            press("n")
            assert.equals(0, #form_calls)
            assert.equals(1, #notified)
            assert.equals(vim.log.levels.WARN, notified[1].level)
            assert.is_truthy(notified[1].msg:find("No active session", 1, true))
        end)

        it("x confirms before stopping and notes the running round continues", function()
            loops_by_session[session] = { make_loop({ id = "loop0003" }) }
            Panel.open()
            cursor_on_row(1)

            local prompts = {}
            vim.fn.confirm = function(prompt, choices, default)
                prompts[#prompts + 1] = { prompt = prompt, choices = choices, default = default }
                return 2 -- &No
            end
            press("x")
            assert.equals(0, #api_calls, "declined confirmation does not stop")
            assert.is_truthy(prompts[1].prompt:find("loop0003", 1, true))
            assert.is_truthy(prompts[1].prompt:find("current running round continues", 1, true))
            assert.equals("&Yes\n&No", prompts[1].choices)
            assert.equals(2, prompts[1].default)

            vim.fn.confirm = function()
                return 1 -- &Yes
            end
            press("x")
            assert.equals(1, #api_calls)
            assert.equals("stop", api_calls[1].name)
            assert.equals(session, api_calls[1].session)
            assert.equals("loop0003", api_calls[1].id)
        end)

        it("R redraws the list from core state", function()
            loops_by_session[session] = { make_loop({ id = "old00001", prompt = "before refresh" }) }
            Panel.open()
            assert.is_truthy(panel_text():find("before refresh", 1, true))
            loops_by_session[session] = { make_loop({ id = "new00002", prompt = "after refresh" }) }
            press("R")
            assert.is_truthy(panel_text():find("after refresh", 1, true))
            assert.is_nil(panel_text():find("before refresh", 1, true))
        end)

        it("q closes the panel", function()
            Panel.open()
            press("q")
            assert.is_nil(panel_win())
        end)

        it("warns and does not call core when an action has no row under cursor", function()
            loops_by_session[session] = { make_loop({ id = "loop0004" }) }
            Panel.open()
            vim.api.nvim_set_current_win(panel_win())
            vim.api.nvim_win_set_cursor(panel_win(), { 1, 0 })
            press("e")
            press("<Space>")
            press("x")
            assert.equals(0, #api_calls)
        end)
    end)

    describe("help and compact panel interactions", function()
        it("p pauses/resumes only the selected loop and never opens a preview float", function()
            loops_by_session[session] = {
                make_loop({ id = "first001", state = "waiting", prompt = "first task" }),
                make_loop({ id = "second02", state = "waiting", prompt = "second task" }),
            }
            Panel.open()
            cursor_on_row(2)
            press("p")
            assert.equals(1, #api_calls)
            assert.equals("pause", api_calls[1].name)
            assert.equals(session, api_calls[1].session)
            assert.equals("second02", api_calls[1].id)
            assert.equals("waiting", loops_by_session[session][1].state, "unselected loop is untouched")
            assert.equals("paused", loops_by_session[session][2].state)
            assert.is_nil(find_win_by_ft("pi-loops-preview"), "p is not a preview key")
            assert.is_true(vim.api.nvim_win_is_valid(panel_win()))
            assert.is_true(vim.wait(1000, function()
                return panel_text():find("paused", 1, true) ~= nil
            end, 5))

            cursor_on_row(2)
            press("p")
            assert.equals(2, #api_calls)
            assert.equals("resume", api_calls[2].name)
            assert.equals("second02", api_calls[2].id)
            assert.is_nil(find_win_by_ft("pi-loops-preview"))
        end)

        it("renders from the Loop.views projection without filesystem I/O", function()
            local uv_mod = vim.uv or vim.loop
            local names = { "fs_stat", "fs_lstat", "fs_read", "fs_open", "fs_access", "fs_readdir", "fs_scandir" }
            local originals, calls = {}, {}
            for _, name in ipairs(names) do
                originals[name] = uv_mod[name]
                uv_mod[name] = function(path, ...)
                    calls[#calls + 1] = { name = name, path = path }
                    if originals[name] then
                        return originals[name](path, ...)
                    end
                    return nil
                end
            end
            local ok, err = pcall(function()
                local loop = make_loop({
                    id = "snap0001",
                    prompt = "snapshot task\nwith extra details",
                    prompt_source = "project",
                    prompt_path = "/nonexistent/project/.pi/loop.md",
                    prompt_truncated = true,
                    state = "waiting",
                    next_due_at = now + 300000,
                })
                local view = LoopView.build({ live = true, loop = loop, rounds = {} }, { now = now })
                local line = Panel.format_line(view, 0, 120, now)
                assert.is_truthy(line:find("snapshot task", 1, true))
                loops_by_session[session] = { loop }
                Panel.open()
                assert.is_truthy(panel_text():find("snapshot task", 1, true))
                assert.is_truthy(panel_text():find("next in 5m", 1, true))
                assert.is_nil(panel_text():find("with extra details", 1, true))
                press("R")
                press("?")
                press("?")
                press("p")
            end)
            for _, name in ipairs(names) do
                uv_mod[name] = originals[name]
            end
            assert.is_true(ok, tostring(err))
            assert.equals(0, #calls, "panel must not perform filesystem I/O")
            assert.is_true(views_calls >= 1, "panel renders through Loop.views")
            assert.equals(0, list_calls, "panel render does not call Loop.list")
        end)

        it("? toggles the help overlay listing the exact approved lines", function()
            Panel.open()
            assert.same(EXPECTED_HELP, Panel._help_entries())
            for _, entry in ipairs(EXPECTED_HELP) do
                assert.is_nil(entry[2]:lower():find("preview", 1, true), "help has no preview entry")
            end
            press("?")
            local help_win, help_buf = find_win_by_ft("pi-dialog")
            assert.is_not_nil(help_win)
            assert.is_false(vim.api.nvim_win_get_config(help_win).focusable)
            local text = table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), "\n")
            for _, entry in ipairs(EXPECTED_HELP) do
                assert.is_truthy(text:find(entry[1], 1, true), "help lists key " .. entry[1])
                assert.is_truthy(text:find(entry[2], 1, true), "help lists desc " .. entry[2])
            end
            assert.is_nil(text:lower():find("preview", 1, true), "help no longer mentions preview")
            press("?")
            assert.is_nil(find_win_by_ft("pi-dialog"))
        end)
    end)

    describe("auto-open, auto-close and on_loop_change", function()
        it("auto-opens without stealing focus and auto-closes when loops vanish", function()
            Config.options.loop.panel.auto_open = true
            loops_by_session[session] = { make_loop({ id = "auto0001", prompt = "auto prompt" }) }
            local prev = vim.api.nvim_get_current_win()
            Panel.on_loop_change(session)
            assert.is_true(vim.wait(10000, function()
                return panel_win() ~= nil
            end, 5))
            assert.equals(prev, vim.api.nvim_get_current_win(), "auto-open restores the previous window")
            assert.is_truthy(panel_text():find("auto prompt", 1, true))

            loops_by_session[session] = {}
            Panel.on_loop_change(session)
            assert.is_true(vim.wait(10000, function()
                return panel_win() == nil
            end, 5))
        end)

        it("defers auto-close while the panel is focused and flushes after focus leaves", function()
            Config.options.loop.panel.auto_open = true
            loops_by_session[session] = { make_loop({ id = "auto0002" }) }
            local other = vim.api.nvim_get_current_win()
            Panel.on_loop_change(session)
            assert.is_true(vim.wait(10000, function()
                return panel_win() ~= nil
            end, 5))
            local win = panel_win()
            vim.api.nvim_set_current_win(win)
            assert.is_true(Panel.has_focus())

            loops_by_session[session] = {}
            Panel.on_loop_change(session)
            vim.wait(300, function()
                return false
            end)
            assert.is_not_nil(panel_win(), "focused auto-opened panel is not yanked")

            vim.api.nvim_set_current_win(other)
            assert.is_true(vim.wait(10000, function()
                return panel_win() == nil
            end, 5))
        end)

        it("keeps a manually opened panel open after the last loop is removed", function()
            Config.options.loop.panel.auto_open = true
            loops_by_session[session] = { make_loop({ id = "manual01" }) }
            Panel.open()
            assert.is_true(vim.api.nvim_win_is_valid(panel_win()))
            loops_by_session[session] = {}
            Panel.on_loop_change(session)
            vim.wait(300, function()
                return false
            end)
            assert.is_not_nil(panel_win())
            assert.is_truthy(panel_text():find("no active loops", 1, true))
        end)

        it("keeps the panel closed when auto_open is false", function()
            loops_by_session[session] = { make_loop() }
            Panel.on_loop_change(session)
            vim.wait(200, function()
                return false
            end)
            assert.is_nil(panel_win())
        end)

        it("suppresses auto-open with opts.no_auto_open while still refreshing rows", function()
            Config.options.loop.panel.auto_open = true
            loops_by_session[session] = { make_loop({ id = "quiet001", prompt = "quiet restore" }) }
            Panel.on_loop_change(session, { no_auto_open = true })
            vim.wait(200, function()
                return false
            end)
            assert.is_nil(panel_win(), "no_auto_open suppresses the panel for a newly appearing loop")

            -- The same call without opts still auto-opens.
            Panel.on_loop_change(session)
            assert.is_true(vim.wait(10000, function()
                return panel_win() ~= nil
            end, 5))
            assert.is_truthy(panel_text():find("quiet restore", 1, true))

            -- An already-open panel still receives row updates with no_auto_open.
            loops_by_session[session] = { make_loop({ id = "quiet002", prompt = "quiet update" }) }
            Panel.on_loop_change(session, { no_auto_open = true })
            assert.is_true(vim.wait(10000, function()
                return panel_text():find("quiet update", 1, true) ~= nil
            end, 5))
        end)

        it("refreshes an open panel when the viewed session's loops change", function()
            loops_by_session[session] = { make_loop({ id = "first001", prompt = "first prompt" }) }
            Panel.open()
            assert.is_truthy(panel_text():find("first prompt", 1, true))
            loops_by_session[session] = { make_loop({ id = "second01", prompt = "second prompt" }) }
            Panel.on_loop_change(session)
            assert.is_true(vim.wait(10000, function()
                return panel_text():find("second prompt", 1, true) ~= nil
            end, 5))
            assert.is_nil(panel_text():find("first prompt", 1, true))
        end)

        it("ignores another session's change and never auto-opens for it", function()
            Config.options.loop.panel.auto_open = true
            local other_session = new_session("sess-other")
            loops_by_session[other_session] = { make_loop({ id = "other001" }) }
            Panel.on_loop_change(other_session)
            vim.wait(200, function()
                return false
            end)
            assert.is_nil(panel_win())

            loops_by_session[session] = { make_loop({ id = "mine0001", prompt = "mine" }) }
            Panel.open()
            loops_by_session[other_session] = { make_loop({ id = "other002", prompt = "theirs" }) }
            Panel.on_loop_change(other_session)
            vim.wait(200, function()
                return false
            end)
            assert.is_truthy(panel_text():find("mine", 1, true))
            assert.is_nil(panel_text():find("theirs", 1, true))
        end)

        it("M.open works with open_with_chat enabled and win/close_tab stay usable", function()
            Config.options.loop.panel.open_with_chat = true
            Panel.open()
            local win = panel_win()
            assert.is_not_nil(win)
            assert.is_true(vim.api.nvim_win_is_valid(win))
            Panel.close_tab(current_tab())
            assert.is_nil(Panel.win(current_tab()))
        end)
    end)

    describe("windows, docking and shared buffer", function()
        it("shares one buffer across tabs with per-tab windows", function()
            Panel.open()
            local tab1 = current_tab()
            local win1 = panel_win()
            local buf1 = vim.api.nvim_win_get_buf(win1)

            vim.cmd("tabnew")
            local tab2 = current_tab()
            sessions_by_tab[tab2] = new_session("sess-tab2")
            Panel.open()
            local win2 = panel_win()
            assert.is_not_nil(win2)
            assert.are_not.equal(win1, win2)
            assert.equals(buf1, vim.api.nvim_win_get_buf(win2), "buffer is shared across tabs")
            assert.equals(tab1, vim.api.nvim_win_get_tabpage(win1))
            assert.equals(tab2, vim.api.nvim_win_get_tabpage(win2))

            Panel.close_tab(tab1)
            assert.is_nil(Panel.win(tab1))
            assert.is_false(vim.api.nvim_win_is_valid(win1))
            assert.equals(tab2, current_tab(), "closing a background tab panel keeps current tab")
            assert.is_true(vim.api.nvim_win_is_valid(win2))
            assert.equals(win2, Panel.win(tab2))

            Panel.close_tab(tab2)
            assert.is_nil(Panel.win(tab2))
            Panel.close_tab(999999)
        end)

        it("renders each tab's own loops and keeps background changes off the shared buffer", function()
            loops_by_session[session] = { make_loop({ id = "taba0001", prompt = "tab A prompt" }) }
            Panel.open()
            local tab_a = current_tab()
            local win_a = panel_win()
            assert.is_truthy(panel_text():find("tab A prompt", 1, true))

            vim.cmd("tabnew")
            local tab_b = current_tab()
            local session_b = new_session("sess-tab-b")
            sessions_by_tab[tab_b] = session_b
            loops_by_session[session_b] = {
                make_loop({ id = "tabb0001", prompt = "tab B prompt", next_due_at = now + 60000 }),
            }
            Panel.open()
            local win_b = panel_win()
            assert.is_not_nil(win_b)
            assert.equals(vim.api.nvim_win_get_buf(win_a), vim.api.nvim_win_get_buf(win_b))
            assert.is_truthy(panel_text():find("tab B prompt", 1, true))
            assert.is_nil(panel_text():find("tab A prompt", 1, true))
            assert.equals(1, #Panel._rows(tab_b))
            assert.equals("tabb0001", Panel._rows(tab_b)[1].view.loop_id)

            -- A change in background tab A must not overwrite shared buffer tab B.
            loops_by_session[session] = { make_loop({ id = "taba0002", prompt = "tab A updated" }) }
            Panel.on_loop_change(session)
            vim.wait(200, function()
                return false
            end)
            assert.is_truthy(panel_text():find("tab B prompt", 1, true))
            assert.is_nil(panel_text():find("tab A updated", 1, true))
            assert.equals("taba0001", Panel._rows(tab_a)[1].view.loop_id, "background rows wait for TabEnter")

            -- Switching back refreshes the shared buffer from tab A's session.
            vim.api.nvim_set_current_tabpage(tab_a)
            assert.is_true(vim.wait(2000, function()
                return panel_text():find("tab A updated", 1, true) ~= nil
            end, 10))
            assert.is_nil(panel_text():find("tab B prompt", 1, true))
            assert.equals("taba0002", Panel._rows(tab_a)[1].view.loop_id)

            -- Tab B's panel actions target tab B's session and loop.
            vim.api.nvim_set_current_tabpage(tab_b)
            assert.is_true(vim.wait(2000, function()
                return panel_text():find("tab B prompt", 1, true) ~= nil
            end, 10))
            cursor_on_row(1)
            press("e")
            assert.equals(1, #api_calls)
            assert.equals("run_now", api_calls[1].name)
            assert.equals(session_b, api_calls[1].session)
            assert.equals("tabb0001", api_calls[1].id)
        end)

        it("refreshes the current tab on TabEnter/VimResized and refits rows to window width", function()
            loops_by_session[session] = { make_loop({ id = "evt00001", prompt = "before event" }) }
            Panel.open()
            assert.is_truthy(panel_text():find("before event", 1, true))

            loops_by_session[session] = {
                make_loop({
                    id = "evt00002",
                    title = string.rep("宽字符", 60),
                    prompt = "wide title task",
                    state = "waiting",
                    next_due_at = now + 300000,
                }),
            }
            vim.api.nvim_exec_autocmds("TabEnter", { group = "PiLoopsPanel" })
            assert.is_true(vim.wait(2000, function()
                return panel_text():find("宽字符", 1, true) ~= nil
            end, 10))

            local win = panel_win()
            local original_get_width = vim.api.nvim_win_get_width
            local mocked_width = 120
            vim.api.nvim_win_get_width = function(w)
                if w == win then
                    return mocked_width
                end
                return original_get_width(w)
            end
            vim.api.nvim_exec_autocmds("VimResized", { group = "PiLoopsPanel" })
            local wide_width = 0
            local wide_ok = vim.wait(2000, function()
                local lines = panel_lines()
                local row_line = lines[Panel._header_lines() + 1]
                if not row_line then
                    return false
                end
                local width = vim.fn.strdisplaywidth(row_line) or 0
                -- The default mock renders at 80 columns; wait for the 120-column redraw.
                if width > 80 and width <= 120 and row_line:find("宽字符", 1, true) then
                    wide_width = width
                    return true
                end
                return false
            end, 10)
            mocked_width = 90
            vim.api.nvim_exec_autocmds("VimResized", { group = "PiLoopsPanel" })
            local narrow_width = 0
            local narrow_ok = vim.wait(2000, function()
                local lines = panel_lines()
                local row_line = lines[Panel._header_lines() + 1]
                if not row_line then
                    return false
                end
                local width = vim.fn.strdisplaywidth(row_line) or 0
                if width <= 90 and width < wide_width and row_line:find("…", 1, true) then
                    narrow_width = width
                    return true
                end
                return false
            end, 10)
            vim.api.nvim_win_get_width = original_get_width
            assert.is_true(wide_ok, "wide window renders a row within 120 columns")
            assert.is_true(narrow_ok, "narrow window truncates the row to 90 columns")
            assert.is_true(narrow_width < wide_width, "narrow re-render shortens the row")
        end)

        it("fits every header and row line within a 60-column window", function()
            test_panel_width = 60
            loops_by_session[session] = {
                make_loop({
                    id = "narrow01",
                    prompt = string.rep("narrow prompt ", 20),
                    state = "running",
                    iterations = 2,
                    max_iterations = 5,
                    last_started_at = now - 7000,
                    next_due_at = nil,
                    consecutive_failures = 2,
                }),
            }
            Panel.open()
            local lines = panel_lines()
            assert.is_true(#lines >= Panel._header_lines() + 1)
            for lnum, line in ipairs(lines) do
                assert.is_true(
                    vim.fn.strdisplaywidth(line) <= 60,
                    string.format("line %d exceeds 60 columns: %s", lnum, line)
                )
            end
            local row = lines[Panel._header_lines() + 1]
            assert.is_truthy(row:find("running", 1, true), row)
            assert.is_truthy(row:find("R2/5", 1, true), row)
            assert.is_truthy(row:find("…", 1, true), row)
            assert.is_nil(row:find("narrow01", 1, true), "rows never show the raw loop id")
            assert.equals("narrow01", Panel._rows()[1].view.loop_id)
        end)

        it("falls back to a compact status/countdown row in a 16-column window", function()
            test_panel_width = 16
            loops_by_session[session] = {
                make_loop({
                    id = "tiny0001",
                    prompt = "check deploy",
                    state = "waiting",
                    next_due_at = now + 300000,
                }),
            }
            Panel.open()
            local lines = panel_lines()
            assert.is_true(#lines >= Panel._header_lines() + 1)
            for lnum, line in ipairs(lines) do
                assert.is_true(
                    vim.fn.strdisplaywidth(line) <= 16,
                    string.format("line %d exceeds 16 columns: %s", lnum, line)
                )
            end
            local row = lines[Panel._header_lines() + 1]
            assert.is_truthy(row:find("waiting", 1, true), row)
            assert.is_truthy(row:find("…", 1, true), row)
            assert.is_nil(row:find("tiny0001", 1, true), "compact fallback drops the id")
            assert.is_nil(row:find("check deploy", 1, true), "compact fallback drops the task title")

            local function compact(fields, tick)
                local view = make_view(make_loop(fields))
                local line, chunks = Panel.format_line(view, tick or 0, 16, now)
                assert.is_true(vim.fn.strdisplaywidth("  " .. line) <= 16, line)
                assert.is_true(#chunks >= 2)
                for _, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                end
                assert.are.equal(Panel.dot_hl(view), chunks[#chunks][3])
                return line
            end
            assert.are.equal("○ waiting nex…", compact({ state = "waiting", next_due_at = now + 300000 }))
            assert.are.equal("○ waiting due…", compact({ state = "waiting", next_due_at = now }))
            assert.are.equal(
                "● ⠋ running 5s",
                compact({ state = "running", last_started_at = now - 5000, next_due_at = nil }, 0)
            )
            assert.are.equal("◌ paused", compact({ state = "paused" }))
        end)

        it("toggles open and closed", function()
            Panel.toggle()
            assert.is_not_nil(panel_win())
            assert.is_true(Panel.has_focus())
            Panel.toggle()
            assert.is_nil(panel_win())
        end)

        it("docks into the right sidebar with configured width/order/height weight", function()
            Panel.open()
            local panels = Sidebar.panels(current_tab(), "right")
            assert.equals(1, #panels)
            assert.equals("loops", panels[1].key)
            assert.equals(panel_win(), panels[1].win)
            assert.equals(60, panels[1].width)
            assert.equals(1, panels[1].order)
            assert.is_true(math.abs(panels[1].weight - (0.35 / 0.65)) < 1e-6)
            Panel.close()
            assert.equals(0, #Sidebar.panels(current_tab(), "right"))
        end)

        it("docks into the left sidebar when configured position is left", function()
            Config.options.loop.panel.position = "left"
            Panel.open()
            local panels = Sidebar.panels(current_tab(), "left")
            assert.equals(1, #panels)
            assert.equals("loops", panels[1].key)
            assert.equals(0, #Sidebar.panels(current_tab(), "right"))
            Panel.close()
            assert.equals(0, #Sidebar.panels(current_tab(), "left"))
        end)

        it("focuses an existing window instead of opening a second one", function()
            Panel.open()
            local first = panel_win()
            vim.cmd("wincmd p")
            assert.is_false(Panel.has_focus())
            Panel.open()
            assert.equals(first, panel_win())
            assert.equals(first, vim.api.nvim_get_current_win())
        end)
    end)

    describe("timer lifecycle", function()
        it("runs only while visible rows are running or waiting", function()
            loops_by_session[session] = { make_loop({ state = "paused" }) }
            Panel.open()
            assert.is_false(Panel._timer_active(), "paused-only rows need no timer")

            loops_by_session[session] = { make_loop({ state = "waiting" }) }
            Panel._render()
            assert.is_true(Panel._timer_active())

            loops_by_session[session] = { make_loop({ state = "paused" }) }
            Panel._render()
            assert.is_false(Panel._timer_active())

            loops_by_session[session] = { make_loop({ state = "running" }) }
            Panel._render()
            assert.is_true(Panel._timer_active())

            Panel.close()
            assert.is_false(Panel._timer_active())

            Panel.open()
            assert.is_true(Panel._timer_active())
            Panel._reset()
            assert.is_false(Panel._timer_active())
        end)

        it("animates a running row's spinner on the 1s tick", function()
            loops_by_session[session] = {
                make_loop({ state = "running", last_started_at = now, next_due_at = nil }),
            }
            Panel._set_tick(0)
            Panel.open()
            assert.is_truthy(panel_text():find(Panel.spinner_frame(0), 1, true))
            assert.is_true(vim.wait(10000, function()
                return panel_text():find(Panel.spinner_frame(1), 1, true) ~= nil
            end, 50))
            Panel.close()
        end)

        it("stops when the panel window is closed externally", function()
            loops_by_session[session] = { make_loop({ state = "waiting" }) }
            Panel.open()
            local win = panel_win()
            assert.is_true(Panel._timer_active())
            vim.api.nvim_win_close(win, true)
            assert.is_false(Panel._timer_active())
            assert.is_nil(Panel.win(current_tab()))
        end)

        it("notifies instead of throwing when uv.new_timer fails or returns nil", function()
            for _, factory in ipairs({
                function()
                    error("timer boom")
                end,
                function()
                    return nil
                end,
            }) do
                Panel._reset()
                loops_by_session[session] = { make_loop({ state = "waiting" }) }
                local notified = {}
                vim.notify = function(msg, level)
                    notified[#notified + 1] = { msg = msg, level = level }
                end
                vim.uv.new_timer = factory
                local ok, err = pcall(Panel.open)
                vim.uv.new_timer = original_new_timer
                vim.notify = original_notify

                assert.is_true(ok, tostring(err))
                assert.is_false(Panel._timer_active())
                assert.is_true(#notified >= 1, "timer failure notifies")
                local found = false
                for _, item in ipairs(notified) do
                    if item.level == vim.log.levels.ERROR and item.msg:find("timer", 1, true) then
                        found = true
                    end
                end
                assert.is_true(found, "timer failure reports an error notification")
            end
        end)

        it("stops the timer on VimLeavePre", function()
            loops_by_session[session] = { make_loop({ state = "waiting" }) }
            Panel.open()
            assert.is_true(Panel._timer_active())
            vim.api.nvim_exec_autocmds("VimLeavePre", { group = "PiLoopsPanel" })
            assert.is_false(Panel._timer_active())
        end)
    end)

    describe("_reset and hooks", function()
        it("_reset closes help, list window, timer and sidebar claim", function()
            Config.options.loop.panel.width = 60
            loops_by_session[session] = { make_loop({ state = "running", last_started_at = now, next_due_at = nil }) }
            Panel.open()
            press("?")
            assert.is_not_nil(find_win_by_ft("pi-dialog"))
            assert.is_nil(find_win_by_ft("pi-loops-preview"))
            assert.is_true(Panel._timer_active())

            Panel._reset()
            assert.is_nil(Panel.win(current_tab()))
            assert.is_nil(find_win_by_ft("pi-dialog"))
            assert.is_nil(find_win_by_ft("pi-loops-preview"))
            assert.is_nil(find_win_by_ft("pi-loops"))
            assert.is_false(Panel._timer_active())
            assert.equals(0, #Sidebar.panels(current_tab(), "right"))
            assert.is_false(Panel.has_focus())
        end)

        it("_set_session_resolver overrides lookup and is cleared by _reset", function()
            local resolved = new_session("sess-resolved")
            loops_by_session[resolved] = { make_loop({ id = "res00001", prompt = "resolved prompt" }) }
            Panel._set_session_resolver(function(t)
                if t == current_tab() then
                    return resolved
                end
                return nil
            end)
            Panel.open()
            assert.is_truthy(panel_text():find("resolved prompt", 1, true))
            Panel.close()
            Panel._reset()
            Panel.open()
            assert.is_truthy(panel_text():find("no active loops", 1, true))
        end)

        it("_reset cancels a pending scheduled on_loop_change", function()
            Config.options.loop.panel.auto_open = true
            loops_by_session[session] = { make_loop({ id = "late0001" }) }
            Panel.on_loop_change(session)
            Panel._reset()
            vim.wait(200, function()
                return false
            end)
            assert.is_nil(panel_win())
        end)
    end)
end)
