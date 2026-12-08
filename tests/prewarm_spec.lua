-- Backend prewarming (`lua/pi/prewarm.lua`):
--   * `setup()` is idempotent, honours `startup.prewarm` / `prewarm_delay_ms`,
--     never spawns on the setup path and never throws,
--   * `take()` adopts the warm `pi.Rpc` once, and only for a plain process
--     shape (no subagent, tools, extra_args or worktree) in the same cwd,
--   * a cwd mismatch stops the warm process, a dead one is dropped,
--   * an unadopted process is stopped by `UNUSED_TTL_MS` and at `VimLeavePre`;
--     an adopted one is never touched again.
--
-- Hermetic: no pi process. `vim.fn.jobstart` hands back a fake handle, so the
-- real `Rpc:start` runs (env files, logging) while nothing is spawned, and
-- `vim.defer_fn` is captured so the VimEnter delay and the two-minute TTL fire
-- on demand instead of after two minutes.
--
-- HYGIENE (this file once cost a sibling agent a 300 s runner kill): no test may
-- wait on the clock, and every timer/autocmd the module arms must be closed by
-- `_reset()`. The failure is not a slow test but a HUNG child — the plenary
-- child only exits through `0cq`, so an error raised OUTSIDE a protected
-- `describe`/`it` body (a `before_each` registered at file scope, for instance)
-- leaves headless nvim reading stdin until the runner kills it. The `hygiene`
-- block at the bottom of this file therefore asserts the wall clock and that no
-- libuv timer survives `_reset()`.

local Config = require("pi.config")
local Prewarm = require("pi.prewarm")

--- Wall clock from file load, so the `hygiene` block can bound the whole spec.
local spec_started = vim.uv.hrtime()

local real = {
    jobstart = vim.fn.jobstart,
    jobstop = vim.fn.jobstop,
    defer_fn = vim.defer_fn,
    notify = vim.notify,
}

---@class SpecFakeJob
---@field cmd string[]
---@field opts table
---@field stopped boolean

---@class SpecDeferred
---@field fn fun()
---@field ms integer
---@field timer table

---@type table<integer, SpecFakeJob>
local jobs = {}

---@type integer
local job_count = 0

---@type SpecDeferred[]
local deferred = {}

local function fake_timer()
    local timer = { stopped = false, closed = false }
    timer.stop = function()
        timer.stopped = true
    end
    timer.close = function()
        timer.closed = true
    end
    timer.is_closing = function()
        return timer.closed
    end
    return timer
end

