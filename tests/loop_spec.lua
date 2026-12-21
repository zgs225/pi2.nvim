-- Unit tests for pi.loop — timed session loops (core state machine/parser/scheduler).
-- Pure Lua with fake sessions and an injected clock; no RPC, no filesystem, no user data.

local Loop = require("pi.loop")

local DAY_MS = 86400000
local MIN_MS = 60000
local now = 1000000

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
    }
    session.rpc = {
        is_running = function()
            return session.rpc_running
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

describe("pi.loop", function()
    before_each(function()
        now = 1000000
        Loop._reset()
        Loop._set_clock(function()
            return now
        end)
        install_stubs()
    end)

    after_each(function()
        Loop._reset()
        Loop._set_clock(nil)
        restore_stubs()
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
                "",
                "   ",
                "5m",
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
            local prefixed = assert(Loop.status(session, a.id:sub(1, 2)))
            assert.are.equal(a.id, prefixed.id)
            local missing, missing_err = Loop.status(session, "deadbeef")
            assert.is_nil(missing)
            assert.is_truthy(missing_err)
            assert.are.equal(b.id, Loop.list(session)[2].id)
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
            assert.is_true(Loop.handle_slash(session, "/loop stop " .. loop.id))
            assert.are.equal(0, #Loop.list(session))
            assert.is_false(Loop.handle_slash(session, "/notloop"))
            assert.is_true(Loop.handle_slash(session, "/loop"))
            assert.is_true(Loop.handle_slash(session, "/loop max=0 check"))
        end)

        it("routes :PiLoop arguments and reports unknown subcommands", function()
            local session = make_session()
            assert.is_true(Loop.run_command(session, "start 5m max=2 check"))
            assert.are.equal(1, #Loop.list(session))
            assert.is_true(Loop.run_command(session, "list"))
            assert.is_true(Loop.run_command(session, "status"))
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
            local list_prompt = list_msg:match(" every 5m (.*)$")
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
end)
