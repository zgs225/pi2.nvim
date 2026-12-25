-- Loop Console (loop task center) — lua/pi/ui/loop_console.lua.
--
-- Hermetic: session manager, pi.loop, subsession viewer, Loop Builder and
-- notify are stubbed; package.loaded is restored after every test. The console
-- reads the shared `pi.loop.views(session)` projection only (one call per
-- render), so the fixtures are plain `pi.LoopView` tables. Covers the wide
-- two-column layout, the narrow drill-down, the one-line title-only list,
-- grouping/header skipping, selection metadata, the selected task's actions,
-- the read-only round descriptor for trimmed rounds, the `opts.loop_id`
-- positioning, truncation honesty, close/cleanup and the `:PiLoop console`
-- command/completion.

local Console = require("pi.ui.loop_console")
local Config = require("pi.config")

local saved = {
    manager = package.loaded["pi.sessions.manager"],
    loop = package.loaded["pi.loop"],
    viewer = package.loaded["pi.ui.subsession_viewer"],
    form = package.loaded["pi.ui.loop_form"],
    notify = package.loaded["pi.notify"],
    subsessions = package.loaded["pi.subsessions"],
}

local now = 1000000
local session = { id = "sess-console", title = "Demo Session", cwd = "/tmp/demo", chat = {} }
local current_session
local views = {}
local notifications = {}
local api_calls = {}
local viewer_calls = {}
local form_calls = {}
local subsession_calls = {}
local change_callbacks = {}
local unsubscribed = 0
local views_calls = 0

local manager_stub = {
    get = function()
        return current_session
    end,
    get_for_tab = function()
        return current_session
    end,
}

