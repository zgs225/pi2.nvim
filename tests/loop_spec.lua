-- Unit tests for pi.loop — timed session loops (core state machine/parser/scheduler).
-- Pure Lua with fake sessions and an injected clock; no RPC, no filesystem, no user data.

local Loop = require("pi.loop")
local LoopPrompt = require("pi.loop_prompt")
local Config = require("pi.config")

local DAY_MS = 86400000
local MIN_MS = 60000
local now = 1000000
local test_root
local test_agent_dir
local test_cwd
local saved_agent_dir
local saved_env_agent_dir

local uv = vim.uv or vim.loop
local original_notify = package.loaded["pi.notify"]
local original_loops_ui = package.loaded["pi.ui.loops"]
local original_manager
local manager_stubbed = false
local original_new_timer
local new_timer_stubbed = false
local notify_log = {}
local panel_events = {}

local function install_stubs()
    notify_log = {}
    panel_events = {}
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
    package.loaded["pi.ui.loops"] = {
        on_loop_change = function(session)
            panel_events[#panel_events + 1] = session
        end,
    }
end

local function restore_manager_stub()
    if manager_stubbed then
        package.loaded["pi.sessions.manager"] = original_manager
        manager_stubbed = false
        original_manager = nil
    end
end

local function restore_timer_stub()
    if new_timer_stubbed then
        uv.new_timer = original_new_timer
        new_timer_stubbed = false
        original_new_timer = nil
    end
end

local function restore_stubs()
    package.loaded["pi.notify"] = original_notify
    package.loaded["pi.ui.loops"] = original_loops_ui
    restore_manager_stub()
    restore_timer_stub()
end

local function stub_manager(manager)
    if not manager_stubbed then
        original_manager = package.loaded["pi.sessions.manager"]
        manager_stubbed = true
    end
    package.loaded["pi.sessions.manager"] = manager
end

local function stub_new_timer(factory)
    if not new_timer_stubbed then
        original_new_timer = uv.new_timer
        new_timer_stubbed = true
    end
    uv.new_timer = factory
end

local function make_fake_timer(opts)
    opts = opts or {}
    local timer = {
        starts = {},
        stop_calls = 0,
        close_calls = 0,
        closed = false,
    }
    function timer:start(delay, repeat_ms, cb)
        if opts.start_error then
            error(opts.start_error)
        end
        self.starts[#self.starts + 1] = { delay = delay, repeat_ms = repeat_ms, cb = cb }
    end
    function timer:stop()
        self.stop_calls = self.stop_calls + 1
    end
    function timer:is_closing()
        return self.closed
    end
    function timer:close()
        self.close_calls = self.close_calls + 1
        self.closed = true
    end
    return timer
end

local function is_valid_utf8(text)
    local i, n = 1, #text
    while i <= n do
        local b = text:byte(i)
        local len
        if b < 0x80 then
            len = 1
        elseif b >= 0xc2 and b <= 0xdf then
            len = 2
        elseif b >= 0xe0 and b <= 0xef then
            len = 3
        elseif b >= 0xf0 and b <= 0xf4 then
            len = 4
        else
            return false
        end
        if i + len - 1 > n then
            return false
        end
        for j = i + 1, i + len - 1 do
            local c = text:byte(j)
            if c < 0x80 or c > 0xbf then
                return false
            end
        end
        i = i + len
    end
    return true
end

local function make_session(opts)
    opts = opts or {}
    local session = {
        cwd = opts.cwd or test_cwd,
        _detached_busy = opts.busy == true,
        rpc_running = opts.rpc_running ~= false,
        streaming = false,
        compacting = false,
        retrying = false,
        fail_submit = opts.fail_submit == true,
        no_chat = opts.no_chat == true,
        submissions = {},
        summaries = {},
        summary_calls = 0,
        last_summary = nil,
        rpc_sent = {},
    }
    session.rpc = {
        is_running = function()
            return session.rpc_running
        end,
        send = function(_, cmd)
            session.rpc_sent[#session.rpc_sent + 1] = cmd
            return true
        end,
    }
    if not session.no_chat then
        session.chat = {
            is_streaming = function()
                return session.streaming
            end,
            is_compacting = function()
                return session.compacting
            end,
            is_retrying = function()
                return session.retrying
            end,
            set_loop_summary = function(_, summary)
                session.summary_calls = session.summary_calls + 1
                session.last_summary = summary
                if summary ~= nil then
                    session.summaries[#session.summaries + 1] = summary
                end
            end,
            submit_loop_prompt = function(_, text, meta, cb)
                if session.fail_submit then
                    return false
                end
                session.submissions[#session.submissions + 1] = {
                    text = text,
                    meta = meta,
                    cb = cb,
                }
                return true
            end,
        }
    end
    return session
end

local function respond(submission, res)
    assert.is_function(submission.cb)
    submission.cb(res or { success = true, data = { disposition = "started" } })
end

local function start(session, overrides)
    local opts = vim.tbl_extend("force", { prompt = "check deploy", interval = "5m" }, overrides or {})
    local loop, err = Loop.start(session, opts)
    assert.is_nil(err)
    assert.is_not_nil(loop)
    return loop
end

local function settle(session, info)
    Loop.on_session_settled(session, info or { aborted = false, error = false })
end

local function set_now(value)
    now = value
end

local function advance(ms)
    now = now + ms
end

local function has_notification(fragment, kind)
    for _, entry in ipairs(notify_log) do
        if (not kind or entry.kind == kind) and entry.message:find(fragment, 1, true) then
            return true
        end
    end
    return false
end

local function count_notifications(fragment, kind)
    local count = 0
    for _, entry in ipairs(notify_log) do
        if (not kind or entry.kind == kind) and entry.message:find(fragment, 1, true) then
            count = count + 1
        end
    end
    return count
end

---@param path string
---@param body string
local function write_file(path, body)
    local dir = path:match("^(.*)/[^/]+$")
    if dir then
        vim.fn.mkdir(dir, "p")
    end
    local f = assert(io.open(path, "w"))
    assert(f:write(body))
    assert(f:close())
end

--- Count filesystem I/O and resolver calls made by `fn`.
---@param fn fun(): any
---@return any result
---@return { stat: integer, lstat: integer, open: integer, read: integer, resolve: integer } counts
local function track_io(fn)
    local counts = { stat = 0, lstat = 0, open = 0, read = 0, resolve = 0 }
    local real_fs_stat = uv.fs_stat
    local real_fs_lstat = uv.fs_lstat
    local real_fs_open = uv.fs_open
    local real_fs_read = uv.fs_read
    local real_resolve = LoopPrompt.resolve
    uv.fs_stat = function(...)
        counts.stat = counts.stat + 1
        return real_fs_stat(...)
    end
    uv.fs_lstat = function(...)
        counts.lstat = counts.lstat + 1
        return real_fs_lstat(...)
    end
    uv.fs_open = function(...)
        counts.open = counts.open + 1
        return real_fs_open(...)
    end
    uv.fs_read = function(...)
        counts.read = counts.read + 1
        return real_fs_read(...)
    end
    LoopPrompt.resolve = function(...)
        counts.resolve = counts.resolve + 1
        return real_resolve(...)
    end
    local ok, result = pcall(fn)
    uv.fs_stat = real_fs_stat
    uv.fs_lstat = real_fs_lstat
    uv.fs_open = real_fs_open
    uv.fs_read = real_fs_read
    LoopPrompt.resolve = real_resolve
    if not ok then
        error(result)
    end
    return result, counts
end

local function test_days_from_civil(year, month, day)
    local y = year
    if month <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = month + (month > 2 and -3 or 9)
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

local function test_utc_epoch(year, month, day, hour, min, sec)
    return test_days_from_civil(year, month, day) * 86400 + hour * 3600 + (min or 0) * 60 + (sec or 0)
end

local function test_offset_value(offset_sec)
    if type(offset_sec) == "table" then
        return offset_sec.value
    end
    return offset_sec
end

local function make_fake_tz(offset_sec, local_hook)
    return {
        zone = "fake",
        epoch_to_local = function(epoch_sec)
            local dt = os.date("!*t", math.floor(epoch_sec) + test_offset_value(offset_sec))
            return { year = dt.year, month = dt.month, day = dt.day, hour = dt.hour, min = dt.min, sec = dt.sec }
        end,
        local_to_epochs = function(year, month, day, hour, min, sec)
            if local_hook then
                local custom = local_hook(year, month, day, hour, min, sec)
                if custom ~= nil then
                    return custom
                end
            end
            return { test_utc_epoch(year, month, day, hour, min, sec or 0) - test_offset_value(offset_sec) }
        end,
    }
end

local WALL0 = 1700000000000

describe("pi.loop", function()
    before_each(function()
        now = 1000000
        Loop._reset()
        Loop._set_clock(function()
            return now
        end)
        install_stubs()
        saved_agent_dir = Config.options.agent_dir
        saved_env_agent_dir = vim.env.PI_CODING_AGENT_DIR
        Config.options.agent_dir = nil
        vim.env.PI_CODING_AGENT_DIR = nil
        local root_path = vim.fn.tempname()
        vim.fn.mkdir(root_path, "p")
        test_root = uv.fs_realpath(root_path) or root_path
        test_agent_dir = test_root .. "/agent"
        test_cwd = test_root .. "/project"
        vim.fn.mkdir(test_agent_dir, "p")
        vim.fn.mkdir(test_cwd, "p")
        LoopPrompt._set_agent_dir(test_agent_dir)
    end)

    after_each(function()
        Loop._reset()
        Loop._set_clock(nil)
        Loop._set_wall_clock(nil)
        restore_stubs()
        Config.options.agent_dir = saved_agent_dir
        vim.env.PI_CODING_AGENT_DIR = saved_env_agent_dir
        if test_root then
            vim.fn.delete(test_root, "rf")
        end
        test_root = nil
        test_agent_dir = nil
        test_cwd = nil
    end)

    describe("parse_start_args", function()
        it("parses interval, prompt and defaults", function()
            local opts, err = Loop.parse_start_args("5m check deploy")
            assert.is_nil(err)
            assert.are.equal("check deploy", opts.prompt)
            assert.are.equal(300000, opts.interval_ms)
            assert.are.equal(30 * DAY_MS, opts.expires_in_ms)
            assert.is_nil(opts.max_iterations)
            assert.are.same({}, opts.warnings)
        end)

        it("parses max= and for= before the prompt", function()
            local opts, err = Loop.parse_start_args("10m max=5 for=2h fix the tests")
            assert.is_nil(err)
            assert.are.equal("fix the tests", opts.prompt)
            assert.are.equal(600000, opts.interval_ms)
            assert.are.equal(5, opts.max_iterations)
            assert.are.equal(2 * 3600000, opts.expires_in_ms)
        end)

        it("accepts fractional units and s/m/h/d", function()
            local opts = assert(Loop.parse_start_args("1.5h check"))
            assert.are.equal(5400000, opts.interval_ms)
            assert.are.equal(DAY_MS, assert(Loop.parse_start_args("1d check")).interval_ms)
            assert.are.equal(90000, assert(Loop.parse_start_args("90s check")).interval_ms)
            assert.are.equal(120000, assert(Loop.parse_start_args("2m check")).interval_ms)
        end)

        it("clamps a below-minimum interval to one minute with a warning", function()
            local opts, err = Loop.parse_start_args("30s check")
            assert.is_nil(err)
            assert.are.equal(MIN_MS, opts.interval_ms)
            assert.are.equal(1, #opts.warnings)
            assert.is_truthy(opts.warnings[1]:find("clamping to 1m", 1, true))
        end)

        it("uses the default interval when omitted", function()
            local opts = assert(Loop.parse_start_args("check deploy"))
            assert.are.equal(600000, opts.interval_ms)
            assert.are.equal("check deploy", opts.prompt)
        end)

        it("returns options without a prompt for empty, whitespace and options-only input", function()
            local empty = assert(Loop.parse_start_args(""))
            assert.is_nil(empty.prompt)
            assert.are.equal(600000, empty.interval_ms)
            assert.are.equal(30 * DAY_MS, empty.expires_in_ms)
            assert.is_nil(empty.max_iterations)
            assert.is_nil(empty.until_marker)
            assert.are.same({}, empty.warnings)

            local spaced = assert(Loop.parse_start_args("   \t  "))
            assert.is_nil(spaced.prompt)
            assert.are.equal(600000, spaced.interval_ms)
            assert.are.equal(30 * DAY_MS, spaced.expires_in_ms)
            assert.are.same({}, spaced.warnings)

            local interval_only = assert(Loop.parse_start_args("5m"))
            assert.is_nil(interval_only.prompt)
            assert.are.equal(300000, interval_only.interval_ms)
            assert.are.equal(30 * DAY_MS, interval_only.expires_in_ms)

            local options_only = assert(Loop.parse_start_args("max=3 until=DONE"))
            assert.is_nil(options_only.prompt)
            assert.are.equal(600000, options_only.interval_ms)
            assert.are.equal(3, options_only.max_iterations)
            assert.are.equal("DONE", options_only.until_marker)
            assert.are.equal(30 * DAY_MS, options_only.expires_in_ms)

            local all_options = assert(Loop.parse_start_args("5m max=3 for=2h until=DONE"))
            assert.is_nil(all_options.prompt)
            assert.are.equal(300000, all_options.interval_ms)
            assert.are.equal(3, all_options.max_iterations)
            assert.are.equal(2 * 3600000, all_options.expires_in_ms)
            assert.are.equal("DONE", all_options.until_marker)
        end)

        it("clamps an options-only short interval with a warning and no prompt", function()
            local opts, err = Loop.parse_start_args("30s")
            assert.is_nil(err)
            assert.is_nil(opts.prompt)
            assert.are.equal(MIN_MS, opts.interval_ms)
            assert.are.equal(1, #opts.warnings)
        end)

        it("rejects non-string input", function()
            for _, value in ipairs({ false, 42, {} }) do
                local opts, err = Loop.parse_start_args(value)
                assert.is_nil(opts)
                assert.is_truthy(err)
            end
        end)

        it("accepts options in either order after the interval", function()
            local opts = assert(Loop.parse_start_args("5m for=30m max=2 check"))
            assert.are.equal(2, opts.max_iterations)
            assert.are.equal(1800000, opts.expires_in_ms)
            assert.are.equal("check", opts.prompt)
        end)

        it("parses until= in any option order and keeps first-token interval detection intact", function()
            local opts = assert(Loop.parse_start_args("5m until=DONE check"))
            assert.are.equal("DONE", opts.until_marker)
            assert.are.equal("check", opts.prompt)
            assert.are.equal(300000, opts.interval_ms)

            local mixed = assert(Loop.parse_start_args("5m max=2 until=DONE for=1h check"))
            assert.are.equal("DONE", mixed.until_marker)
            assert.are.equal(2, mixed.max_iterations)
            assert.are.equal(3600000, mixed.expires_in_ms)
            assert.are.equal("check", mixed.prompt)

            local reversed = assert(Loop.parse_start_args("5m for=1h until=DONE max=2 check"))
            assert.are.equal("DONE", reversed.until_marker)
            assert.are.equal(2, reversed.max_iterations)
            assert.are.equal(3600000, reversed.expires_in_ms)

            local first = assert(Loop.parse_start_args("until=DONE check"))
            assert.are.equal("DONE", first.until_marker)
            assert.are.equal("check", first.prompt)
            assert.are.equal(600000, first.interval_ms)
        end)

        it("rejects duplicate and empty until= options", function()
            local opts, err = Loop.parse_start_args("5m until=DONE until=STOP check")
            assert.is_nil(opts)
            assert.is_truthy(err)
            assert.is_truthy(err:find("duplicate until=", 1, true))

            opts, err = Loop.parse_start_args("5m until= check")
            assert.is_nil(opts)
            assert.is_truthy(err)
            assert.is_truthy(err:find("until=", 1, true))

            opts, err = Loop.parse_start_args("5m max=2 until=")
            assert.is_nil(opts)
            assert.is_truthy(err)
        end)

        it("rejects invalid arguments and local control commands", function()
            local cases = {
                "max=0 check",
                "max=abc check",
                "max=1 max=2 check",
                "for=0s check",
                "for=31d check",
                "for=1h for=2h check",
                "until= check",
                "5m until= check",
                "5m until=DONE until=STOP check",
                "5m /loop check",
                "5m /new check",
                "5m /tree check",
                "5m /fork check",
                "5m /clone check",
                "5x check",
                "-5m check",
            }
            for _, text in ipairs(cases) do
                local opts, err = Loop.parse_start_args(text)
                assert.is_nil(opts, "expected failure for: " .. text)
                assert.is_truthy(err, "expected error for: " .. text)
            end
        end)
    end)

    describe("start, list and limits", function()
        it("starts the first round immediately and returns an 8-char id", function()
            local session = make_session()
            local loop = start(session, { prompt = "check deploy", interval = "5m" })

            assert.is_truthy(loop.id:match("^%x%x%x%x%x%x%x%x$"))
            assert.are.equal("running", loop.state)
            assert.are.equal(1, loop.iterations)
            assert.are.equal("check deploy", loop.prompt)
            assert.are.equal(now, loop.created_at)
            assert.are.equal(now + 30 * DAY_MS, loop.expires_at)
            assert.are.equal(1, #session.submissions)
            assert.are.equal("check deploy", session.submissions[1].text)
            assert.are.equal(loop.id, session.submissions[1].meta.loop_id)
            assert.are.equal(1, session.submissions[1].meta.iteration)
        end)

        it("clamps a short interval passed to start()", function()
            local session = make_session()
            local loop = start(session, { interval = "30s" })
            assert.are.equal(MIN_MS, loop.interval_ms)
            assert.is_truthy(has_notification("clamping to 1m", "warn"))
        end)

        it("validates max_iterations, duration and prompt in start()", function()
            local session = make_session()
            local loop, err = Loop.start(session, { prompt = "x", max_iterations = 0 })
            assert.is_nil(loop)
            assert.is_truthy(err)
            loop, err = Loop.start(session, { prompt = "x", duration = "31d" })
            assert.is_nil(loop)
            assert.is_truthy(err)
            loop, err = Loop.start(session, { prompt = "x", duration = 0 })
            assert.is_nil(loop)
            assert.is_truthy(err)
            loop, err = Loop.start(session, { prompt = "  " })
            assert.is_nil(loop)
            assert.is_truthy(err)
            loop, err = Loop.start(session, { prompt = "/loop again" })
            assert.is_nil(loop)
            assert.is_truthy(err)
            loop, err = Loop.start(session, { prompt = 42 })
            assert.is_nil(loop)
            assert.is_truthy(err)
        end)

        it("allows a maximum of 50 active loops per session", function()
            local session = make_session()
            for i = 1, 50 do
                local loop, err = Loop.start(session, { prompt = "loop " .. i, interval = "5m" })
                assert.is_nil(err, "loop " .. i .. " should start")
                assert.is_not_nil(loop)
            end
            local loop, err = Loop.start(session, { prompt = "one too many", interval = "5m" })
            assert.is_nil(loop)
            assert.is_truthy(err:find("too many active loops", 1, true))
            assert.are.equal(50, #Loop.list(session))
        end)

        it("sorts running, due waiting, then paused loops and reports summary", function()
            local session = make_session()
            local first = start(session, { prompt = "one", interval = "5m" })
            local second = start(session, { prompt = "two", interval = "5m" })
            local third = start(session, { prompt = "three", interval = "5m" })
            Loop.pause(session, third.id)

            local list = Loop.list(session)
            assert.are.equal(3, #list)
            assert.are.equal(first.id, list[1].id)
            assert.are.equal("running", list[1].state)
            assert.are.equal(second.id, list[2].id)
            assert.are.equal("waiting", list[2].state)
            assert.are.equal(third.id, list[3].id)
            assert.are.equal("paused", list[3].state)

            local summary = Loop.summary(session)
            assert.are.equal(3, summary.total)
            assert.are.equal(1, summary.running)
            assert.are.equal(1, summary.waiting)
            assert.are.equal(1, summary.paused)
            assert.are.equal(now, summary.next_due_at)
        end)

        it("status supports omitted id, exact id, unique prefix and returns list when multiple", function()
            local session = make_session()
            local a = start(session, { prompt = "a" })
            local b = start(session, { prompt = "b" })

            local multi, err = Loop.status(session)
            assert.is_nil(err)
            assert.is_nil(multi.id)
            assert.are.equal(2, #multi)

            local one = assert(Loop.status(session, a.id))
            assert.are.equal(a.id, one.id)
            local prefix = nil
            for i = 1, #a.id do
                local candidate = a.id:sub(1, i)
                if b.id:sub(1, i) ~= candidate then
                    prefix = candidate
                    break
                end
            end
            assert.is_not_nil(prefix)
            local prefixed = assert(Loop.status(session, prefix))
            assert.are.equal(a.id, prefixed.id)
            local missing, missing_err = Loop.status(session, "deadbeef")
            assert.is_nil(missing)
            assert.is_truthy(missing_err)
            assert.are.equal(b.id, Loop.list(session)[2].id)
        end)

        it("reports ambiguous loop id prefixes deterministically", function()
            local session = make_session()
            local seen = {}
            local ambiguous_prefix = nil
            for i = 1, 17 do
                local loop = start(session, { prompt = "loop " .. i, interval = "5m" })
                local first = loop.id:sub(1, 1)
                if seen[first] then
                    ambiguous_prefix = first
                    break
                end
                seen[first] = true
            end
            assert.is_not_nil(ambiguous_prefix, "17 loops must share a first hex character (pigeonhole)")
            local loop, err = Loop.status(session, ambiguous_prefix)
            assert.is_nil(loop)
            assert.is_truthy(err)
            assert.is_truthy(err:find("ambiguous", 1, true))
        end)

        it("returns snapshots, not live internal tables", function()
            local session = make_session()
            local loop = start(session)
            loop.state = "paused"
            loop.iterations = 999
            assert.are.equal("running", Loop.status(session, loop.id).state)
            assert.are.equal(1, Loop.status(session, loop.id).iterations)
        end)

        it("stores until_marker in start snapshots, validates it and shows it in status", function()
            local session = make_session()
            local loop = start(session, { prompt = "check", interval = "5m", until_marker = "DONE" })
            assert.are.equal("DONE", loop.until_marker)
            assert.are.equal("DONE", Loop.status(session, loop.id).until_marker)
            assert.are.equal("DONE", Loop.list(session)[1].until_marker)

            local plain = start(session, { prompt = "plain", interval = "5m" })
            assert.is_nil(plain.until_marker)

            local bad, err = Loop.start(session, { prompt = "x", until_marker = "" })
            assert.is_nil(bad)
            assert.is_truthy(err)
            bad, err = Loop.start(session, { prompt = "x", until_marker = 42 })
            assert.is_nil(bad)
            assert.is_truthy(err)
            bad, err = Loop.start(session, { prompt = "x", until_marker = "   " })
            assert.is_nil(bad)
            assert.is_truthy(err)

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop status " .. loop.id))
            assert.is_truthy(has_notification("until=DONE", "info"))

            local slash_session = make_session()
            assert.is_true(Loop.handle_slash(slash_session, "/loop 5m until=DONE check"))
            assert.are.equal("DONE", Loop.list(slash_session)[1].until_marker)
        end)
    end)

    describe("validate_start_opts", function()
        local saved_loop_cfg

        local function expect_err(opts, expected)
            local normalized, err = Loop.validate_start_opts(opts)
            assert.is_nil(normalized)
            if expected then
                assert.are.equal(expected, err)
            else
                assert.is_truthy(err)
            end
        end

        before_each(function()
            saved_loop_cfg = vim.deepcopy(Config.options.loop)
        end)

        after_each(function()
            Config.options.loop = saved_loop_cfg
        end)

        it("normalizes interval defaults, strings, numbers and clamps short values", function()
            local defaults = assert(Loop.validate_start_opts({}))
            assert.are.equal(600000, defaults.interval_ms)
            assert.is_nil(defaults.prompt)
            assert.is_nil(defaults.cron)
            assert.is_nil(defaults.tz)
            assert.are.equal("fixed", defaults.pace)
            assert.are.equal("reuse", defaults.context)
            assert.is_nil(defaults.max_iterations)
            assert.are.equal(30 * DAY_MS, defaults.expires_in_ms)
            assert.is_nil(defaults.until_marker)
            assert.are.same({}, defaults.warnings)

            Config.options.loop.default_interval_ms = 120000
            local custom = assert(Loop.validate_start_opts({}))
            assert.are.equal(120000, custom.interval_ms)

            local str = assert(Loop.validate_start_opts({ interval = "5m" }))
            assert.are.equal(300000, str.interval_ms)
            assert.are.same({}, str.warnings)

            local num = assert(Loop.validate_start_opts({ interval = 90000 }))
            assert.are.equal(90000, num.interval_ms)

            local ms_opt = assert(Loop.validate_start_opts({ interval_ms = 120000 }))
            assert.are.equal(120000, ms_opt.interval_ms)

            local short = assert(Loop.validate_start_opts({ interval = "30s" }))
            assert.are.equal(MIN_MS, short.interval_ms)
            assert.are.same({ "interval is below the 1m minimum; clamping to 1m" }, short.warnings)

            local short_ms = assert(Loop.validate_start_opts({ interval_ms = 1000 }))
            assert.are.equal(MIN_MS, short_ms.interval_ms)
            assert.are.same({ "interval is below the 1m minimum; clamping to 1m" }, short_ms.warnings)

            expect_err({ interval = "bad" }, "invalid interval: invalid duration 'bad'")
            expect_err({ interval = "-5m" }, "invalid interval: duration must be positive")
            expect_err({ interval = true }, "interval must be a duration string or number of milliseconds")
            expect_err({ interval = -1 }, "interval must be a positive number of milliseconds")
            expect_err({ interval_ms = 0 }, "interval_ms must be a positive number of milliseconds")
            expect_err({ interval_ms = "5m" }, "interval_ms must be a positive number of milliseconds")
        end)

        it("normalizes cron and at expressions and rejects conflicts", function()
            local cron = assert(Loop.validate_start_opts({ cron = "0 9 * * 1-5" }))
            assert.are.equal("0 9 * * 1,2,3,4,5", cron.cron)
            assert.is_nil(cron.interval_ms)
            assert.is_nil(cron.tz)

            local at = assert(Loop.validate_start_opts({ at = "09:05" }))
            assert.are.equal("5 9 * * *", at.cron)
            assert.is_nil(at.interval_ms)

            expect_err({ cron = "0 9 * * *", at = "09:00" }, "cron and at cannot be combined")
            expect_err({ cron = "0 9 * * *", interval = "5m" }, "cron/at cannot be combined with an interval")
            expect_err({ at = "09:00", interval_ms = 300000 }, "cron/at cannot be combined with an interval")
            expect_err({ cron = "0 9 * * *", pace = "auto" }, "pace=auto cannot be combined with cron or at")
            expect_err({ at = "09:00", pace = "auto" }, "pace=auto cannot be combined with cron or at")
            expect_err({ tz = "UTC" }, "tz requires cron or at")
            expect_err({ tz = "local", interval = "5m" }, "tz requires cron or at")
            expect_err({ cron = "" }, "cron must be a non-empty string")
            expect_err({ cron = 12 }, "cron must be a non-empty string")
            expect_err({ at = "   " }, "at must be a non-empty string")
            expect_err({ at = 900 }, "at must be a non-empty string")
            expect_err({ cron = "0 9 * * *", tz = "" }, "tz must be a non-empty string")
            expect_err({ cron = "0 9 * * *", tz = 42 }, "tz must be a non-empty string")
            expect_err({ cron = "not a cron" })
            expect_err({ at = "25:00" })
        end)

        it("resolves tz from explicit values, local and config defaults for cron/at", function()
            Config.options.loop.cron.default_tz = "Asia/Shanghai"
            local implied = assert(Loop.validate_start_opts({ cron = "0 9 * * *" }))
            assert.are.equal("Asia/Shanghai", implied.tz)

            local explicit_local = assert(Loop.validate_start_opts({ cron = "0 9 * * *", tz = "local" }))
            assert.is_nil(explicit_local.tz)

            local explicit = assert(Loop.validate_start_opts({ at = "09:00", tz = "UTC" }))
            assert.are.equal("UTC", explicit.tz)

            Config.options.loop.cron.default_tz = nil
            local none = assert(Loop.validate_start_opts({ cron = "0 9 * * *" }))
            assert.is_nil(none.tz)

            Config.options.loop.cron.default_tz = "local"
            local cfg_local = assert(Loop.validate_start_opts({ at = "09:00" }))
            assert.is_nil(cfg_local.tz)
        end)

        it("validates limits, duration, until_marker and prompt", function()
            local full = assert(Loop.validate_start_opts({
                max_iterations = 5,
                duration = "2h",
                until_marker = "DONE",
                prompt = "  do work  ",
            }))
            assert.are.equal(5, full.max_iterations)
            assert.are.equal(2 * 3600000, full.expires_in_ms)
            assert.are.equal("DONE", full.until_marker)
            assert.are.equal("do work", full.prompt)

            local num_dur = assert(Loop.validate_start_opts({ duration = 90000 }))
            assert.are.equal(90000, num_dur.expires_in_ms)

            local alias = assert(Loop.validate_start_opts({ expires_in_ms = 1000, duration = "2h" }))
            assert.are.equal(1000, alias.expires_in_ms)

            expect_err({ max_iterations = 0 }, "max_iterations must be a positive integer")
            expect_err({ max_iterations = 1.5 }, "max_iterations must be a positive integer")
            expect_err({ max_iterations = "3" }, "max_iterations must be a positive integer")
            expect_err({ duration = "31d" }, "duration cannot exceed 30 days")
            expect_err({ expires_in_ms = 31 * DAY_MS }, "duration cannot exceed 30 days")
            expect_err({ duration = 0 }, "duration must be a positive number of milliseconds")
            expect_err({ duration = true }, "duration must be a duration string or number of milliseconds")
            expect_err({ duration = "bad" })
            expect_err({ prompt = "" }, "prompt is required")
            expect_err({ prompt = "   " }, "prompt is required")
            expect_err({ prompt = 42 }, "prompt must be a string")
            expect_err({ prompt = "/loop again" }, "prompt cannot start with local command '/loop'")
            expect_err({ prompt = "/new thing" }, "prompt cannot start with local command '/new'")
            expect_err({ until_marker = "" }, "until_marker must be a non-empty string")
            expect_err({ until_marker = "   " }, "until_marker must be a non-empty string")
            expect_err({ until_marker = 42 }, "until_marker must be a non-empty string")
        end)

        it("normalizes pace/context enums and reads config defaults at call time", function()
            Config.options.loop.context = "fresh"
            local cfg_fresh = assert(Loop.validate_start_opts({}))
            assert.are.equal("fresh", cfg_fresh.context)
            assert.are.equal("fixed", cfg_fresh.pace)

            local overridden = assert(Loop.validate_start_opts({ context = "reuse", pace = "auto" }))
            assert.are.equal("reuse", overridden.context)
            assert.are.equal("auto", overridden.pace)

            Config.options.loop.context = "bogus"
            local fallback = assert(Loop.validate_start_opts({}))
            assert.are.equal("reuse", fallback.context)

            expect_err({ pace = "fast" }, "pace must be auto or fixed")
            expect_err({ context = "maybe" }, "context must be fresh or reuse")
            expect_err("not a table", "start options table is required")
            expect_err(nil, "start options table is required")
        end)

        it("keeps start behavior and error messages aligned with validate_start_opts", function()
            local session = make_session()
            local raw = { prompt = "  check deploy  ", interval = "30s" }
            local normalized = assert(Loop.validate_start_opts(raw))
            local loop = assert(Loop.start(session, raw))
            assert.are.equal(normalized.prompt, loop.prompt)
            assert.are.equal("check deploy", loop.prompt)
            assert.are.equal("literal", loop.prompt_source)
            assert.are.equal(normalized.interval_ms, loop.interval_ms)
            assert.are.equal(MIN_MS, loop.interval_ms)
            assert.are.equal("fixed", loop.pace)
            assert.are.equal("reuse", loop.context)
            assert.are.equal(normalized.expires_in_ms, loop.expires_at - loop.created_at)
            assert.is_truthy(has_notification("clamping to 1m", "warn"))

            local default_session = make_session()
            local default_normalized = assert(Loop.validate_start_opts({ interval = "5m" }))
            assert.is_nil(default_normalized.prompt)
            local default_loop = assert(Loop.start(default_session, { interval = "5m" }))
            assert.are.equal("builtin", default_loop.prompt_source)
            assert.are.equal(LoopPrompt.BUILTIN, default_loop.prompt)

            local no_session, no_session_err = Loop.start(nil, "bad")
            assert.is_nil(no_session)
            assert.are.equal("No active session", no_session_err)

            local cases = {
                { prompt = "  " },
                { prompt = "/loop again" },
                { pace = "fast" },
                { context = "maybe" },
                { cron = "0 9 * * *", at = "09:00" },
                { cron = "0 9 * * *", interval = "5m" },
                { cron = "0 9 * * *", pace = "auto" },
                { tz = "UTC" },
                { interval = "bad" },
                { interval_ms = 0 },
                { max_iterations = 0 },
                { duration = "31d" },
                { until_marker = "" },
            }
            for _, opts in ipairs(cases) do
                local _, validate_err = Loop.validate_start_opts(opts)
                local started, start_err = Loop.start(make_session(), opts)
                assert.is_nil(started)
                assert.are.equal(validate_err, start_err)
            end
        end)
    end)

    describe("default prompt resolution", function()
        local function project_file()
            return test_cwd .. "/.pi/loop.md"
        end

        local function user_file()
            return test_agent_dir .. "/loop.md"
        end

        it("keeps literal prompts disk-free even when loop.md exists", function()
            local session = make_session()
            write_file(project_file(), "PROJECT DEFAULT")
            write_file(user_file(), "USER DEFAULT")
            local loop, counts = track_io(function()
                local started, err = Loop.start(session, { prompt = "literal work", interval = "5m" })
                assert.is_nil(err)
                return started
            end)
            assert.are.equal("literal work", loop.prompt)
            assert.are.equal("literal", loop.prompt_source)
            assert.is_nil(loop.prompt_path)
            assert.is_nil(loop.prompt_truncated)
            assert.are.equal(0, counts.resolve)
            assert.are.equal(0, counts.stat)
            assert.are.equal(0, counts.lstat)
            assert.are.equal(0, counts.open)
            assert.are.equal(0, counts.read)
            assert.are.equal("literal work", session.submissions[1].text)
            local listed = Loop.list(session)[1]
            assert.are.equal("literal", listed.prompt_source)
            assert.is_nil(listed.prompt_path)
            assert.is_nil(listed.prompt_truncated)
        end)

        it("resolves project > user > builtin and snapshots prompt fields", function()
            local builtin_session = make_session()
            local builtin = assert(Loop.start(builtin_session, { interval = "5m" }))
            assert.are.equal(LoopPrompt.BUILTIN, builtin.prompt)
            assert.are.equal("builtin", builtin.prompt_source)
            assert.is_nil(builtin.prompt_path)
            assert.is_nil(builtin.prompt_truncated)
            assert.are.equal(LoopPrompt.BUILTIN, builtin_session.submissions[1].text)
            local builtin_status = assert(Loop.status(builtin_session, builtin.id))
            assert.are.equal("builtin", builtin_status.prompt_source)
            assert.is_nil(builtin_status.prompt_path)
            assert.is_nil(builtin_status.prompt_truncated)

            write_file(user_file(), "user prompt")
            local user_session = make_session()
            local user_loop = assert(Loop.start(user_session, { interval = "5m" }))
            assert.are.equal("user prompt", user_loop.prompt)
            assert.are.equal("user", user_loop.prompt_source)
            assert.are.equal(user_file(), user_loop.prompt_path)
            assert.is_nil(user_loop.prompt_truncated)
            assert.are.equal("user prompt", user_session.submissions[1].text)

            write_file(project_file(), "project prompt")
            local project_session = make_session()
            local project_loop = assert(Loop.start(project_session, { interval = "5m" }))
            assert.are.equal("project prompt", project_loop.prompt)
            assert.are.equal("project", project_loop.prompt_source)
            assert.are.equal(project_file(), project_loop.prompt_path)
            assert.is_nil(project_loop.prompt_truncated)
            assert.are.equal("project prompt", project_session.submissions[1].text)
            local listed = Loop.list(project_session)[1]
            assert.are.equal("project", listed.prompt_source)
            assert.are.equal(project_file(), listed.prompt_path)
            local status = assert(Loop.status(project_session, project_loop.id))
            assert.are.equal("project", status.prompt_source)
            assert.are.equal(project_file(), status.prompt_path)
        end)

        it("marks truncated prompt files in snapshots", function()
            write_file(project_file(), string.rep("x", LoopPrompt.MAX_BYTES + 10))
            local session = make_session()
            local loop = assert(Loop.start(session, { interval = "5m" }))
            assert.are.equal("project", loop.prompt_source)
            assert.are.equal(project_file(), loop.prompt_path)
            assert.is_true(loop.prompt_truncated)
            assert.are.equal(LoopPrompt.MAX_BYTES, #loop.prompt)
            assert.are.equal(LoopPrompt.MAX_BYTES, #session.submissions[1].text)
            local status = assert(Loop.status(session, loop.id))
            assert.is_true(status.prompt_truncated)
            assert.are.equal(project_file(), status.prompt_path)
            local listed = Loop.list(session)[1]
            assert.is_true(listed.prompt_truncated)
            assert.is_true(has_notification("exceeds", "warn"))
        end)

        it("re-resolves the default prompt before each round and picks up edits", function()
            write_file(project_file(), "first prompt")
            local session = make_session()
            local loop = assert(Loop.start(session, { interval = "5m" }))
            assert.are.equal("first prompt", session.submissions[1].text)
            assert.are.equal("project", loop.prompt_source)
            respond(session.submissions[1])
            settle(session)
            local waiting = Loop.status(session, loop.id)
            assert.are.equal("waiting", waiting.state)

            write_file(project_file(), "second prompt")
            set_now(waiting.next_due_at)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            assert.are.equal("second prompt", session.submissions[2].text)
            local running = Loop.status(session, loop.id)
            assert.are.equal("second prompt", running.prompt)
            assert.are.equal("project", running.prompt_source)
            assert.are.equal(project_file(), running.prompt_path)
        end)

        it("refreshes the default prompt before the first actual round when busy", function()
            write_file(project_file(), "start prompt")
            local session = make_session({ busy = true })
            local loop = assert(Loop.start(session, { interval = "1m" }))
            assert.are.equal("start prompt", loop.prompt)
            assert.are.equal(0, #session.submissions)

            write_file(project_file(), "edited while busy")
            session._detached_busy = false
            Loop._tick()
            assert.are.equal(1, #session.submissions)
            assert.are.equal("edited while busy", session.submissions[1].text)
            assert.are.equal("edited while busy", Loop.status(session, loop.id).prompt)
        end)

        it("falls back to the next source when the project prompt is deleted", function()
            write_file(user_file(), "user fallback")
            write_file(project_file(), "project first")
            local session = make_session()
            local loop = assert(Loop.start(session, { interval = "5m" }))
            assert.are.equal("project", loop.prompt_source)
            respond(session.submissions[1])
            settle(session)
            local due1 = Loop.status(session, loop.id).next_due_at

            vim.fn.delete(project_file())
            set_now(due1)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            assert.are.equal("user fallback", session.submissions[2].text)
            local after_user = Loop.status(session, loop.id)
            assert.are.equal("user", after_user.prompt_source)
            assert.are.equal(user_file(), after_user.prompt_path)
            assert.is_nil(after_user.prompt_truncated)

            respond(session.submissions[2])
            settle(session)
            local due2 = Loop.status(session, loop.id).next_due_at
            vim.fn.delete(user_file())
            set_now(due2)
            Loop._tick()
            assert.are.equal(3, #session.submissions)
            assert.are.equal(LoopPrompt.BUILTIN, session.submissions[3].text)
            local after_builtin = Loop.status(session, loop.id)
            assert.are.equal("builtin", after_builtin.prompt_source)
            assert.is_nil(after_builtin.prompt_path)
            assert.is_nil(after_builtin.prompt_truncated)
        end)

        it("warns and falls back without pausing on invalid or unreadable project prompts", function()
            write_file(user_file(), "user fallback")
            write_file(project_file(), "project first")
            local session = make_session()
            local loop = assert(Loop.start(session, { interval = "5m" }))
            respond(session.submissions[1])
            settle(session)
            local due = Loop.status(session, loop.id).next_due_at

            write_file(project_file(), "/loop nope")
            notify_log = {}
            set_now(due)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            assert.are.equal("user fallback", session.submissions[2].text)
            assert.is_true(has_notification("ignoring", "warn"))
            local state = Loop.status(session, loop.id)
            assert.are.equal("running", state.state)
            assert.are.equal("user", state.prompt_source)

            respond(session.submissions[2])
            settle(session)
            local due2 = Loop.status(session, loop.id).next_due_at
            vim.fn.delete(project_file())
            vim.fn.mkdir(project_file(), "p")
            notify_log = {}
            set_now(due2)
            Loop._tick()
            assert.are.equal(3, #session.submissions)
            assert.are.equal("user fallback", session.submissions[3].text)
            assert.is_true(has_notification("not a regular file", "warn"))
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("keeps the previous prompt and warns when the resolver itself fails", function()
            write_file(project_file(), "first prompt")
            local session = make_session()
            local loop = assert(Loop.start(session, { interval = "5m" }))
            respond(session.submissions[1])
            settle(session)
            local due = Loop.status(session, loop.id).next_due_at

            local saved_module = package.loaded["pi.loop_prompt"]
            package.loaded["pi.loop_prompt"] = {
                resolve = function()
                    error("resolver exploded")
                end,
            }
            notify_log = {}
            set_now(due)
            Loop._tick()
            package.loaded["pi.loop_prompt"] = saved_module
            assert.are.equal(2, #session.submissions)
            assert.are.equal("first prompt", session.submissions[2].text)
            local state = Loop.status(session, loop.id)
            assert.are.equal("running", state.state)
            assert.are.equal("project", state.prompt_source)
            assert.is_true(has_notification("failed to resolve loop prompt", "warn"))
        end)

        it("returns an error without creating state when default resolution fails", function()
            local session = make_session()
            local saved_module = package.loaded["pi.loop_prompt"]
            package.loaded["pi.loop_prompt"] = {
                resolve = function()
                    error("boom")
                end,
            }
            local loop, err = Loop.start(session, { interval = "5m" })
            package.loaded["pi.loop_prompt"] = saved_module
            assert.is_nil(loop)
            assert.is_truthy(err)
            assert.is_truthy(tostring(err):find("loop prompt", 1, true))
            assert.is_nil(Loop.summary(session))
            assert.are.equal(0, #session.submissions)
        end)

        it("never re-resolves literal loops after file edits or deletion", function()
            write_file(project_file(), "project initial")
            local session = make_session()
            local loop = assert(Loop.start(session, { prompt = "literal prompt", interval = "5m" }))
            assert.are.equal("literal", loop.prompt_source)
            respond(session.submissions[1])
            settle(session)
            local due = Loop.status(session, loop.id).next_due_at

            write_file(project_file(), "project changed")
            local _, counts = track_io(function()
                set_now(due)
                Loop._tick()
            end)
            assert.are.equal(2, #session.submissions)
            assert.are.equal("literal prompt", session.submissions[2].text)
            assert.are.equal(0, counts.resolve)
            assert.are.equal(0, counts.stat + counts.lstat + counts.open + counts.read)
            assert.are.equal("literal", Loop.status(session, loop.id).prompt_source)
            respond(session.submissions[2])
            settle(session)
            local due2 = Loop.status(session, loop.id).next_due_at

            vim.fn.delete(project_file())
            set_now(due2)
            Loop._tick()
            assert.are.equal(3, #session.submissions)
            assert.are.equal("literal prompt", session.submissions[3].text)
            local final = Loop.status(session, loop.id)
            assert.are.equal("literal", final.prompt_source)
            assert.is_nil(final.prompt_path)
            assert.is_nil(final.prompt_truncated)
        end)

        it("uses the session worktree cwd for project prompt resolution", function()
            local main_cwd = test_root .. "/main-checkout"
            local worktree_cwd = test_root .. "/worktree-checkout"
            vim.fn.mkdir(main_cwd, "p")
            vim.fn.mkdir(worktree_cwd, "p")
            write_file(main_cwd .. "/.pi/loop.md", "main prompt")
            write_file(worktree_cwd .. "/.pi/loop.md", "worktree prompt")
            local main_loop = assert(Loop.start(make_session({ cwd = main_cwd }), { interval = "5m" }))
            local worktree_loop = assert(Loop.start(make_session({ cwd = worktree_cwd }), { interval = "5m" }))
            assert.are.equal("main prompt", main_loop.prompt)
            assert.are.equal(main_cwd .. "/.pi/loop.md", main_loop.prompt_path)
            assert.are.equal("worktree prompt", worktree_loop.prompt)
            assert.are.equal(worktree_cwd .. "/.pi/loop.md", worktree_loop.prompt_path)
            assert.are.equal("project", worktree_loop.prompt_source)

            -- A worktree without its own file must not read the main checkout's.
            local other_worktree = test_root .. "/other-worktree"
            vim.fn.mkdir(other_worktree, "p")
            local other_loop = assert(Loop.start(make_session({ cwd = other_worktree }), { interval = "5m" }))
            assert.are.equal("builtin", other_loop.prompt_source)
            assert.are.equal(LoopPrompt.BUILTIN, other_loop.prompt)
        end)

        it("M.list and M.status perform no filesystem I/O or prompt resolution", function()
            write_file(project_file(), "project prompt")
            local session = make_session()
            local loop = assert(Loop.start(session, { interval = "5m" }))
            respond(session.submissions[1])
            settle(session)
            local _, counts = track_io(function()
                local listed = Loop.list(session)
                assert.are.equal(1, #listed)
                assert.are.equal("project", listed[1].prompt_source)
                local one = assert(Loop.status(session, loop.id))
                assert.are.equal(loop.id, one.id)
                local all = Loop.status(session)
                assert.are.equal(loop.id, all.id)
            end)
            assert.are.equal(0, counts.resolve)
            assert.are.equal(0, counts.stat)
            assert.are.equal(0, counts.lstat)
            assert.are.equal(0, counts.open)
            assert.are.equal(0, counts.read)
        end)

        it("includes source= in list and status summaries", function()
            write_file(project_file(), "project prompt")
            local session = make_session()
            local loop = assert(Loop.start(session, { interval = "5m" }))
            respond(session.submissions[1])
            settle(session)

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop list"))
            local list_msg
            for _, entry in ipairs(notify_log) do
                if entry.message:find(loop.id, 1, true) then
                    list_msg = entry.message
                end
            end
            assert.is_not_nil(list_msg)
            assert.is_truthy(list_msg:find("source=project", 1, true))

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop status " .. loop.id))
            assert.is_truthy(has_notification("source=project", "info"))

            local literal_session = make_session()
            local literal_loop = start(literal_session, { prompt = "literal", interval = "5m" })
            notify_log = {}
            assert.is_true(Loop.handle_slash(literal_session, "/loop status " .. literal_loop.id))
            assert.is_truthy(has_notification("source=literal", "info"))
            notify_log = {}
            assert.is_true(Loop.handle_slash(literal_session, "/loop list"))
            assert.is_truthy(has_notification("source=literal", "info"))
        end)

        it("starts default loops from bare /loop and options-only starts", function()
            write_file(project_file(), "project loop prompt")
            local session = make_session()
            assert.is_true(Loop.handle_slash(session, "/loop"))
            local first = Loop.list(session)[1]
            assert.is_not_nil(first)
            assert.are.equal("project loop prompt", first.prompt)
            assert.are.equal("project", first.prompt_source)
            assert.are.equal(600000, first.interval_ms)
            assert.are.equal("project loop prompt", session.submissions[1].text)
            assert.is_false(has_notification("Usage: /loop", "info"))
            respond(session.submissions[1])
            settle(session)
            assert.is_true(Loop.handle_slash(session, "/loop stop " .. first.id))
            assert.are.equal(0, #Loop.list(session))

            assert.is_true(Loop.handle_slash(session, "/loop 5m"))
            local second = Loop.list(session)[1]
            assert.are.equal(300000, second.interval_ms)
            assert.are.equal("project", second.prompt_source)
            assert.are.equal("project loop prompt", session.submissions[2].text)
            respond(session.submissions[2])
            settle(session)
            assert.is_true(Loop.handle_slash(session, "/loop stop " .. second.id))
            assert.are.equal(0, #Loop.list(session))

            assert.is_true(Loop.handle_slash(session, "/loop max=3 until=DONE"))
            local third = Loop.list(session)[1]
            assert.are.equal(3, third.max_iterations)
            assert.are.equal("DONE", third.until_marker)
            assert.are.equal("project", third.prompt_source)
            assert.are.equal(600000, third.interval_ms)
            assert.are.equal("project loop prompt", session.submissions[3].text)
        end)

        it("treats /loop 5m list and /loop max=3 list as literal prompt loops", function()
            local session = make_session()
            assert.is_true(Loop.handle_slash(session, "/loop 5m list"))
            local first = Loop.list(session)[1]
            assert.is_not_nil(first)
            assert.are.equal("list", first.prompt)
            assert.are.equal("literal", first.prompt_source)
            assert.are.equal(300000, first.interval_ms)
            respond(session.submissions[1])
            settle(session)

            assert.is_true(Loop.handle_slash(session, "/loop max=3 list"))
            local both = Loop.list(session)
            assert.are.equal(2, #both)
            local second
            for _, item in ipairs(both) do
                if item.id ~= first.id then
                    second = item
                end
            end
            assert.is_not_nil(second)
            assert.are.equal("list", second.prompt)
            assert.are.equal("literal", second.prompt_source)
            assert.are.equal(3, second.max_iterations)
            assert.are.equal(2, #session.submissions)
            assert.are.equal("list", session.submissions[2].text)
        end)

        it("keeps /loop list and management subcommands as commands with argument errors", function()
            local session = make_session()
            assert.is_true(Loop.handle_slash(session, "/loop list"))
            assert.are.equal(0, #Loop.list(session))
            assert.is_truthy(has_notification("No loops", "info"))

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop list extra"))
            assert.is_truthy(has_notification("Usage: /loop list", "error"))
            assert.are.equal(0, #Loop.list(session))

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop pause a b"))
            assert.is_truthy(has_notification("Usage: /loop pause [id]", "error"))
            assert.are.equal(0, #Loop.list(session))
        end)

        it("starts default-prompt loops from :PiLoop start without a prompt", function()
            write_file(project_file(), "project default")
            local session = make_session()
            assert.is_true(Loop.run_command(session, "start"))
            local first = Loop.list(session)[1]
            assert.is_not_nil(first)
            assert.are.equal("project default", first.prompt)
            assert.are.equal("project", first.prompt_source)
            assert.are.equal(600000, first.interval_ms)
            respond(session.submissions[1])
            settle(session)
            assert.is_true(Loop.run_command(session, "stop " .. first.id))
            assert.are.equal(0, #Loop.list(session))

            assert.is_true(Loop.run_command(session, "start 5m"))
            local second = Loop.list(session)[1]
            assert.are.equal(300000, second.interval_ms)
            assert.are.equal("project", second.prompt_source)
            respond(session.submissions[2])
            settle(session)
            assert.is_true(Loop.run_command(session, "stop " .. second.id))
            assert.are.equal(0, #Loop.list(session))

            assert.is_true(Loop.run_command(session, "start max=3 until=DONE"))
            local third = Loop.list(session)[1]
            assert.are.equal(3, third.max_iterations)
            assert.are.equal("DONE", third.until_marker)
            assert.are.equal("project", third.prompt_source)
            assert.is_false(Loop.run_command(session, ""))
            assert.is_true(has_notification("Usage: :PiLoop", "error"))
        end)
    end)

    describe("scheduling", function()
        it("schedules the next round from the previous settle time, not from the start", function()
            local session = make_session()
            local loop = start(session, { interval = "5m" })
            local first_sub = session.submissions[1]
            respond(first_sub)
            advance(120000)
            settle(session)

            local waiting = Loop.status(session, loop.id)
            assert.are.equal("waiting", waiting.state)
            assert.are.equal(now + 300000, waiting.next_due_at)
            assert.are.equal(1, #session.submissions)

            set_now(waiting.next_due_at - 1)
            Loop._tick()
            assert.are.equal(1, #session.submissions)

            set_now(waiting.next_due_at)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            assert.are.equal(loop.id, session.submissions[2].meta.loop_id)
            assert.are.equal(2, session.submissions[2].meta.iteration)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("does not start while the session is busy and coalesces missed intervals into one round", function()
            local session = make_session({ busy = true })
            local loop = start(session, { interval = "1m" })
            assert.are.equal(0, #session.submissions)
            assert.are.equal("waiting", Loop.status(session, loop.id).state)

            advance(180000)
            Loop._tick()
            assert.are.equal(0, #session.submissions)

            session._detached_busy = false
            session.streaming = true
            Loop._tick()
            assert.are.equal(0, #session.submissions)

            session.streaming = false
            settle(session)
            assert.are.equal(1, #session.submissions, "one coalesced catch-up round after going idle")
            assert.are.equal(1, Loop.status(session, loop.id).iterations)
            respond(session.submissions[1])
            settle(session)
            local waiting = Loop.status(session, loop.id)
            assert.are.equal(now + 60000, waiting.next_due_at, "new interval starts after the catch-up round")
        end)

        it("waits for a busy session and ignores non-running RPC / compacting / retrying states", function()
            local session = make_session({ rpc_running = false })
            local loop = start(session, { interval = "1m" })
            assert.are.equal(0, #session.submissions)

            session.rpc_running = true
            session.compacting = true
            Loop._tick()
            assert.are.equal(0, #session.submissions)
            session.compacting = false
            session.retrying = true
            Loop._tick()
            assert.are.equal(0, #session.submissions)

            session.retrying = false
            Loop._tick()
            assert.are.equal(1, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("runs multiple due loops serially and fairly without overlapping", function()
            local session = make_session()
            local first = start(session, { prompt = "first", interval = "1m" })
            local second = start(session, { prompt = "second", interval = "1m" })
            assert.are.equal(1, #session.submissions)
            assert.are.equal(first.id, session.submissions[1].meta.loop_id)

            respond(session.submissions[1])
            settle(session)
            assert.are.equal(2, #session.submissions, "second due loop starts after the first settles")
            assert.are.equal(second.id, session.submissions[2].meta.loop_id)
            assert.are.equal("waiting", Loop.status(session, first.id).state)
            assert.are.equal("running", Loop.status(session, second.id).state)

            respond(session.submissions[2])
            settle(session)
            assert.are.equal(2, #session.submissions, "both loops now wait for their own interval")
            assert.are.equal(now + 60000, Loop.status(session, first.id).next_due_at)
            assert.are.equal(now + 60000, Loop.status(session, second.id).next_due_at)
        end)
    end)

    describe("pause, resume, run now and stop", function()
        it("pause/resume cancels and restarts scheduling", function()
            local session = make_session()
            local loop = start(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session)

            local paused = assert(Loop.pause(session, loop.id))
            assert.are.equal("paused", paused.state)
            assert.is_nil(paused.next_due_at)
            local summary = Loop.summary(session)
            assert.are.equal(1, summary.paused)
            assert.are.equal(0, summary.waiting)

            advance(600000)
            Loop._tick()
            assert.are.equal(1, #session.submissions)

            local resumed = assert(Loop.resume(session, loop.id))
            assert.are.equal("running", resumed.state)
            assert.are.equal(2, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("pausing a running loop lets that round finish and keeps it paused", function()
            local session = make_session()
            local loop = start(session, { interval = "1m" })
            local paused = assert(Loop.pause(session, loop.id))
            assert.are.equal("paused", paused.state)
            assert.are.equal("paused by user", paused.paused_reason)

            respond(session.submissions[1])
            settle(session)
            local after_settle = Loop.status(session, loop.id)
            assert.are.equal("paused", after_settle.state)
            assert.is_nil(after_settle.next_due_at)

            advance(600000)
            Loop._tick()
            assert.are.equal(1, #session.submissions)

            assert(Loop.resume(session, loop.id))
            assert.are.equal(2, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("run now executes an extra round and preserves the scheduled next due", function()
            local session = make_session()
            local loop = start(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session)
            local scheduled_due = Loop.status(session, loop.id).next_due_at
            assert.are.equal(now + 300000, scheduled_due)

            advance(60000)
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(2, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
            assert.are.equal(2, Loop.status(session, loop.id).iterations)

            respond(session.submissions[2])
            settle(session)
            local after_extra = Loop.status(session, loop.id)
            assert.are.equal("waiting", after_extra.state)
            assert.are.equal(scheduled_due, after_extra.next_due_at)
            assert.are.equal(2, after_extra.iterations)
        end)

        it("run now coalesces while busy and does not stack extra rounds", function()
            local session = make_session()
            local loop = start(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session)
            local scheduled_due = Loop.status(session, loop.id).next_due_at

            session.streaming = true
            assert(Loop.run_now(session, loop.id))
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(1, #session.submissions)

            session.streaming = false
            settle(session)
            assert.are.equal(2, #session.submissions)
            assert.are.equal(2, Loop.status(session, loop.id).iterations)
            respond(session.submissions[2])
            settle(session)
            local after = Loop.status(session, loop.id)
            assert.are.equal(scheduled_due, after.next_due_at)
            assert.are.equal(2, after.iterations)
        end)

        it("stop removes a waiting loop and cancels future rounds", function()
            local session = make_session()
            local loop = start(session, { interval = "1m" })
            respond(session.submissions[1])
            settle(session)
            local stopped = assert(Loop.stop(session, loop.id))
            assert.are.equal(loop.id, stopped.id)
            assert.are.equal(0, #Loop.list(session))
            assert.is_nil(Loop.summary(session))
            advance(600000)
            Loop._tick()
            assert.are.equal(1, #session.submissions)
        end)

        it("stop while running does not submit again and settles cleanly", function()
            local session = make_session()
            local loop = start(session, { interval = "1m" })
            local cb = session.submissions[1].cb
            assert(Loop.stop(session, loop.id))
            assert.are.equal(0, #Loop.list(session))
            cb({ success = true, data = { disposition = "started" } })
            settle(session)
            advance(600000)
            Loop._tick()
            assert.are.equal(1, #session.submissions)
        end)

        it("re-pausing a paused loop cancels a queued run-now and stays a no-op otherwise", function()
            local session = make_session()
            local loop = start(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session)
            assert(Loop.pause(session, loop.id))

            session.streaming = true
            assert(Loop.run_now(session, loop.id))
            local calls_before = session.summary_calls
            local repaused = assert(Loop.pause(session, loop.id))
            assert.are.equal("paused", repaused.state)
            assert.is_true(session.summary_calls > calls_before, "clearing queued extra dirties UI")

            local calls_after = session.summary_calls
            assert(Loop.pause(session, loop.id))
            assert.are.equal(calls_after, session.summary_calls, "no-op re-pause does not commit")

            session.streaming = false
            advance(60000)
            Loop._tick()
            assert.are.equal(1, #session.submissions)
            Loop.on_session_idle(session)
            assert.are.equal(1, #session.submissions)
        end)

        it("rejects ambiguous management when multiple loops exist without an id", function()
            local session = make_session()
            start(session, { prompt = "a" })
            start(session, { prompt = "b" })
            local loop, err = Loop.pause(session)
            assert.is_nil(loop)
            assert.is_truthy(err)
        end)
    end)

    describe("settle outcomes and limits", function()
        it("pauses immediately on abort", function()
            local session = make_session()
            local loop = start(session, { interval = "1m" })
            respond(session.submissions[1])
            settle(session, { aborted = true })

            local paused = Loop.status(session, loop.id)
            assert.are.equal("paused", paused.state)
            assert.are.equal("aborted by user", paused.paused_reason)
            assert.is_nil(paused.next_due_at)
            assert.are.equal(0, paused.consecutive_failures)
            advance(600000)
            Loop._tick()
            assert.are.equal(1, #session.submissions)
        end)

        it("counts consecutive errors and pauses after three, while a success resets the count", function()
            local session = make_session()
            local loop = start(session, { interval = "1m" })
            respond(session.submissions[1])
            settle(session, { error = true, error_message = "boom" })
            assert.are.equal(1, Loop.status(session, loop.id).consecutive_failures)
            assert.are.equal("waiting", Loop.status(session, loop.id).state)

            set_now(Loop.status(session, loop.id).next_due_at)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            respond(session.submissions[2])
            settle(session, { error = true, error_message = "boom" })
            assert.are.equal(2, Loop.status(session, loop.id).consecutive_failures)

            set_now(Loop.status(session, loop.id).next_due_at)
            Loop._tick()
            assert.are.equal(3, #session.submissions)
            respond(session.submissions[3])
            settle(session, { error = true, error_message = "last error" })
            local paused = Loop.status(session, loop.id)
            assert.are.equal("paused", paused.state)
            assert.are.equal("last error", paused.paused_reason)
            assert.are.equal(3, paused.consecutive_failures)
            assert.is_truthy(has_notification("paused after 3 consecutive failures", "error"))

            assert(Loop.resume(session, loop.id))
            respond(session.submissions[4])
            settle(session, {})
            assert.are.equal(0, Loop.status(session, loop.id).consecutive_failures)
        end)

        it("pauses on a failed prompt response and on a synchronous submit failure", function()
            local session = make_session()
            local loop = start(session, { interval = "1m" })
            respond(session.submissions[1], { success = false, error = "provider rejected" })
            local paused = Loop.status(session, loop.id)
            assert.are.equal("paused", paused.state)
            assert.are.equal("provider rejected", paused.paused_reason)
            assert.are.equal(1, paused.consecutive_failures)

            local broken = make_session({ fail_submit = true })
            local failed = assert(Loop.start(broken, { prompt = "x", interval = "1m" }))
            assert.are.equal("paused", failed.state)
            assert.are.equal("failed to submit loop prompt", failed.paused_reason)
            assert.are.equal(0, #broken.submissions)
        end)

        it("pauses when the session has no chat submit pipeline", function()
            local session = make_session({ no_chat = true })
            local loop = assert(Loop.start(session, { prompt = "x", interval = "1m" }))
            assert.are.equal("paused", loop.state)
            assert.are.equal("session chat cannot submit loop prompts", loop.paused_reason)
        end)

        it("treats an extension-command handled disposition as a completed trigger", function()
            local session = make_session()
            local loop = start(session, { interval = "5m" })
            respond(session.submissions[1], { success = true, data = { disposition = "handled" } })
            local waiting = Loop.status(session, loop.id)
            assert.are.equal("waiting", waiting.state)
            assert.are.equal(now + 300000, waiting.next_due_at)
            assert.are.equal(1, waiting.iterations)

            set_now(waiting.next_due_at)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
        end)

        it("stops after max_iterations", function()
            local session = make_session()
            local loop = start(session, { interval = "1m", max_iterations = 1 })
            respond(session.submissions[1])
            settle(session)
            assert.are.equal(0, #Loop.list(session))
            assert.is_nil(Loop.summary(session))
            assert.is_truthy(has_notification("max iterations reached", "info"))

            local session2 = make_session()
            local two = start(session2, { interval = "1m", max_iterations = 2 })
            respond(session2.submissions[1])
            settle(session2)
            assert.are.equal("waiting", Loop.status(session2, two.id).state)
            set_now(Loop.status(session2, two.id).next_due_at)
            Loop._tick()
            respond(session2.submissions[2])
            settle(session2)
            assert.are.equal(0, #Loop.list(session2))
        end)

        it("expires at the configured duration and never starts another round after expiry", function()
            local session = make_session()
            local loop = start(session, { interval = "1m", duration = "90s" })
            respond(session.submissions[1])
            settle(session)
            assert.are.equal(now + 60000, Loop.status(session, loop.id).next_due_at)

            set_now(loop.created_at + 90000)
            Loop._tick()
            assert.are.equal(0, #Loop.list(session))
            assert.are.equal(1, #session.submissions)
            assert.is_truthy(has_notification("expired", "warn"))
        end)

        it("stops with info when final_text matches until_marker and continues otherwise", function()
            local session = make_session()
            local loop = start(session, { interval = "5m", until_marker = "DONE" })
            respond(session.submissions[1])
            settle(session, { aborted = false, error = false, final_text = "work in progress" })
            local waiting = Loop.status(session, loop.id)
            assert.are.equal("waiting", waiting.state)
            assert.are.equal(now + 300000, waiting.next_due_at)
            assert.is_false(has_notification("completion condition met"))

            set_now(waiting.next_due_at)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            respond(session.submissions[2])
            settle(session, { aborted = false, error = false, final_text = "all DONE!" })
            assert.are.equal(0, #Loop.list(session))
            assert.is_nil(Loop.summary(session))
            assert.is_truthy(has_notification("Loop " .. loop.id .. " finished (completion condition met)", "info"))
        end)

        it("does not trigger until_marker completion on aborted or error turns", function()
            local aborted_session = make_session()
            local aborted_loop = start(aborted_session, { interval = "1m", until_marker = "DONE" })
            respond(aborted_session.submissions[1])
            settle(aborted_session, { aborted = true, final_text = "DONE" })
            local after_abort = Loop.status(aborted_session, aborted_loop.id)
            assert.is_not_nil(after_abort)
            assert.are.equal("paused", after_abort.state)
            assert.is_false(has_notification("completion condition met"))

            notify_log = {}
            local error_session = make_session()
            local error_loop = start(error_session, { interval = "1m", until_marker = "DONE" })
            respond(error_session.submissions[1])
            settle(error_session, { error = true, error_message = "boom", final_text = "DONE" })
            local after_error = Loop.status(error_session, error_loop.id)
            assert.is_not_nil(after_error)
            assert.are.equal("waiting", after_error.state)
            assert.are.equal(1, after_error.consecutive_failures)
            assert.is_false(has_notification("completion condition met"))
        end)

        it("triggers until_marker completion after an extra run", function()
            local session = make_session()
            local loop = start(session, { interval = "5m", until_marker = "DONE" })
            respond(session.submissions[1])
            settle(session, { final_text = "not yet" })
            local due = Loop.status(session, loop.id).next_due_at
            assert.is_not_nil(due)
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(2, #session.submissions)
            respond(session.submissions[2])
            settle(session, { final_text = "DONE" })
            assert.are.equal(0, #Loop.list(session))
            assert.is_truthy(has_notification("completion condition met", "info"))
        end)

        it("ignores stale callbacks after clear_session", function()
            local session = make_session()
            start(session)
            local cb = session.submissions[1].cb
            Loop.clear_session(session)
            cb({ success = true, data = { disposition = "started" } })
            assert.are.equal(0, #Loop.list(session))
            assert.is_nil(Loop.summary(session))
        end)
    end)

    describe("commands, UI sync and lifecycle", function()
        it("routes /loop start and management commands", function()
            local session = make_session()
            assert.is_true(Loop.handle_slash(session, "/loop 5m check deploy"))
            local loop = Loop.list(session)[1]
            assert.is_not_nil(loop)
            assert.are.equal(1, #session.submissions)
            respond(session.submissions[1])
            settle(session)

            assert.is_true(Loop.handle_slash(session, "/loop list"))
            assert.is_truthy(has_notification(loop.id, "info"))
            assert.is_true(Loop.handle_slash(session, "/loop status " .. loop.id))
            assert.is_truthy(has_notification("state=waiting", "info"))
            assert.is_true(Loop.handle_slash(session, "/loop pause " .. loop.id))
            assert.are.equal("paused", Loop.status(session, loop.id).state)
            assert.is_true(Loop.handle_slash(session, "/loop resume " .. loop.id))
            assert.are.equal("running", Loop.status(session, loop.id).state)
            respond(session.submissions[2])
            settle(session)
            assert.is_true(Loop.handle_slash(session, "/loop run " .. loop.id))
            assert.are.equal(3, #session.submissions)
            respond(session.submissions[3])
            settle(session)
            assert.is_true(Loop.handle_slash(session, "/loop stop " .. loop.id))
            assert.are.equal(0, #Loop.list(session))
            assert.is_false(Loop.handle_slash(session, "/notloop"))
            assert.is_true(Loop.handle_slash(session, "/loop"))
            local default_loop = Loop.list(session)[1]
            assert.is_not_nil(default_loop)
            assert.are.equal("builtin", default_loop.prompt_source)
            assert.are.equal(LoopPrompt.BUILTIN, default_loop.prompt)
            assert.are.equal(4, #session.submissions)
            respond(session.submissions[4])
            settle(session)
            assert.is_true(Loop.handle_slash(session, "/loop stop " .. default_loop.id))
            assert.is_true(Loop.handle_slash(session, "/loop max=0 check"))
            assert.are.equal(0, #Loop.list(session))
        end)

        it("routes :PiLoop arguments and reports unknown subcommands", function()
            local session = make_session()
            assert.is_true(Loop.run_command(session, "start 5m max=2 check"))
            assert.are.equal(1, #Loop.list(session))
            respond(session.submissions[1])
            settle(session)
            assert.is_true(Loop.run_command(session, "list"))
            assert.is_true(Loop.run_command(session, "status"))
            assert.is_true(Loop.run_command(session, "stop"))
            assert.are.equal(0, #Loop.list(session))
            assert.is_true(Loop.run_command(session, "start 5m list"))
            local literal = Loop.list(session)[1]
            assert.are.equal("list", literal.prompt)
            assert.are.equal("literal", literal.prompt_source)
            assert.are.equal(2, #session.submissions)
            assert.are.equal("list", session.submissions[2].text)
            respond(session.submissions[2])
            settle(session)
            assert.is_true(Loop.run_command(session, "stop"))
            assert.are.equal(0, #Loop.list(session))
            assert.is_false(Loop.run_command(session, "bogus"))
            assert.is_false(Loop.run_command(session, ""))
        end)

        it("syncs chat summary, listeners and the lazy panel hook on state changes", function()
            local session = make_session()
            local events = {}
            local unsubscribe = Loop.on_change(function(s)
                events[#events + 1] = s
            end)
            start(session)
            assert.are.equal(1, #events)
            assert.are.same({ session }, panel_events)
            assert.are.equal(1, session.summary_calls)
            assert.are.equal(1, session.summaries[#session.summaries].total)

            unsubscribe()
            local calls_before = session.summary_calls
            Loop.clear_session(session)
            assert.are.equal(1, #events, "unsubscribe removes listener")
            assert.are.equal(calls_before + 1, session.summary_calls)
            assert.is_nil(session.last_summary, "clear pushes nil summary")
        end)

        it("clears all loop state for a session and resets test hooks", function()
            local session = make_session()
            local other = make_session()
            start(session)
            start(other)
            Loop.clear_session(session)
            assert.are.equal(0, #Loop.list(session))
            assert.are.equal(1, #Loop.list(other))

            Loop._set_clock(nil)
            assert.is_true(Loop._reset() == nil)
            assert.are.equal(0, #Loop.list(other))
            assert.is_truthy(pcall(function()
                Loop._set_clock("not a function")
            end) == false)
        end)

        it("_tick accepts an explicit time and processes all sessions", function()
            local session = make_session({ busy = true })
            start(session, { interval = "1m" })
            session._detached_busy = false
            Loop._tick(now + 10)
            assert.are.equal(1, #session.submissions)
        end)

        it("validates and resets the wall clock test hook", function()
            assert.is_false(pcall(function()
                Loop._set_wall_clock("not a function")
            end))
            Loop._set_wall_clock(function()
                return 12345
            end)
            Loop._reset()
            Loop._set_clock(function()
                return now
            end)
            assert.is_true(pcall(function()
                Loop._set_wall_clock(function()
                    return 12345
                end)
            end))
            Loop._set_wall_clock(nil)
        end)

        it("performs no persistence I/O for fake sessions without a persistence key", function()
            local session = make_session()
            local loop = start(session, { prompt = "literal", interval = "5m" })
            local _, counts = track_io(function()
                respond(session.submissions[1])
                settle(session)
                Loop.pause(session, loop.id)
                Loop.resume(session, loop.id)
                respond(session.submissions[2])
                settle(session)
                Loop.run_now(session, loop.id)
                Loop.suspend(session)
                Loop.discard(session)
            end)
            assert.are.equal(0, counts.stat)
            assert.are.equal(0, counts.lstat)
            assert.are.equal(0, counts.open)
            assert.are.equal(0, counts.read)
            assert.are.equal(0, counts.resolve)
        end)
    end)

    describe("event-driven scheduling and robustness", function()
        it("uses a 30s low-frequency fallback timer while the session is busy", function()
            local fake = make_fake_timer()
            stub_new_timer(function()
                return fake
            end)
            local session = make_session({ busy = true })
            local loop = start(session, { interval = "1m" })
            assert.are.equal("waiting", loop.state)
            assert.are.equal(1, #fake.starts)
            assert.are.equal(30000, fake.starts[1].delay)
            assert.is_true(fake.starts[1].delay >= 30000)
            assert.are_not.equal(1000, fake.starts[1].delay)

            -- _reset must stop/close the fake timer without error.
            Loop._reset()
            assert.are.equal(1, fake.close_calls)
        end)

        it("timer callbacks process their own session from the current clock", function()
            local fake = make_fake_timer()
            stub_new_timer(function()
                return fake
            end)
            local session = make_session()
            local loop = start(session, { interval = "1m" })
            respond(session.submissions[1])
            settle(session)
            assert.is_true(#fake.starts >= 1)
            local armed = fake.starts[#fake.starts]
            assert.are.equal(60000, armed.delay)
            assert.is_function(armed.cb)

            set_now(now + 60000)
            armed.cb()
            vim.wait(50, function()
                return #session.submissions >= 2
            end)
            assert.are.equal(2, #session.submissions)
            assert.are.equal(loop.id, session.submissions[2].meta.loop_id)
        end)

        it("on_session_idle starts a due loop without _tick and does not catch up extra rounds", function()
            local session = make_session({ busy = true })
            local loop = start(session, { interval = "1m" })
            assert.are.equal(0, #session.submissions)
            advance(5 * 60000)
            session._detached_busy = false
            Loop.on_session_idle(session)
            assert.are.equal(1, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
            assert.are.equal(1, Loop.status(session, loop.id).iterations)

            Loop.on_session_idle(session)
            assert.are.equal(1, #session.submissions, "active run blocks another idle trigger")

            respond(session.submissions[1])
            settle(session)
            assert.are.equal(1, #session.submissions)
            assert.are.equal(now + 60000, Loop.status(session, loop.id).next_due_at)
        end)

        it("is_idle delegates to manager.is_run_in_flight when available", function()
            local session = make_session()
            local busy = true
            local calls = 0
            stub_manager({
                is_run_in_flight = function(s)
                    calls = calls + 1
                    assert.are.equal(session, s)
                    if busy then
                        return true, "working"
                    end
                    return false, nil
                end,
            })
            local loop = start(session, { interval = "1m" })
            assert.are.equal(0, #session.submissions)
            assert.are.equal("waiting", Loop.status(session, loop.id).state)
            assert.is_true(calls >= 1)

            busy = false
            advance(60000)
            Loop.on_session_idle(session)
            assert.are.equal(1, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("falls back to chat and detached probes when the manager probe fails", function()
            stub_manager({
                is_run_in_flight = function()
                    error("manager probe failed")
                end,
            })
            local session = make_session()
            session._detached_compacting = true
            local loop = start(session, { interval = "1m" })
            assert.are.equal(0, #session.submissions)
            session._detached_compacting = false
            advance(60000)
            Loop.on_session_idle(session)
            assert.are.equal(1, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("arms the timer for the earliest expiry instead of waiting for next_due_at", function()
            local fake = make_fake_timer()
            stub_new_timer(function()
                return fake
            end)
            local session = make_session()
            local loop = start(session, { interval = "5m", duration = "2m" })
            respond(session.submissions[1])
            advance(10000)
            settle(session)
            local waiting = Loop.status(session, loop.id)
            assert.are.equal(now + 300000, waiting.next_due_at)
            local armed = fake.starts[#fake.starts]
            assert.are.equal(loop.expires_at - now, armed.delay)
            assert.is_true(armed.delay < waiting.next_due_at - now)

            set_now(loop.expires_at)
            armed.cb()
            vim.wait(50, function()
                return #Loop.list(session) == 0
            end)
            assert.are.equal(0, #Loop.list(session))
            assert.are.equal(1, #session.submissions)
            assert.is_truthy(has_notification("expired", "warn"))
        end)

        it("uses a 1ms timer when the earliest expiry is already due", function()
            local fake = make_fake_timer()
            stub_new_timer(function()
                return fake
            end)
            local session = make_session()
            local expiring = start(session, { prompt = "short", interval = "5m", duration = "2m" })
            respond(session.submissions[1])
            settle(session)
            local keeper = start(session, { prompt = "keep", interval = "10m" })
            assert.are.equal(2, #session.submissions)
            respond(session.submissions[2])
            settle(session)

            advance(180000)
            Loop.pause(session, keeper.id)
            local armed = fake.starts[#fake.starts]
            assert.are.equal(1, armed.delay)

            armed.cb()
            vim.wait(50, function()
                return Loop.status(session, expiring.id) == nil
            end)
            assert.is_nil(Loop.status(session, expiring.id))
            assert.is_truthy(has_notification("expired", "warn"))
            assert.is_not_nil(Loop.status(session, keeper.id))
        end)

        it("notifies an error when timer creation fails and recovers once available", function()
            stub_new_timer(function()
                error("timer factory down")
            end)
            local session = make_session({ busy = true })
            local loop = start(session, { interval = "1m" })
            assert.are.equal("waiting", loop.state)
            assert.is_true(has_notification("timer creation failed", "error"))

            restore_timer_stub()
            local working = make_fake_timer()
            stub_new_timer(function()
                return working
            end)
            advance(1000)
            Loop._tick()
            assert.are.equal(0, #session.submissions)
            assert.are.equal(1, #working.starts)
            assert.are.equal(30000, working.starts[1].delay)

            session._detached_busy = false
            advance(60000)
            Loop._tick()
            assert.are.equal(1, #session.submissions)
            assert.are.equal("running", Loop.status(session, loop.id).state)
        end)

        it("notifies an error when timer.start throws and recovers with a fresh timer", function()
            local failing = make_fake_timer({ start_error = "timer start exploded" })
            stub_new_timer(function()
                return failing
            end)
            local session = make_session({ busy = true })
            local loop = start(session, { interval = "1m" })
            assert.are.equal("waiting", loop.state)
            assert.is_true(has_notification("timer start failed", "error"))
            assert.is_true(failing.closed)

            restore_timer_stub()
            local working = make_fake_timer()
            stub_new_timer(function()
                return working
            end)
            advance(1000)
            Loop._tick()
            assert.are.equal(0, #session.submissions)
            assert.are.equal(1, #working.starts)
            assert.are.equal(30000, working.starts[1].delay)
        end)

        it("truncates long Chinese/emoji prompts by display width in list and status notifications", function()
            local session = make_session({ busy = true })
            local prompt = string.rep("中文🚀", 30)
            local loop = start(session, { prompt = prompt, interval = "5m" })
            assert.are.equal(0, #session.submissions)

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop list"))
            local list_msg
            for _, entry in ipairs(notify_log) do
                if entry.message:find(loop.id, 1, true) then
                    list_msg = entry.message
                    break
                end
            end
            assert.is_not_nil(list_msg)
            assert.is_true(is_valid_utf8(list_msg))
            assert.is_truthy(list_msg:find("…", 1, true))
            local list_prompt = list_msg:match(" every 5m context=reuse (.*)$")
            assert.is_not_nil(list_prompt)
            assert.is_true(vim.fn.strdisplaywidth(list_prompt) <= 80)

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop status " .. loop.id))
            local status_msg
            for _, entry in ipairs(notify_log) do
                if entry.message:find(loop.id, 1, true) then
                    status_msg = entry.message
                    break
                end
            end
            assert.is_not_nil(status_msg)
            assert.is_true(is_valid_utf8(status_msg))
            assert.is_truthy(status_msg:find("…", 1, true))
            local status_prompt = status_msg:match(" prompt=(.-) next_due_at=")
            assert.is_not_nil(status_prompt)
            assert.is_true(vim.fn.strdisplaywidth(status_prompt) <= 120)
        end)

        it("now_ms reflects the injected clock and returns a number without one", function()
            set_now(123456)
            assert.are.equal(123456, Loop.now_ms())
            Loop._set_clock(nil)
            local value = Loop.now_ms()
            assert.are.equal("number", type(value))
            assert.is_true(value == math.floor(value))
        end)
    end)

    describe("cron, at, tz and wall-clock scheduling", function()
        local wall
        local saved_cron_cfg
        local offset_ref
        local local_provider
        local zone_providers
        local provider_calls

        local function install_provider()
            provider_calls = {}
            Loop._set_tz_provider(function(zone)
                provider_calls[#provider_calls + 1] = zone
                if zone == nil or zone == "local" then
                    return local_provider
                end
                local provider = zone_providers[zone]
                if provider then
                    return provider
                end
                return nil, "unknown zone " .. tostring(zone)
            end)
        end

        local function start_cron(session, overrides)
            local opts =
                vim.tbl_extend("force", { prompt = "cron check", cron = "0 9 * * *", tz = "UTC" }, overrides or {})
            local loop, err = Loop.start(session, opts)
            assert.is_nil(err)
            assert.is_not_nil(loop)
            return loop
        end

        local function advance_both(ms)
            now = now + ms
            wall = wall + ms
        end

        before_each(function()
            wall = WALL0
            Loop._set_wall_clock(function()
                return wall
            end)
            saved_cron_cfg = vim.deepcopy(Config.options.loop.cron)
            Config.options.loop.cron = { default_tz = nil, jitter_ms = 0 }
            offset_ref = { value = 0 }
            local_provider = make_fake_tz(offset_ref)
            zone_providers = {
                UTC = make_fake_tz(0),
                ["Asia/Shanghai"] = make_fake_tz(8 * 3600),
            }
            install_provider()
        end)

        after_each(function()
            Config.options.loop.cron = saved_cron_cfg
            Loop._set_random(nil)
            Loop._set_tz_provider(nil)
            Loop._set_wall_clock(nil)
        end)

        it("parses cron/at/tz options, quotes, conflicts and preserves raw prompts", function()
            local opts, err = Loop.parse_start_args('cron="0 9 * * 1-5" tz="Asia/Shanghai" check   deploy')
            assert.is_nil(err)
            assert.are.equal("0 9 * * 1,2,3,4,5", opts.cron)
            assert.are.equal("Asia/Shanghai", opts.tz)
            assert.are.equal("check   deploy", opts.prompt)
            assert.is_nil(opts.interval_ms)
            assert.are.equal(30 * DAY_MS, opts.expires_in_ms)

            opts = assert(Loop.parse_start_args("at='09:05' tz=UTC max=3 until=DONE"))
            assert.are.equal("5 9 * * *", opts.cron)
            assert.are.equal("UTC", opts.tz)
            assert.are.equal(3, opts.max_iterations)
            assert.are.equal("DONE", opts.until_marker)
            assert.is_nil(opts.prompt)
            assert.is_nil(opts.interval_ms)

            opts = assert(Loop.parse_start_args("at=09:00 check"))
            assert.are.equal("0 9 * * *", opts.cron)
            assert.are.equal("check", opts.prompt)
            assert.is_nil(opts.tz)

            opts = assert(Loop.parse_start_args('5m "hello   world"'))
            assert.are.equal('"hello   world"', opts.prompt)
            assert.are.equal(300000, opts.interval_ms)

            local cases = {
                'cron="0 9 * * *" at=09:00',
                'cron="0 9 * * *" cron="1 9 * * *"',
                "at=09:00 at=10:00",
                "tz=UTC tz=UTC",
                'cron="0 9 * * *" tz=UTC tz=UTC',
                '5m cron="0 9 * * *"',
                "5m 6m check",
                "tz=UTC check",
                'cron="0 9 * * *',
                'tz="UTC',
                'at="09:00',
                "at=24:00",
                'cron="bad"',
            }
            for _, text in ipairs(cases) do
                local bad, bad_err = Loop.parse_start_args(text)
                assert.is_nil(bad, "expected failure for: " .. text)
                assert.is_truthy(bad_err, "expected error for: " .. text)
            end
            local unterminated, unterminated_err = Loop.parse_start_args('cron="0 9 * * *')
            assert.is_nil(unterminated)
            assert.is_truthy(unterminated_err:find("unterminated quote", 1, true))
        end)

        it("does not coerce /loop 5m list and /loop list management", function()
            local session = make_session()
            assert.is_true(Loop.handle_slash(session, "/loop 5m list"))
            local literal = Loop.list(session)[1]
            assert.are.equal("list", literal.prompt)
            assert.are.equal("literal", literal.prompt_source)
            respond(session.submissions[1])
            settle(session)

            local other = make_session()
            notify_log = {}
            assert.is_true(Loop.handle_slash(other, "/loop list"))
            assert.are.equal(0, #Loop.list(other))
            assert.is_truthy(has_notification("No loops", "info"))
        end)

        it("starts cron/at loops strictly in the future without immediate submission", function()
            local expected = test_utc_epoch(2023, 11, 15, 9, 0, 0) * 1000
            local session = make_session()
            local loop = assert(Loop.start(session, { prompt = "cron", cron = "0 9 * * *", tz = "UTC" }))
            assert.are.equal("waiting", loop.state)
            assert.are.equal(0, #session.submissions)
            assert.are.equal("0 9 * * *", loop.cron)
            assert.are.equal("UTC", loop.tz)
            assert.is_nil(loop.interval_ms)
            assert.are.equal(expected, loop.next_wall_ms)
            assert.are.equal(now + (expected - wall), loop.next_due_at)

            local snap = assert(Loop.status(session, loop.id))
            assert.are.equal("0 9 * * *", snap.cron)
            assert.are.equal("UTC", snap.tz)
            assert.are.equal(expected, snap.next_wall_ms)
            assert.is_nil(snap.interval_ms)

            local at_session = make_session()
            local at_loop = assert(Loop.start(at_session, { prompt = "at", at = "09:00", tz = "UTC" }))
            assert.are.equal("0 9 * * *", at_loop.cron)
            assert.are.equal(expected, at_loop.next_wall_ms)
            assert.are.equal(0, #at_session.submissions)

            local sh_expected = test_utc_epoch(2023, 11, 15, 1, 0, 0) * 1000
            Config.options.loop.cron.default_tz = "Asia/Shanghai"
            local sh_session = make_session()
            local sh = assert(Loop.start(sh_session, { prompt = "sh", cron = "0 9 * * *" }))
            assert.are.equal("Asia/Shanghai", sh.tz)
            assert.are.equal(sh_expected, sh.next_wall_ms)

            local local_session = make_session()
            local local_loop = assert(Loop.start(local_session, { prompt = "local", cron = "0 9 * * *", tz = "local" }))
            assert.is_nil(local_loop.tz)
            assert.are.equal(expected, local_loop.next_wall_ms)

            Config.options.loop.cron = nil
            local guarded_session = make_session()
            local guarded = assert(Loop.start(guarded_session, { prompt = "guarded", cron = "0 9 * * *" }))
            assert.is_nil(guarded.tz)
            assert.are.equal(expected, guarded.next_wall_ms)
            Config.options.loop.cron = { default_tz = nil, jitter_ms = 0 }

            local bad_cases = {
                { prompt = "x", cron = "bad" },
                { prompt = "x", cron = 42 },
                { prompt = "x", at = "9:00" },
                { prompt = "x", cron = "0 9 * * *", at = "09:00" },
                { prompt = "x", cron = "0 9 * * *", interval = "5m" },
                { prompt = "x", cron = "0 9 * * *", interval_ms = 60000 },
                { prompt = "x", tz = "UTC" },
                { prompt = "x", cron = "0 9 * * *", tz = "Nowhere" },
                { prompt = "x", cron = "0 9 * * *", tz = "" },
                { prompt = "x", cron = "0 9 * * *", tz = 42 },
            }
            for _, opts in ipairs(bad_cases) do
                local bad, bad_err = Loop.start(make_session(), opts)
                assert.is_nil(bad)
                assert.is_truthy(bad_err)
            end
            Loop._set_tz_provider(function()
                return {}
            end)
            local bad_provider, provider_err = Loop.start(make_session(), { prompt = "x", cron = "0 9 * * *" })
            assert.is_nil(bad_provider)
            assert.is_truthy(provider_err:find("missing", 1, true))
        end)

        it("applies jitter deterministically and ignores invalid jitter config", function()
            local base = test_utc_epoch(2023, 11, 15, 9, 0, 0) * 1000
            Config.options.loop.cron.jitter_ms = 5000
            local max_seen = nil
            Loop._set_random(function(max)
                max_seen = max
                return 1234
            end)
            local loop = start_cron(make_session())
            assert.are.equal(5000, max_seen)
            assert.are.equal(base + 1234, loop.next_wall_ms)
            assert.are.equal(now + (base + 1234 - wall), loop.next_due_at)

            Config.options.loop.cron.jitter_ms = -5
            Loop._set_random(function()
                error("random must not be called")
            end)
            local clamped = start_cron(make_session())
            assert.are.equal(base, clamped.next_wall_ms)

            Config.options.loop.cron.jitter_ms = 2.5
            local fractional = start_cron(make_session())
            assert.are.equal(base, fractional.next_wall_ms)
        end)

        it("keeps list, status and formatting snapshots free of provider and disk I/O", function()
            local session = make_session()
            local loop = start_cron(session)
            provider_calls = {}
            local listed, status_result = nil, nil
            local _, counts = track_io(function()
                listed = Loop.list(session)
                status_result = Loop.status(session, loop.id)
            end)
            assert.are.equal(0, #provider_calls)
            assert.are.equal(0, counts.stat + counts.lstat + counts.open + counts.read + counts.resolve)
            assert.are.equal("0 9 * * *", listed[1].cron)
            assert.are.equal("UTC", listed[1].tz)
            assert.are.equal(loop.next_wall_ms, listed[1].next_wall_ms)
            assert.is_nil(listed[1].interval_ms)
            assert.is_nil(status_result.interval_ms)

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop list"))
            local list_msg = nil
            for _, entry in ipairs(notify_log) do
                if entry.message:find(loop.id, 1, true) then
                    list_msg = entry.message
                end
            end
            assert.is_not_nil(list_msg)
            assert.is_truthy(list_msg:find("cron=0 9 * * *", 1, true))
            assert.is_truthy(list_msg:find("tz=UTC", 1, true))
            assert.is_nil(list_msg:find(" every ", 1, true))
            assert.is_nil(list_msg:find("interval=", 1, true))

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop status " .. loop.id))
            local status_msg = nil
            for _, entry in ipairs(notify_log) do
                if entry.message:find(loop.id, 1, true) then
                    status_msg = entry.message
                end
            end
            assert.is_not_nil(status_msg)
            assert.is_truthy(status_msg:find("cron=0 9 * * *", 1, true))
            assert.is_truthy(status_msg:find("tz=UTC", 1, true))
            assert.is_nil(status_msg:find("interval=", 1, true))
            assert.are.equal(0, #provider_calls)

            local interval_session = make_session()
            local interval_loop = assert(Loop.start(interval_session, { prompt = "i", interval = "5m" }))
            assert.are.equal(300000, interval_loop.interval_ms)
            assert.is_nil(interval_loop.cron)
            notify_log = {}
            assert.is_true(Loop.handle_slash(interval_session, "/loop list"))
            assert.is_truthy(has_notification("every 5m", "info"))
            assert.is_false(has_notification("cron=", "info"))
        end)

        it("settles cron rounds to the next occurrence and clears schedule on pause/abort/max/expiry", function()
            local session = make_session()
            local loop = start_cron(session)
            now = loop.next_due_at
            wall = loop.next_wall_ms
            Loop._tick()
            assert.are.equal(1, #session.submissions)
            local running = assert(Loop.status(session, loop.id))
            assert.are.equal("running", running.state)
            assert.is_nil(running.next_wall_ms)
            respond(session.submissions[1])
            settle(session)
            local next_target = test_utc_epoch(2023, 11, 16, 9, 0, 0) * 1000
            local waiting = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", waiting.state)
            assert.are.equal(next_target, waiting.next_wall_ms)
            assert.are.equal(now + (next_target - wall), waiting.next_due_at)

            now = waiting.next_due_at
            wall = waiting.next_wall_ms
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            respond(session.submissions[2])
            settle(session, { error = true, error_message = "boom" })
            local after_error = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", after_error.state)
            assert.are.equal(1, after_error.consecutive_failures)
            local error_target = test_utc_epoch(2023, 11, 17, 9, 0, 0) * 1000
            assert.are.equal(error_target, after_error.next_wall_ms)
            assert.are.equal(now + (error_target - wall), after_error.next_due_at)

            now = after_error.next_due_at
            wall = after_error.next_wall_ms
            Loop._tick()
            assert.are.equal(3, #session.submissions)
            respond(session.submissions[3])
            settle(session, { aborted = true })
            local aborted = assert(Loop.status(session, loop.id))
            assert.are.equal("paused", aborted.state)
            assert.is_nil(aborted.next_due_at)
            assert.is_nil(aborted.next_wall_ms)

            local subs_before = #session.submissions
            assert(Loop.resume(session, loop.id))
            assert.are.equal(subs_before, #session.submissions)
            local resumed = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", resumed.state)
            local resume_target = test_utc_epoch(2023, 11, 18, 9, 0, 0) * 1000
            assert.are.equal(resume_target, resumed.next_wall_ms)
            assert.are.equal(now + (resume_target - wall), resumed.next_due_at)

            assert(Loop.pause(session, loop.id))
            local paused = assert(Loop.status(session, loop.id))
            assert.are.equal("paused", paused.state)
            assert.is_nil(paused.next_due_at)
            assert.is_nil(paused.next_wall_ms)

            local max_session = make_session()
            local max_loop = start_cron(max_session, { max_iterations = 1 })
            now = max_loop.next_due_at
            wall = max_loop.next_wall_ms
            Loop._tick()
            respond(max_session.submissions[1])
            settle(max_session)
            assert.are.equal(0, #Loop.list(max_session))

            local exp_session = make_session()
            local exp_loop = start_cron(exp_session, { expires_in_ms = 1000 })
            now = exp_loop.expires_at
            wall = now
            Loop._tick()
            assert.are.equal(0, #Loop.list(exp_session))
            assert.are.equal(0, #exp_session.submissions)
        end)

        it("preserves cron due/wall across run_now extras and busy pending extras", function()
            local session = make_session()
            local loop = start_cron(session)
            local target = loop.next_wall_ms
            local due = loop.next_due_at
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(1, #session.submissions)
            local running = assert(Loop.status(session, loop.id))
            assert.are.equal("running", running.state)
            assert.are.equal(1, running.iterations)
            assert.are.equal(target, running.next_wall_ms)
            assert.are.equal(due, running.next_due_at)
            advance_both(1000)
            respond(session.submissions[1])
            settle(session)
            local after_extra = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", after_extra.state)
            assert.are.equal(target, after_extra.next_wall_ms)
            assert.are.equal(due, after_extra.next_due_at)

            session.streaming = true
            assert(Loop.run_now(session, loop.id))
            local pending = assert(Loop.status(session, loop.id))
            assert.are.equal(target, pending.next_wall_ms)
            assert.are.equal(due, pending.next_due_at)
            session.streaming = false
            Loop.on_session_idle(session)
            assert.are.equal(2, #session.submissions)
            respond(session.submissions[2])
            settle(session)
            local final = assert(Loop.status(session, loop.id))
            assert.are.equal(target, final.next_wall_ms)
            assert.are.equal(due, final.next_due_at)
        end)

        it("orders mixed interval and cron loops by due time", function()
            local session = make_session()
            local interval_loop = assert(Loop.start(session, { prompt = "interval", interval = "1m" }))
            respond(session.submissions[1])
            settle(session)
            local interval_due = assert(Loop.status(session, interval_loop.id)).next_due_at
            assert.are.equal(now + 60000, interval_due)

            local cron_loop = start_cron(session, { prompt = "cron", cron = "* * * * *", tz = "UTC" })
            local cron_target = test_utc_epoch(2023, 11, 14, 22, 14, 0) * 1000
            assert.are.equal(cron_target, cron_loop.next_wall_ms)
            local cron_due = cron_loop.next_due_at
            assert.is_true(cron_due > now and cron_due < interval_due)

            now = cron_due
            wall = cron_target
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            assert.are.equal(cron_loop.id, session.submissions[2].meta.loop_id)
        end)

        it("revalidates waiting cron loops across wall jumps and local tz changes", function()
            local session = make_session()
            local loop = start_cron(session, { prompt = "local", tz = "local" })
            local target = loop.next_wall_ms
            local due = loop.next_due_at
            wall = wall - 300000
            now = now + 1000
            Loop.on_session_idle(session)
            local backward = assert(Loop.status(session, loop.id))
            assert.are.equal(target, backward.next_wall_ms)
            assert.are.equal(now + (target - wall), backward.next_due_at)
            assert.is_true(backward.next_due_at > due)
            assert.are.equal(0, #session.submissions)

            session._detached_busy = true
            wall = target + 5000
            now = now + 5000
            Loop.on_session_idle(session)
            local forward = assert(Loop.status(session, loop.id))
            assert.are.equal(now, forward.next_due_at)
            assert.are.equal(0, #session.submissions)
            session._detached_busy = false
            Loop._tick()
            assert.are.equal(1, #session.submissions)
            respond(session.submissions[1])
            settle(session)
            local after_catchup = assert(Loop.status(session, loop.id))
            assert.is_true(after_catchup.next_wall_ms > wall)
            assert.is_true(after_catchup.next_due_at > now)

            local tz_session = make_session()
            local tz_loop = start_cron(tz_session, { prompt = "local-tz", tz = "local" })
            local old_target = tz_loop.next_wall_ms
            offset_ref.value = 3600
            Loop.on_session_idle(tz_session)
            local changed = assert(Loop.status(tz_session, tz_loop.id))
            assert.are.equal(old_target - 3600000, changed.next_wall_ms)
            assert.are.equal(now + (changed.next_wall_ms - wall), changed.next_due_at)
            assert.are.equal(0, #tz_session.submissions)

            local fixed_session = make_session()
            local fixed_loop = start_cron(fixed_session, { prompt = "fixed", tz = "UTC" })
            local fixed_target = fixed_loop.next_wall_ms
            provider_calls = {}
            offset_ref.value = 7200
            Loop.on_session_idle(fixed_session)
            local fixed = assert(Loop.status(fixed_session, fixed_loop.id))
            assert.are.equal(fixed_target, fixed.next_wall_ms)
            assert.are.equal(0, #provider_calls)
        end)

        it("forwards cron/at/tz through /loop and :PiLoop start", function()
            local slash_session = make_session()
            assert.is_true(Loop.handle_slash(slash_session, '/loop cron="0 9 * * *" tz="UTC" slash check'))
            local slash_loop = Loop.list(slash_session)[1]
            assert.are.equal("0 9 * * *", slash_loop.cron)
            assert.are.equal("UTC", slash_loop.tz)
            assert.are.equal("slash check", slash_loop.prompt)
            assert.are.equal(0, #slash_session.submissions)

            local cmd_session = make_session()
            assert.is_true(Loop.run_command(cmd_session, "start at=09:00 tz=Asia/Shanghai cmd check"))
            local cmd_loop = Loop.list(cmd_session)[1]
            assert.are.equal("0 9 * * *", cmd_loop.cron)
            assert.are.equal("Asia/Shanghai", cmd_loop.tz)
            assert.are.equal("cmd check", cmd_loop.prompt)
            assert.are.equal(0, #cmd_session.submissions)
        end)
    end)

    describe("self-paced loops (#145)", function()
        local saved_self_paced
        local DEFAULT_MIN = 60000
        local DEFAULT_MAX = 3600000

        before_each(function()
            saved_self_paced = vim.deepcopy(Config.options.loop.self_paced)
            Config.options.loop.self_paced = { min_interval_ms = DEFAULT_MIN, max_interval_ms = DEFAULT_MAX }
        end)

        after_each(function()
            Config.options.loop.self_paced = saved_self_paced
            Loop._set_tz_provider(nil)
            Loop._set_wall_clock(nil)
            Loop._set_random(nil)
        end)

        local function start_auto(session, overrides)
            return start(
                session,
                vim.tbl_extend("force", { prompt = "check deploy", interval = "5m", pace = "auto" }, overrides or {})
            )
        end

        it("parses pace= in any option order, quotes, conflicts and duplicates", function()
            local opts = assert(Loop.parse_start_args("pace=auto 5m check"))
            assert.are.equal("auto", opts.pace)
            assert.are.equal(300000, opts.interval_ms)
            assert.are.equal("check", opts.prompt)

            opts = assert(Loop.parse_start_args("5m pace=auto max=2 until=DONE check"))
            assert.are.equal("auto", opts.pace)
            assert.are.equal(2, opts.max_iterations)
            assert.are.equal("DONE", opts.until_marker)
            assert.are.equal("check", opts.prompt)

            opts = assert(Loop.parse_start_args('pace="fixed" 5m check'))
            assert.are.equal("fixed", opts.pace)
            assert.are.equal(300000, opts.interval_ms)
            assert.are.equal("check", opts.prompt)

            opts = assert(Loop.parse_start_args("5m check"))
            assert.is_nil(opts.pace)

            opts = assert(Loop.parse_start_args('pace=fixed cron="0 9 * * *" check'))
            assert.are.equal("fixed", opts.pace)
            assert.are.equal("0 9 * * *", opts.cron)

            local bad_cases = {
                "pace= check",
                "pace=other check",
                "5m pace=AUTO check",
                "5m pace=auto pace=fixed check",
                '5m pace=auto cron="0 9 * * *" check',
                'cron="0 9 * * *" pace=auto check',
                "pace=auto at=09:00 check",
                "at=09:00 pace=auto check",
            }
            for _, text in ipairs(bad_cases) do
                local parsed, err = Loop.parse_start_args(text)
                assert.is_nil(parsed, "expected failure for: " .. text)
                assert.is_truthy(err, "expected error for: " .. text)
            end
        end)

        it("starts auto/fixed loops through API, /loop and :PiLoop with self_paced meta", function()
            local session = make_session()
            local fixed = start(session, { prompt = "fixed work", interval = "5m" })
            assert.are.equal("fixed", fixed.pace)
            assert.is_false(fixed.self_paced)
            assert.is_nil(fixed.last_delay_ms)
            assert.is_nil(fixed.last_delay_reason)
            assert.is_nil(fixed.last_paced_at)
            assert.is_nil(fixed.last_delay_source)
            assert.is_false(session.submissions[1].meta.self_paced)
            assert.are.equal("fixed work", session.submissions[1].text)
            assert.is_nil(session.submissions[1].text:find("pi-loop-instruction", 1, true))

            local auto_session = make_session()
            local auto = start_auto(auto_session)
            assert.are.equal("auto", auto.pace)
            assert.is_true(auto.self_paced)
            assert.is_true(auto_session.submissions[1].meta.self_paced)
            assert.are.equal("check deploy", auto_session.submissions[1].text)

            local slash_session = make_session()
            assert.is_true(Loop.handle_slash(slash_session, "/loop pace=auto 5m slash work"))
            local slash_loop = Loop.list(slash_session)[1]
            assert.are.equal("auto", slash_loop.pace)
            assert.is_true(slash_loop.self_paced)
            assert.are.equal("slash work", slash_loop.prompt)
            assert.is_true(slash_session.submissions[1].meta.self_paced)

            local cmd_session = make_session()
            assert.is_true(Loop.run_command(cmd_session, "start pace=auto 5m cmd work"))
            local cmd_loop = Loop.list(cmd_session)[1]
            assert.are.equal("auto", cmd_loop.pace)
            assert.is_true(cmd_loop.self_paced)
            assert.are.equal("cmd work", cmd_loop.prompt)
            assert.is_true(cmd_session.submissions[1].meta.self_paced)

            notify_log = {}
            assert.is_true(Loop.handle_slash(make_session(), "/loop pace=other 5m nope"))
            assert.is_truthy(has_notification("pace must be auto or fixed", "error"))

            for _, bad_pace in ipairs({ "", "other", "AUTO", 42, true, {} }) do
                local rejected, err = Loop.start(make_session(), { prompt = "x", interval = "5m", pace = bad_pace })
                assert.is_nil(rejected)
                assert.is_truthy(err)
            end
            local conflict, err = Loop.start(make_session(), { prompt = "x", cron = "0 9 * * *", pace = "auto" })
            assert.is_nil(conflict)
            assert.is_truthy(err)
            conflict, err = Loop.start(make_session(), { prompt = "x", at = "09:00", pace = "auto" })
            assert.is_nil(conflict)
            assert.is_truthy(err)

            Loop._set_wall_clock(function()
                return WALL0
            end)
            Loop._set_tz_provider(function()
                return make_fake_tz(0)
            end)
            local fixed_cron = assert(Loop.start(make_session(), {
                prompt = "fixed cron",
                cron = "0 9 * * *",
                tz = "UTC",
                pace = "fixed",
            }))
            assert.are.equal("fixed", fixed_cron.pace)
            assert.is_false(fixed_cron.self_paced)
            assert.are.equal("0 9 * * *", fixed_cron.cron)
        end)

        it("resolves marker delays and schedules next_due_at from settle time", function()
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            respond(session.submissions[1])
            advance(1000)
            settle(session, {
                final_text = 'Done checking.\n<!-- pi-loop next=3m reason="waiting for CI" -->',
            })
            local waiting = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", waiting.state)
            assert.are.equal(180000, waiting.last_delay_ms)
            assert.are.equal("waiting for CI", waiting.last_delay_reason)
            assert.are.equal(now, waiting.last_paced_at)
            assert.are.equal("marker", waiting.last_delay_source)
            assert.are.equal(now + 180000, waiting.next_due_at)
            assert.is_nil(waiting.next_wall_ms)
            assert.is_false(has_notification("self-paced", "warn"))

            set_now(waiting.next_due_at)
            Loop._tick()
            assert.are.equal(2, #session.submissions)
            assert.is_true(session.submissions[2].meta.self_paced)
        end)

        it("clamps marker delays to configured bounds and warns on transitions", function()
            Config.options.loop.self_paced = { min_interval_ms = 120000, max_interval_ms = 300000 }
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session, { final_text = '<!-- pi-loop next=30s reason="too fast" -->' })
            local snap = assert(Loop.status(session, loop.id))
            assert.are.equal(120000, snap.last_delay_ms)
            assert.are.equal("too fast", snap.last_delay_reason)
            assert.are.equal("clamp", snap.last_delay_source)
            assert.are.equal(now + 120000, snap.next_due_at)
            assert.is_true(has_notification(loop.id, "warn"))
            assert.is_truthy(has_notification("clamped", "warn"))
            local warn_count = count_notifications(loop.id, "warn")

            set_now(snap.next_due_at)
            Loop._tick()
            respond(session.submissions[2])
            settle(session, { final_text = '<!-- pi-loop next=10m reason="too slow" -->' })
            snap = assert(Loop.status(session, loop.id))
            assert.are.equal(300000, snap.last_delay_ms)
            assert.are.equal("too slow", snap.last_delay_reason)
            assert.are.equal("clamp", snap.last_delay_source)
            assert.are.equal(now + 300000, snap.next_due_at)
            assert.are.equal(warn_count, count_notifications(loop.id, "warn"), "repeat clamp must be silent")

            Config.options.loop.self_paced = { min_interval_ms = 500000, max_interval_ms = 100000 }
            set_now(snap.next_due_at)
            Loop._tick()
            respond(session.submissions[3])
            settle(session, { final_text = "<!-- pi-loop next=20m -->" })
            snap = assert(Loop.status(session, loop.id))
            assert.are.equal(1200000, snap.last_delay_ms, "invalid bounds fall back to defaults")
            assert.are.equal("marker", snap.last_delay_source)
            assert.is_nil(snap.last_delay_reason)

            Config.options.loop.self_paced = nil
            advance(1000)
            set_now(snap.next_due_at)
            Loop._tick()
            respond(session.submissions[4])
            settle(session, { final_text = "<!-- pi-loop next=2m -->" })
            snap = assert(Loop.status(session, loop.id))
            assert.are.equal(120000, snap.last_delay_ms)
            assert.are.equal("marker", snap.last_delay_source)
        end)

        it("falls back on missing/invalid markers, clamps fallback and dedupes warnings", function()
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session, { final_text = "no marker here" })
            local snap = assert(Loop.status(session, loop.id))
            assert.are.equal(300000, snap.last_delay_ms)
            assert.is_nil(snap.last_delay_reason)
            assert.are.equal("fallback", snap.last_delay_source)
            assert.are.equal(now + 300000, snap.next_due_at)
            assert.is_true(has_notification(loop.id, "warn"))
            assert.is_truthy(has_notification("fallback", "warn"))
            local warn_count = count_notifications(loop.id, "warn")
            assert.are.equal(1, warn_count)

            set_now(snap.next_due_at)
            Loop._tick()
            respond(session.submissions[2])
            settle(session, { final_text = "still missing" })
            assert.are.equal(warn_count, count_notifications(loop.id, "warn"), "repeat fallback must be silent")
            snap = assert(Loop.status(session, loop.id))
            assert.are.equal("fallback", snap.last_delay_source)

            set_now(snap.next_due_at)
            Loop._tick()
            respond(session.submissions[3])
            settle(session, { final_text = "<!-- pi-loop next=2m -->" })
            snap = assert(Loop.status(session, loop.id))
            assert.are.equal("marker", snap.last_delay_source)
            assert.are.equal(warn_count, count_notifications(loop.id, "warn"))

            set_now(snap.next_due_at)
            Loop._tick()
            respond(session.submissions[4])
            settle(session, { final_text = "<!-- pi-loop next=1m --> trailing" })
            snap = assert(Loop.status(session, loop.id))
            assert.are.equal("fallback", snap.last_delay_source)
            assert.are.equal(warn_count + 1, count_notifications(loop.id, "warn"), "marker clears dedupe state")

            local invalid_cases = {
                "<!-- pi-loop next=1m --> <!-- pi-loop next=2m -->",
                "<!-- pi-loop bad -->",
                { aborted = false, error = false },
            }
            for _, case in ipairs(invalid_cases) do
                local other = make_session()
                local other_loop = start_auto(other, { interval = "5m" })
                respond(other.submissions[1])
                if type(case) == "table" then
                    settle(other, case)
                else
                    settle(other, { final_text = case })
                end
                local other_snap = assert(Loop.status(other, other_loop.id))
                assert.are.equal("fallback", other_snap.last_delay_source)
                assert.are.equal(300000, other_snap.last_delay_ms)
            end

            Config.options.loop.self_paced = { min_interval_ms = 600000, max_interval_ms = 1200000 }
            local clamped_session = make_session()
            local clamped_loop = start_auto(clamped_session, { interval = "5m" })
            respond(clamped_session.submissions[1])
            settle(clamped_session, { final_text = "missing" })
            local clamped_snap = assert(Loop.status(clamped_session, clamped_loop.id))
            assert.are.equal(600000, clamped_snap.last_delay_ms)
            assert.are.equal("fallback", clamped_snap.last_delay_source)

            Config.options.loop.self_paced = { min_interval_ms = 60000, max_interval_ms = 300000 }
            local capped_session = make_session()
            local capped_loop = start_auto(capped_session, { interval = "10m" })
            respond(capped_session.submissions[1])
            settle(capped_session, { final_text = "missing" })
            local capped_snap = assert(Loop.status(capped_session, capped_loop.id))
            assert.are.equal(300000, capped_snap.last_delay_ms)
            assert.are.equal("fallback", capped_snap.last_delay_source)
        end)

        it("ignores markers on aborted/error turns and keeps error scheduling unchanged", function()
            local error_session = make_session()
            local error_loop = start_auto(error_session, { interval = "5m" })
            respond(error_session.submissions[1])
            settle(error_session, {
                error = true,
                error_message = "boom",
                final_text = "<!-- pi-loop next=stop -->",
            })
            local after_error = assert(Loop.status(error_session, error_loop.id))
            assert.are.equal("waiting", after_error.state)
            assert.are.equal(1, after_error.consecutive_failures)
            assert.are.equal(now + 300000, after_error.next_due_at)
            assert.is_nil(after_error.last_delay_ms)
            assert.is_nil(after_error.last_delay_source)
            assert.is_false(has_notification("self-paced", "warn"))
            assert.is_false(has_notification("self-paced next=stop", "info"))

            local abort_session = make_session()
            local abort_loop = start_auto(abort_session, { interval = "5m" })
            respond(abort_session.submissions[1])
            settle(abort_session, {
                aborted = true,
                final_text = "<!-- pi-loop next=stop -->",
            })
            local after_abort = assert(Loop.status(abort_session, abort_loop.id))
            assert.are.equal("paused", after_abort.state)
            assert.are.equal("aborted by user", after_abort.paused_reason)
            assert.is_nil(after_abort.last_delay_ms)
            assert.is_nil(after_abort.next_due_at)
        end)

        it("keeps until/max/expiry precedence over stop and delay markers", function()
            local until_session = make_session()
            local until_loop = start_auto(until_session, { interval = "5m", until_marker = "DONE" })
            respond(until_session.submissions[1])
            settle(until_session, { final_text = "DONE <!-- pi-loop next=stop -->" })
            assert.is_nil(Loop.status(until_session, until_loop.id))
            assert.is_true(has_notification("completion condition met", "info"))
            assert.is_false(has_notification("self-paced next=stop", "info"))

            local max_session = make_session()
            local max_loop = start_auto(max_session, { interval = "5m", max_iterations = 1 })
            respond(max_session.submissions[1])
            settle(max_session, { final_text = "<!-- pi-loop next=3m -->" })
            assert.is_nil(Loop.status(max_session, max_loop.id))
            assert.is_true(has_notification("max iterations reached", "info"))

            local expiry_session = make_session()
            local expiry_loop = start_auto(expiry_session, { interval = "5m", duration = "1s" })
            respond(expiry_session.submissions[1])
            advance(5000)
            settle(expiry_session, { final_text = "<!-- pi-loop next=stop -->" })
            assert.is_nil(Loop.status(expiry_session, expiry_loop.id))
            assert.is_true(has_notification("expired", "warn"))
            assert.is_false(has_notification("self-paced next=stop", "info"))
        end)

        it("removes the loop on next=stop and next=done", function()
            for _, next_value in ipairs({ "stop", "done" }) do
                local session = make_session()
                local loop = start_auto(session, { interval = "5m" })
                respond(session.submissions[1])
                settle(session, {
                    final_text = string.format('All done <!-- pi-loop next=%s reason="finished" -->', next_value),
                })
                assert.is_nil(Loop.status(session, loop.id))
                assert.is_nil(Loop.summary(session))
                assert.is_true(has_notification("Loop " .. loop.id .. " finished (self-paced next=stop)", "info"))
            end
        end)

        it("keeps extra-round schedule, records source=extra and honours stop", function()
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session, { final_text = '<!-- pi-loop next=2m reason="base" -->' })
            local scheduled_due = assert(Loop.status(session, loop.id)).next_due_at
            assert.are.equal(now + 120000, scheduled_due)

            advance(10000)
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(2, #session.submissions)
            respond(session.submissions[2])
            settle(session, { final_text = '<!-- pi-loop next=90s reason="extra round" -->' })
            local after_extra = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", after_extra.state)
            assert.are.equal(scheduled_due, after_extra.next_due_at)
            assert.are.equal(90000, after_extra.last_delay_ms)
            assert.are.equal("extra round", after_extra.last_delay_reason)
            assert.are.equal(now, after_extra.last_paced_at)
            assert.are.equal("extra", after_extra.last_delay_source)
            assert.is_false(has_notification("fallback", "warn"))
            assert.is_false(has_notification("clamped", "warn"))

            advance(5000)
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(3, #session.submissions)
            respond(session.submissions[3])
            settle(session, { final_text = "no marker" })
            local fallback_extra = assert(Loop.status(session, loop.id))
            assert.are.equal(scheduled_due, fallback_extra.next_due_at)
            assert.are.equal(300000, fallback_extra.last_delay_ms)
            assert.are.equal("extra", fallback_extra.last_delay_source)
            assert.is_nil(fallback_extra.last_delay_reason)
            assert.is_false(has_notification("fallback", "warn"))

            advance(5000)
            assert(Loop.run_now(session, loop.id))
            assert.are.equal(4, #session.submissions)
            respond(session.submissions[4])
            settle(session, { final_text = "<!-- pi-loop next=stop -->" })
            assert.is_nil(Loop.status(session, loop.id))
            assert.is_true(has_notification("self-paced next=stop", "info"))
        end)

        it("leaves fixed loops untouched by markers and extra settle", function()
            local session = make_session()
            local loop = start(session, { prompt = "fixed", interval = "5m" })
            respond(session.submissions[1])
            settle(session, { final_text = "<!-- pi-loop next=stop -->" })
            local waiting = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", waiting.state)
            assert.are.equal(now + 300000, waiting.next_due_at)
            assert.is_nil(waiting.last_delay_ms)
            assert.is_nil(waiting.last_delay_source)
            assert.is_false(has_notification("self-paced", "warn"))

            local scheduled_due = waiting.next_due_at
            advance(1000)
            assert(Loop.run_now(session, loop.id))
            respond(session.submissions[2])
            settle(session, { final_text = "<!-- pi-loop next=3m -->" })
            local after_extra = assert(Loop.status(session, loop.id))
            assert.are.equal(scheduled_due, after_extra.next_due_at)
            assert.is_nil(after_extra.last_delay_ms)
            assert.is_nil(after_extra.last_delay_source)
        end)

        it("keeps interval schedule on command-handled responses", function()
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            respond(session.submissions[1], { success = true, data = { disposition = "handled" } })
            local snap = assert(Loop.status(session, loop.id))
            assert.are.equal("waiting", snap.state)
            assert.are.equal(now + 300000, snap.next_due_at)
            assert.is_nil(snap.last_delay_ms)
            assert.is_nil(snap.last_delay_source)
            assert.is_nil(snap.last_delay_reason)
            assert.is_nil(snap.last_paced_at)
        end)

        it("pauses/resumes auto loops without applying markers during pause", function()
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            assert(Loop.pause(session, loop.id))
            respond(session.submissions[1])
            settle(session, { final_text = "<!-- pi-loop next=2m -->" })
            local paused = assert(Loop.status(session, loop.id))
            assert.are.equal("paused", paused.state)
            assert.is_nil(paused.next_due_at)
            assert.is_nil(paused.last_delay_ms)
            assert.is_nil(paused.last_delay_source)

            assert(Loop.resume(session, loop.id))
            assert.are.equal(2, #session.submissions)
            local running = assert(Loop.status(session, loop.id))
            assert.are.equal("running", running.state)
            assert.is_nil(running.next_due_at)

            respond(session.submissions[2])
            settle(session, { final_text = "<!-- pi-loop next=2m -->" })
            local waiting = assert(Loop.status(session, loop.id))
            assert.are.equal(now + 120000, waiting.next_due_at)
            assert(Loop.pause(session, loop.id))
            local paused_after = assert(Loop.status(session, loop.id))
            assert.is_nil(paused_after.next_due_at)
            assert.are.equal(120000, paused_after.last_delay_ms)
            assert.are.equal("marker", paused_after.last_delay_source)
        end)

        it("shows self-paced fields in list/status and keeps fixed summaries unchanged", function()
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session, { final_text = '<!-- pi-loop next=3m reason="waiting for CI" -->' })

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop list"))
            local list_msg
            for _, entry in ipairs(notify_log) do
                if entry.message:find(loop.id, 1, true) then
                    list_msg = entry.message
                    break
                end
            end
            assert.is_not_nil(list_msg)
            assert.is_truthy(list_msg:find("pace=auto", 1, true))
            assert.is_truthy(list_msg:find("last_delay_ms=180000", 1, true))
            assert.is_truthy(list_msg:find("last_delay_source=marker", 1, true))
            assert.is_truthy(list_msg:find("last_delay_reason=waiting for CI", 1, true))
            assert.is_truthy(list_msg:find("last_paced_at=" .. tostring(now), 1, true))

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop status " .. loop.id))
            local status_msg
            for _, entry in ipairs(notify_log) do
                if entry.message:find(loop.id, 1, true) then
                    status_msg = entry.message
                    break
                end
            end
            assert.is_not_nil(status_msg)
            assert.is_truthy(status_msg:find("pace=auto", 1, true))
            assert.is_truthy(status_msg:find("last_delay_ms=180000", 1, true))
            assert.is_truthy(status_msg:find("last_delay_source=marker", 1, true))
            assert.is_truthy(status_msg:find("last_delay_reason=waiting for CI", 1, true))
            assert.is_truthy(status_msg:find("last_paced_at=" .. tostring(now), 1, true))

            local fixed_session = make_session()
            local fixed_loop = start(fixed_session, { interval = "5m" })
            notify_log = {}
            assert.is_true(Loop.run_command(fixed_session, "list"))
            local fixed_list
            for _, entry in ipairs(notify_log) do
                if entry.message:find(fixed_loop.id, 1, true) then
                    fixed_list = entry.message
                    break
                end
            end
            assert.is_not_nil(fixed_list)
            assert.is_nil(fixed_list:find("pace=", 1, true))
            assert.is_nil(fixed_list:find("last_delay", 1, true))
            assert.is_truthy(fixed_list:find("every 5m", 1, true))

            notify_log = {}
            assert.is_true(Loop.run_command(fixed_session, "status " .. fixed_loop.id))
            local fixed_status
            for _, entry in ipairs(notify_log) do
                if entry.message:find(fixed_loop.id, 1, true) then
                    fixed_status = entry.message
                    break
                end
            end
            assert.is_not_nil(fixed_status)
            assert.is_nil(fixed_status:find("pace=", 1, true))
            assert.is_nil(fixed_status:find("last_delay", 1, true))
            assert.is_truthy(fixed_status:find("interval=5m", 1, true))
        end)

        it("clears warn dedupe state on _reset", function()
            local session = make_session()
            local loop = start_auto(session, { interval = "5m" })
            respond(session.submissions[1])
            settle(session, { final_text = "missing" })
            assert.are.equal(1, count_notifications("fallback", "warn"))

            Loop._reset()
            Loop._set_clock(function()
                return now
            end)
            install_stubs()
            local session2 = make_session()
            local loop2 = start_auto(session2, { interval = "5m" })
            respond(session2.submissions[1])
            settle(session2, { final_text = "missing" })
            assert.are.equal(1, count_notifications("fallback", "warn"))
            assert.is_not_nil(Loop.status(session2, loop2.id))
        end)
    end)
    describe("fresh context loops (#147)", function()
        local saved_subsessions
        local saved_context
        local saved_keep_rounds
        local saved_persist
        local spawn_calls
        local trim_calls
        local clear_calls
        local interrupt_calls
        local cancel_calls

        local function install_sub_stub(no_cancel_handle)
            spawn_calls = {}
            trim_calls = {}
            clear_calls = {}
            interrupt_calls = {}
            cancel_calls = {}
            local sub = {
                spawn_round = function(session, opts, handlers)
                    local call = { session = session, opts = opts, handlers = handlers }
                    spawn_calls[#spawn_calls + 1] = call
                    local handle = {}
                    if not no_cancel_handle then
                        handle.cancel = function(reason)
                            call.cancel_reasons = call.cancel_reasons or {}
                            call.cancel_reasons[#call.cancel_reasons + 1] = reason
                            cancel_calls[#cancel_calls + 1] = { call = call, reason = reason }
                        end
                    end
                    call.handle = handle
                    return handle
                end,
                trim_rounds = function(session, loop_id, keep)
                    trim_calls[#trim_calls + 1] = { session = session, loop_id = loop_id, keep = keep }
                end,
                clear_rounds = function(session)
                    clear_calls[#clear_calls + 1] = { session = session }
                end,
                interrupt_round = function(session_id, reason)
                    interrupt_calls[#interrupt_calls + 1] = { session_id = session_id, reason = reason }
                end,
            }
            package.loaded["pi.subsessions"] = sub
            return sub
        end

        local function make_fresh_session(notices)
            local session = make_session()
            session.id = "parent-session-1"
            session.session_file = test_root .. "/sessions/parent.jsonl"
            session.chat.add_notice = function(_, text)
                notices[#notices + 1] = text
            end
            return session
        end

        local function start_fresh(session, overrides)
            local opts =
                vim.tbl_extend("force", { prompt = "fresh work", interval = "5m", context = "fresh" }, overrides or {})
            local loop, err = Loop.start(session, opts)
            assert.is_nil(err)
            assert.is_not_nil(loop)
            return loop
        end

        before_each(function()
            saved_subsessions = package.loaded["pi.subsessions"]
            saved_context = Config.options.loop.context
            saved_keep_rounds = Config.options.loop.keep_rounds
            saved_persist = Config.options.loop.persist
            Config.options.loop.context = "reuse"
            Config.options.loop.keep_rounds = 5
            Config.options.loop.persist = false
            install_sub_stub(false)
        end)

        after_each(function()
            Loop._reset()
            Config.options.loop.context = saved_context
            Config.options.loop.keep_rounds = saved_keep_rounds
            Config.options.loop.persist = saved_persist
            package.loaded["pi.subsessions"] = saved_subsessions
        end)

        it("parses context=, rejects duplicate/invalid values and resolves config vs opts", function()
            local parsed = assert(Loop.parse_start_args("5m context=fresh max=2 check"))
            assert.are.equal("fresh", parsed.context)
            assert.are.equal("check", parsed.prompt)
            parsed = assert(Loop.parse_start_args("context=reuse check"))
            assert.are.equal("reuse", parsed.context)
            assert.is_nil(assert(Loop.parse_start_args("5m check")).context)

            local opts, err = Loop.parse_start_args("context=fresh context=reuse check")
            assert.is_nil(opts)
            assert.is_truthy(err:find("duplicate context=", 1, true))

            opts, err = Loop.parse_start_args("5m context=other check")
            assert.is_nil(opts)
            assert.are.equal("context must be fresh or reuse", err)

            Config.options.loop.context = "fresh"
            local reuse_session = make_session()
            local reuse = assert(Loop.start(reuse_session, { prompt = "explicit", interval = "5m", context = "reuse" }))
            assert.are.equal("reuse", reuse.context)
            assert.are.equal(0, #spawn_calls)
            assert.are.equal(1, #reuse_session.submissions)

            Config.options.loop.context = "bogus"
            local fallback_session = make_session()
            local fallback = assert(Loop.start(fallback_session, { prompt = "fallback", interval = "5m" }))
            assert.are.equal("reuse", fallback.context)
            assert.are.equal(0, #spawn_calls)

            local fresh_session = make_session()
            local fresh =
                assert(Loop.start(fresh_session, { prompt = "api fresh", interval = "5m", context = "fresh" }))
            assert.are.equal("fresh", fresh.context)
            assert.are.equal(1, #spawn_calls)
            assert.are.equal(0, #fresh_session.submissions)

            local bad_loop, bad_err = Loop.start(make_session(), { prompt = "x", context = "bogus" })
            assert.is_nil(bad_loop)
            assert.are.equal("context must be fresh or reuse", bad_err)
        end)

        it("spawns a fresh round only when triggered with clean-context prompt metadata", function()
            local notices = {}
            local session = make_fresh_session(notices)
            session.secret_history = "UNIQUE_PARENT_HISTORY"
            session._detached_busy = true
            local loop = start_fresh(session, {
                max_iterations = 3,
                until_marker = "DONE",
                prompt = "do work",
            })
            assert.are.equal(0, #spawn_calls)
            assert.are.equal("waiting", loop.state)
            assert.are.equal("fresh", loop.context)

            session._detached_busy = false
            Loop.on_session_idle(session)
            assert.are.equal(1, #spawn_calls)
            local call = spawn_calls[1]
            assert.are.equal(loop.id, call.opts.loop_id)
            assert.are.equal(1, call.opts.iteration)
            assert.are.equal("loop " .. loop.id .. " #1", call.opts.name)
            local prompt = call.opts.prompt
            assert.is_truthy(prompt:find(loop.id, 1, true))
            assert.is_truthy(prompt:find("1/3", 1, true))
            assert.is_truthy(prompt:find("context=fresh", 1, true))
            assert.is_truthy(prompt:find(test_cwd, 1, true))
            assert.is_truthy(prompt:find("until: DONE", 1, true))
            assert.is_truthy(prompt:find("workspace files", 1, true))
            assert.is_truthy(prompt:find("git", 1, true))
            assert.is_truthy(prompt:find("no parent conversation history", 1, true))
            assert.is_nil(prompt:find("UNIQUE_PARENT_HISTORY", 1, true))
            assert.are.equal("do work", prompt:sub(-#"do work"))
            assert.is_truthy(prompt:find("\n\ndo work", 1, true))

            call.handlers.on_started({ id = "round-child-1", session_file = "/tmp/round-1.jsonl" })
            local snap = assert(Loop.status(session, loop.id))
            assert.are.equal("running", snap.round_status)
            assert.are.equal("round-child-1", snap.round_session_id)
            assert.are.equal("/tmp/round-1.jsonl", snap.round_session_file)
            assert.are.equal(0, #session.submissions)
            local started_notice = notices[#notices]
            assert.is_truthy(started_notice:find("Round #1 started", 1, true))
            assert.is_truthy(started_notice:find("do work", 1, true))
            -- The rendered event no longer exposes the raw child UUID.
            assert.is_falsy(started_notice:find("round-child-1", 1, true))

            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop status " .. loop.id))
            assert.is_truthy(has_notification("context=fresh", "info"))
            assert.is_truthy(has_notification("round_session_id=round-child-1", "info"))
            assert.is_truthy(has_notification("round_session_file=/tmp/round-1.jsonl", "info"))
            assert.is_truthy(has_notification("round_status=running", "info"))
            notify_log = {}
            assert.is_true(Loop.handle_slash(session, "/loop list"))
            assert.is_truthy(has_notification("context=fresh", "info"))
            assert.is_truthy(has_notification("round_status=running", "info"))
        end)

        it("records reuse rounds against the parent session and settles them", function()
            local session = make_session()
            session.id = "parent-reuse"
            session.session_file = "/tmp/parent-reuse.jsonl"
            local loop = assert(Loop.start(session, { prompt = "reuse", interval = "5m" }))
            assert.are.equal("reuse", loop.context)
            assert.are.equal("parent-reuse", loop.round_session_id)
            assert.are.equal("/tmp/parent-reuse.jsonl", loop.round_session_file)
            assert.are.equal("running", loop.round_status)
            assert.are.equal(0, #spawn_calls)
            respond(session.submissions[1])
            settle(session)
            local snap = assert(Loop.status(session, loop.id))
            assert.are.equal("completed", snap.round_status)
            assert.are.equal("waiting", snap.state)
        end)

        it("drives on_settled until/error/aborted outcomes with trim_rounds and notices", function()
            Config.options.loop.keep_rounds = 2

            local until_notices = {}
            local until_session = make_fresh_session(until_notices)
            local until_loop = start_fresh(until_session, { until_marker = "DONE", prompt = "run until" })
            local until_call = spawn_calls[1]
            until_call.handlers.on_started({ id = "round-until", session_file = "/tmp/until.jsonl" })
            until_call.handlers.on_settled({
                session_id = "round-until",
                session_file = "/tmp/until.jsonl",
                aborted = false,
                error = false,
                final_text = "all DONE",
                status = "completed",
            })
            assert.is_nil(Loop.status(until_session, until_loop.id))
            assert.are.equal(1, #trim_calls)
            assert.are.equal(until_loop.id, trim_calls[1].loop_id)
            assert.are.equal(2, trim_calls[1].keep)
            assert.is_truthy(table.concat(until_notices, "\n"):find("finished", 1, true))
            assert.is_truthy(table.concat(until_notices, "\n"):find("all DONE", 1, true))
            assert.is_truthy(until_notices[#until_notices]:find("completion condition met", 1, true))

            local ok_notices = {}
            local ok_session = make_fresh_session(ok_notices)
            local ok_loop = start_fresh(ok_session, { prompt = "keep going" })
            local ok_call = spawn_calls[2]
            ok_call.handlers.on_started({ id = "round-ok", session_file = "/tmp/ok.jsonl" })
            ok_call.handlers.on_settled({
                session_id = "round-ok",
                session_file = "/tmp/ok-2.jsonl",
                aborted = false,
                error = false,
                final_text = "still going",
                status = "completed",
            })
            local ok_snap = assert(Loop.status(ok_session, ok_loop.id))
            assert.are.equal("waiting", ok_snap.state)
            assert.are.equal("completed", ok_snap.round_status)
            assert.are.equal("round-ok", ok_snap.round_session_id)
            assert.are.equal("/tmp/ok-2.jsonl", ok_snap.round_session_file)
            assert.are.equal(2, #trim_calls)
            assert.is_truthy(ok_notices[#ok_notices]:find("finished", 1, true))
            assert.is_truthy(ok_notices[#ok_notices]:find("still going", 1, true))

            local abort_notices = {}
            local abort_session = make_fresh_session(abort_notices)
            local abort_loop = start_fresh(abort_session, { until_marker = "DONE", prompt = "abort me" })
            local abort_call = spawn_calls[3]
            abort_call.handlers.on_started({ id = "round-abort", session_file = "/tmp/abort.jsonl" })
            abort_call.handlers.on_settled({
                session_id = "round-abort",
                aborted = true,
                error = false,
                final_text = "DONE",
                status = "interrupted",
            })
            local abort_snap = assert(Loop.status(abort_session, abort_loop.id))
            assert.are.equal("paused", abort_snap.state)
            assert.are.equal("aborted by user", abort_snap.paused_reason)
            assert.are.equal("aborted", abort_snap.round_status)
            assert.are.equal(0, abort_snap.consecutive_failures)
            assert.are.equal(3, #trim_calls)
            assert.is_truthy(abort_notices[#abort_notices]:find("aborted", 1, true))

            local err_notices = {}
            local err_session = make_fresh_session(err_notices)
            local err_loop = start_fresh(err_session, { prompt = "fail me" })
            local err_call = spawn_calls[4]
            err_call.handlers.on_started({ id = "round-err", session_file = "/tmp/err.jsonl" })
            err_call.handlers.on_settled({
                session_id = "round-err",
                aborted = false,
                error = true,
                error_message = "provider exploded",
                status = "failed",
            })
            local err_snap = assert(Loop.status(err_session, err_loop.id))
            assert.are.equal("waiting", err_snap.state)
            assert.are.equal("failed", err_snap.round_status)
            assert.are.equal(1, err_snap.consecutive_failures)
            assert.are.equal(4, #trim_calls)
            assert.is_truthy(err_notices[#err_notices]:find("failed", 1, true))
            assert.is_truthy(err_notices[#err_notices]:find("provider exploded", 1, true))
        end)

        it("handles fresh on_error for aborted/cancelled and hard failures", function()
            local notices = {}
            local abort_session = make_fresh_session(notices)
            local abort_loop = start_fresh(abort_session, { prompt = "abort error" })
            local abort_call = spawn_calls[1]
            abort_call.handlers.on_started({ id = "round-abort-err", session_file = "/tmp/a.jsonl" })
            abort_call.handlers.on_error("cancelled: aborted by user", {
                id = "round-abort-err",
                session_file = "/tmp/a.jsonl",
            })
            local abort_snap = assert(Loop.status(abort_session, abort_loop.id))
            assert.are.equal("paused", abort_snap.state)
            assert.are.equal("aborted by user", abort_snap.paused_reason)
            assert.are.equal("aborted", abort_snap.round_status)
            assert.are.equal("round-abort-err", abort_snap.round_session_id)
            assert.are.equal(1, #trim_calls)

            local fail_session = make_fresh_session(notices)
            local fail_loop = start_fresh(fail_session, { prompt = "fail error" })
            local fail_call = spawn_calls[2]
            fail_call.handlers.on_error("spawn broke", {
                id = "round-fail-err",
                session_file = "/tmp/f.jsonl",
            })
            local fail_snap = assert(Loop.status(fail_session, fail_loop.id))
            assert.are.equal("paused", fail_snap.state)
            assert.are.equal("spawn broke", fail_snap.paused_reason)
            assert.are.equal("failed", fail_snap.round_status)
            assert.are.equal("round-fail-err", fail_snap.round_session_id)
            assert.are.equal("/tmp/f.jsonl", fail_snap.round_session_file)
            assert.are.equal(1, fail_snap.consecutive_failures)
        end)

        it("ignores the parent settle for an active fresh round but keeps reuse settling", function()
            local notices = {}
            local fresh_session = make_fresh_session(notices)
            local fresh_loop = start_fresh(fresh_session, { until_marker = "DONE", prompt = "parent settle" })
            local call = spawn_calls[1]
            call.handlers.on_started({ id = "round-parent", session_file = "/tmp/p.jsonl" })
            Loop.on_session_settled(fresh_session, { final_text = "DONE", aborted = false, error = false })
            local snap = assert(Loop.status(fresh_session, fresh_loop.id))
            assert.are.equal("running", snap.state)
            assert.are.equal("running", snap.round_status)
            call.handlers.on_settled({
                session_id = "round-parent",
                aborted = false,
                error = false,
                final_text = "DONE",
                status = "completed",
            })
            assert.is_nil(Loop.status(fresh_session, fresh_loop.id))

            local reuse_session = make_session()
            local reuse_loop = assert(Loop.start(reuse_session, {
                prompt = "reuse settle",
                interval = "5m",
                until_marker = "DONE",
            }))
            respond(reuse_session.submissions[1])
            Loop.on_session_settled(reuse_session, { final_text = "DONE", aborted = false, error = false })
            assert.is_nil(Loop.status(reuse_session, reuse_loop.id))
        end)

        it("keeps pause/stop/run_now semantics for fresh rounds and trims on stop", function()
            local notices = {}
            local pause_session = make_fresh_session(notices)
            local pause_loop = start_fresh(pause_session, { prompt = "pause round" })
            local pause_call = spawn_calls[1]
            pause_call.handlers.on_started({ id = "round-pause", session_file = "/tmp/pa.jsonl" })
            assert.is_not_nil(Loop.pause(pause_session, pause_loop.id))
            assert.are.equal(nil, pause_call.cancel_reasons)
            pause_call.handlers.on_settled({ aborted = false, error = false, status = "completed" })
            local paused_snap = assert(Loop.status(pause_session, pause_loop.id))
            assert.are.equal("paused", paused_snap.state)
            assert.are.equal("completed", paused_snap.round_status)

            local stop_session = make_fresh_session(notices)
            local stop_loop = start_fresh(stop_session, { prompt = "stop round" })
            local stop_call = spawn_calls[2]
            stop_call.handlers.on_started({ id = "round-stop", session_file = "/tmp/s.jsonl" })
            assert.is_not_nil(Loop.stop(stop_session, stop_loop.id))
            assert.is_nil(Loop.status(stop_session, stop_loop.id))
            assert.are.equal(nil, stop_call.cancel_reasons)
            assert.are.equal(2, #trim_calls)
            assert.are.equal(stop_loop.id, trim_calls[2].loop_id)
            stop_call.handlers.on_settled({ aborted = false, error = false, status = "completed" })
            assert.are.equal(2, #spawn_calls)

            local run_session = make_fresh_session(notices)
            local run_loop = start_fresh(run_session, { prompt = "run now" })
            local run_call = spawn_calls[3]
            run_call.handlers.on_started({ id = "round-run", session_file = "/tmp/r.jsonl" })
            assert.is_not_nil(Loop.run_now(run_session, run_loop.id))
            assert.are.equal(3, #spawn_calls)
            run_call.handlers.on_settled({ aborted = false, error = false, status = "completed" })
            assert.are.equal(4, #spawn_calls)
            assert.are.equal(2, spawn_calls[4].opts.iteration)
        end)

        it("suspends/discards/resets active fresh rounds via cancel, interrupt fallback and clear_rounds", function()
            local notices = {}
            local suspend_session = make_fresh_session(notices)
            local suspend_loop = start_fresh(suspend_session, { prompt = "suspend round" })
            local suspend_call = spawn_calls[1]
            suspend_call.handlers.on_started({ id = "round-suspend", session_file = "/tmp/su.jsonl" })
            Loop.suspend(suspend_session)
            assert.is_false(Loop.has_state(suspend_session))
            assert.are.equal(1, #cancel_calls)
            assert.are.equal(suspend_call, cancel_calls[1].call)
            assert.is_true(cancel_calls[1].reason ~= nil)
            assert.is_not_nil(suspend_loop.id)

            install_sub_stub(true)
            local fallback_session = make_fresh_session(notices)
            local fallback_loop = start_fresh(fallback_session, { prompt = "fallback interrupt" })
            local fallback_call = spawn_calls[1]
            fallback_call.handlers.on_started({ id = "round-fallback", session_file = "/tmp/fb.jsonl" })
            Loop.suspend(fallback_session)
            assert.are.equal(1, #interrupt_calls)
            assert.are.equal("round-fallback", interrupt_calls[1].session_id)
            assert.is_true(interrupt_calls[1].reason ~= nil)
            assert.is_not_nil(fallback_loop.id)

            install_sub_stub(false)
            local discard_session = make_fresh_session(notices)
            local discard_loop = start_fresh(discard_session, { prompt = "discard round" })
            local discard_call = spawn_calls[1]
            discard_call.handlers.on_started({ id = "round-discard", session_file = "/tmp/d.jsonl" })
            Loop.discard(discard_session)
            assert.is_false(Loop.has_state(discard_session))
            assert.are.equal(1, #cancel_calls)
            assert.are.equal(1, #clear_calls)
            assert.are.equal(discard_session, clear_calls[1].session)
            assert.is_not_nil(discard_loop.id)

            local reset_session = make_fresh_session(notices)
            start_fresh(reset_session, { prompt = "reset round" })
            local reset_call = spawn_calls[1]
            reset_call.handlers.on_started({ id = "round-reset", session_file = "/tmp/re.jsonl" })
            Loop._reset()
            assert.are.equal(2, #cancel_calls)
            Loop._set_clock(function()
                return now
            end)
        end)

        it("validates keep_rounds config when trimming fresh rounds", function()
            local cases = { { value = 0, expected = 0 }, { value = -1, expected = 5 }, { value = 2.5, expected = 5 } }
            for index, case in ipairs(cases) do
                Config.options.loop.keep_rounds = case.value
                local session = make_session()
                local loop = start_fresh(session, { prompt = "trim " .. index })
                spawn_calls[#spawn_calls].handlers.on_started({
                    id = "round-trim-" .. index,
                    session_file = "/tmp/trim-" .. index .. ".jsonl",
                })
                assert.is_not_nil(Loop.stop(session, loop.id))
                assert.are.equal(case.expected, trim_calls[#trim_calls].keep)
            end
        end)

        -- The parent of a fresh-context loop never completes a turn, so the
        -- bundled title extension can only name it from the loop prompt, sent
        -- as a private `prompt` RPC the extension consumes (`handled`).
        describe("parent title trigger", function()
            local TRIGGER_PREFIX = "__pi2_internal_loop_title__ "
            local saved_title

            before_each(function()
                saved_title = vim.deepcopy(Config.options.title)
            end)

            after_each(function()
                Config.options.title = saved_title
            end)

            local function title_prompts(session)
                local out = {}
                for _, cmd in ipairs(session.rpc_sent) do
                    if cmd.type == "prompt" and type(cmd.message) == "string" then
                        out[#out + 1] = cmd.message
                    end
                end
                return out
            end

            it("requests one title from the resolved loop prompt when a fresh loop starts", function()
                local notices = {}
                local session = make_fresh_session(notices)
                start_fresh(session, { prompt = "port the migration" })
                local sent = title_prompts(session)
                assert.are.equal(1, #sent)
                assert.are.equal(TRIGGER_PREFIX .. "port the migration", sent[1])
                -- Nothing else is sent: no prompt reaches the parent chat.
                assert.are.equal(1, #session.rpc_sent)
                assert.are.equal(0, #session.submissions)
            end)

            it("resolves the project default prompt before requesting a title", function()
                write_file(test_cwd .. "/.pi/loop.md", "ship the release")
                local notices = {}
                local session = make_fresh_session(notices)
                local loop = assert(Loop.start(session, { interval = "5m", context = "fresh" }))
                assert.are.equal("ship the release", loop.prompt)
                assert.are.equal("project", loop.prompt_source)
                local sent = title_prompts(session)
                assert.are.equal(1, #sent)
                assert.are.equal(TRIGGER_PREFIX .. "ship the release", sent[1])
            end)

            it("does not request a title for a reuse loop", function()
                local session = make_session()
                assert(Loop.start(session, { prompt = "reuse work", interval = "5m", context = "reuse" }))
                assert.are.equal(0, #title_prompts(session))
                assert.are.equal(0, #session.rpc_sent)
                assert.are.equal(1, #session.submissions)
            end)

            it("still sends the title trigger when AI titles are disabled (deterministic fallback)", function()
                Config.options.title.enabled = false
                local notices = {}
                local session = make_fresh_session(notices)
                start_fresh(session, { prompt = "silent loop" })
                local sent = title_prompts(session)
                assert.are.equal(1, #sent)
                assert.are.equal(TRIGGER_PREFIX .. "silent loop", sent[1])
                assert.are.equal(1, #spawn_calls)
            end)

            it("defers the title trigger until a busy parent session is idle", function()
                local notices = {}
                local session = make_fresh_session(notices)
                session._detached_busy = true
                start_fresh(session, { prompt = "busy loop" })
                assert.are.equal(0, #title_prompts(session))
                session._detached_busy = false
                Loop.on_session_settled(session, {})
                assert.is_true(vim.wait(1000, function()
                    return #title_prompts(session) == 1
                end, 5))
                assert.are.equal(TRIGGER_PREFIX .. "busy loop", title_prompts(session)[1])
            end)

            it("is harmless without a live rpc and never notifies", function()
                local notices = {}
                local session = make_fresh_session(notices)
                session.rpc_running = false
                local loop = start_fresh(session, { prompt = "offline loop" })
                assert.is_not_nil(loop.id)
                assert.are.equal(0, #session.rpc_sent)
                assert.are.equal(0, count_notifications("title", "error"))
                assert.are.equal(0, count_notifications("title", "warn"))
            end)

            it("tolerates a session.rpc without send", function()
                local notices = {}
                local session = make_fresh_session(notices)
                session.rpc = {
                    is_running = function()
                        return true
                    end,
                }
                local loop = start_fresh(session, { prompt = "no sender" })
                assert.is_not_nil(loop.id)
                assert.are.equal(1, #spawn_calls)
            end)

            it("requests one title when fresh loops are restored from persistence", function()
                Loop._set_wall_clock(function()
                    return WALL0
                end)
                local notices = {}
                local session = make_fresh_session(notices)
                local record = {
                    version = 1,
                    loops = {
                        ["abc00001"] = {
                            id = "abc00001",
                            prompt = "restored fresh prompt",
                            prompt_source = "literal",
                            context = "fresh",
                            interval_ms = 300000,
                            created_at = WALL0 - 10000,
                            expires_at = WALL0 + DAY_MS,
                            iterations = 0,
                            state = "waiting",
                            next_due_at = WALL0 + 60000,
                        },
                        ["abc00002"] = {
                            id = "abc00002",
                            prompt = "restored reuse prompt",
                            prompt_source = "literal",
                            context = "reuse",
                            interval_ms = 300000,
                            created_at = WALL0 - 10000,
                            expires_at = WALL0 + DAY_MS,
                            iterations = 0,
                            state = "waiting",
                            next_due_at = WALL0 + 120000,
                        },
                    },
                }
                local restored, dropped, err = Loop.restore(session, record, nil)
                assert.is_nil(err)
                assert.are.equal(2, restored)
                assert.are.equal(0, dropped)
                assert.are.equal(0, #title_prompts(session), "restore must not send synchronously")
                assert.is_true(vim.wait(1000, function()
                    return #title_prompts(session) == 1
                end, 5))
                -- ONE request for the whole record, from the fresh loop only.
                assert.are.equal(TRIGGER_PREFIX .. "restored fresh prompt", title_prompts(session)[1])
            end)
        end)
    end)
end)