--- Run the captured `vim.defer_fn` callbacks (arrival order). Callbacks whose
--- handle was stopped/closed never run, like the real timer.
---@param ms? integer only callbacks with this delay (default: all)
local function run_deferred(ms)
    local pending = deferred
    deferred = {}
    for _, item in ipairs(pending) do
        if item.timer.closed or item.timer.stopped then
            -- Real `vim.defer_fn` never fires a closed timer.
        elseif ms == nil or item.ms == ms then
            item.fn()
        else
            deferred[#deferred + 1] = item
        end
    end
end

--- Setup and spawn deterministically. `setup()` arms the delayed spawn itself
--- when it runs after startup, and installs the one-shot VimEnter hook when it
--- runs before it (which is the case under `-c`, where the plenary child runs
--- the spec); firing the hook is a no-op when nothing is installed.
local function arm()
    Prewarm.setup()
    pcall(vim.api.nvim_exec_autocmds, "VimEnter", { group = "pi-prewarm" })
end

--- Active libuv timers in this process. A module-owned timer left armed here is
--- exactly what keeps a plenary child alive after the last `it`.
---@return integer
local function active_timers()
    local count = 0
    vim.uv.walk(function(handle)
        if handle:get_type() == "timer" and handle:is_active() then
            count = count + 1
        end
    end)
    return count
end

--- The `UNUSED_TTL_MS` callback captured for the current warm process.
---@return SpecDeferred?
local function ttl_timer()
    for _, item in ipairs(deferred) do
        if item.ms == Prewarm.UNUSED_TTL_MS then
            return item
        end
    end
    return nil
end

describe("prewarm", function()
    before_each(function()
        jobs = {}
        job_count = 0
        deferred = {}
        vim.fn.jobstart = function(cmd, opts)
            job_count = job_count + 1
            jobs[job_count] = { cmd = cmd, opts = opts, stopped = false }
            return job_count
        end
        vim.fn.jobstop = function(id)
            local job = jobs[id]
            if job then
                job.stopped = true
            end
        end
        vim.defer_fn = function(fn, ms)
            local timer = fake_timer()
            deferred[#deferred + 1] = { fn = fn, ms = ms, timer = timer }
            return timer
        end
        vim.notify = function() end
        -- `_reset()` first: it stops the previous spec's warm processes while the
        -- fake jobstop is already installed.
        Config.setup({})
        Prewarm._reset()
    end)

    after_each(function()
        Prewarm._reset()
        Config.setup({})
        vim.fn.jobstart = real.jobstart
        vim.fn.jobstop = real.jobstop
        vim.defer_fn = real.defer_fn
        vim.notify = real.notify
    end)

    describe("setup", function()
        it("spawns one warm backend for the current tab, off the setup path", function()
            arm()
            assert.equals(0, job_count, "setup() itself must not spawn")
            assert.equals(1, #deferred)
            assert.equals(0, deferred[1].ms, "the default delay is 0")

            run_deferred()
            assert.equals(1, job_count)
            assert.equals(vim.fn.getcwd(), jobs[1].opts.cwd)
            assert.is_not_nil(Prewarm.take(vim.api.nvim_get_current_tabpage()))
        end)

        it("is idempotent", function()
            arm()
            arm()
            run_deferred()
            assert.equals(1, job_count)

            -- A re-setup after the spawn must not arm a second one: the warm
            -- entry already exists.
            local timers = #deferred
            arm()
            assert.equals(timers, #deferred, "no second spawn timer")
            assert.equals(1, job_count)
        end)

        it("honours prewarm_delay_ms", function()
            Config.setup({ startup = { prewarm_delay_ms = 2500 } })
            arm()
            assert.equals(2500, deferred[1].ms)
        end)

        it("never spawns when prewarm is off", function()
            Config.setup({ startup = { prewarm = "off" } })
            Prewarm.setup()
            assert.equals(0, #deferred, "off must not even arm a timer")
            pcall(vim.api.nvim_exec_autocmds, "VimEnter", { group = "pi-prewarm" })
            run_deferred()

            assert.equals(0, job_count)
            assert.is_nil(Prewarm.take(vim.api.nvim_get_current_tabpage()))
        end)

        it("keeps the old behaviour (nothing warm) for on_first_open", function()
            Config.setup({ startup = { prewarm = "on_first_open" } })
            Prewarm.setup()
            assert.equals(0, #deferred)
            run_deferred()

            assert.equals(0, job_count)
            assert.is_nil(Prewarm.take(vim.api.nvim_get_current_tabpage()), "take stays a no-op")
        end)

        it("falls back to the default policy for an unknown value", function()
            Config.setup({ startup = { prewarm = "whenever" } })
            arm()
            run_deferred()
            assert.equals(1, job_count)
        end)

        it("stops an earlier warm process when a live re-setup turns it off", function()
            Prewarm._spawn()
            local rpc = Prewarm._spawn()
            assert.is_not_nil(rpc)
            assert.equals(1, job_count)

            Config.setup({ startup = { prewarm = "off" } })
            Prewarm.setup()

            assert.is_false(rpc:is_running())
            assert.is_true(jobs[1].stopped)
        end)

        it("does not throw when the backend cannot start", function()
            vim.fn.jobstart = function()
                return -1
            end
            arm()
            run_deferred()

            assert.is_nil(Prewarm.take(vim.api.nvim_get_current_tabpage()))
        end)
    end)

    describe("spawn", function()
        it("reuses the warm process instead of spawning a second one", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local first = Prewarm._spawn(tab)
            local second = Prewarm._spawn(tab)
            assert.is_not_nil(first)
            assert.is_true(first == second)
            assert.equals(1, job_count)

            -- `Rpc:start`'s own early return is the second line of defence: an
            -- adopted rpc is never restarted by a later start() call.
            assert.is_true(first:start())
            assert.equals(1, job_count)
        end)

        it("does not spawn for a tab that already owns a session", function()
            -- The lazy-loaded case: pi.setup() runs inside the first
            -- <leader>ap, so the arm lands in the same keypress that created
            -- the session. A warm child there could never be adopted.
            local Sessions = require("pi.sessions.manager")
            local real_get = Sessions.get
            Sessions.get = function()
                return { attached_tab = vim.api.nvim_get_current_tabpage() }
            end
            local ok, rpc = pcall(Prewarm._spawn)
            Sessions.get = real_get

            assert.is_true(ok)
            assert.is_nil(rpc)
            assert.equals(0, job_count, "the tab's own session already has a process")
        end)

        it("still spawns for a tab without a session (a fresh tab)", function()
            local Sessions = require("pi.sessions.manager")
            local real_get = Sessions.get
            Sessions.get = function()
                return nil
            end
            local rpc = Prewarm._spawn()
            Sessions.get = real_get

            assert.is_not_nil(rpc)
            assert.equals(1, job_count)
        end)
    end)

    describe("take", function()
        it("rejects a process shape the prewarm cannot serve, without consuming it", function()
            local tab = vim.api.nvim_get_current_tabpage()
            assert.is_not_nil(Prewarm._spawn(tab))

            assert.is_nil(Prewarm.take(tab, { subagent = true }))
            assert.is_nil(Prewarm.take(tab, { tools = { "read" } }))
            assert.is_nil(Prewarm.take(tab, { extra_args = { "--fork", "/tmp/s.jsonl" } }))
            assert.is_nil(Prewarm.take(tab, { worktree_path = "/tmp/wt" }))

            -- Nothing above consumed the entry (and nothing was stopped).
            assert.is_false(jobs[1].stopped)
            assert.is_not_nil(Prewarm.take(tab, { tools = {}, extra_args = {} }), "empty lists count as unset")
        end)

        it("returns the same rpc once and only once", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local spawned = Prewarm._spawn(tab)
            assert.is_not_nil(spawned)

            local adopted = Prewarm.take(tab)
            assert.is_not_nil(adopted)
            assert.is_true(adopted == spawned, "the warm process itself must be adopted")

            assert.is_nil(Prewarm.take(tab), "a second take must not hand out the same process")
            assert.is_true(adopted:is_running(), "adoption must not stop the process")
            assert.is_false(jobs[1].stopped)
        end)

        it("rejects and stops on a cwd mismatch", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local rpc = Prewarm._spawn(tab)
            assert.is_not_nil(rpc)
            local job_id = rpc._job_id
            assert.is_not_nil(job_id)

            assert.is_nil(Prewarm.take(tab, { cwd = vim.fn.tempname() }))

            assert.is_false(rpc:is_running())
            assert.is_true(jobs[job_id].stopped)
            assert.is_nil(Prewarm.take(tab), "the stopped entry is not left behind")
        end)

        it("accepts the cwd it was spawned in, however it is spelled", function()
            local tab = vim.api.nvim_get_current_tabpage()
            assert.is_not_nil(Prewarm._spawn(tab))
            local spelled = vim.fn.getcwd() .. "/"
            assert.is_not_nil(Prewarm.take(tab, { cwd = spelled }))
        end)

        it("drops a dead warm process", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local rpc = Prewarm._spawn(tab)
            assert.is_not_nil(rpc)
            rpc:stop()

            assert.is_nil(Prewarm.take(tab))
            assert.is_nil(Prewarm.take(tab), "the dead entry was dropped, not retried")
        end)

        it("is a no-op without a warm process", function()
            assert.is_nil(Prewarm.take(vim.api.nvim_get_current_tabpage()))
            assert.is_nil(Prewarm.take(0))
        end)
    end)

    describe("lifecycle", function()
        it("stops an unadopted process after UNUSED_TTL_MS", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local rpc = Prewarm._spawn(tab)
            assert.is_not_nil(rpc)
            local ttl = ttl_timer()
            assert.is_not_nil(ttl)
            assert.equals(120000, ttl.ms)

            run_deferred(Prewarm.UNUSED_TTL_MS)

            assert.is_false(rpc:is_running())
            assert.is_true(jobs[1].stopped)
            assert.is_nil(Prewarm.take(tab))
        end)

        it("never stops an adopted process on the TTL path", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local rpc = Prewarm._spawn(tab)
            local ttl = ttl_timer()
            assert.is_not_nil(ttl)
            assert.is_not_nil(Prewarm.take(tab))

            assert.is_true(ttl.timer.closed, "adoption closes the TTL timer")
            run_deferred(Prewarm.UNUSED_TTL_MS)
            assert.is_true(rpc:is_running())
            assert.is_false(jobs[1].stopped)
        end)

        it("stops unadopted processes at VimLeavePre and leaves an adopted one alone", function()
            Prewarm.setup() -- installs the VimLeavePre hook
            local first_tab = vim.api.nvim_get_current_tabpage()
            local adopted = Prewarm._spawn(first_tab)
            assert.is_not_nil(adopted)

            vim.cmd("tabnew")
            local second_tab = vim.api.nvim_get_current_tabpage()
            local leftover = Prewarm._spawn(second_tab)
            assert.is_not_nil(leftover)
            local leftover_job = leftover._job_id
            assert.is_not_nil(leftover_job)

            assert.is_not_nil(Prewarm.take(first_tab))

            vim.api.nvim_exec_autocmds("VimLeavePre", { group = "pi-prewarm" })

            assert.is_true(adopted:is_running(), "an adopted rpc belongs to its session")
            assert.is_false(leftover:is_running())
            assert.is_true(jobs[leftover_job].stopped)

            vim.cmd("tabclose")
        end)
    end)

    describe("hygiene", function()
        it("closes the pending spawn timer on _reset()", function()
            -- Real `vim.defer_fn` on purpose: the captured fake cannot leak, so
            -- only the real path proves `_reset()` closes what it owns.
            vim.defer_fn = real.defer_fn
            local baseline = active_timers()

            Config.setup({ startup = { prewarm_delay_ms = 60000 } })
            arm()
            local armed = active_timers()
            assert.is_true(armed > baseline, "the pending spawn timer must really be armed")

            Prewarm._reset()
            local after = active_timers()
            print(("hygiene: spawn timer baseline=%d armed=%d after_reset=%d"):format(baseline, armed, after))
            assert.is_true(after <= baseline, "_reset() must close the pending spawn timer")
        end)

        it("closes the UNUSED_TTL_MS timer on _reset()", function()
            vim.defer_fn = real.defer_fn
            local baseline = active_timers()

            assert.is_not_nil(Prewarm._spawn())
            local armed = active_timers()
            assert.is_true(armed > baseline, "the TTL timer must really be armed")

            Prewarm._reset()
            local after = active_timers()
            print(("hygiene: ttl timer baseline=%d armed=%d after_reset=%d"):format(baseline, armed, after))
            assert.is_true(after <= baseline, "_reset() must close the TTL timer")
            assert.is_true(jobs[1].stopped, "_reset() must stop the unadopted warm process")
            assert.is_nil(Prewarm.take(vim.api.nvim_get_current_tabpage()), "_reset() must forget the entry")
        end)

        it("finishes in well under the plenary child budget", function()
            local elapsed_ms = (vim.uv.hrtime() - spec_started) / 1e6
            print(("hygiene: prewarm_spec wall clock %.0f ms"):format(elapsed_ms))
            -- Pure Lua against stubs: anything near this means the spec waits on
            -- the clock (a real timer, a real `pi`, a `vim.wait`). The bound is
            -- 800x the measured runtime, so a loaded CI box cannot flake it.
            assert.is_true(
                elapsed_ms < 10000,
                ("the spec must not wait on wall-clock time (%.0f ms)"):format(elapsed_ms)
            )
        end)
    end)
end)