local loop_stub = {}
local notify_stub = {
    info = function(msg)
        notifications[#notifications + 1] = { level = "info", msg = msg }
    end,
    warn = function(msg)
        notifications[#notifications + 1] = { level = "warn", msg = msg }
    end,
    error = function(msg)
        notifications[#notifications + 1] = { level = "error", msg = msg }
    end,
}
local viewer_stub = {
    open_round = function(round, opts)
        viewer_calls[#viewer_calls + 1] = { round = round, opts = opts }
        return true
    end,
}
local form_stub = {
    open = function(opts)
        form_calls[#form_calls + 1] = opts
        return true
    end,
}
local subsessions_stub = {
    switch_to = function()
        subsession_calls[#subsession_calls + 1] = "switch_to"
    end,
    revive = function()
        subsession_calls[#subsession_calls + 1] = "revive"
    end,
}

local function install_stubs()
    loop_stub.now_ms = function()
        return now
    end
    loop_stub.views = function()
        views_calls = views_calls + 1
        return views
    end
    loop_stub.pause = function(s, id)
        api_calls[#api_calls + 1] = { name = "pause", session = s, id = id }
        return { id = id }
    end
    loop_stub.resume = function(s, id)
        api_calls[#api_calls + 1] = { name = "resume", session = s, id = id }
        return { id = id }
    end
    loop_stub.run_now = function(s, id)
        api_calls[#api_calls + 1] = { name = "run_now", session = s, id = id }
        return { id = id }
    end
    loop_stub.stop = function(s, id)
        api_calls[#api_calls + 1] = { name = "stop", session = s, id = id }
        return { id = id }
    end
    loop_stub.on_change = function(fn)
        change_callbacks[#change_callbacks + 1] = fn
        local active = true
        return function()
            if active then
                active = false
                unsubscribed = unsubscribed + 1
            end
        end
    end
    package.loaded["pi.sessions.manager"] = manager_stub
    package.loaded["pi.loop"] = loop_stub
    package.loaded["pi.ui.subsession_viewer"] = viewer_stub
    package.loaded["pi.ui.loop_form"] = form_stub
    package.loaded["pi.notify"] = notify_stub
    package.loaded["pi.subsessions"] = subsessions_stub
end

local function restore_stubs()
    package.loaded["pi.sessions.manager"] = saved.manager
    package.loaded["pi.loop"] = saved.loop
    package.loaded["pi.ui.subsession_viewer"] = saved.viewer
    package.loaded["pi.ui.loop_form"] = saved.form
    package.loaded["pi.notify"] = saved.notify
    package.loaded["pi.subsessions"] = saved.subsessions
end

---@param fields table?
---@return pi.LoopView
local function make_view(fields)
    local base = {
        loop_id = "loop-a",
        title = "Build Watch",
        prompt = "run the tests",
        phase = "waiting",
        phase_label = "waiting",
        is_active = false,
        live = true,
        closed = false,
        context = "reuse",
        pace = "fixed",
        interval_ms = 300000,
        iteration = 1,
        started_at = now - 60000,
        next_due_at = now + 60000,
        elapsed_ms = 60000,
        consecutive_failures = 0,
        rounds = {},
        events = {},
        counts = { rounds = 0, events = 0, rounds_dropped = 0, events_dropped = 0, truncated = false },
        truncated = false,
    }
    return vim.tbl_extend("force", base, fields or {})
end

---@return string
local function buffer_text()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(w) then
            local b = vim.api.nvim_win_get_buf(w)
            if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "pi-loop-console" then
                return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
            end
        end
    end
    return ""
end

local console_buf

---@param needle string
---@return integer
local function line_of(needle)
    local b = assert(console_buf(), "console buffer missing")
    local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
    for i, line in ipairs(lines) do
        if line:find(needle, 1, true) then
            return i
        end
    end
    error("line not found: " .. needle .. "\n" .. table.concat(lines, "\n"))
end

---@param needle string
---@return boolean
local function has_text(needle)
    return buffer_text():find(needle, 1, true) ~= nil
end

---@return string[]
local function buffer_lines()
    local b = assert(console_buf(), "console buffer missing")
    return vim.api.nvim_buf_get_lines(b, 0, -1, false)
end

---@param text string
---@return string
local function strip_trailing(text)
    return (text:gsub("%s+$", ""))
end

---@param line string
---@return string
local function left_of(line)
    local sep = line:find(" │ ", 1, true)
    if not sep then
        return line
    end
    return line:sub(1, sep - 1)
end

--- Row index whose left column (or whole narrow line) contains `needle`.
---@param needle string
---@return integer
local function left_line_of(needle)
    for i, line in ipairs(buffer_lines()) do
        if left_of(line):find(needle, 1, true) then
            return i
        end
    end
    error("left-column line not found: " .. needle .. "\n" .. buffer_text())
end

--- Background selection bars (priority 5) drawn by the console.
---@return { row: integer, col: integer, end_col: integer }[]
local function selection_bars()
    local b = assert(console_buf(), "console buffer missing")
    local nsid = vim.api.nvim_get_namespaces()["pi-loop-console"]
    assert.is_not_nil(nsid, "pi-loop-console namespace missing")
    local out = {}
    local sel_id = vim.api.nvim_get_hl_id_by_name("PiLoopConsoleSelected")
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(b, nsid, 0, -1, { details = true })) do
        local details = mark[4] or {}
        local hl = details.hl_group
        if details.priority == 5 and (hl == "PiLoopConsoleSelected" or hl == sel_id) then
            out[#out + 1] = { row = mark[2] + 1, col = mark[3], end_col = details.end_col }
        end
    end
    return out
end

---@param b integer
---@param lhs string
local function press(b, lhs)
    for _, map in ipairs(vim.api.nvim_buf_get_keymap(b, "n")) do
        if map.lhs == lhs then
            map.callback()
            return
        end
    end
    error("keymap not found: " .. lhs)
end

console_buf = function()
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(w) then
            local b = vim.api.nvim_win_get_buf(w)
            if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "pi-loop-console" then
                return b, w
            end
        end
    end
    return nil, nil
end

local function console_win()
    return select(2, console_buf())
end

--- Move the cursor onto `lnum` and fire CursorMoved (as normal-mode motion does).
---@param lnum integer
local function cursor_to(lnum)
    local b, w = console_buf()
    assert.is_not_nil(w, "console window missing")
    vim.api.nvim_set_current_win(w)
    vim.api.nvim_win_set_cursor(w, { lnum, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = b })
end

---@return integer
local function clock_at(at)
    return os.date("%H:%M:%S", math.floor(at / 1000))
end

local function setup_rich_data()
    current_session = session
    views_calls = 0
    local finished_round = {
        loop_id = "loop-active",
        iteration = 2,
        index = 1,
        status = "completed",
        status_label = "finished",
        title = "Build Watch",
        settled = true,
        can_open = true,
        session_id = "round-2",
        session_file = "/tmp/round-2.jsonl",
        duration_ms = 5520000,
        duration = "1h32m",
        headline = "All tests pass",
    }
    local running_round = {
        loop_id = "loop-active",
        iteration = 3,
        index = 1,
        status = "running",
        status_label = "running",
        title = "Build Watch",
        can_open = true,
        session_id = "round-3",
        started_at = now - 120000,
    }
    local failed_round = {
        loop_id = "loop-b",
        iteration = 22,
        index = 1,
        status = "failed",
        status_label = "failed",
        title = "Nightly Report",
        settled = true,
        stale = false,
        can_open = true,
        session_id = "round-22",
        session_file = "/tmp/round-22.jsonl",
        duration_ms = 61000,
        duration = "1m",
        error = "backend exploded",
        usage = { input = 1200, output = 800 },
    }
    views = {
        make_view({
            loop_id = "loop-active",
            title = "Build Watch",
            prompt = "run the tests with details\nsecond prompt line",
            phase = "running",
            phase_label = "running",
            is_active = true,
            context = "fresh",
            pace = "auto",
            interval_ms = 120000,
            iteration = 3,
            max_iterations = 5,
            started_at = now - 600000,
            next_due_at = now + 30000,
            elapsed_ms = 600000,
            current_round = running_round,
            latest_round = finished_round,
            rounds = { finished_round },
            events = {
                {
                    at = now - 10000,
                    kind = "round_started",
                    severity = "info",
                    iteration = 3,
                    message = "Build Watch · Round #3 started",
                },
                {
                    at = now - 5000,
                    kind = "round_interrupted",
                    severity = "warn",
                    iteration = 2,
                    message = "RAW MESSAGE MUST NOT BE SHOWN",
                },
            },
            counts = { rounds = 1, events = 2, rounds_dropped = 0, events_dropped = 0, truncated = false },
        }),
        make_view({
            loop_id = "loop-b",
            title = "Nightly Report",
            prompt = "write the nightly report",
            phase = "closed",
            phase_label = "closed",
            live = false,
            closed = true,
            close_reason = "max_iterations",
            close_reason_label = "max iterations",
            closed_at = now - 10000,
            context = "reuse",
            iteration = 22,
            max_iterations = 22,
            latest_round = failed_round,
            rounds = { failed_round },
            events = {},
        }),
    }
end

describe("loop console", function()
    local original_confirm = vim.fn.confirm
    local original_columns = vim.o.columns
    local original_lines = vim.o.lines

    before_each(function()
        Console._reset()
        install_stubs()
        current_session = session
        views = {}
        views_calls = 0
        notifications = {}
        api_calls = {}
        viewer_calls = {}
        form_calls = {}
        subsession_calls = {}
        change_callbacks = {}
        unsubscribed = 0
        vim.fn.confirm = function()
            return 2
        end
    end)

    after_each(function()
        Console._reset()
        vim.fn.confirm = original_confirm
        vim.o.columns = original_columns
        vim.o.lines = original_lines
        restore_stubs()
    end)

    it("warns and opens no window when there is no active session", function()
        current_session = nil
        local win = Console.open()
        assert.is_nil(win)
        assert.is_false(Console.is_open())
        assert.equals(1, #notifications)
        assert.equals("warn", notifications[1].level)
        assert.equals("No active session", notifications[1].msg)
        assert.is_nil(console_buf())
    end)

    it("opens a centered float and shows the empty state with a hint", function()
        local win = Console.open()
        assert.is_not_nil(win)
        assert.is_true(Console.is_open())
        local b = console_buf()
        assert.is_not_nil(b)
        assert.equals("pi-loop-console", vim.bo[b].filetype)
        assert.equals("nofile", vim.bo[b].buftype)
        assert.equals("wipe", vim.bo[b].bufhidden)
        assert.is_false(vim.bo[b].modifiable)
        assert.is_false(vim.wo[win].wrap)
        assert.equals("pi://loop-console", vim.api.nvim_buf_get_name(b))
        local cfg = vim.api.nvim_win_get_config(win)
        assert.equals("editor", cfg.relative)
        assert.equals("rounded", type(cfg.border) == "table" and "rounded" or cfg.border)
        assert.is_true(has_text("Loop Console · Demo Session"))
        assert.is_true(has_text("cwd: /tmp/demo"))
        assert.is_true(has_text("No loops in this session"))
        assert.is_true(has_text("Press n to create a loop"))
        assert.is_true(has_text("? help · q close"))
        assert.is_false(vim.wo[win].cursorline)
    end)

    it("renders each narrow task as one title+status-dot-only line in the list", function()
        setup_rich_data()
        local win = Console.open()
        assert.equals(1, views_calls)
        local lines = buffer_lines()
        local running_row = line_of("Running")
        assert.equals("Running", lines[running_row])
        assert.equals("▸ ● Build Watch", lines[running_row + 1])
        assert.equals("Closed", lines[running_row + 2])
        assert.equals("  ◇ Nightly Report", lines[running_row + 3])
        -- Exactly one line per task; title and status dot only, no phase/timing/iteration/summary.
        assert.is_nil(buffer_text():find("│", 1, true), "narrow layout is a single list")
        local list_text = table.concat({
            lines[running_row],
            lines[running_row + 1],
            lines[running_row + 2],
            lines[running_row + 3],
        }, "\n")
        for _, forbidden in ipairs({
            "running",
            "closed",
            "R3",
            "R22",
            "R3/5",
            "R22/22",
            "next in",
            "backend exploded",
            "All tests pass",
            "2m",
        }) do
            assert.is_nil(list_text:find(forbidden, 1, true), "status leaked into list: " .. forbidden)
        end
        -- Selection highlight covers only the selected task row on narrow.
        local bars = selection_bars()
        assert.equals(1, #bars)
        assert.equals(running_row + 1, bars[1].row)
        assert.equals(#lines[running_row + 1], bars[1].end_col)
        assert.is_false(vim.wo[win].cursorline)
        -- The prompt and the activity audit are detail-only; the raw event
        -- message text is never rendered anywhere.
        assert.is_nil(buffer_text():find("run the tests with details", 1, true))
        assert.is_nil(buffer_text():find("RAW MESSAGE MUST NOT BE SHOWN", 1, true))
    end)

    it("shows the truncation hint from view.counts", function()
        current_session = session
        views = {
            make_view({
                loop_id = "loop-t",
                phase = "closed",
                phase_label = "closed",
                live = false,
                closed = true,
                closed_at = now - 1000,
                close_reason = "finished",
                close_reason_label = "finished",
                counts = {
                    rounds = 2,
                    events = 1,
                    rounds_dropped = 3,
                    events_dropped = 5,
                    truncated = true,
                },
                truncated = true,
            }),
        }
        Console.open()
        assert.is_true(has_text("history truncated · 3 round(s), 5 event(s) dropped"))
    end)

    it("narrow layout drills into the detail and returns with q", function()
        setup_rich_data()
        local win = Console.open()
        local b = console_buf()
        assert.equals("list", Console._mode())
        press(b, "<CR>")
        assert.equals("detail", Console._mode())
        assert.is_true(Console.is_open())
        assert.is_true(has_text("phase running · R3/5 · context=fresh"))
        assert.is_true(has_text("run the tests with details second prompt line"))
        assert.is_true(has_text("rounds (2)"))
        assert.is_true(has_text("task"))
        assert.is_true(has_text("activity"))
        -- Activity audit: human-readable kind + round + clock, never raw message text.
        assert.is_true(has_text("· round started · R3 · " .. clock_at(now - 10000)), buffer_text())
        assert.is_true(has_text("· round interrupted · R2 · " .. clock_at(now - 5000)))
        assert.is_nil(buffer_text():find("RAW MESSAGE MUST NOT BE SHOWN", 1, true))
        -- The embedded back hint was removed; it is merged into the bottom short footer hint.
        assert.is_nil(buffer_text():find("<Esc>/q back to the list", 1, true))
        -- q returns to the list, a second q closes the console.
        press(b, "q")
        assert.equals("list", Console._mode())
        assert.is_true(Console.is_open())
        assert.is_false(has_text("phase running · R3/5"))
        local title_row = line_of("Build Watch")
        assert.equals("▸ ● Build Watch", buffer_lines()[title_row])
        assert.is_nil(buffer_text():find("● running", 1, true))
        press(b, "q")
        assert.is_false(Console.is_open())
        assert.is_nil(console_win())
        assert.is_not_nil(win)
    end)

    it("wide layout shows one-line titles on the left and all status detail on the right", function()
        vim.o.columns = 200
        vim.o.lines = 50
        setup_rich_data()
        local win = Console.open()
        assert.is_not_nil(win)
        assert.is_true(console_win() and vim.api.nvim_win_get_width(console_win()) >= 120)
        assert.is_false(vim.wo[win].cursorline)
        local text = buffer_text()
        assert.is_truthy(text:find("│", 1, true))

        local lines = buffer_lines()
        local task_row = left_line_of("Build Watch")
        assert.equals("▸ ● Build Watch", strip_trailing(left_of(lines[task_row])))
        assert.is_nil(left_of(lines[task_row]):find("running", 1, true))
        assert.is_nil(left_of(lines[task_row]):find("R3", 1, true))
        assert.is_nil(left_of(lines[task_row]):find("All tests pass", 1, true))
        -- One line per task: the Build Watch row is immediately followed by the next group header.
        assert.equals("Closed", strip_trailing(left_of(lines[task_row + 1])))

        -- Right detail carries the complete status information.
        assert.is_true(has_text("phase running · R3/5 · context=fresh"))
        assert.is_true(has_text("run the tests with details second prompt line"))
        assert.is_true(has_text("schedule: every 2m · max 5 · pace auto"))
        assert.is_true(has_text("✓ R2 finished in 1h32m — All tests pass"))
        assert.is_true(has_text("R3 running"))
        assert.is_nil(buffer_text():find("↻", 1, true))
        assert.is_true(has_text("round started"))
        assert.is_true(has_text("rounds (2)"))
        assert.equals("loop-active", Console._selection().loop_id)

        -- Selection background covers only the left cell, up to (not across) the bar.
        local sep = lines[task_row]:find(" │ ", 1, true)
        assert.is_not_nil(sep)
        local left_end = sep - 1
        local bars = selection_bars()
        assert.equals(1, #bars)
        assert.equals(task_row, bars[1].row)
        assert.equals(left_end, bars[1].end_col)
        assert.is_true(bars[1].end_col < #lines[task_row])

        -- Moving the cursor onto the closed task selects it and swaps the detail.
        cursor_to(left_line_of("Nightly Report"))
        assert.equals("loop-b", Console._selection().loop_id)
        assert.is_true(has_text("close: max iterations"))
        assert.is_true(has_text("context=reuse"))
        assert.is_true(has_text("ran 1m"))
        assert.is_true(has_text("schedule: every 5m · max 22"))
        assert.is_true(has_text("✗ R22 failed after 1m: backend exploded"))
        assert.is_true(has_text("error: backend exploded"))
        assert.is_true(has_text("usage: input=1200 · output=800"))
        local closed_lines = buffer_lines()
        local closed_row = left_line_of("Nightly Report")
        assert.equals("▸ ◇ Nightly Report", strip_trailing(left_of(closed_lines[closed_row])))
        bars = selection_bars()
        assert.equals(1, #bars)
        assert.equals(closed_row, bars[1].row)
        assert.equals(closed_lines[closed_row]:find(" │ ", 1, true) - 1, bars[1].end_col)
    end)

    it("updates the header cwd from the selected task workspace with round > view > session priority", function()
        current_session = session
        views = {
            make_view({
                loop_id = "loop-current",
                title = "Current Workspace",
                phase = "running",
                phase_label = "running",
                current_round = { iteration = 3, status = "running", workspace = "/ws/current" },
                latest_round = { iteration = 2, status = "completed", workspace = "/ws/latest" },
                workspace = "/ws/view",
            }),
            make_view({
                loop_id = "loop-latest",
                title = "Latest Workspace",
                phase = "waiting",
                phase_label = "waiting",
                current_round = nil,
                latest_round = { iteration = 1, status = "completed", workspace = "/ws/latest-only" },
                workspace = "/ws/view-only",
            }),
            make_view({
                loop_id = "loop-view",
                title = "View Workspace",
                phase = "waiting",
                phase_label = "waiting",
                current_round = nil,
                latest_round = nil,
                rounds = {},
                workspace = "/ws/view-only",
            }),
            make_view({
                loop_id = "loop-fallback",
                title = "Fallback Workspace",
                phase = "closed",
                phase_label = "closed",
                live = false,
                closed = true,
                close_reason = "finished",
                close_reason_label = "finished",
                current_round = nil,
                latest_round = nil,
                rounds = {},
                workspace = nil,
            }),
        }
        Console.open()
        assert.is_true(has_text("cwd: /ws/current"))
        cursor_to(left_line_of("Latest Workspace"))
        assert.equals("loop-latest", Console._selection().loop_id)
        assert.is_true(has_text("cwd: /ws/latest-only"))
        assert.is_false(has_text("cwd: /ws/current"))
        cursor_to(left_line_of("View Workspace"))
        assert.is_true(has_text("cwd: /ws/view-only"))
        cursor_to(left_line_of("Fallback Workspace"))
        assert.is_true(has_text("cwd: /tmp/demo"))
    end)

    it("skips group headers so they never become a selection stop", function()
        current_session = session
        views = {
            make_view({ loop_id = "loop-1", title = "First Task", phase = "running", phase_label = "running" }),
            make_view({
                loop_id = "loop-2",
                title = "Second Task",
                phase = "closed",
                phase_label = "closed",
                closed = true,
                live = false,
            }),
        }
        Console.open()
        assert.equals("loop-1", Console._selection().loop_id)
        local first = line_of("First Task")
        local header = line_of("Closed")
        local second = line_of("Second Task")
        assert.equals(first + 1, header)
        assert.equals(header + 1, second)
        -- Moving down onto the header snaps to the next task.
        cursor_to(header)
        assert.equals("loop-2", Console._selection().loop_id)
        assert.equals(second, vim.api.nvim_win_get_cursor(console_win())[1])
        -- Moving back up onto the header snaps to the previous task.
        cursor_to(header)
        assert.equals("loop-1", Console._selection().loop_id)
        assert.equals(first, vim.api.nvim_win_get_cursor(console_win())[1])
    end)

    it("opens the round under the cursor read-only with o and <CR>, never spawning", function()
        setup_rich_data()
        vim.o.columns = 200
        vim.o.lines = 50
        Console.open()
        local b = console_buf()
        -- Wide: put the cursor on the RIGHT column of the row carrying the
        -- finished round (R2). A wide line carries the left task cell and a
        -- detail row, so the column decides what `<CR>` means.
        local round_row = line_of("✓ R2 finished in 1h32m")
        local win = console_win()
        local lines = buffer_lines()
        local sep = assert(lines[round_row]:find(" │ ", 1, true))
        vim.api.nvim_win_set_cursor(win, { round_row, sep })
        vim.api.nvim_exec_autocmds("CursorMoved", { buffer = b })
        press(b, "<CR>")
        assert.equals(1, #viewer_calls)
        assert.equals("round-2", viewer_calls[1].round.round_session_id)
        assert.equals("/tmp/round-2.jsonl", viewer_calls[1].round.round_session_file)
        assert.equals("round-2", viewer_calls[1].round.session_id)
        assert.equals("/tmp/demo", viewer_calls[1].opts.cwd)
        assert.equals("Build Watch", viewer_calls[1].round.title)
        assert.equals(2, viewer_calls[1].round.iteration)
        press(b, "o")
        assert.equals(2, #viewer_calls)
        assert.equals("round-2", viewer_calls[2].round.round_session_id)
        assert.equals(0, #subsession_calls)
    end)

    it("wide <CR> on a task row selects it and jumps to its rounds without opening a preview", function()
        setup_rich_data()
        vim.o.columns = 200
        vim.o.lines = 50
        Console.open()
        local b = console_buf()
        local win = console_win()
        -- Cursor in the LEFT column of the Build Watch task row.
        cursor_to(left_line_of("Build Watch"))
        assert.equals("loop-active", Console._selection().loop_id)
        press(b, "<CR>")
        assert.equals(0, #viewer_calls)
        -- The wide layout already shows the detail beside the list: no drill-down.
        assert.equals("list", Console._mode())
        assert.is_true(Console.is_open())
        -- The cursor left the task row for the detail's first round row.
        local ln, col = unpack(vim.api.nvim_win_get_cursor(win))
        local lines = buffer_lines()
        local sep = assert(lines[ln]:find(" │ ", 1, true), lines[ln])
        assert.is_true(col >= sep, "cursor must sit in the right column")
        assert.is_truthy(lines[ln]:find("R3", 1, true), lines[ln])
    end)

    it("narrow <CR> drills into the detail and lands on the first round row", function()
        setup_rich_data()
        local b = console_buf()
        Console.open()
        b = console_buf()
        press(b, "<CR>")
        assert.equals("detail", Console._mode())
        local ln = vim.api.nvim_win_get_cursor(console_win())[1]
        local lines = buffer_lines()
        assert.is_truthy(lines[ln]:find("R3", 1, true), "expected the live round row, got: " .. tostring(lines[ln]))
        assert.equals(0, #viewer_calls)
    end)

    it("<CR> on a task without rounds stays put and explains why", function()
        current_session = session
        vim.o.columns = 200
        vim.o.lines = 50
        views = { make_view({ loop_id = "loop-empty", title = "Empty Loop", rounds = {} }) }
        Console.open()
        local b = console_buf()
        local row = left_line_of("Empty Loop")
        vim.api.nvim_win_set_cursor(console_win(), { row, 0 })
        press(b, "<CR>")
        assert.equals(0, #viewer_calls)
        local found = false
        for _, n in ipairs(notifications) do
            if n.level == "info" and n.msg:find("No rounds recorded", 1, true) then
                found = true
            end
        end
        assert.is_true(found, vim.inspect(notifications))
    end)

    it("o on a task row without a round under the cursor opens its current/latest round", function()
        setup_rich_data()
        Console.open()
        local b = console_buf()
        -- Narrow list: the cursor is on the first task row (no round target).
        press(b, "o")
        assert.equals(1, #viewer_calls)
        assert.equals("round-3", viewer_calls[1].round.round_session_id)
        assert.equals("loop-active", viewer_calls[1].round.loop_id)
        assert.equals("/tmp/demo", viewer_calls[1].opts.cwd)
        assert.equals(0, #subsession_calls)
    end)

    it("notifies when the selected task has no openable round", function()
        current_session = session
        views = { make_view({ loop_id = "loop-empty", rounds = {}, current_round = nil, latest_round = nil }) }
        Console.open()
        local b = console_buf()
        press(b, "o")
        assert.equals(0, #viewer_calls)
        local found = false
        for _, n in ipairs(notifications) do
            if n.level == "info" and n.msg:find("No round to open", 1, true) then
                found = true
            end
        end
        assert.is_true(found)
        assert.equals(0, #subsession_calls)
    end)

    it("p/e/x act only on the selected task; x confirms and explains the running round", function()
        vim.o.columns = 200
        vim.o.lines = 50
        setup_rich_data()
        Console.open()
        local b = console_buf()
        -- Select the closed task first: controls must not touch the running one.
        cursor_to(left_line_of("Nightly Report"))
        assert.equals("loop-b", Console._selection().loop_id)
        press(b, "p")
        assert.equals(0, #api_calls, "a closed task cannot be paused")
        local inactive = false
        for _, n in ipairs(notifications) do
            if n.level == "info" and n.msg == "Loop is not active" then
                inactive = true
            end
        end
        assert.is_true(inactive)

        -- Select the running task and pause it.
        cursor_to(left_line_of("Build Watch"))
        assert.equals("loop-active", Console._selection().loop_id)
        press(b, "p")
        assert.equals(1, #api_calls)
        assert.equals("pause", api_calls[1].name)
        assert.equals(session, api_calls[1].session)
        assert.equals("loop-active", api_calls[1].id)

        press(b, "e")
        assert.equals(2, #api_calls)
        assert.equals("run_now", api_calls[2].name)
        assert.equals("loop-active", api_calls[2].id)

        local prompts = {}
        vim.fn.confirm = function(prompt, choices, default)
            prompts[#prompts + 1] = { prompt = prompt, choices = choices, default = default }
            return 2
        end
        press(b, "x")
        assert.equals(2, #api_calls)
        assert.is_truthy(prompts[1].prompt:find("loop-active", 1, true))
        assert.is_truthy(prompts[1].prompt:find("current running round continues", 1, true))
        assert.equals("&Yes\n&No", prompts[1].choices)
        assert.equals(2, prompts[1].default)

        vim.fn.confirm = function()
            return 1
        end
        press(b, "x")
        assert.equals(3, #api_calls)
        assert.equals("stop", api_calls[3].name)
        assert.equals("loop-active", api_calls[3].id)
    end)

    it("resumes a paused task selected with opts.loop_id", function()
        setup_rich_data()
        views[1].loop_id = "loop-a"
        views[1].phase = "paused"
        views[1].phase_label = "paused"
        views[1].is_active = false
        views[1].paused_reason = "user"
        local win = Console.open(session, { loop_id = "loop-b" })
        assert.is_not_nil(win)
        assert.equals("loop-b", Console._selection().loop_id)
        assert.is_true(has_text("Nightly Report"), buffer_text())
        -- Position the cursor on the loop-b row so actions target it.
        local row = left_line_of("Nightly Report")
        vim.api.nvim_win_set_cursor(win, { row, 0 })
        assert.equals("loop-b", Console._selection().loop_id)
        -- Now target loop-active with opts.loop_id and resume it.
        Console.open(session, { loop_id = "loop-a" })
        assert.equals("loop-a", Console._selection().loop_id)
        assert.is_true(has_text("◌ Build Watch"))
        press(console_buf(), "p")
        assert.equals(1, #api_calls)
        assert.equals("resume", api_calls[1].name)
        assert.equals("loop-a", api_calls[1].id)
    end)

    it("n opens the Loop Builder form", function()
        Console.open()
        press(console_buf(), "n")
        assert.equals(1, #form_calls)
        assert.equals(session, form_calls[1].session)
    end)

    it("R refreshes, on_change coalesces a redraw and q closes/unsubscribes", function()
        setup_rich_data()
        Console.open()
        local b = console_buf()
        views[1].title = "Renamed Loop"
        press(b, "R")
        assert.is_true(has_text("Renamed Loop"))

        views[1].title = "Changed Later"
        change_callbacks[1](session)
        assert.is_true(vim.wait(500, function()
            local cb = console_buf()
            return cb ~= nil and buffer_text():find("Changed Later", 1, true) ~= nil
        end, 10))

        press(b, "q")
        assert.is_false(Console.is_open())
        assert.is_nil(console_buf())
        assert.is_true(unsubscribed >= 1)
    end)

    it("does not open a second window for a change event from another session", function()
        setup_rich_data()
        Console.open()
        local before = #change_callbacks
        change_callbacks[before]({ id = "other-session" })
        vim.wait(50, function()
            return false
        end, 5)
        assert.is_true(Console.is_open())
        assert.is_not_nil(console_buf())
    end)

    it("_reset closes the window and clears state", function()
        setup_rich_data()
        Console.open()
        assert.is_true(Console.is_open())
        Console._reset()
        assert.is_false(Console.is_open())
        assert.is_nil(console_buf())
        assert.is_nil(Console._selection().loop_id)
    end)

    it("help toggle shows the key reference", function()
        Console.open()
        local b = console_buf()
        press(b, "?")
        local found = false
        for _, w in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_is_valid(w) then
                local wb = vim.api.nvim_win_get_buf(w)
                if vim.bo[wb].filetype == "pi-dialog" then
                    local text = table.concat(vim.api.nvim_buf_get_lines(wb, 0, -1, false), "\n")
                    found = text:find("pause / resume", 1, true) ~= nil
                end
            end
        end
        assert.is_true(found)
        press(b, "?")
    end)

    it("dispatches :PiLoop console to the console toggle and completes console", function()
        local orig_toggle = Console.toggle
        local toggles = 0
        Console.toggle = function()
            toggles = toggles + 1
        end
        if vim.fn.exists(":PiLoop") ~= 2 then
            require("pi.commands").setup()
        end
        vim.cmd("PiLoop   console  ")
        assert.equals(1, toggles)
        local completion = vim.fn.getcompletion("PiLoop ", "cmdline")
        assert.is_true(vim.tbl_contains(completion, "console"))
        local LoopArgs = require("pi.completion.loop_args")
        assert.is_true(vim.tbl_contains(LoopArgs.PI_COMMAND_ORDER, "console"))
        assert.is_truthy(#LoopArgs.PI_COMMAND_DESCRIPTIONS.console > 0)
        assert.is_truthy(LoopArgs.PI_COMMAND_DESCRIPTIONS.console:find("task center", 1, true))
        assert.is_truthy(vim.fn.execute("command PiLoop"):find("Loop task center", 1, true))
        Console.toggle = orig_toggle
    end)

    describe("geometry and footer (UI/UX contract)", function()
        local saved_console_opts
        local saved_cmdheight

        local function geometry()
            assert.equals("function", type(Console._geometry), "Console._geometry hook missing")
            return Console._geometry()
        end

        before_each(function()
            if type(Config.options.loop) == "table" then
                saved_console_opts = Config.options.loop.console
            end
            saved_cmdheight = vim.o.cmdheight
            Config.options.loop = Config.options.loop or {}
            Config.options.loop.console = { width = 0.85, height = 0.8, border = "rounded" }
        end)

        after_each(function()
            if type(Config.options.loop) == "table" then
                Config.options.loop.console = saved_console_opts
            end
            saved_console_opts = nil
            vim.o.cmdheight = saved_cmdheight
        end)

        it("_geometry uses proportional defaults centered in the available area", function()
            vim.o.columns = 200
            vim.o.lines = 50
            vim.o.cmdheight = 1
            -- avail_h = 50 - 1 - 1 = 48; width = floor(200*0.85) = 170; height = floor(48*0.8) = 38.
            local geo = geometry()
            assert.equals(170, geo.width)
            assert.equals(38, geo.height)
            assert.equals(15, geo.col)
            assert.equals(5, geo.row)
            -- The open float uses the same geometry the hook reports.
            local win = Console.open()
            assert.is_not_nil(win)
            local cfg = vim.api.nvim_win_get_config(win)
            assert.equals(geo.width, cfg.width)
            assert.equals(geo.height, cfg.height)
            assert.equals(geo.col, cfg.col)
            assert.equals(geo.row, cfg.row)
        end)

        it("_geometry treats width/height >= 1 as absolute values and clamps to the screen", function()
            vim.o.columns = 200
            vim.o.lines = 50
            vim.o.cmdheight = 1
            Config.options.loop.console = { width = 100, height = 20, border = "rounded" }
            local geo = geometry()
            assert.equals(100, geo.width)
            assert.equals(20, geo.height)
            assert.equals(50, geo.col)
            assert.equals(14, geo.row)
            -- Oversized absolutes clamp to [20, cols-4] x [5, avail_h-2].
            Config.options.loop.console = { width = 1000, height = 1000, border = "rounded" }
            geo = geometry()
            assert.equals(196, geo.width)
            assert.equals(46, geo.height)
            assert.is_true(geo.col >= 0 and geo.col + geo.width <= 200)
            assert.is_true(geo.row >= 0 and geo.row + geo.height <= 48)
        end)

        it("_geometry stays in bounds on a tiny screen", function()
            vim.o.columns = 24
            vim.o.lines = 10
            vim.o.cmdheight = 1
            local avail_h = 10 - 1 - 1
            local geo = geometry()
            assert.equals(20, geo.width)
            assert.equals(6, geo.height)
            assert.is_true(geo.width >= 20 and geo.width <= 24 - 4)
            assert.is_true(geo.height >= 5 and geo.height <= avail_h - 2)
            assert.is_true(geo.col >= 0 and geo.col + geo.width <= 24)
            assert.is_true(geo.row >= 0 and geo.row + geo.height <= avail_h)
        end)

        it("_geometry upper bound wins when the minimum exceeds the available space", function()
            -- columns=18 => hi = 14 < lo = 20; lines=8, cmdheight=1 => avail_h=6, hi = 4 < lo = 5.
            vim.o.columns = 18
            vim.o.lines = 8
            vim.o.cmdheight = 1
            local geo = geometry()
            assert.equals(14, geo.width)
            assert.equals(4, geo.height)
            assert.is_true(geo.col >= 0 and geo.col + geo.width <= 18)
            assert.is_true(geo.row >= 0 and geo.row + geo.height <= 6)
        end)

        it("_geometry tolerates cmdheight 0 and oversized cmdheight", function()
            vim.o.columns = 200
            vim.o.lines = 50
            vim.o.cmdheight = 0
            -- avail_h = 50 - 0 - 1 = 49; height = floor(49*0.8) = 39.
            local geo = geometry()
            assert.equals(39, geo.height)
            assert.is_true(geo.row >= 0 and geo.row + geo.height <= 49)
            vim.o.cmdheight = 60
            -- avail_h floors at 1; height clamps to the (tiny) upper bound, never negative.
            geo = geometry()
            assert.is_true(geo.height >= 1 and geo.height <= 1)
            assert.is_true(geo.row >= 0 and geo.row + geo.height <= 1)
        end)

        it("VimResized refits the float to the new editor size", function()
            vim.o.columns = 200
            vim.o.lines = 50
            vim.o.cmdheight = 1
            local win = Console.open()
            assert.is_not_nil(win)
            local before = vim.api.nvim_win_get_config(win)
            assert.equals(170, before.width)
            vim.o.columns = 120
            vim.o.lines = 30
            vim.api.nvim_exec_autocmds("VimResized", {})
            local after = vim.api.nvim_win_get_config(win)
            -- avail_h = 30 - 1 - 1 = 28; width = floor(120*0.85) = 102; height = floor(28*0.8) = 22.
            assert.equals(102, after.width)
            assert.equals(22, after.height)
            assert.is_true(Console.is_open())
        end)

        it("_geometry reflects loop.console option changes at call time", function()
            vim.o.columns = 200
            vim.o.lines = 50
            vim.o.cmdheight = 1
            assert.equals(170, geometry().width)
            Config.options.loop.console.width = 0.5
            assert.equals(100, geometry().width)
            Config.options.loop.console.height = 0.5
            assert.equals(24, geometry().height)
            Config.options.loop.console.width = 80
            assert.equals(80, geometry().width)
        end)

        it("non-empty list ends with the short footer and drops the legacy long FOOTER", function()
            setup_rich_data()
            Console.open()
            local lines = buffer_lines()
            assert.equals("? help · q close", strip_trailing(lines[#lines]))
            local text = buffer_text()
            assert.is_nil(text:find("pause/resume", 1, true), "legacy FOOTER leaked: " .. text)
            assert.is_nil(text:find("q close/back", 1, true), "legacy FOOTER leaked: " .. text)
            assert.is_nil(text:find("<CR> detail/round", 1, true), "legacy FOOTER leaked: " .. text)
        end)

        it("empty state keeps the Press n line and ends with the short footer", function()
            Console.open()
            assert.is_true(has_text("Press n to create a loop"))
            local lines = buffer_lines()
            assert.equals("? help · q close", strip_trailing(lines[#lines]))
            assert.is_nil(buffer_text():find("pause/resume", 1, true))
        end)
    end)
end)
