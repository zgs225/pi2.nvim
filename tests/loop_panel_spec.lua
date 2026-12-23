-- Loops panel (:PiLoop) UI — lua/pi/ui/loops.lua.
--
-- Hermetic: session manager and core pi.loop are stubbed, so no RPC process,
-- loop scheduler or user data directory is touched. Covers empty states and
-- metrics, row formatting/highlights, buffer-local keymaps and actions, help
-- overlay, preview float, auto-open/auto-close with focus deferral, shared
-- buffer per-tab windows, sidebar docking, timer lifecycle and _reset.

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
        return loops_by_session[session] or {}
    end
    core_stub.views = function(session, opts)
        local out = {}
        local t = type(opts) == "table" and opts.now or now
        for _, loop in ipairs(loops_by_session[session] or {}) do
            out[#out + 1] = LoopView.build({ live = true, loop = loop, rounds = {} }, { now = t })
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
    { "<CR>", "Open the Loop Console" },
    { "o", "Open the loop's current/latest round (read-only)" },
    { "a, i", "Return to chat and type at the prompt's end" },
    { "<Space>", "Pause / resume the loop under the cursor" },
    { "e", "Run the loop under the cursor once now" },
    { "n", "New loop (interactive form)" },
    { "p", "Preview loop details (read-only float)" },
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

        it("renders rows with dot, id, prompt, iterations, state and reasons", function()
            loops_by_session[session] = {
                make_loop({
                    id = "run00001",
                    prompt = "run the test suite\nwith details",
                    state = "running",
                    iterations = 2,
                    max_iterations = 5,
                    last_started_at = now - 5000,
                    next_due_at = nil,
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

            assert.is_truthy(running_row:find("run00001", 1, true))
            assert.is_truthy(running_row:find("run the test suite with details", 1, true))
            assert.is_truthy(running_row:find("#2/5", 1, true))
            assert.is_truthy(running_row:find("running", 1, true))
            assert.is_truthy(running_row:find("5s", 1, true))
            assert.is_truthy(running_row:find(Panel.spinner_frame(0), 1, true))

            assert.is_truthy(waiting_row:find("wait0002", 1, true))
            assert.is_truthy(waiting_row:find("#1", 1, true))
            assert.is_truthy(waiting_row:find("waiting", 1, true))
            assert.is_truthy(waiting_row:find("next in 1m 30s", 1, true))
            assert.is_truthy(waiting_row:find("…", 1, true), "long prompt is truncated")

            assert.is_truthy(paused_row:find("pause003", 1, true))
            assert.is_truthy(paused_row:find("paused", 1, true))
            assert.is_truthy(paused_row:find("aborted by user", 1, true))
            assert.is_truthy(paused_row:find("3 failures", 1, true))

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
            assert.equals(3, #Panel._rows())
        end)

        it("truncates UTF-8 and emoji summaries by display width with clamped chunks", function()
            local row = {
                loop = make_loop({
                    id = "utf80001",
                    prompt = string.rep("你好👩‍💻", 20),
                    state = "running",
                    last_started_at = now - 3000,
                    next_due_at = nil,
                }),
            }
            for _, width in ipairs({ 42, 48, 60 }) do
                local line, chunks = Panel.format_line(row, 0, width, now)
                assert.is_true(
                    vim.fn.strdisplaywidth("  " .. line) <= width,
                    "line exceeds width " .. width .. ": " .. line
                )
                assert.is_truthy(line:find("…", 1, true), "wide summary is truncated with an ellipsis")
                for _, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                end
            end
        end)

        it("formats a row within the width budget and animates the spinner", function()
            local loop = make_loop({
                id = "long0001",
                prompt = string.rep("y", 200),
                state = "running",
                iterations = 1,
                last_started_at = now - 1000,
                next_due_at = nil,
            })
            local row = { loop = loop }
            local line0, chunks0 = Panel.format_line(row, 0, 40, now)
            assert.is_true(vim.fn.strdisplaywidth("  " .. line0) <= 40)
            assert.is_truthy(line0:find("…", 1, true))
            assert.is_truthy(line0:find(Panel.spinner_frame(0), 1, true))
            assert.equals("PiLoopsListRunning", chunks0[1][3])
            assert.equals("PiLoopsListDotDim", chunks0[#chunks0 - 2][3])
            assert.equals("PiLoopsListRunning", chunks0[#chunks0][3])

            local line1 = Panel.format_line(row, 1, 40, now)
            assert.is_truthy(line1:find(Panel.spinner_frame(1), 1, true))
            assert.are_not.equal(line0, line1)
        end)

        it("uses the paused/failure dot groups and does not show failures while running", function()
            local paused = make_loop({ state = "paused" })
            assert.equals("PiLoopsListPaused", Panel.dot_hl({ loop = paused }))
            local failed = make_loop({ state = "waiting", consecutive_failures = 1 })
            assert.equals("PiLoopsListFailure", Panel.dot_hl({ loop = failed }))
            local running = make_loop({ state = "running", consecutive_failures = 2 })
            assert.equals("PiLoopsListRunning", Panel.dot_hl({ loop = running }))
        end)

        it("includes a sanitized prompt source in row metadata only when present", function()
            local plain = make_loop({ id = "meta0001", prompt = "check" })
            local plain_line = Panel.format_line({ loop = plain }, 0, 120, now)
            assert.is_nil(plain_line:find("source=", 1, true))

            local empty = make_loop({ id = "meta0002", prompt = "check", prompt_source = "" })
            assert.is_nil(Panel.format_line({ loop = empty }, 0, 120, now):find("source=", 1, true))

            local project = make_loop({ id = "meta0003", prompt = "check", prompt_source = "project" })
            assert.is_truthy(Panel.format_line({ loop = project }, 0, 120, now):find("source=project", 1, true))

            local dirty = make_loop({
                id = "meta0004",
                prompt = "check",
                prompt_source = "\27[31muser\27[0m",
            })
            local dirty_line = Panel.format_line({ loop = dirty }, 0, 120, now)
            assert.is_truthy(dirty_line:find("source=user", 1, true))
            assert.is_nil(dirty_line:find("\27", 1, true))
        end)

        it("shows cron and tz metadata on cron rows and keeps interval rows unchanged", function()
            local cron = make_loop({
                id = "cron0001",
                prompt = "weekday standup",
                cron = "0 9 * * 1-5",
                tz = "Asia/Shanghai",
                next_due_at = now + 60000,
            })
            cron.interval_ms = nil
            local line = Panel.format_line({ loop = cron }, 0, 120, now)
            assert.is_truthy(line:find("cron=0 9 * * 1-5", 1, true))
            assert.is_truthy(line:find("tz=Asia/Shanghai", 1, true))
            assert.is_truthy(line:find("next in 1m", 1, true))
            assert.is_nil(line:find("interval=", 1, true))

            local local_cron = make_loop({
                id = "cron0002",
                prompt = "local cron",
                cron = "*/5 * * * *",
                next_due_at = now + 60000,
            })
            local_cron.interval_ms = nil
            local local_line = Panel.format_line({ loop = local_cron }, 0, 120, now)
            assert.is_truthy(local_line:find("cron=*/5 * * * *", 1, true))
            assert.is_nil(local_line:find("tz=", 1, true))

            local dirty = make_loop({
                id = "cron0003",
                prompt = "dirty cron",
                cron = "\27[31m0 9 * * *\27[0m",
                tz = "\27[32mUTC\27[0m",
                next_due_at = now + 60000,
            })
            dirty.interval_ms = nil
            local dirty_line = Panel.format_line({ loop = dirty }, 0, 120, now)
            assert.is_truthy(dirty_line:find("cron=0 9 * * *", 1, true))
            assert.is_truthy(dirty_line:find("tz=UTC", 1, true))
            assert.is_nil(dirty_line:find("\27", 1, true))

            local interval = make_loop({
                id = "int00001",
                prompt = "interval loop",
                interval_ms = 300000,
                next_due_at = now + 300000,
            })
            local interval_line = Panel.format_line({ loop = interval }, 0, 120, now)
            assert.is_truthy(interval_line:find("next in 5m", 1, true))
            assert.is_nil(interval_line:find("cron=", 1, true))
            assert.is_nil(interval_line:find("tz=", 1, true))
        end)

        it("fits cron rows in narrow widths and uses the compact fallback", function()
            local loop = make_loop({
                id = "cronn001",
                prompt = string.rep("cron prompt ", 10),
                cron = "0 9 * * 1-5",
                tz = "America/New_York",
                next_due_at = now + 300000,
            })
            loop.interval_ms = nil
            for _, width in ipairs({ 100, 60, 40, 20 }) do
                local line, chunks = Panel.format_line({ loop = loop }, 0, width, now)
                assert.is_true(
                    vim.fn.strdisplaywidth("  " .. line) <= width,
                    "line exceeds width " .. width .. ": " .. line
                )
                for _, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                end
            end
            local wide_line = Panel.format_line({ loop = loop }, 0, 100, now)
            assert.is_truthy(wide_line:find("cron=0 9 * * 1-5", 1, true))
            assert.is_truthy(wide_line:find("tz=America/New_York", 1, true))
            local compact_line = Panel.format_line({ loop = loop }, 0, 16, now)
            assert.are.equal("○ next in 5m", compact_line)
            assert.is_true(vim.fn.strdisplaywidth("  " .. compact_line) <= 16)
        end)

        it("shows self-paced metadata on rows only when present", function()
            local legacy = make_loop({ id = "legacy01", prompt = "legacy" })
            local legacy_line = Panel.format_line({ loop = legacy }, 0, 160, now)
            assert.is_nil(legacy_line:find("pace=", 1, true))
            assert.is_nil(legacy_line:find("last_delay=", 1, true))
            assert.is_nil(legacy_line:find("delay_source=", 1, true))
            assert.is_nil(legacy_line:find("reason=", 1, true))

            local paced = make_loop({
                id = "pace0001",
                prompt = "check",
                self_paced = true,
                last_delay_ms = 180000,
                last_delay_source = "marker",
                last_delay_reason = "waiting for CI",
                last_paced_at = now - 45000,
            })
            local line = Panel.format_line({ loop = paced }, 0, 160, now)
            assert.is_truthy(line:find("pace=auto", 1, true))
            assert.is_truthy(line:find("last_delay=3m", 1, true))
            assert.is_truthy(line:find("delay_source=marker", 1, true))
            assert.is_truthy(line:find("reason=waiting for CI", 1, true))

            local fixed = make_loop({
                id = "fixed001",
                prompt = "check",
                self_paced = false,
                last_delay_ms = 180000,
                last_delay_source = "marker",
                last_delay_reason = "waiting for CI",
            })
            local fixed_line = Panel.format_line({ loop = fixed }, 0, 160, now)
            assert.is_nil(fixed_line:find("pace=", 1, true))
            assert.is_truthy(fixed_line:find("last_delay=3m", 1, true))

            local dirty = make_loop({
                id = "pace0002",
                prompt = "check",
                self_paced = true,
                last_delay_ms = 60000,
                last_delay_source = "\27[31mmarker\27[0m",
                last_delay_reason = "\27[32mline one\nline two\27[0m",
            })
            local dirty_line = Panel.format_line({ loop = dirty }, 0, 160, now)
            assert.is_truthy(dirty_line:find("delay_source=marker", 1, true))
            assert.is_truthy(dirty_line:find("reason=line one line two", 1, true))
            assert.is_nil(dirty_line:find("\27", 1, true))
        end)

        it("fits self-paced rows in narrow widths and uses the compact fallback", function()
            local loop = make_loop({
                id = "pacen001",
                prompt = string.rep("pace prompt ", 10),
                self_paced = true,
                last_delay_ms = 180000,
                last_delay_source = "marker",
                last_delay_reason = "waiting for CI",
                next_due_at = now + 300000,
            })
            for _, width in ipairs({ 160, 120, 100, 60, 40, 20 }) do
                local line, chunks = Panel.format_line({ loop = loop }, 0, width, now)
                assert.is_true(
                    vim.fn.strdisplaywidth("  " .. line) <= width,
                    "line exceeds width " .. width .. ": " .. line
                )
                for _, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                end
            end
            local wide_line = Panel.format_line({ loop = loop }, 0, 160, now)
            assert.is_truthy(wide_line:find("pace=auto", 1, true))
            assert.is_truthy(wide_line:find("last_delay=3m", 1, true))
            assert.is_truthy(wide_line:find("delay_source=marker", 1, true))
            assert.is_truthy(wide_line:find("reason=waiting for CI", 1, true))
            local compact_line = Panel.format_line({ loop = loop }, 0, 16, now)
            assert.are.equal("○ next in 5m", compact_line)
            assert.is_true(vim.fn.strdisplaywidth("  " .. compact_line) <= 16)
        end)

        it("shows context=fresh and round metadata on rows only when present", function()
            local reuse = make_loop({ id = "reuse001", prompt = "reuse", context = "reuse" })
            local reuse_line = Panel.format_line({ loop = reuse }, 0, 160, now)
            assert.is_nil(reuse_line:find("context=", 1, true))
            assert.is_nil(reuse_line:find("round=", 1, true))
            assert.is_nil(reuse_line:find("round_id=", 1, true))

            local fresh = make_loop({
                id = "fresh001",
                prompt = "fresh",
                context = "fresh",
                round_status = "running",
                round_session_id = "abcdef1234567890",
            })
            local fresh_line = Panel.format_line({ loop = fresh }, 0, 160, now)
            assert.is_truthy(fresh_line:find("context=fresh", 1, true))
            assert.is_truthy(fresh_line:find("round=running", 1, true))
            assert.is_truthy(fresh_line:find("round_id=abcdef12", 1, true))
            assert.is_nil(fresh_line:find("abcdef1234567890", 1, true))

            local dirty = make_loop({
                id = "fresh002",
                prompt = "fresh dirty",
                context = "fresh",
                round_status = "\27[31mcompleted\27[0m",
                round_session_id = "\27[32mshortid999999\27[0m",
            })
            local dirty_line = Panel.format_line({ loop = dirty }, 0, 160, now)
            assert.is_truthy(dirty_line:find("round=completed", 1, true))
            assert.is_truthy(dirty_line:find("round_id=shortid9", 1, true))
            assert.is_nil(dirty_line:find("\27", 1, true))

            for _, width in ipairs({ 100, 60, 40, 20 }) do
                local line, chunks = Panel.format_line({ loop = fresh }, 0, width, now)
                assert.is_true(
                    vim.fn.strdisplaywidth("  " .. line) <= width,
                    "line exceeds width " .. width .. ": " .. line
                )
                for _, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                end
            end
        end)

        it("degrades fresh rows by dropping metadata before the prompt at panel widths", function()
            local fresh_waiting = make_loop({
                id = "freshw01",
                prompt = "fresh task",
                context = "fresh",
                state = "waiting",
                iterations = 1,
                max_iterations = 2,
                next_due_at = now + 300000,
                round_status = "completed",
                round_session_id = "abcdef1234567890",
            })
            local fresh_running = make_loop({
                id = "freshr01",
                prompt = "fresh task",
                context = "fresh",
                state = "running",
                iterations = 1,
                max_iterations = 2,
                last_started_at = now - 5000,
                next_due_at = nil,
                round_status = "running",
                round_session_id = "abcdef1234567890",
            })

            local function assert_valid_row(loop, line, chunks, width)
                assert.is_true(
                    vim.fn.strdisplaywidth("  " .. line) <= width,
                    "line exceeds width " .. width .. ": " .. line
                )
                for i, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                    assert.is_true(line:sub(chunk[1] + 1, chunk[2]) ~= "", "chunk covers an empty range")
                    if i > 1 then
                        assert.is_true(chunk[1] >= chunks[i - 1][2])
                    end
                end
                local expected_dot = loop.state == "running" and "●" or "○"
                assert.equals(expected_dot, line:sub(chunks[1][1] + 1, chunks[1][2]))
                local id_piece
                for _, chunk in ipairs(chunks) do
                    if chunk[3] == "PiLoopsListDotDim" then
                        id_piece = line:sub(chunk[1] + 1, chunk[2])
                    end
                end
                assert.equals(loop.id, id_piece)
            end

            for _, width in ipairs({ 42, 60, 80, 100 }) do
                for _, loop in ipairs({ fresh_waiting, fresh_running }) do
                    local line, chunks = Panel.format_line({ loop = loop }, 0, width, now)
                    assert_valid_row(loop, line, chunks, width)
                    assert.is_truthy(line:find(loop.id, 1, true), "missing id at width " .. width .. ": " .. line)
                    assert.is_truthy(line:find("fresh", 1, true), "missing prompt at width " .. width .. ": " .. line)
                end
            end
            -- Metadata is dropped first: the 100-column waiting row has only 2
            -- cells left once metadata is kept, so it must degrade to id+prompt.
            for _, width in ipairs({ 42, 60, 80, 100 }) do
                local line = Panel.format_line({ loop = fresh_waiting }, 0, width, now)
                assert.is_nil(line:find("context=fresh", 1, true))
                assert.is_nil(line:find("round=", 1, true))
                assert.is_nil(line:find("round_id=", 1, true))
            end
            for _, width in ipairs({ 42, 60, 80 }) do
                local line = Panel.format_line({ loop = fresh_running }, 0, width, now)
                assert.is_nil(line:find("context=fresh", 1, true))
            end

            -- Dropping the id keeps the prompt at narrow-but-not-compact widths.
            local narrow_waiting, narrow_chunks = Panel.format_line({ loop = fresh_waiting }, 0, 20, now)
            assert.is_nil(narrow_waiting:find("freshw01", 1, true))
            assert.is_truthy(narrow_waiting:find("fresh task", 1, true))
            for _, chunk in ipairs(narrow_chunks) do
                assert.is_true(chunk[1] >= 0)
                assert.is_true(chunk[2] >= chunk[1])
                assert.is_true(chunk[2] <= #narrow_waiting)
            end

            for _, loop in ipairs({ fresh_waiting, fresh_running }) do
                local line, chunks = Panel.format_line({ loop = loop }, 0, 160, now)
                assert_valid_row(loop, line, chunks, 160)
                assert.is_truthy(line:find(loop.id, 1, true))
                assert.is_truthy(line:find("fresh task", 1, true))
                assert.is_truthy(line:find("context=fresh", 1, true))
                assert.is_truthy(line:find("round=" .. loop.round_status, 1, true))
                assert.is_truthy(line:find("round_id=abcdef12", 1, true))
                assert.is_nil(line:find("abcdef1234567890", 1, true))
            end

            local waiting_compact = Panel.format_line({ loop = fresh_waiting }, 0, 16, now)
            assert.are.equal("○ next in 5m", waiting_compact)
            assert.is_nil(waiting_compact:find("freshw01", 1, true))
            local running_compact, running_chunks = Panel.format_line({ loop = fresh_running }, 0, 16, now)
            assert.are.equal("● " .. Panel.spinner_frame(0) .. " running 5s", running_compact)
            assert.is_true(vim.fn.strdisplaywidth("  " .. running_compact) <= 16)
            for _, chunk in ipairs(running_chunks) do
                assert.is_true(chunk[1] >= 0)
                assert.is_true(chunk[2] >= chunk[1])
                assert.is_true(chunk[2] <= #running_compact)
            end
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
                ["<CR>"] = "Open the Loop Console",
                o = "Open the loop's current/latest round (read-only)",
                a = "Return to chat and type at the prompt's end",
                i = "Return to chat and type at the prompt's end",
                ["<Space>"] = "Pause / resume the loop under the cursor",
                e = "Run the loop under the cursor once now",
                n = "New loop (interactive form)",
                p = "Preview loop details (read-only float)",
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

        it("<CR> opens the Loop Console and o opens the loop's latest round read-only", function()
            local saved_console = package.loaded["pi.ui.loop_console"]
            local saved_viewer = package.loaded["pi.ui.subsession_viewer"]
            local console_calls = {}
            local round_calls = {}
            package.loaded["pi.ui.loop_console"] = {
                open = function(s)
                    console_calls[#console_calls + 1] = s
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
            }
            core_stub.rounds = function(_session, loop_id)
                assert.equals("roundloop", loop_id)
                return { round }
            end
            loops_by_session[session] = { make_loop({ id = "roundloop", iterations = 2 }) }
            Panel.open()
            press("<CR>")
            assert.equals(1, #console_calls)
            assert.equals(session, console_calls[1])
            assert.is_not_nil(panel_win(), "<CR> keeps the panel open")
            cursor_on_row(1)
            press("o")
            assert.equals(1, #round_calls)
            assert.equals(round, round_calls[1].round)
            assert.equals(session.cwd, round_calls[1].opts.cwd)
            package.loaded["pi.ui.loop_console"] = saved_console
            package.loaded["pi.ui.subsession_viewer"] = saved_viewer
            core_stub.rounds = nil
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

    describe("preview and help floats", function()
        it("p toggles a read-only preview with full prompt and metadata", function()
            local loop = make_loop({
                id = "prev0001",
                prompt = "first prompt line\nsecond prompt line",
                state = "paused",
                interval_ms = 300000,
                iterations = 2,
                max_iterations = 5,
                created_at = now - 600000,
                expires_at = now + 3600000,
                next_due_at = now + 90000,
                last_started_at = now - 120000,
                last_settled_at = now - 10000,
                consecutive_failures = 3,
                paused_reason = "3 consecutive failures",
            })
            loops_by_session[session] = { loop }
            Panel.open()
            cursor_on_row(1)
            press("p")

            local preview_win, preview_buf = find_win_by_ft("pi-loops-preview")
            assert.is_not_nil(preview_win)
            assert.equals(preview_win, vim.api.nvim_get_current_win(), "preview float opens focused")
            assert.is_false(vim.bo[preview_buf].modifiable)
            local cfg = vim.api.nvim_win_get_config(preview_win)
            local title = type(cfg.title) == "table" and cfg.title[1][1] or tostring(cfg.title)
            assert.is_truthy(title:find("prev0001", 1, true))
            assert.is_truthy(vim.wo[preview_win].winhighlight:find("PiLoopsListFloatTitle", 1, true))

            local lines = vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false)
            local text = table.concat(lines, "\n")
            assert.is_truthy(text:find("first prompt line", 1, true))
            assert.is_truthy(text:find("second prompt line", 1, true), "full prompt keeps all lines")
            assert.is_truthy(text:find("id: prev0001", 1, true))
            assert.is_truthy(text:find("state: paused", 1, true))
            assert.is_truthy(text:find("context: reuse", 1, true))
            assert.is_truthy(text:find("source: literal", 1, true))
            assert.is_nil(text:find("prompt path:", 1, true))
            assert.is_nil(text:find("prompt truncated:", 1, true))
            assert.is_truthy(text:find("interval: 5m", 1, true))
            assert.is_truthy(text:find("iterations: 2/5", 1, true))
            assert.is_truthy(text:find("created:", 1, true))
            assert.is_truthy(text:find("expires: in 1h", 1, true))
            assert.is_truthy(text:find("next due: in 1m 30s", 1, true))
            assert.is_truthy(text:find("last started: 2m ago", 1, true))
            assert.is_truthy(text:find("last settled: 10s ago", 1, true))
            assert.is_truthy(text:find("consecutive failures: 3", 1, true))
            assert.is_truthy(text:find("paused reason: 3 consecutive failures", 1, true))
            assert.is_nil(text:find("until:", 1, true))

            local preview_ns = vim.api.nvim_create_namespace("pi-loops-preview")
            local meta_count = 0
            for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(preview_buf, preview_ns, 0, -1, { details = true })) do
                if mark[4] and mark[4].hl_group == "PiLoopsPreviewMeta" then
                    meta_count = meta_count + 1
                end
            end
            assert.are.equal(13, meta_count)

            -- p inside the preview closes the float and restores focus to the list.
            press("p")
            assert.is_nil(find_win_by_ft("pi-loops-preview"))
            assert.is_true(vim.api.nvim_win_is_valid(panel_win()))
            assert.equals(panel_win(), vim.api.nvim_get_current_win())

            -- Reopen; q inside the preview also closes only the float.
            press("p")
            assert.is_not_nil(find_win_by_ft("pi-loops-preview"))
            press("q")
            assert.is_nil(find_win_by_ft("pi-loops-preview"))
            assert.is_not_nil(panel_win(), "q in the preview does not close the panel")
        end)

        it("p shows the until marker in preview metadata only when non-empty", function()
            loops_by_session[session] = {
                make_loop({ id = "until001", prompt = "poll the deploy", until_marker = "DEPLOY_OK" }),
            }
            Panel.open()
            cursor_on_row(1)
            press("p")

            local preview_win, preview_buf = find_win_by_ft("pi-loops-preview")
            assert.is_not_nil(preview_win)
            local lines = vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false)
            local text = table.concat(lines, "\n")
            assert.is_truthy(text:find("until: DEPLOY_OK", 1, true))

            local until_lnum
            for i, line in ipairs(lines) do
                if line == "until: DEPLOY_OK" then
                    until_lnum = i
                    break
                end
            end
            assert.is_not_nil(until_lnum, "until marker metadata line missing")
            local preview_ns = vim.api.nvim_create_namespace("pi-loops-preview")
            local marks = vim.api.nvim_buf_get_extmarks(
                preview_buf,
                preview_ns,
                { until_lnum - 1, 0 },
                { until_lnum - 1, -1 },
                { details = true }
            )
            assert.is_true(#marks >= 1)
            assert.are.equal("PiLoopsPreviewMeta", marks[1][4].hl_group)
            press("p")
            assert.is_nil(find_win_by_ft("pi-loops-preview"))

            loops_by_session[session] = { make_loop({ id = "until002", prompt = "poll", until_marker = "" }) }
            Panel._render()
            cursor_on_row(1)
            press("p")
            local _, empty_buf = find_win_by_ft("pi-loops-preview")
            local empty_text = table.concat(vim.api.nvim_buf_get_lines(empty_buf, 0, -1, false), "\n")
            assert.is_nil(empty_text:find("until:", 1, true))
            press("p")
        end)

        it("shows preview source, prompt path and truncation metadata", function()
            local function preview_text(fields)
                loops_by_session[session] = {
                    make_loop(vim.tbl_extend("force", { id = "src00001", prompt = "source prompt" }, fields or {})),
                }
                if panel_win() == nil then
                    Panel.open()
                else
                    Panel._render()
                end
                cursor_on_row(1)
                press("p")
                local _, preview_buf = find_win_by_ft("pi-loops-preview")
                assert.is_not_nil(preview_buf)
                local text = table.concat(vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false), "\n")
                press("p")
                assert.is_nil(find_win_by_ft("pi-loops-preview"))
                return text
            end

            local legacy = preview_text({})
            assert.is_truthy(legacy:find("source: literal", 1, true))
            assert.is_nil(legacy:find("prompt path:", 1, true))
            assert.is_nil(legacy:find("prompt truncated:", 1, true))

            local literal = preview_text({ prompt_source = "literal" })
            assert.is_truthy(literal:find("source: literal", 1, true))
            assert.is_nil(literal:find("prompt path:", 1, true))

            local project = preview_text({
                prompt_source = "project",
                prompt_path = ".pi/loop.md",
                prompt_truncated = true,
            })
            assert.is_truthy(project:find("source: project", 1, true))
            assert.is_truthy(project:find("prompt path: .pi/loop.md", 1, true))
            assert.is_truthy(project:find("prompt truncated: yes", 1, true))

            local user = preview_text({
                prompt_source = "user",
                prompt_path = "/agent/loop.md",
                prompt_truncated = false,
            })
            assert.is_truthy(user:find("source: user", 1, true))
            assert.is_truthy(user:find("prompt path: /agent/loop.md", 1, true))
            assert.is_nil(user:find("prompt truncated:", 1, true))

            local builtin = preview_text({ prompt_source = "builtin", prompt_path = "" })
            assert.is_truthy(builtin:find("source: builtin", 1, true))
            assert.is_nil(builtin:find("prompt path:", 1, true))
        end)

        it("shows self-paced metadata in preview only when present", function()
            local function preview_text(fields)
                loops_by_session[session] = {
                    make_loop(vim.tbl_extend("force", { id = "prevpace", prompt = "paced prompt" }, fields or {})),
                }
                if panel_win() == nil then
                    Panel.open()
                else
                    Panel._render()
                end
                cursor_on_row(1)
                press("p")
                local _, preview_buf = find_win_by_ft("pi-loops-preview")
                assert.is_not_nil(preview_buf)
                local text = table.concat(vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false), "\n")
                press("p")
                assert.is_nil(find_win_by_ft("pi-loops-preview"))
                return text
            end

            local legacy = preview_text({})
            assert.is_nil(legacy:find("pace:", 1, true))
            assert.is_nil(legacy:find("last delay:", 1, true))
            assert.is_nil(legacy:find("delay source:", 1, true))
            assert.is_nil(legacy:find("last paced:", 1, true))
            assert.is_nil(legacy:find("delay reason:", 1, true))

            local paced = preview_text({
                self_paced = true,
                last_delay_ms = 180000,
                last_delay_source = "marker",
                last_paced_at = now - 45000,
                last_delay_reason = "waiting for CI",
            })
            assert.is_truthy(paced:find("pace: auto", 1, true))
            assert.is_truthy(paced:find("last delay: 3m", 1, true))
            assert.is_truthy(paced:find("delay source: marker", 1, true))
            assert.is_truthy(paced:find("last paced: 45s ago", 1, true))
            assert.is_truthy(paced:find("delay reason: waiting for CI", 1, true))

            local fallback = preview_text({
                self_paced = true,
                last_delay_ms = 600000,
                last_delay_source = "\27[31mfallback\27[0m",
                last_paced_at = now - 120000,
                last_delay_reason = "\27[32mmissing marker\nmove on\27[0m",
            })
            assert.is_truthy(fallback:find("delay source: fallback", 1, true))
            assert.is_truthy(fallback:find("last paced: 2m ago", 1, true))
            assert.is_truthy(fallback:find("delay reason: missing marker move on", 1, true))
            assert.is_nil(fallback:find("\27", 1, true))
        end)

        it("shows context and round metadata in preview", function()
            local function preview_text(fields)
                loops_by_session[session] = {
                    make_loop(vim.tbl_extend("force", { id = "prevctx1", prompt = "context prompt" }, fields or {})),
                }
                if panel_win() == nil then
                    Panel.open()
                else
                    Panel._render()
                end
                cursor_on_row(1)
                press("p")
                local _, preview_buf = find_win_by_ft("pi-loops-preview")
                assert.is_not_nil(preview_buf)
                local text = table.concat(vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false), "\n")
                press("p")
                assert.is_nil(find_win_by_ft("pi-loops-preview"))
                return text
            end

            local legacy = preview_text({})
            assert.is_truthy(legacy:find("context: reuse", 1, true))
            assert.is_nil(legacy:find("round status:", 1, true))
            assert.is_nil(legacy:find("round session:", 1, true))
            assert.is_nil(legacy:find("round file:", 1, true))

            local reuse = preview_text({ context = "reuse", round_status = "completed" })
            assert.is_truthy(reuse:find("context: reuse", 1, true))
            assert.is_truthy(reuse:find("round status: completed", 1, true))

            local fresh = preview_text({
                context = "fresh",
                round_status = "running",
                round_session_id = "roundid1234567890",
                round_session_file = "/tmp/sessions/round.jsonl",
            })
            assert.is_truthy(fresh:find("context: fresh", 1, true))
            assert.is_truthy(fresh:find("round status: running", 1, true))
            assert.is_truthy(fresh:find("round session: roundid1234567890", 1, true))
            assert.is_truthy(fresh:find("round file: /tmp/sessions/round.jsonl", 1, true))

            local dirty = preview_text({
                context = "fresh",
                round_status = "\27[31mfailed\27[0m",
                round_session_id = "\27[32mroundid2\27[0m",
                round_session_file = "\27[33m/tmp/a\nb.jsonl\27[0m",
            })
            assert.is_truthy(dirty:find("round status: failed", 1, true))
            assert.is_truthy(dirty:find("round session: roundid2", 1, true))
            assert.is_truthy(dirty:find("round file: /tmp/a b.jsonl", 1, true))
            assert.is_nil(dirty:find("\27", 1, true))
        end)

        it("previews cron/tz and an absolute UTC next wall without interval metadata", function()
            local loop = make_loop({
                id = "cronprev",
                prompt = "weekday check",
                cron = "0 9 * * 1-5",
                tz = "Asia/Shanghai",
                next_due_at = now + 60000,
                next_wall_ms = 1767225600000,
            })
            loop.interval_ms = nil
            loops_by_session[session] = { loop }
            Panel.open()
            cursor_on_row(1)
            press("p")

            local preview_win, preview_buf = find_win_by_ft("pi-loops-preview")
            assert.is_not_nil(preview_win)
            local text = table.concat(vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false), "\n")
            assert.is_truthy(text:find("cron: 0 9 * * 1-5", 1, true))
            assert.is_truthy(text:find("tz: Asia/Shanghai", 1, true))
            assert.is_nil(text:find("interval:", 1, true))
            assert.is_truthy(text:find("next due: in 1m", 1, true))
            assert.is_truthy(text:find("next wall: 2026-01-01 00:00:00 UTC", 1, true))
            press("p")

            local local_cron = make_loop({
                id = "cronloc1",
                prompt = "local cron",
                cron = "*/5 * * * *",
                next_due_at = now + 60000,
                next_wall_ms = 1700000000000,
            })
            local_cron.interval_ms = nil
            loops_by_session[session] = { local_cron }
            Panel._render()
            cursor_on_row(1)
            press("p")
            local _, local_buf = find_win_by_ft("pi-loops-preview")
            local local_text = table.concat(vim.api.nvim_buf_get_lines(local_buf, 0, -1, false), "\n")
            assert.is_truthy(local_text:find("cron: */5 * * * *", 1, true))
            assert.is_nil(local_text:find("tz:", 1, true))
            assert.is_nil(local_text:find("interval:", 1, true))
            assert.is_truthy(local_text:find("next wall: 2023-11-14 22:13:20 UTC", 1, true))
            press("p")
        end)

        it("keeps interval preview metadata unchanged and tolerates a missing interval_ms", function()
            local interval = make_loop({ id = "prevint1", prompt = "interval", interval_ms = 300000 })
            loops_by_session[session] = { interval }
            Panel.open()
            cursor_on_row(1)
            press("p")
            local _, preview_buf = find_win_by_ft("pi-loops-preview")
            local text = table.concat(vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false), "\n")
            assert.is_truthy(text:find("interval: 5m", 1, true))
            assert.is_nil(text:find("cron:", 1, true))
            assert.is_nil(text:find("tz:", 1, true))
            assert.is_nil(text:find("next wall:", 1, true))
            press("p")

            local missing = make_loop({ id = "prevnil1", prompt = "missing interval" })
            missing.interval_ms = nil
            loops_by_session[session] = { missing }
            Panel._render()
            cursor_on_row(1)
            press("p")
            local _, missing_buf = find_win_by_ft("pi-loops-preview")
            local missing_text = table.concat(vim.api.nvim_buf_get_lines(missing_buf, 0, -1, false), "\n")
            assert.is_truthy(missing_text:find("interval: 0s", 1, true))
            press("p")
        end)

        it("renders, previews and formats snapshots without filesystem I/O", function()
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
                    prompt = "snapshot prompt",
                    prompt_source = "project",
                    prompt_path = "/nonexistent/project/.pi/loop.md",
                    prompt_truncated = true,
                })
                local line = Panel.format_line({ loop = loop }, 0, 120, now)
                assert.is_truthy(line:find("source=project", 1, true))
                loops_by_session[session] = { loop }
                Panel.open()
                assert.is_truthy(panel_text():find("snapshot prompt", 1, true))
                assert.is_truthy(panel_text():find("source=project", 1, true))
                cursor_on_row(1)
                press("p")
                local _, preview_buf = find_win_by_ft("pi-loops-preview")
                assert.is_not_nil(preview_buf)
                local preview = table.concat(vim.api.nvim_buf_get_lines(preview_buf, 0, -1, false), "\n")
                assert.is_truthy(preview:find("snapshot prompt", 1, true))
                assert.is_truthy(preview:find("prompt path: /nonexistent/project/.pi/loop.md", 1, true))
                assert.is_truthy(preview:find("prompt truncated: yes", 1, true))
                press("p")
            end)
            for _, name in ipairs(names) do
                uv_mod[name] = originals[name]
            end
            assert.is_true(ok, tostring(err))
            assert.equals(0, #calls, "panel must not perform filesystem I/O")
        end)

        it("? toggles the help overlay listing the exact approved lines", function()
            Panel.open()
            assert.same(EXPECTED_HELP, Panel._help_entries())
            press("?")
            local help_win, help_buf = find_win_by_ft("pi-dialog")
            assert.is_not_nil(help_win)
            assert.is_false(vim.api.nvim_win_get_config(help_win).focusable)
            local text = table.concat(vim.api.nvim_buf_get_lines(help_buf, 0, -1, false), "\n")
            for _, entry in ipairs(EXPECTED_HELP) do
                assert.is_truthy(text:find(entry[1], 1, true), "help lists key " .. entry[1])
                assert.is_truthy(text:find(entry[2], 1, true), "help lists desc " .. entry[2])
            end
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
            assert.equals("tabb0001", Panel._rows(tab_b)[1].loop.id)

            -- A change in background tab A must not overwrite shared buffer tab B.
            loops_by_session[session] = { make_loop({ id = "taba0002", prompt = "tab A updated" }) }
            Panel.on_loop_change(session)
            vim.wait(200, function()
                return false
            end)
            assert.is_truthy(panel_text():find("tab B prompt", 1, true))
            assert.is_nil(panel_text():find("tab A updated", 1, true))
            assert.equals("taba0001", Panel._rows(tab_a)[1].loop.id, "background rows wait for TabEnter")

            -- Switching back refreshes the shared buffer from tab A's session.
            vim.api.nvim_set_current_tabpage(tab_a)
            assert.is_true(vim.wait(2000, function()
                return panel_text():find("tab A updated", 1, true) ~= nil
            end, 10))
            assert.is_nil(panel_text():find("tab B prompt", 1, true))
            assert.equals("taba0002", Panel._rows(tab_a)[1].loop.id)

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

        it("refreshes the current tab on TabEnter/VimResized and truncates to window width", function()
            loops_by_session[session] = { make_loop({ id = "evt00001", prompt = "before event" }) }
            Panel.open()
            assert.is_truthy(panel_text():find("before event", 1, true))

            loops_by_session[session] = {
                make_loop({
                    id = "evt00002",
                    prompt = string.rep("宽字符", 30),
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
            local wide_ok = vim.wait(2000, function()
                local lines = panel_lines()
                local row_line = lines[Panel._header_lines() + 1]
                return row_line ~= nil and vim.fn.strdisplaywidth(row_line) > 90
            end, 10)
            mocked_width = 90
            vim.api.nvim_exec_autocmds("VimResized", { group = "PiLoopsPanel" })
            local narrow_ok = vim.wait(2000, function()
                local lines = panel_lines()
                local row_line = lines[Panel._header_lines() + 1]
                return row_line ~= nil
                    and vim.fn.strdisplaywidth(row_line) <= 90
                    and row_line:find("…", 1, true) ~= nil
            end, 10)
            vim.api.nvim_win_get_width = original_get_width
            assert.is_true(wide_ok)
            assert.is_true(narrow_ok)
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
            assert.is_truthy(row:find("narrow01", 1, true))
            assert.is_truthy(row:find("…", 1, true))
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
            assert.is_truthy(row:find("next in 5m", 1, true), row)
            assert.is_nil(row:find("tiny0001", 1, true), "compact fallback drops the id")

            local function compact(fields, tick)
                local loop = make_loop(fields)
                local line, chunks = Panel.format_line({ loop = loop }, tick or 0, 16, now)
                assert.is_true(vim.fn.strdisplaywidth("  " .. line) <= 16, line)
                assert.is_true(#chunks >= 2)
                for _, chunk in ipairs(chunks) do
                    assert.is_true(chunk[1] >= 0)
                    assert.is_true(chunk[2] >= chunk[1])
                    assert.is_true(chunk[2] <= #line)
                end
                assert.are.equal(Panel.dot_hl({ loop = loop }), chunks[#chunks][3])
                return line
            end
            assert.are.equal("○ next in 5m", compact({ state = "waiting", next_due_at = now + 300000 }))
            assert.are.equal("○ due now", compact({ state = "waiting", next_due_at = now }))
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
        it("_reset closes help, preview, list window, timer and sidebar claim", function()
            Config.options.loop.panel.width = 60
            loops_by_session[session] = { make_loop({ state = "running", last_started_at = now, next_due_at = nil }) }
            Panel.open()
            press("?")
            assert.is_not_nil(find_win_by_ft("pi-dialog"))
            press("p")
            assert.is_not_nil(find_win_by_ft("pi-loops-preview"))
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
