-- Unit tests for the session-goal core (`/goal`, :PiGoal): pure helpers,
-- runtime config publication, entry mirror, turn labels, slash/command
-- dispatch, start quoting, and `/goal` argument completion.
--
-- Hermetic: runtime file goes to a temp path, sessions are plain fakes, and
-- UI/notify/manager are stubbed; no RPC process or user data is touched.

local Goal = require("pi.goal")
local Config = require("pi.config")
local GoalArgs = require("pi.completion.goal_args")
local Blink = require("pi.completion.blink")
local Omnifunc = require("pi.completion.omnifunc")

local Kinds = vim.lsp.protocol.CompletionItemKind

local saved_ui_goal = package.loaded["pi.ui.goal"]
local saved_manager = package.loaded["pi.sessions.manager"]
local saved_loop = package.loaded["pi.loop"]
local saved_notify = package.loaded["pi.notify"]

local test_dir
local notify_log = {}
local ui_calls = {}
local ui_goal_stub
local manager_stub
local current_session_value
local sessions_by_tab = {}

local function wait_until(pred, msg)
    assert.is_true(vim.wait(2000, pred, 5), msg or "condition not met")
end

local function wait_settle()
    vim.wait(40, function()
        return false
    end, 5)
end

local function new_session(id)
    local session = {
        id = id or "sess-goal-1",
        rpc_sent = {},
        rpc_send_result = true,
        rpc_throw = false,
    }
    session.rpc = {
        send = function(_, cmd)
            if session.rpc_throw then
                error("simulated rpc send failure")
            end
            session.rpc_sent[#session.rpc_sent + 1] = cmd
            return session.rpc_send_result
        end,
    }
    session.chat = {
        summaries = {},
        summary_calls = {},
        last_summary = nil,
        notes = {},
        note_opts = {},
        set_goal_summary = function(self, summary)
            self.summary_calls[#self.summary_calls + 1] = { summary = summary }
            self.last_summary = summary
            if summary ~= nil then
                self.summaries[#self.summaries + 1] = summary
            end
        end,
        append_system_note = function(self, chunks, opts)
            self.notes[#self.notes + 1] = chunks
            self.note_opts[#self.note_opts + 1] = opts
        end,
    }
    return session
end

local function make_goal(overrides)
    local goal = {
        v = 1,
        id = "goal0001",
        objective = "make the test suite pass",
        done_when = "npm test exits 0",
        verify = "make test",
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
    return goal
end

local function goal_entry(goal, data_overrides, custom_type)
    local data = { v = 1, seq = 1, goal = goal }
    if data_overrides then
        for k, v in pairs(data_overrides) do
            data[k] = v
        end
    end
    return { type = "custom", customType = custom_type or "pi2_goal_state", data = data }
end

local function install_stubs()
    ui_goal_stub = {
        on_state_change = function(session, goal)
            ui_calls[#ui_calls + 1] = { kind = "state", session = session, goal = goal }
        end,
        open = function()
            ui_calls[#ui_calls + 1] = { kind = "open" }
        end,
        close = function()
            ui_calls[#ui_calls + 1] = { kind = "close" }
        end,
        toggle = function()
            ui_calls[#ui_calls + 1] = { kind = "toggle" }
        end,
        open_form = function(session)
            ui_calls[#ui_calls + 1] = { kind = "open_form", session = session }
            return true
        end,
    }
    package.loaded["pi.ui.goal"] = ui_goal_stub
    manager_stub = {
        get = function()
            return current_session_value
        end,
        get_for_tab = function(tab)
            return sessions_by_tab[tab]
        end,
    }
    package.loaded["pi.sessions.manager"] = manager_stub
    package.loaded["pi.loop"] = nil
    package.loaded["pi.notify"] = {
        info = function(msg)
            notify_log[#notify_log + 1] = { kind = "info", message = msg }
        end,
        warn = function(msg)
            notify_log[#notify_log + 1] = { kind = "warn", message = msg }
        end,
        error = function(msg)
            notify_log[#notify_log + 1] = { kind = "error", message = msg }
        end,
    }
end

local function last_warn()
    for i = #notify_log, 1, -1 do
        if notify_log[i].kind == "warn" then
            return notify_log[i].message
        end
    end
    return nil
end

describe("goal core", function()
    before_each(function()
        test_dir = vim.fn.tempname()
        vim.fn.mkdir(test_dir, "p")
        Goal._reset()
        Goal._set_path(test_dir .. "/goal-config.json")
        Config.setup({})
        notify_log = {}
        ui_calls = {}
        current_session_value = nil
        sessions_by_tab = {}
        install_stubs()
    end)

    after_each(function()
        Goal._set_path(test_dir .. "/goal-config.json")
        Config.setup({})
        Goal._reset()
        vim.fn.delete(test_dir, "rf")
        package.loaded["pi.ui.goal"] = saved_ui_goal
        package.loaded["pi.sessions.manager"] = saved_manager
        package.loaded["pi.loop"] = saved_loop
        package.loaded["pi.notify"] = saved_notify
    end)

    describe("state_path and runtime config", function()
        it("builds a per-pid runtime path and honors the test override", function()
            Goal._reset()
            Goal._set_path(nil)
            local path = Goal.state_path()
            assert.is_truthy(path:find("pi2nvim-goal-config-", 1, true))
            assert.is_truthy(path:find(tostring(vim.fn.getpid()), 1, true))
            Goal._set_path(test_dir .. "/custom-goal.json")
            assert.are.equal(test_dir .. "/custom-goal.json", Goal.state_path())
        end)

        it("publishes and reads back all default config fields with a null model", function()
            Goal.publish({})
            local f = assert(io.open(Goal.state_path(), "r"))
            local raw = f:read("*a")
            f:close()
            local decoded = vim.json.decode(raw)
            assert.is_not_nil(rawget(decoded, "evaluator"))
            assert.are.equal(vim.NIL, decoded.evaluator.model)

            local published = assert(Goal.published())
            assert.is_true(published.enabled)
            assert.are.equal(100, published.default_turns)
            assert.are.equal(0, published.max_tokens)
            assert.are.equal(0, published.max_cost)
            assert.are.equal(0, published.max_wall_ms)
            assert.are.equal(3, published.no_progress_limit)
            assert.is_nil(published.evaluator.model)
            assert.are.equal("low", published.evaluator.thinking_level)
            assert.are.equal(20000, published.evaluator_max_chars)
            assert.are.equal(120000, published.evaluator_timeout_ms)
            assert.are.equal(120000, published.verify_timeout_ms)
            assert.are.equal(8192, published.verify_max_output_bytes)
        end)

        it("publishes the three spend budgets, accepting a fractional cost", function()
            Goal.publish({ max_tokens = 2000000, max_cost = 5.25, max_wall_ms = 7200000 })
            local p = assert(Goal.published())
            assert.are.equal(2000000, p.max_tokens)
            assert.are.equal(5.25, p.max_cost)
            assert.are.equal(7200000, p.max_wall_ms)

            Goal.publish({ max_tokens = 0, max_cost = 0, max_wall_ms = 0 })
            local zero = assert(Goal.published())
            assert.are.equal(0, zero.max_tokens)
            assert.are.equal(0, zero.max_cost)
            assert.are.equal(0, zero.max_wall_ms)
        end)

        it("falls back on invalid values and trims valid evaluator strings", function()
            Goal.publish({
                enabled = false,
                default_turns = -1,
                max_tokens = 1.5,
                max_cost = -0.5,
                max_wall_ms = "bad",
                no_progress_limit = 1.5,
                evaluator = { model = "  provider/model  ", thinking_level = " high " },
                evaluator_max_chars = 0,
                evaluator_timeout_ms = "bad",
                verify_timeout_ms = -4,
                verify_max_output_bytes = "bad",
            })
            local p = assert(Goal.published())
            assert.is_false(p.enabled)
            assert.are.equal(100, p.default_turns)
            assert.are.equal(0, p.max_tokens)
            assert.are.equal(0, p.max_cost)
            assert.are.equal(0, p.max_wall_ms)
            assert.are.equal(3, p.no_progress_limit)
            assert.are.equal("provider/model", p.evaluator.model)
            assert.are.equal("high", p.evaluator.thinking_level)
            assert.are.equal(20000, p.evaluator_max_chars)
            assert.are.equal(120000, p.evaluator_timeout_ms)
            assert.are.equal(120000, p.verify_timeout_ms)
            assert.are.equal(8192, p.verify_max_output_bytes)

            Goal.publish({
                default_turns = 0,
                no_progress_limit = 0,
                evaluator = { model = "   ", thinking_level = "" },
                evaluator_max_chars = 500,
                verify_timeout_ms = 10,
                verify_max_output_bytes = 5,
            })
            p = assert(Goal.published())
            assert.are.equal(0, p.default_turns)
            assert.are.equal(0, p.no_progress_limit)
            assert.is_nil(p.evaluator.model)
            assert.are.equal("low", p.evaluator.thinking_level)
            assert.are.equal(500, p.evaluator_max_chars)
            assert.are.equal(10, p.verify_timeout_ms)
            assert.are.equal(5, p.verify_max_output_bytes)
        end)

        it("writes enabled = false explicitly and tells config setup to republish live", function()
            Goal.publish({ enabled = false })
            assert.is_false(assert(Goal.published()).enabled)

            Config.setup({ goal = { default_turns = 25, evaluator = { thinking_level = "medium" } } })
            local p = assert(Goal.published())
            assert.are.equal(25, p.default_turns)
            assert.are.equal("medium", p.evaluator.thinking_level)
            assert.is_true(p.enabled)

            Config.setup({ goal = { enabled = false } })
            assert.is_false(assert(Goal.published()).enabled)
        end)

        it("returns nil before anything was published", function()
            Goal._reset()
            Goal._set_path(test_dir .. "/missing.json")
            assert.is_nil(Goal.published())
        end)

        it("publishes atomically, leaves no temp sibling and is idempotent", function()
            Goal.publish({ enabled = true, default_turns = 42 })
            local path = Goal.state_path()
            local function read_raw()
                local f = assert(io.open(path, "rb"))
                local raw = f:read("*a")
                f:close()
                return raw
            end
            local first = read_raw()
            assert.are.equal(42, vim.json.decode(first).default_turns)
            assert.are.same({}, vim.fn.glob(path .. ".tmp*", false, true))

            Goal.publish({ enabled = true, default_turns = 42 })
            local second = read_raw()
            assert.are.equal(first, second, "re-publishing identical config must be byte-identical")
            assert.are.same({}, vim.fn.glob(path .. ".tmp*", false, true))
        end)
    end)

    describe("on_entry mirror", function()
        it("mirrors state/digest entries per session and exposes get/status/summary", function()
            local s1 = new_session("s1")
            local s2 = new_session("s2")
            local goal = make_goal({
                last_verdict = {
                    turn = 3,
                    verdict = "continue",
                    reason = "still failing",
                    evidence = {},
                    progress = false,
                    at = 2000,
                },
            })
            Goal.on_entry(s1, goal_entry(goal, { seq = 1 }, "pi2_goal_state"))
            wait_until(function()
                return #ui_calls == 1
            end, "scheduled UI sync did not run")

            local got = assert(Goal.get(s1))
            assert.are.equal("goal0001", got.id)
            assert.are.equal("make the test suite pass", got.objective)
            assert.is_nil(Goal.get(s2), "state must stay session-scoped")
            assert.are.equal(got.id, assert(Goal.status(s1)).id)
            assert.is_nil(Goal.status(s2))
            assert.is_true(Goal.is_active(s1))
            assert.is_false(Goal.is_active(s2))

            local summary = assert(Goal.summary(s1))
            assert.are.same({
                id = "goal0001",
                status = "active",
                turns_used = 3,
                max_turns = 100,
                max_tokens = 0,
                max_cost = 0,
                max_wall_ms = 0,
                objective = "make the test suite pass",
            }, summary)
            assert.are.same(summary, Goal.summary(got))
            assert.are.equal(1, #s1.chat.summaries)
            assert.are.equal("goal0001", s1.chat.summaries[1].id)
            assert.are.equal("state", ui_calls[1].kind)
            assert.are.equal(s1, ui_calls[1].session)

            -- A digest entry updates the same session.
            local updated = make_goal({ status = "paused", paused_reason = "user", turns_used = 4 })
            Goal.on_entry(s1, goal_entry(updated, { seq = 2 }, "pi2_goal_digest"))
            wait_until(function()
                return #ui_calls == 2
            end)
            assert.is_false(Goal.is_active(s1))
            assert.are.equal("paused", Goal.get(s1).status)
            assert.are.equal("user", Goal.get(s1).paused_reason)
            assert.are.equal(2, #s1.chat.summaries)
            assert.are.equal("paused", s1.chat.summaries[2].status)
        end)

        it("handles unlimited max_turns = 0 in the summary and status flags", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal({ max_turns = 0, turns_used = 0 })))
            local summary = assert(Goal.summary(s))
            assert.are.equal(0, summary.max_turns)
            assert.are.equal(0, summary.turns_used)
            assert.is_true(Goal.is_active(s))
        end)

        it("carries the spend budgets and budget_hit through the summary", function()
            local s = new_session()
            local goal = make_goal({
                status = "paused",
                paused_reason = "budget_exhausted",
                budget_hit = "cost",
                max_tokens = 2000000,
                max_cost = 5.25,
                max_wall_ms = 7200000,
                turn_usage = {
                    input_tokens = 1000,
                    output_tokens = 200,
                    cache_read = 100,
                    cache_write = 0,
                    total_tokens = 1300,
                    cost = 5.25,
                },
                wall_ms_used = 720000,
                last_active_at = 0,
            })
            Goal.on_entry(s, goal_entry(goal))
            wait_until(function()
                return #ui_calls == 1
            end)
            local summary = assert(Goal.summary(s))
            assert.are.equal(2000000, summary.max_tokens)
            assert.are.equal(5.25, summary.max_cost)
            assert.are.equal(7200000, summary.max_wall_ms)
            assert.are.equal("cost", summary.budget_hit)
            assert.are.equal("budget_exhausted", summary.paused_reason)
            assert.are.equal("cost", s.chat.last_summary.budget_hit)
            -- The full mirrored state keeps every budget field too.
            local got = assert(Goal.get(s))
            assert.are.equal(5.25, got.max_cost)
            assert.are.equal(1300, got.turn_usage.total_tokens)
            assert.are.equal(720000, got.wall_ms_used)
        end)

        it("drops an unknown budget_hit label but keeps the goal", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal({ status = "paused", budget_hit = "mystery" })))
            wait_until(function()
                return #ui_calls == 1
            end)
            local got = assert(Goal.get(s))
            assert.is_nil(got.budget_hit)
            assert.are.equal("goal0001", got.id)
        end)

        it("clears the mirror on goal = nil or vim.NIL and schedules a null summary", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal()))
            wait_until(function()
                return #ui_calls == 1
            end)

            Goal.on_entry(s, goal_entry(nil, { seq = 2 }))
            wait_until(function()
                return #ui_calls == 2
            end)
            assert.is_nil(Goal.get(s))
            assert.is_nil(Goal.status(s))
            assert.is_false(Goal.is_active(s))
            assert.is_nil(Goal.summary(s))
            assert.is_nil(s.chat.last_summary)
            assert.are.equal(2, #s.chat.summary_calls)
            assert.is_nil(ui_calls[2].goal)

            Goal.on_entry(s, goal_entry(make_goal()))
            wait_until(function()
                return #ui_calls == 3
            end)
            Goal.on_entry(s, goal_entry(vim.NIL, { seq = 3 }))
            wait_until(function()
                return #ui_calls == 4
            end)
            assert.is_nil(Goal.get(s))
            assert.is_nil(s.chat.last_summary)
        end)

        it("does not reschedule identical state", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal(), { seq = 1 }))
            wait_until(function()
                return #ui_calls == 1
            end)
            local summaries = #s.chat.summaries
            Goal.on_entry(s, goal_entry(make_goal(), { seq = 2 }))
            wait_settle()
            assert.are.equal(1, #ui_calls)
            assert.are.equal(summaries, #s.chat.summaries)
        end)

        it("ignores malformed entry/data and goal shapes", function()
            local s = new_session()
            Goal.on_entry(s, nil)
            Goal.on_entry(s, {})
            Goal.on_entry(s, { type = "custom", customType = "other", data = { v = 1, goal = make_goal() } })
            Goal.on_entry(s, { type = "custom", customType = "pi2_goal_state", data = "bad" })
            Goal.on_entry(s, { type = "custom", customType = "pi2_goal_state", data = { v = 1, goal = "bad" } })
            Goal.on_entry(s, goal_entry({ v = 2, id = "bad" }))
            Goal.on_entry(s, goal_entry({ id = "bad" }))
            wait_settle()
            assert.is_nil(Goal.get(s))
            assert.are.equal(0, #ui_calls)

            -- A malformed update can never clear or corrupt an existing state.
            Goal.on_entry(s, goal_entry(make_goal()))
            wait_until(function()
                return #ui_calls == 1
            end)
            Goal.on_entry(s, goal_entry({ v = 2, id = "bad" }))
            Goal.on_entry(s, goal_entry({ id = "bad" }))
            wait_settle()
            assert.are.equal("goal0001", Goal.get(s).id)
            assert.are.equal(1, #ui_calls)
        end)

        it("ignores invalid goal shapes instead of clearing or corrupting the mirror", function()
            local cases = {
                { name = "bad status", goal = make_goal({ status = "bogus" }) },
                { name = "empty id", goal = make_goal({ id = "   " }) },
                { name = "non-string objective", goal = make_goal({ objective = 42 }) },
                { name = "negative counter", goal = make_goal({ turns_used = -1 }) },
                { name = "float counter", goal = make_goal({ max_turns = 1.5 }) },
                { name = "unknown paused_reason", goal = make_goal({ status = "paused", paused_reason = "mystery" }) },
                {
                    name = "malformed history record",
                    goal = make_goal({
                        history = {
                            { turn = 1, verdict = "continue", reason = "r", evidence = {}, progress = true },
                        },
                    }),
                },
                {
                    name = "malformed last_verdict",
                    goal = make_goal({
                        last_verdict = {
                            turn = 1,
                            verdict = "maybe",
                            reason = "r",
                            evidence = {},
                            progress = true,
                            at = 1,
                        },
                    }),
                },
                { name = "non-finite timestamp", goal = make_goal({ created_at = math.huge }) },
                {
                    name = "bad evaluator_usage",
                    goal = make_goal({ evaluator_usage = { input_tokens = -1, output_tokens = 0, cost = 0 } }),
                },
            }
            local fresh = new_session("invalid-fresh")
            local existing = new_session("invalid-existing")
            Goal.on_entry(existing, goal_entry(make_goal({ id = "kept-goal" }), { seq = 1 }))
            wait_until(function()
                return #ui_calls == 1
            end)
            for i, case in ipairs(cases) do
                Goal.on_entry(fresh, goal_entry(case.goal, { seq = 100 + i }))
                Goal.on_entry(existing, goal_entry(case.goal, { seq = 200 + i }))
            end
            wait_settle()
            assert.is_nil(Goal.get(fresh), "invalid goals must not create mirror state")
            assert.are.equal("kept-goal", Goal.get(existing).id, "invalid goals must not clear or replace state")
            assert.are.equal(1, #ui_calls)
        end)

        it("accepts verdict records carrying optional source/evaluator_progress and carries budget_hit", function()
            local s = new_session()
            local record = {
                turn = 1,
                verdict = "continue",
                reason = "verify failed",
                evidence = { "out" },
                progress = false,
                next_step = "fix",
                at = 1234,
                source = "verify",
                evaluator_progress = false,
            }
            local goal = make_goal({
                status = "paused",
                paused_reason = "no_progress",
                budget_hit = "tokens",
                last_verdict = record,
                history = { record },
            })
            Goal.on_entry(s, goal_entry(goal))
            wait_until(function()
                return #ui_calls == 1
            end)
            local got = assert(Goal.get(s))
            assert.are.equal("verify", got.last_verdict.source)
            assert.is_false(got.last_verdict.evaluator_progress)
            assert.are.equal("verify", got.history[1].source)
            assert.is_false(got.history[1].evaluator_progress)
            assert.are.equal("tokens", assert(Goal.summary(s)).budget_hit)
        end)

        it("ignores entries whose data.v is not 1 (goal-core entry contract)", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal(), { v = 2 }))
            wait_settle()
            assert.is_nil(Goal.get(s), "data.v must be 1; a v=2 entry must be ignored")
            assert.are.equal(0, #ui_calls)
        end)

        it("get_for_tab resolves through the session manager", function()
            local tab = vim.api.nvim_get_current_tabpage()
            local s = new_session()
            sessions_by_tab[tab] = s
            Goal.on_entry(s, goal_entry(make_goal()))
            wait_until(function()
                return #ui_calls == 1
            end)
            assert.are.equal("goal0001", assert(Goal.get_for_tab(tab)).id)
            assert.is_nil(Goal.get_for_tab(999999))
        end)

        it("_reset clears every mirrored state and scheduled callback", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal()))
            Goal._reset()
            wait_settle()
            assert.is_nil(Goal.get(s))
            assert.is_nil(Goal.status(s))
            assert.are.equal(0, #ui_calls, "a scheduled sync from before _reset must be dropped")
        end)
    end)

    describe("on_turn_message", function()
        it("renders the default ◎ Goal · turn <n>/<max> label and dedupes per (goal, turn)", function()
            local s = new_session()
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 2, max_turns = 100 } })
            assert.are.same({ { "◎ Goal · turn 2/100", "PiGoalMessageLabel" } }, s.chat.notes[1])
            assert.are.same({ gap_above = true, tight_below = true }, s.chat.note_opts[1])
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 2, max_turns = 100 } })
            assert.are.equal(1, #s.chat.notes, "duplicate (goal_id, turn) must be dropped")
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 3, max_turns = 100 } })
            Goal.on_turn_message(s, { details = { goal_id = "g2", turn = 2, max_turns = 100 } })
            assert.are.equal(3, #s.chat.notes)
            assert.are.equal("◎ Goal · turn 3/100", s.chat.notes[2][1][1])
            assert.are.equal("◎ Goal · turn 2/100", s.chat.notes[3][1][1])

            local s2 = new_session("s2")
            Goal.on_turn_message(s2, { details = { goal_id = "g1", turn = 2, max_turns = 100 } })
            assert.are.equal(1, #s2.chat.notes, "dedupe is per session")
        end)

        it("prefers details.max_turns over the mirror and omits /N when it is 0", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal({ max_turns = 10 })))
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 1, max_turns = 20 } })
            assert.are.equal("◎ Goal · turn 1/20", s.chat.notes[1][1][1])
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 2, max_turns = 0 } })
            assert.are.equal("◎ Goal · turn 2", s.chat.notes[2][1][1])
        end)

        it("falls back to the session mirror budget for old details without max_turns", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal({ max_turns = 25 })))
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 7 } })
            assert.are.equal("◎ Goal · turn 7/25", s.chat.notes[1][1][1])
        end)

        it("omits the budget when neither details nor the mirror has one", function()
            local s = new_session()
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 7 } })
            assert.are.equal("◎ Goal · turn 7", s.chat.notes[1][1][1])
            local s2 = new_session("s2")
            Goal.on_turn_message(s2, { details = { goal_id = "g1", turn = 3, max_turns = -1 } })
            assert.are.equal("◎ Goal · turn 3", s2.chat.notes[1][1][1])
        end)

        it("uses labels.goal_message when configured", function()
            local s = new_session()
            local saved = Config.options.labels.goal_message
            Config.options.labels.goal_message = "G"
            Goal.on_turn_message(s, { details = { goal_id = "g1", turn = 1, max_turns = 2 } })
            Config.options.labels.goal_message = saved
            assert.are.equal("G Goal · turn 1/2", s.chat.notes[1][1][1])
        end)

        it("dedupes repeated turns and re-arms after on_history_cleared", function()
            local s = new_session()
            local msg = { details = { goal_id = "g1", turn = 2, max_turns = 100 } }
            Goal.on_turn_message(s, msg)
            assert.are.equal(1, #s.chat.notes, "first delivery renders a note")
            Goal.on_turn_message(s, msg)
            assert.are.equal(1, #s.chat.notes, "duplicate (goal_id, turn) still dedupes")
            Goal.on_history_cleared(s)
            Goal.on_turn_message(s, msg)
            assert.are.equal(2, #s.chat.notes, "clearing the history re-arms the dedupe")
            Goal.on_turn_message(s, msg)
            assert.are.equal(2, #s.chat.notes, "the replayed turn dedupes again")
            assert.has_no.errors(function()
                Goal.on_history_cleared(nil)
            end)
        end)

        it("ignores malformed details and sessions without a chat", function()
            local s = new_session()
            local bad = {
                {},
                { details = "bad" },
                { details = { goal_id = "", turn = 1 } },
                { details = { goal_id = 3, turn = 1 } },
                { details = { goal_id = "g1" } },
                { details = { goal_id = "g1", turn = -1 } },
                { details = { goal_id = "g1", turn = 1.5 } },
                { details = { goal_id = "g1", turn = "nope" } },
            }
            for _, msg in ipairs(bad) do
                Goal.on_turn_message(s, msg)
            end
            Goal.on_turn_message(s, nil)
            assert.are.equal(0, #s.chat.notes)
            assert.has_no.errors(function()
                Goal.on_turn_message(nil, { details = { goal_id = "g1", turn = 1 } })
                Goal.on_turn_message({ id = "no-chat" }, { details = { goal_id = "g1", turn = 1 } })
            end)
        end)
    end)

    describe("handle_slash", function()
        it("opens the panel for /goal and /goal history", function()
            local s = new_session()
            assert.is_true(Goal.handle_slash(s, "/goal"))
            assert.is_true(Goal.handle_slash(s, "  /goal history  "))
            assert.are.equal(2, #ui_calls)
            assert.are.equal("open", ui_calls[1].kind)
            assert.are.equal("open", ui_calls[2].kind)
            assert.are.equal(0, #s.rpc_sent)
        end)

        it("opens the edit form for /goal edit", function()
            local s = new_session()
            assert.is_true(Goal.handle_slash(s, "/goal edit"))
            assert.are.equal(1, #ui_calls)
            assert.are.equal("open_form", ui_calls[1].kind)
            assert.are.equal(s, ui_calls[1].session)
            assert.are.equal(0, #s.rpc_sent)
        end)

        it("forwards pause/status/start commands to RPC as prompt text", function()
            local commands = {
                "/goal pause",
                "/goal resume",
                "/goal clear",
                "/goal status",
                '/goal 把 X 做了 --done "npm test exits 0" --turns 5',
            }
            for _, text in ipairs(commands) do
                local s = new_session()
                assert.is_true(Goal.handle_slash(s, "  " .. text .. "  "))
                assert.are.equal(1, #s.rpc_sent)
                assert.are.same({ type = "prompt", message = text }, s.rpc_sent[1])
            end
        end)

        it("returns false for non-/goal input and warns safely without session/rpc", function()
            local s = new_session()
            assert.is_false(Goal.handle_slash(s, "/loop 5m check"))
            assert.is_false(Goal.handle_slash(s, "hello"))
            assert.is_false(Goal.handle_slash(s, nil))
            assert.are.equal(0, #s.rpc_sent)

            notify_log = {}
            assert.is_false(Goal.send_command(nil, "/goal pause"))
            assert.is_truthy(last_warn():find("No active session", 1, true))
            local no_rpc = { id = "no-rpc" }
            notify_log = {}
            assert.is_false(Goal.send_command(no_rpc, "/goal pause"))
            assert.is_truthy(last_warn():find("No active RPC process", 1, true))
            notify_log = {}
            assert.is_true(Goal.handle_slash(no_rpc, "/goal pause"))
            assert.is_truthy(last_warn():find("No active RPC process", 1, true))
        end)
    end)

    describe("start command quoting", function()
        it("quotes backslashes and double quotes for a string objective without optional flags", function()
            local s = new_session()
            assert.is_true(Goal.start('say "hi" \\ there', s))
            assert.are.equal(1, #s.rpc_sent)
            assert.are.same({
                type = "prompt",
                message = '/goal "say \\"hi\\" \\\\ there"',
            }, s.rpc_sent[1])
        end)

        it("appends --done, --verify and --turns flags only when provided", function()
            local s = new_session()
            assert.is_true(Goal.start({
                objective = "ship it",
                done_when = 'exit 0, "clean"',
                verify = "echo ok",
                turns = 0,
            }, s))
            assert.are.equal(
                '/goal "ship it" --done "exit 0, \\"clean\\"" --verify "echo ok" --turns 0',
                s.rpc_sent[1].message
            )

            local s2 = new_session()
            assert.is_true(Goal.start({ objective = "only objective" }, s2))
            assert.are.equal('/goal "only objective"', s2.rpc_sent[1].message)

            local s3 = new_session()
            assert.is_true(Goal.start({ objective = "string turns", turns = "5" }, s3))
            assert.are.equal('/goal "string turns" --turns 5', s3.rpc_sent[1].message)
        end)

        it("appends --tokens, --cost and --time for the spend budgets", function()
            local s = new_session()
            assert.is_true(Goal.start({
                objective = "ship it",
                tokens = 2000000,
                cost = 5.25,
                wall = "2h",
            }, s))
            assert.are.equal('/goal "ship it" --tokens 2000000 --cost 5.25 --time 2h', s.rpc_sent[1].message)

            -- `wall` as milliseconds is sent in whole seconds; `cost` may be a string.
            local s2 = new_session()
            assert.is_true(Goal.start({ objective = "go", tokens = "0", cost = "2.50", wall = 7200000 }, s2))
            assert.are.equal('/goal "go" --tokens 0 --cost 2.50 --time 7200s', s2.rpc_sent[1].message)

            local s3 = new_session()
            assert.is_true(Goal.start({ objective = "go", wall = "90s" }, s3))
            assert.are.equal('/goal "go" --time 90s', s3.rpc_sent[1].message)

            local s4 = new_session()
            assert.is_true(Goal.start({ objective = "go", wall = 0 }, s4))
            assert.are.equal('/goal "go" --time 0', s4.rpc_sent[1].message)
        end)

        it("rejects invalid spend budgets without sending", function()
            local s = new_session()
            for _, opts in ipairs({
                { objective = "ok", tokens = -1 },
                { objective = "ok", tokens = 1.5 },
                { objective = "ok", tokens = "abc" },
                { objective = "ok", cost = -1 },
                { objective = "ok", cost = "abc" },
                { objective = "ok", wall = -1 },
                { objective = "ok", wall = "2w" },
                { objective = "ok", wall = "5" },
            }) do
                notify_log = {}
                assert.is_false(Goal.start(opts, s), vim.inspect(opts))
                assert.is_truthy(last_warn(), "expected a warning for " .. vim.inspect(opts))
            end
            assert.are.equal(0, #s.rpc_sent)
        end)

        it("preserves a >4000-char multiline objective with bare --flags in one quoted prompt", function()
            -- Regression: a long markdown objective whose fenced code block
            -- carries bare `--vad-only` / `--input/--output` tokens must
            -- survive quoting verbatim (newlines included) so the backend
            -- parser sees the whole objective, not a rejected flag.
            local lines = { "# plan", "", "```text", "  run --vad-only --input/--output out.wav", "```" }
            for i = 1, 220 do
                lines[#lines + 1] = ("line %d: keep the objective text intact with --vad-only mentioned"):format(i)
            end
            lines[#lines + 1] = "按上述推荐项确认后，我就按第 4 节启动实现与验证。"
            local objective = table.concat(lines, "\n")
            assert.is_true(#objective > 4000, "fixture objective must exceed 4000 chars")

            local s = new_session()
            assert.is_true(Goal.start(objective, s))
            assert.are.equal(1, #s.rpc_sent)
            local message = s.rpc_sent[1].message
            assert.are.equal("prompt", s.rpc_sent[1].type)
            assert.is_true(message:sub(1, 7) == '/goal "', "prompt starts with the quoted /goal prefix")
            assert.is_truthy(message:find(objective, 1, true), "the original objective survives quoting verbatim")
            assert.is_truthy(message:find("--vad-only", 1, true))
            assert.is_truthy(message:find("--input/--output", 1, true))
            assert.is_truthy(message:find("```text\n  run --vad-only", 1, true), "newlines/indentation preserved")
        end)

        it("rejects empty objectives and invalid turns without sending", function()
            local s = new_session()
            for _, opts in ipairs({
                "",
                "   ",
                {},
                { objective = 3 },
                { objective = "ok", turns = -1 },
                { objective = "ok", turns = 1.5 },
                { objective = "ok", turns = "abc" },
            }) do
                notify_log = {}
                assert.is_false(Goal.start(opts, s))
                assert.is_truthy(last_warn(), "expected a warning for invalid start opts")
            end
            assert.are.equal(0, #s.rpc_sent)

            Goal.start(42, s)
            assert.are.equal(0, #s.rpc_sent)
        end)

        it("fails safely without an active session", function()
            current_session_value = nil
            notify_log = {}
            assert.is_false(Goal.start("no session"))
            assert.is_truthy(last_warn():find("No active session", 1, true))

            current_session_value = new_session("current")
            assert.is_true(Goal.start("uses current"))
            assert.are.equal(1, #current_session_value.rpc_sent)
        end)
    end)

    describe("run_command and control wrappers", function()
        it("routes edit/history/status/pause/resume/clear", function()
            local s = new_session()
            assert.is_true(Goal.run_command(s, "edit"))
            assert.are.equal("open_form", ui_calls[#ui_calls].kind)
            assert.are.equal(s, ui_calls[#ui_calls].session)

            assert.is_true(Goal.run_command(s, "history"))
            assert.are.equal("open", ui_calls[#ui_calls].kind)
            assert.is_true(Goal.run_command(s, "status"))
            assert.are.equal("open", ui_calls[#ui_calls].kind)

            assert.is_true(Goal.run_command(s, "pause"))
            assert.is_true(Goal.run_command(s, "resume"))
            assert.is_true(Goal.run_command(s, "clear"))
            assert.are.equal(3, #s.rpc_sent)
            assert.are.equal("/goal pause", s.rpc_sent[1].message)
            assert.are.equal("/goal resume", s.rpc_sent[2].message)
            assert.are.equal("/goal clear", s.rpc_sent[3].message)

            notify_log = {}
            assert.is_false(Goal.run_command(s, "bogus"))
            assert.is_truthy(last_warn():find("Usage: :PiGoal", 1, true))
            assert.is_false(Goal.run_command(s, nil))
        end)

        it("forwards pause/resume/clear/edit wrappers on the current session", function()
            local s = new_session("current")
            current_session_value = s
            assert.is_true(Goal.pause())
            assert.is_true(Goal.resume())
            assert.is_true(Goal.clear())
            assert.are.same({
                { type = "prompt", message = "/goal pause" },
                { type = "prompt", message = "/goal resume" },
                { type = "prompt", message = "/goal clear" },
            }, s.rpc_sent)

            assert.is_true(Goal.edit())
            assert.are.equal("open_form", ui_calls[#ui_calls].kind)
            assert.are.equal(s, ui_calls[#ui_calls].session)

            Goal.toggle_panel()
            Goal.open_panel()
            Goal.close_panel()
            assert.are.equal("toggle", ui_calls[#ui_calls - 2].kind)
            assert.are.equal("open", ui_calls[#ui_calls - 1].kind)
            assert.are.equal("close", ui_calls[#ui_calls].kind)

            current_session_value = nil
            notify_log = {}
            assert.is_false(Goal.pause())
            assert.is_truthy(last_warn():find("No active session", 1, true))
            assert.is_false(Goal.edit())
        end)

        it("send_command reports rpc refuse and throw as false with a warning", function()
            local s = new_session()
            assert.is_true(Goal.send_command(s, "/goal status"))
            assert.are.same({ type = "prompt", message = "/goal status" }, s.rpc_sent[1])

            local refused = new_session("refused")
            refused.rpc_send_result = false
            notify_log = {}
            assert.is_false(Goal.send_command(refused, "/goal pause"))
            assert.is_truthy(last_warn():find("Failed to send goal command", 1, true))

            local throwing = new_session("throwing")
            throwing.rpc_throw = true
            notify_log = {}
            assert.is_false(Goal.send_command(throwing, "/goal pause"))
            assert.is_truthy(last_warn():find("Failed to send goal command", 1, true))

            notify_log = {}
            assert.is_false(Goal.send_command(s, ""))
            assert.is_truthy(last_warn():find("Goal command is empty", 1, true))
        end)
    end)

    describe("conversation replace and session close", function()
        it("clears state and updates summary/UI on conversation replace", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal()))
            wait_until(function()
                return #ui_calls == 1
            end)
            Goal.on_conversation_replaced(s)
            wait_until(function()
                return #ui_calls == 2
            end)
            assert.is_nil(Goal.get(s))
            assert.is_nil(s.chat.last_summary)
            assert.are.equal(2, #s.chat.summary_calls)
            assert.is_nil(ui_calls[2].goal)
        end)

        it("clears the mirror when a replacement starts and finishes with no digest", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal()))
            wait_until(function()
                return #ui_calls == 1
            end)
            Goal.on_conversation_started(s)
            Goal.on_conversation_replaced(s)
            wait_until(function()
                return #ui_calls == 2
            end)
            assert.is_nil(Goal.get(s))
            assert.is_nil(s.chat.last_summary)
            assert.are.equal(2, #s.chat.summary_calls)
            assert.is_nil(ui_calls[2].goal)
        end)

        it("keeps a new-conversation digest that arrives after the start watermark and before replaced", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal({ id = "old-goal" })))
            wait_until(function()
                return #ui_calls == 1
            end)
            Goal.on_conversation_started(s)
            local new_goal = make_goal({ id = "new-goal", objective = "new conversation goal" })
            Goal.on_entry(s, goal_entry(new_goal, { seq = 2 }, "pi2_goal_digest"))
            wait_until(function()
                return #ui_calls == 2
            end)
            Goal.on_conversation_replaced(s)
            wait_settle()
            assert.are.equal("new-goal", assert(Goal.get(s)).id)
            assert.are.equal("new conversation goal", s.chat.last_summary.objective)
            assert.are.equal(2, #ui_calls, "replacement must not schedule an empty UI sync over the digest")
        end)

        it("keeps a new-conversation digest that arrives after replaced", function()
            local s = new_session()
            Goal.on_entry(s, goal_entry(make_goal({ id = "old-goal" })))
            wait_until(function()
                return #ui_calls == 1
            end)
            Goal.on_conversation_started(s)
            Goal.on_conversation_replaced(s)
            wait_until(function()
                return #ui_calls == 2
            end)
            assert.is_nil(Goal.get(s))
            local new_goal = make_goal({ id = "new-goal", objective = "new conversation goal" })
            Goal.on_entry(s, goal_entry(new_goal, { seq = 2 }, "pi2_goal_digest"))
            wait_until(function()
                return #ui_calls == 3
            end)
            assert.are.equal("new-goal", assert(Goal.get(s)).id)
            assert.are.equal("new conversation goal", s.chat.last_summary.objective)
        end)

        it("stamps an identical new-conversation digest so replacement keeps it", function()
            local s = new_session()
            local goal = make_goal()
            Goal.on_entry(s, goal_entry(goal))
            wait_until(function()
                return #ui_calls == 1
            end)
            Goal.on_conversation_started(s)
            Goal.on_entry(s, goal_entry(make_goal(), { seq = 2 }, "pi2_goal_digest"))
            wait_settle()
            Goal.on_conversation_replaced(s)
            wait_settle()
            assert.are.equal("goal0001", assert(Goal.get(s)).id)
            assert.are.equal("goal0001", s.chat.last_summary.id)
            assert.are.equal(1, #ui_calls)
        end)

        it("clears state and closes the session panel on session close", function()
            local s = new_session()
            local closed_for
            ui_goal_stub.close_for_session = function(session)
                closed_for = session
            end
            Goal.on_entry(s, goal_entry(make_goal()))
            wait_until(function()
                return #ui_calls == 1
            end)
            Goal.on_session_closed(s)
            wait_until(function()
                return closed_for ~= nil
            end)
            assert.is_nil(Goal.get(s))
            assert.is_nil(s.chat.last_summary)
            assert.are.equal(2, #s.chat.summary_calls)
            assert.are.equal(s, closed_for)
        end)
    end)

    describe("/goal argument completion", function()
        local function labels(items)
            local out = {}
            for _, item in ipairs(items) do
                out[#out + 1] = item.label
            end
            return out
        end

        local function find(items, label)
            for _, item in ipairs(items) do
                if item.label == label then
                    return item
                end
            end
            return nil
        end

        it("offers subcommands then flags at /goal and filters by prefix", function()
            local c = assert(GoalArgs.complete("/goal "))
            assert.are.equal(6, c.start_col)
            assert.are.equal(6, c.end_col)
            assert.are.same({
                "pause",
                "resume",
                "clear",
                "edit",
                "history",
                "status",
                "--done",
                "--turns",
                "--tokens",
                "--cost",
                "--time",
                "--verify",
            }, labels(c.items))
            for i = 1, 6 do
                assert.are.equal("subcommand", c.items[i].kind)
                assert.are.equal(c.items[i].label, c.items[i].insert)
                assert.is_truthy(#c.items[i].description > 0)
            end
            for i = 7, 12 do
                assert.are.equal("option", c.items[i].kind)
                assert.are.equal(c.items[i].label .. " ", c.items[i].insert)
                assert.is_truthy(#c.items[i].description > 0)
            end

            assert.are.same({ "pause" }, labels(assert(GoalArgs.complete("/goal pa")).items))
            assert.are.same({ "pause" }, labels(assert(GoalArgs.complete("/goal PA")).items))
            assert.are.same(
                { "--done", "--turns", "--tokens", "--cost", "--time", "--verify" },
                labels(assert(GoalArgs.complete("/goal --")).items)
            )
            assert.are.same({ "--done" }, labels(assert(GoalArgs.complete("/goal --d")).items))
            local done = assert(find(assert(GoalArgs.complete("/goal --d")).items, "--done"))
            assert.are.equal("--done ", done.insert)
        end)

        it("stops after used flags and --flag= values, and after objective text", function()
            local c = assert(GoalArgs.complete("/goal --done x "))
            assert.are.same({ "--turns", "--tokens", "--cost", "--time", "--verify" }, labels(c.items))
            c = assert(GoalArgs.complete("/goal --done=x "))
            assert.are.same({ "--turns", "--tokens", "--cost", "--time", "--verify" }, labels(c.items))
            c = assert(GoalArgs.complete("/goal --turns=0 --done y "))
            assert.are.same({ "--tokens", "--cost", "--time", "--verify" }, labels(c.items))

            assert.is_nil(GoalArgs.complete("/goal --done="))
            assert.is_nil(GoalArgs.complete("/goal --done "))
            assert.is_nil(GoalArgs.complete("/goal --done "))
            assert.is_nil(GoalArgs.complete("/goal objective text"))
            assert.is_nil(GoalArgs.complete("/goal build --done"))
            assert.is_nil(GoalArgs.complete("/goal build "))
            assert.is_nil(GoalArgs.complete('/goal "quoted'))
            assert.is_nil(GoalArgs.complete("/loop "))
            assert.is_nil(GoalArgs.complete("/goalx "))
            assert.is_nil(GoalArgs.complete("/goal"))
            assert.is_nil(GoalArgs.complete("/goal time 10m"))
        end)

        it("wires /goal completion through the blink source with the [Pi] goal menu", function()
            local result
            Blink.new():get_completions({ line = "/goal pa", cursor = { 1, 8 } }, function(res)
                result = res
            end)
            assert.is_not_nil(result)
            assert.are.equal(1, #result.items)
            local item = result.items[1]
            assert.are.equal("pause", item.label)
            assert.are.equal("pause", item.insertText)
            assert.are.equal("pause", item.filterText)
            assert.are.equal(Kinds.Keyword, item.kind)
            assert.same({
                newText = "pause",
                range = {
                    start = { line = 0, character = 6 },
                    ["end"] = { line = 0, character = 8 },
                },
            }, item.textEdit)
            assert.is_truthy(item.labelDetails.description:find("Pause", 1, true))
        end)

        it("wires /goal completion through the completefunc fallback", function()
            local orig_buf = vim.api.nvim_get_current_buf()
            local buf = vim.api.nvim_create_buf(false, true)
            vim.api.nvim_set_current_buf(buf)
            vim.bo[buf].filetype = "pi-chat-prompt"
            local saved_ve = vim.wo.virtualedit
            vim.wo.virtualedit = "onemore"
            local ok, err = pcall(function()
                local line = "/goal pa"
                vim.api.nvim_buf_set_lines(buf, 0, -1, false, { line })
                vim.api.nvim_win_set_cursor(0, { 1, #line })
                local start_col = Omnifunc.completefunc(1, "")
                assert.are.equal(6, start_col)
                local items = Omnifunc.completefunc(0, line:sub(start_col + 1))
                assert.are.equal(1, #items)
                assert.are.equal("pause", items[1].word)
                assert.are.equal("pause", items[1].abbr)
                assert.are.equal("[Pi] goal", items[1].menu)
                assert.are.equal("c", items[1].kind)
                assert.is_truthy(items[1].info:find("Pause", 1, true))
            end)
            vim.wo.virtualedit = saved_ve
            if vim.api.nvim_buf_is_valid(orig_buf) then
                vim.api.nvim_set_current_buf(orig_buf)
            end
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
            assert.is_true(ok, tostring(err))
        end)
    end)
end)
