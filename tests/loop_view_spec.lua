-- Unit tests for pi.loop_view — the pure read-only loop projection.
-- No filesystem, no config, no `pi.loop`/`pi.loop_store` require: every case
-- drives plain tables only.

local V = require("pi.loop_view")

local uv = vim.uv or vim.loop

describe("pi.loop_view", function()
    it("builds a view without any I/O and never requires the loop core", function()
        local touched = {}
        local names = { "fs_open", "fs_read", "fs_write", "fs_stat", "fs_fstat", "fs_scandir", "fs_opendir" }
        local saved = {}
        for _, name in ipairs(names) do
            if type(uv[name]) == "function" then
                saved[name] = uv[name]
                uv[name] = function()
                    touched[#touched + 1] = name
                    error("I/O in projection: " .. name)
                end
            end
        end
        local ok, view = pcall(V.build, {
            live = true,
            loop = { id = "abcdabcd", state = "waiting", title = "T", prompt = "P", iterations = 1 },
            rounds = { { loop_id = "abcdabcd", iteration = 1, status = "completed", settled_at = 2000 } },
            events = {},
        }, { now = 5000 })
        for name, fn in pairs(saved) do
            uv[name] = fn
        end
        assert.is_true(ok)
        assert.are.equal(0, #touched)
        assert.are.equal("abcdabcd", view.loop_id)
    end)

    it("keeps phase, round outcome and close reason orthogonal", function()
        local view = V.build({
            live = false,
            meta = {
                id = "l1",
                title = "Task",
                prompt = "do the thing",
                context = "fresh",
                pace = "fixed",
                interval_ms = 600000,
                max_iterations = 3,
                close_reason = "max_iterations",
                closed_at = 9000,
                state = "closed",
                created_at = 1000,
            },
            rounds = {
                { loop_id = "l1", iteration = 2, status = "completed", ended_at = 8000, started_at = 7000 },
                { loop_id = "l1", iteration = 1, status = "failed", error = "boom" },
            },
            events = {
                { id = "e1", at = 100, kind = "started", severity = "info", message = "started" },
                { id = "e2", at = 200, kind = "finished", severity = "ok", message = "done" },
            },
            truncated = { bytes = false, rounds = true, events = false, rounds_dropped = 4, events_dropped = 0 },
            now = 20000,
        })
        assert.are.equal("closed", view.phase)
        assert.are.equal("closed", view.phase_label)
        assert.is_true(view.closed)
        assert.is_false(view.is_active)
        assert.are.equal("max_iterations", view.close_reason)
        assert.are.equal("max iterations", view.close_reason_label)
        assert.are.equal(9000, view.closed_at)
        assert.are.equal(2, view.latest_round.iteration)
        assert.are.equal("completed", view.latest_round.status)
        assert.are.equal("failed", view.rounds[2].status)
        assert.are.equal("boom", view.rounds[2].error)
        assert.is_nil(view.current_round)
        assert.are.equal("Task", view.title)
        assert.are.equal("do the thing", view.prompt)
        assert.are.equal(600000, view.interval_ms)
        assert.are.equal(3, view.max_iterations)
        assert.are.equal(8000, view.elapsed_ms)
        assert.are.equal("e2", view.latest_event.id)
        assert.is_true(view.truncated)
        assert.are.equal(4, view.counts.rounds_dropped)
        assert.are.equal(2, view.counts.rounds)
        assert.are.equal(2, view.counts.events)
    end)

    it("never reports a ledger round as running without a live snapshot", function()
        local view = V.build({
            live = false,
            meta = { id = "l2", title = "Ghost", created_at = 500 },
            rounds = {
                {
                    loop_id = "l2",
                    iteration = 1,
                    status = "running",
                    started_at = 600,
                    round_session_file = "/tmp/a.jsonl",
                },
            },
        }, { now = 1000 })
        assert.are.not_equal("running", view.phase)
        assert.is_false(view.is_active)
        assert.is_nil(view.current_round)
        assert.are.equal("interrupted", view.latest_round.status)
        assert.is_true(view.latest_round.stale)
        assert.is_false(view.latest_round.settled)
        assert.is_true(view.latest_round.can_open)
    end)

    it("reports a live running round as running and synthesizes one from the snapshot", function()
        local loop = {
            id = "l3",
            title = "Live",
            prompt = "work",
            state = "running",
            iterations = 2,
            max_iterations = 5,
            last_started_at = 1000,
            round_status = "running",
            round_session_id = "sid-2",
            round_session_file = "/tmp/round2.jsonl",
            workspace = "/work",
        }
        local view = V.build({
            live = true,
            loop = loop,
            meta = { id = "l3", created_at = 400 },
            rounds = {
                { loop_id = "l3", iteration = 2, status = "running", started_at = 900, workload = 1 },
                {
                    loop_id = "l3",
                    iteration = 1,
                    status = "completed",
                    started_at = 100,
                    settled_at = 200,
                    duration_ms = 100,
                },
            },
            now = 1500,
        }, { now = 1500 })
        assert.are.equal("running", view.phase)
        assert.is_true(view.is_active)
        assert.is_false(view.closed)
        assert.are.equal("running", view.latest_round.status)
        assert.are.equal(view.latest_round, view.current_round)
        assert.is_false(view.latest_round.stale)
        assert.are.equal("completed", view.rounds[2].status)
        assert.are.equal(1400, view.elapsed_ms)

        local synthetic = V.build({
            live = true,
            loop = {
                id = "l4",
                title = "S",
                state = "running",
                iterations = 1,
                round_status = "running",
                round_session_id = "sid-9",
                round_session_file = "/tmp/r9.jsonl",
                last_started_at = 700,
            },
            rounds = {},
            now = 900,
        }, { now = 900 })
        assert.is_true(synthetic.is_active)
        assert.are.not_nil(synthetic.current_round)
        assert.is_true(synthetic.current_round.synthetic)
        assert.are.equal("running", synthetic.current_round.status)
        assert.are.equal("sid-9", synthetic.current_round.session_id)
        assert.is_true(synthetic.current_round.can_open)
    end)

    it("projects round descriptors with duration, scope fields and can_open", function()
        local view = V.build({
            live = false,
            meta = { id = "l5", title = "Rounds", created_at = 100 },
            rounds = {
                {
                    loop_id = "l5",
                    iteration = 1,
                    status = "completed",
                    started_at = 1000,
                    settled_at = 4600,
                    duration_ms = 3600,
                    headline = "Did it",
                    excerpt = "Did it well",
                    session_id = "sid-1",
                    session_file = "/tmp/s1.jsonl",
                    workspace = "/repo",
                    model = "provider/model",
                    thinking_level = "high",
                    usage = { input = 10, output = 20 },
                },
                { loop_id = "l5", iteration = 2, status = "aborted", error = "cancelled" },
            },
        })
        local round = view.rounds[1]
        assert.are.equal(1, round.index)
        assert.are.equal(1, round.iteration)
        assert.are.equal("completed", round.status)
        assert.are.equal("finished", round.status_label)
        assert.are.equal("3s", round.duration)
        assert.are.equal(3600, round.duration_ms)
        assert.are.equal(4600, round.ended_at)
        assert.are.equal("Did it", round.headline)
        assert.are.equal("Did it well", round.excerpt)
        assert.are.equal("sid-1", round.session_id)
        assert.are.equal("/tmp/s1.jsonl", round.session_file)
        assert.is_true(round.can_open)
        assert.are.equal("/repo", round.workspace)
        assert.are.equal("provider/model", round.model)
        assert.are.equal("high", round.thinking_level)
        assert.are.same({ input = 10, output = 20 }, round.usage)
        assert.is_true(round.settled)

        local aborted = view.rounds[2]
        assert.are.equal(2, aborted.index)
        assert.are.equal(2, aborted.iteration)
        assert.are.equal("aborted", aborted.status)
        assert.is_false(aborted.can_open)
        assert.are.equal("cancelled", aborted.error)
    end)

    it("derives a title from the prompt and normalizes close reasons", function()
        local view = V.build({
            live = false,
            meta = { id = "l6", prompt = "/loop 10m review the diff\nmore", close_reason = "until_met" },
        })
        assert.are.equal("review the diff", view.title)
        assert.are.equal("until met", view.close_reason_label)
        assert.are.equal("until_met", V.close_reason("until"))
        assert.are.equal("max_iterations", V.close_reason("max"))
        assert.are.equal("expired", V.close_reason("expired"))
        assert.are.equal("stopped", V.close_reason("stopped"))
        assert.are.equal("unknown", V.close_reason(nil))
        assert.are.equal("unknown", V.phase({ live = false }))
    end)

    it("merges live snapshots and history-only loops in display order", function()
        local live = {
            { id = "b", title = "Waiting", state = "waiting", next_due_at = 500, iterations = 0 },
            { id = "a", title = "Running", state = "running", iterations = 1, round_status = "running" },
            { id = "c", title = "Paused", state = "paused", paused_reason = "paused by user", iterations = 1 },
        }
        local history = {
            loops = {
                a = { id = "a", title = "Running", created_at = 10 },
                b = { id = "b", title = "Waiting", created_at = 10 },
                c = { id = "c", title = "Paused", created_at = 10 },
                old = { id = "old", title = "Old", created_at = 10, closed_at = 100, close_reason = "expired" },
                older = { id = "older", title = "Older", created_at = 10, closed_at = 50, close_reason = "stopped" },
            },
            rounds = {},
            events = {},
            truncated = { bytes = true, rounds = false, events = false, rounds_dropped = 0, events_dropped = 0 },
        }
        local views = V.views(live, history, { now = 1000 })
        local order = {}
        for _, view in ipairs(views) do
            order[#order + 1] = view.loop_id
        end
        assert.are.same({ "a", "b", "c", "old", "older" }, order)
        assert.are.equal("running", views[1].phase)
        assert.is_true(views[1].is_active)
        assert.are.equal("waiting", views[2].phase)
        assert.are.equal("paused", views[3].phase)
        assert.are.equal("closed", views[4].phase)
        assert.are.equal("expired", views[4].close_reason)
        assert.are.equal("stopped", views[5].close_reason)
        assert.is_true(views[4].truncated)
    end)

    it("computes running elapsed and waiting countdown in their own clock domains", function()
        local wall = 1700000000000
        local mono = 5000000

        local running = V.build({
            live = true,
            loop = {
                id = "r",
                state = "running",
                iterations = 2,
                max_iterations = 5,
                round_status = "running",
                last_started_at = mono - 192000,
            },
            rounds = {
                { loop_id = "r", iteration = 2, status = "running", started_at = wall - 192000 },
            },
        }, { now = wall, wall_now = wall, mono_now = mono })
        assert.are.equal(192000, running.active_elapsed_ms, "wall-clock round start vs wall now")
        assert.is_nil(running.next_due_in_ms)

        local waiting = V.build({
            live = true,
            loop = {
                id = "w",
                state = "waiting",
                iterations = 1,
                max_iterations = 3,
                next_due_at = mono + 150000,
            },
            rounds = {},
        }, { now = wall, wall_now = wall, mono_now = mono })
        assert.are.equal(150000, waiting.next_due_in_ms, "monotonic due vs monotonic now")

        -- A cron-style wall schedule uses the wall clock instead.
        local cron = V.build({
            live = true,
            loop = { id = "c", state = "waiting", iterations = 1, next_wall_ms = wall + 60000 },
            rounds = {},
        }, { now = wall, wall_now = wall, mono_now = mono })
        assert.are.equal(60000, cron.next_due_in_ms)

        -- A synthetic live round (no ledger row yet) measures from the snapshot's monotonic start.
        local synthetic = V.build({
            live = true,
            loop = {
                id = "s",
                state = "running",
                iterations = 1,
                round_status = "running",
                last_started_at = mono - 5000,
            },
            rounds = {},
        }, { now = wall, wall_now = wall, mono_now = mono })
        assert.is_true(synthetic.current_round.synthetic)
        assert.are.equal(5000, synthetic.active_elapsed_ms)

        -- Without the domain clocks nothing is invented (callers fall back).
        local bare = V.build({
            live = true,
            loop = { id = "b", state = "waiting", iterations = 1, next_due_at = mono + 150000 },
            rounds = {},
        }, { now = wall })
        assert.is_nil(bare.next_due_in_ms)
    end)
end)
