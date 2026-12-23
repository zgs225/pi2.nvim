-- Loop Console UI — lua/pi/ui/loop_console.lua.
--
-- Hermetic: session manager, pi.loop, subsession viewer, Loop Builder and
-- notify are stubbed; package.loaded is restored after every test. Covers the
-- window/buffer setup, active/closed loop rendering, read-only round opening,
-- pause/resume/run/stop actions, refresh/on_change wiring, close/cleanup, the
-- :PiLoop console command and completion candidates.

local Console = require("pi.ui.loop_console")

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
local loops = {}
local history = { loops = {}, rounds = {}, events = {} }
local rounds_by_loop = {}
local notifications = {}
local api_calls = {}
local viewer_calls = {}
local form_calls = {}
local subsession_calls = {}
local change_callbacks = {}
local unsubscribed = 0

local function find_loop(id)
    for _, loop in ipairs(loops) do
        if loop.id == id then
            return loop
        end
    end
    return nil
end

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
    loop_stub.list = function()
        return loops
    end
    loop_stub.history = function()
        return history
    end
    loop_stub.rounds = function(_, loop_id)
        return rounds_by_loop[loop_id] or {}
    end
    loop_stub.pause = function(s, id)
        api_calls[#api_calls + 1] = { name = "pause", session = s, id = id }
        local loop = find_loop(id)
        if loop then
            loop.state = "paused"
        end
        return loop or { id = id }
    end
    loop_stub.resume = function(s, id)
        api_calls[#api_calls + 1] = { name = "resume", session = s, id = id }
        local loop = find_loop(id)
        if loop then
            loop.state = "waiting"
        end
        return loop or { id = id }
    end
    loop_stub.run_now = function(s, id)
        api_calls[#api_calls + 1] = { name = "run_now", session = s, id = id }
        return find_loop(id) or { id = id }
    end
    loop_stub.stop = function(s, id)
        api_calls[#api_calls + 1] = { name = "stop", session = s, id = id }
        local loop = find_loop(id)
        if loop then
            table.remove(loops, 1)
        end
        return loop or { id = id }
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

---@return string
local function buffer_text()
    local b = vim.api.nvim_get_current_buf()
    return table.concat(vim.api.nvim_buf_get_lines(b, 0, -1, false), "\n")
end

---@param b integer
---@param needle string
---@return integer
local function line_of(b, needle)
    local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
    for i, line in ipairs(lines) do
        if line:find(needle, 1, true) then
            return i
        end
    end
    error("line not found: " .. needle)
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

local function console_buf()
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

local function setup_rich_data()
    current_session = session
    loops = {
        {
            id = "loop-active",
            title = "Build Watch",
            context = "fresh",
            state = "running",
            iterations = 3,
            max_iterations = 5,
            last_started_at = now - 120000,
            round_status = "running",
            round_session_id = "round-3",
        },
    }
    rounds_by_loop["loop-active"] = {
        {
            loop_id = "loop-active",
            iteration = 3,
            status = "running",
            round_session_id = "round-3",
            started_at = now - 120000,
        },
        {
            loop_id = "loop-active",
            iteration = 2,
            status = "completed",
            round_session_id = "round-2",
            round_session_file = "/tmp/round-2.jsonl",
            duration_ms = 5520000,
            headline = "All tests pass",
        },
    }
    rounds_by_loop["loop-closed"] = {
        {
            loop_id = "loop-closed",
            iteration = 22,
            status = "failed",
            round_session_id = "round-22",
            duration_ms = 61000,
            error = "backend exploded",
        },
    }
    history = {
        loops = {
            ["loop-active"] = { id = "loop-active", title = "Build Watch", context = "fresh" },
            ["loop-closed"] = {
                id = "loop-closed",
                title = "Nightly Report",
                context = "reuse",
                close_reason = "max_iterations",
                closed_at = now - 10000,
                state = "finished",
            },
        },
        rounds = {},
        events = {
            ["loop-active"] = {
                { message = "Build Watch started" },
                { message = "Round #2 finished" },
            },
        },
    }
end

describe("loop console", function()
    local original_confirm = vim.fn.confirm

    before_each(function()
        Console._reset()
        install_stubs()
        current_session = session
        loops = {}
        history = { loops = {}, rounds = {}, events = {} }
        rounds_by_loop = {}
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
        local b = console_buf()
        assert.is_nil(b)
    end)

    it("opens a centered float buffer with active/closed loops, rounds and events", function()
        setup_rich_data()
        local win = Console.open()
        assert.is_not_nil(win)
        assert.is_true(Console.is_open())
        local b = console_buf()
        assert.is_not_nil(b)
        assert.equals("pi-loop-console", vim.bo[b].filetype)
        assert.equals("nofile", vim.bo[b].buftype)
        assert.equals("wipe", vim.bo[b].bufhidden)
        assert.is_false(vim.bo[b].modifiable)
        assert.is_true(vim.wo[win].wrap)
        assert.equals("pi://loop-console", vim.api.nvim_buf_get_name(b))
        local cfg = vim.api.nvim_win_get_config(win)
        assert.equals("editor", cfg.relative)
        assert.equals("rounded", type(cfg.border) == "table" and "rounded" or cfg.border)
        local text = buffer_text()
        assert.is_truthy(text:find("Loop Console · Demo Session", 1, true))
        assert.is_truthy(text:find("cwd: /tmp/demo", 1, true))
        assert.is_truthy(text:find("Build Watch", 1, true))
        assert.is_truthy(text:find("R3/5", 1, true))
        assert.is_truthy(text:find("running 2m", 1, true))
        assert.is_truthy(text:find("id=loop-active", 1, true))
        assert.is_truthy(text:find("↻ R3 running", 1, true))
        assert.is_truthy(text:find("R2 finished in 1h32m — All tests pass", 1, true))
        assert.is_truthy(text:find("Nightly Report", 1, true))
        assert.is_truthy(text:find("closed: max_iterations", 1, true))
        assert.is_truthy(text:find("R22 failed after 1m: backend exploded", 1, true))
        assert.is_truthy(text:find("· Build Watch started", 1, true))
        assert.is_truthy(text:find("q close · o open round · R refresh", 1, true))
    end)

    it("shows the empty state and degrades gracefully when data calls fail", function()
        loop_stub.list = function()
            error("list unavailable")
        end
        loop_stub.history = function()
            return nil
        end
        local win = Console.open()
        assert.is_not_nil(win)
        assert.is_truthy(buffer_text():find("No loops in this session", 1, true))
    end)

    it("opens a round line descriptor read-only with <CR> and o without touching subsessions", function()
        setup_rich_data()
        Console.open()
        local b = console_buf()
        local lnum = line_of(b, "R2 finished in 1h32m")
        vim.api.nvim_win_set_cursor(0, { lnum, 0 })
        press(b, "<CR>")
        assert.equals(1, #viewer_calls)
        assert.equals(rounds_by_loop["loop-active"][2], viewer_calls[1].round)
        assert.equals("/tmp/demo", viewer_calls[1].opts.cwd)
        press(b, "o")
        assert.equals(2, #viewer_calls)
        assert.equals(rounds_by_loop["loop-active"][2], viewer_calls[2].round)
        assert.equals(0, #subsession_calls)
    end)

    it("opens the active/latest round when the cursor is not on a round line", function()
        setup_rich_data()
        Console.open()
        local b = console_buf()
        local lnum = line_of(b, "● Build Watch")
        vim.api.nvim_win_set_cursor(0, { lnum, 0 })
        press(b, "o")
        assert.equals(1, #viewer_calls)
        assert.equals(rounds_by_loop["loop-active"][1], viewer_calls[1].round)
        assert.equals("/tmp/demo", viewer_calls[1].opts.cwd)
    end)

    it("pauses/resumes, runs now and confirms before stopping the loop under the cursor", function()
        setup_rich_data()
        loops[1].state = "waiting"
        loops[1].round_status = nil
        loops[1].round_session_id = nil
        Console.open()
        local b = console_buf()
        local lnum = line_of(b, "Build Watch")
        vim.api.nvim_win_set_cursor(0, { lnum, 0 })

        press(b, "p")
        assert.equals(1, #api_calls)
        assert.equals("pause", api_calls[1].name)
        assert.equals(session, api_calls[1].session)
        assert.equals("loop-active", api_calls[1].id)
        assert.equals("paused", loops[1].state)

        line_of(b, "Build Watch")
        vim.api.nvim_win_set_cursor(0, { line_of(b, "Build Watch"), 0 })
        press(b, "p")
        assert.equals(2, #api_calls)
        assert.equals("resume", api_calls[2].name)
        assert.equals("waiting", loops[1].state)

        press(b, "e")
        assert.equals(3, #api_calls)
        assert.equals("run_now", api_calls[3].name)

        local prompts = {}
        vim.fn.confirm = function(prompt, choices, default)
            prompts[#prompts + 1] = { prompt = prompt, choices = choices, default = default }
            return 2
        end
        press(b, "x")
        assert.equals(3, #api_calls)
        assert.is_truthy(prompts[1].prompt:find("loop-active", 1, true))
        assert.is_truthy(prompts[1].prompt:find("current running round continues", 1, true))
        assert.equals("&Yes\n&No", prompts[1].choices)
        assert.equals(2, prompts[1].default)

        vim.fn.confirm = function()
            return 1
        end
        press(b, "x")
        assert.equals(4, #api_calls)
        assert.equals("stop", api_calls[4].name)
        assert.equals("loop-active", api_calls[4].id)
    end)

    it("n opens the Loop Builder form and notifies when there is no round to open", function()
        current_session = session
        Console.open()
        local b = console_buf()
        press(b, "n")
        assert.equals(1, #form_calls)
        assert.equals(session, form_calls[1].session)
        vim.api.nvim_win_set_cursor(0, { 1, 0 })
        press(b, "o")
        assert.equals(0, #viewer_calls)
        local found = false
        for _, n in ipairs(notifications) do
            if n.level == "info" and n.msg:find("No loop on this line", 1, true) then
                found = true
            end
        end
        assert.is_true(found)
    end)

    it("R refreshes, on_change coalesces a redraw and q closes/unsubscribes", function()
        setup_rich_data()
        Console.open()
        local b = console_buf()
        loops[1].title = "Renamed Loop"
        press(b, "R")
        assert.is_truthy(buffer_text():find("Renamed Loop", 1, true))

        loops[1].title = "Changed Later"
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

    it("_reset closes the window and clears state", function()
        setup_rich_data()
        Console.open()
        assert.is_true(Console.is_open())
        Console._reset()
        assert.is_false(Console.is_open())
        assert.is_nil(console_buf())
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
        Console.toggle = orig_toggle
    end)
end)
