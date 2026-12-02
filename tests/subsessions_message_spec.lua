-- Contract of lua/pi/subsessions/message.lua: the `message_subagent` host
-- action. It only ever addresses a run that already exists (`steer` /
-- `follow_up`), never a bare `prompt` -- starting a run belongs to
-- `dispatch_subagents`, and the tests below hold that line in every branch.

local Config = require("pi.config")
local Manifest = require("pi.subsessions.manifest")
local Message = require("pi.subsessions.message")
local Sessions = require("pi.sessions.manager")

local TARGET = "child-1"
local PARENT_ID = "parent-1"
-- pi's rejection text for a prompt that arrives mid-stream; the module matches
-- it loosely (lowercased substring) to justify one follow-up retry.
local BUSY_REJECTION =
    "Agent is already processing. Specify streamingBehavior ('steer' or 'followUp') to queue the message."

describe("subsessions.message", function()
    local real_path
    local real_get_by_id
    local real_subagent
    local tmp

    before_each(function()
        tmp = vim.fn.tempname() .. "-message-manifest.json"
        real_path = Manifest.path
        real_get_by_id = Sessions.get_by_id
        real_subagent = Config.options.subagent
        Manifest._reset()
        Manifest.path = function()
            return tmp
        end
        Config.options.subagent = vim.tbl_extend("force", {}, real_subagent or {}, {
            max_messages_per_run = 5,
            message_default_mode = "steer",
        })
    end)

    after_each(function()
        Manifest.path = real_path
        Sessions.get_by_id = real_get_by_id
        Config.options.subagent = real_subagent
        Manifest._reset()
        os.remove(tmp)
    end)

    --- Row as `dispatch_subagents` writes it, plus per-test run accounting.
    ---@param overrides? table
    local function row(overrides)
        local entry = {
            parent_id = PARENT_ID,
            name = TARGET,
            task_prompt = "task",
            config = {},
            status = "active",
            created_at = Manifest.iso_now(),
            last_active_at = Manifest.iso_now(),
        }
        for k, v in pairs(overrides or {}) do
            entry[k] = v
        end
        Manifest.upsert(TARGET, entry)
        return entry
    end

    ---@return table
    local function parent()
        return { id = PARENT_ID, cwd = tmp .. "-workspace" }
    end

    --- Records every command; replies are popped in order, then default to ok.
    ---@param replies? table[]
    local function fake_rpc(replies)
        replies = replies or {}
        local rpc = { sent = {} }
        function rpc:is_running()
            return true
        end
        function rpc:send(cmd, cb)
            self.sent[#self.sent + 1] = cmd
            local reply = table.remove(replies, 1) or { success = true, data = {} }
            if cb then
                cb(reply)
            end
            return true
        end
        return rpc
    end

    ---@param child table
    local function stub_child(child)
        Sessions.get_by_id = function(id)
            if id == TARGET then
                return child
            end
            return nil
        end
    end

    --- Run `handle` and return the result handed to `done`.
    ---@param params table
    ---@param p? any
    ---@return table result
    local function run(params, p)
        local captured
        Message.handle(p == nil and parent() or p, params, function(res)
            captured = res
        end)
        assert.is_table(captured)
        return captured
    end

    ---@param cmds table[]
    ---@return table[]
    local function types_of(cmds)
        local out = {}
        for _, cmd in ipairs(cmds) do
            out[#out + 1] = cmd.type
        end
        return out
    end

    describe("normalize", function()
        it("rejects a non-table request", function()
            local req, err = Message.normalize("nope")
            assert.is_nil(req)
            assert.equals("invalid request", err.error)
        end)

        it("requires a non-empty target", function()
            local req, err = Message.normalize({ message = "hi" })
            assert.is_nil(req)
            assert.equals("target required", err.error)
            req, err = Message.normalize({ target = "", message = "hi" })
            assert.is_nil(req)
            assert.equals("target required", err.error)
        end)

        it("requires a non-empty message", function()
            local req, err = Message.normalize({ target = TARGET })
            assert.is_nil(req)
            assert.equals("message required", err.error)
            req, err = Message.normalize({ target = TARGET, message = "" })
            assert.is_nil(req)
            assert.equals("message required", err.error)
        end)

        it("accepts MAX_CHARS but rejects one character more", function()
            local ok = Message.normalize({ target = TARGET, message = string.rep("a", Message.MAX_CHARS) })
            assert.equals(Message.MAX_CHARS, #ok.message)
            local req, err = Message.normalize({ target = TARGET, message = string.rep("a", Message.MAX_CHARS + 1) })
            assert.is_nil(req)
            assert.equals(("message too long (max %d characters)"):format(Message.MAX_CHARS), err.error)
        end)

        it("rejects an unknown mode", function()
            local req, err = Message.normalize({ target = TARGET, message = "hi", mode = "prompt" })
            assert.is_nil(req)
            assert.equals("mode must be 'steer' or 'queue'", err.error)
        end)

        it("defaults the mode from subagent.message_default_mode", function()
            Config.options.subagent.message_default_mode = "queue"
            local req = Message.normalize({ target = TARGET, message = "hi" })
            assert.equals("queue", req.mode)
            Config.options.subagent.message_default_mode = "steer"
            req = Message.normalize({ target = TARGET, message = "hi" })
            assert.equals("steer", req.mode)
        end)
    end)

    describe("command", function()
        it("maps steer to steer and queue to follow_up", function()
            assert.same({ type = "steer", message = "m" }, Message.command("steer", "m"))
            assert.same({ type = "follow_up", message = "m" }, Message.command("queue", "m"))
        end)
    end)

    describe("is_busy_rejection", function()
        it("matches 'already processing' case-insensitively", function()
            assert.is_true(Message.is_busy_rejection(BUSY_REJECTION))
            assert.is_true(Message.is_busy_rejection("ALREADY PROCESSING"))
        end)

        it("is false for other text and non-strings", function()
            assert.is_false(Message.is_busy_rejection("rpc channel closed"))
            assert.is_false(Message.is_busy_rejection(nil))
            assert.is_false(Message.is_busy_rejection({}))
        end)
    end)

    describe("sent_this_run", function()
        it("is zero for a missing entry", function()
            assert.equals(0, Message.sent_this_run(nil))
        end)

        it("is zero when the generations differ (a new run has a fresh budget)", function()
            assert.equals(
                0,
                Message.sent_this_run({ run_generation = 4, message_generation = 3, message_count_run = 7 })
            )
        end)

        it("is zero for a missing or negative count", function()
            assert.equals(0, Message.sent_this_run({ run_generation = 2 }))
            assert.equals(
                0,
                Message.sent_this_run({ run_generation = 2, message_generation = 2, message_count_run = -1 })
            )
        end)

        it("returns the count of the current run", function()
            assert.equals(
                3,
                Message.sent_this_run({ run_generation = 2, message_generation = 2, message_count_run = 3 })
            )
        end)
    end)

    describe("check_cap", function()
        it("refuses at the cap with a hint", function()
            local entry = { run_generation = 1, message_generation = 1, message_count_run = 2 }
            local err = Message.check_cap(entry, 2)
            assert.equals("message limit reached for this run (2)", err.error)
            assert.is_string(err.hint)
        end)

        it("allows below the cap and when the cap is disabled", function()
            local entry = { run_generation = 1, message_generation = 1, message_count_run = 1 }
            assert.is_nil(Message.check_cap(entry, 2))
            assert.is_nil(Message.check_cap(entry, 0))
        end)
    end)

    describe("receipt", function()
        it("records time, mode, count and generation", function()
            local patch = Message.receipt({ run_generation = 3 }, "steer", "handled", false)
            assert.is_string(patch.last_message_at)
            assert.equals("steer", patch.last_message_mode)
            assert.equals(1, patch.message_count_run)
            assert.equals(3, patch.message_generation)
            assert.equals("handled", patch.last_message_disposition)
            -- not downgraded: the field is REMOVED from the row, not set false
            assert.equals(Manifest.REMOVE, patch.last_message_downgraded)
        end)

        it("increments the count of the current run and restarts after a revive", function()
            local same = Message.receipt(
                { run_generation = 3, message_generation = 3, message_count_run = 1 },
                "queue",
                nil,
                false
            )
            assert.equals(2, same.message_count_run)
            local revived = Message.receipt(
                { run_generation = 4, message_generation = 3, message_count_run = 7 },
                "queue",
                nil,
                false
            )
            assert.equals(1, revived.message_count_run)
            assert.equals(4, revived.message_generation)
        end)

        it("omits the disposition unless it is a non-empty string", function()
            assert.is_nil(Message.receipt({ run_generation = 1 }, "steer", nil, false).last_message_disposition)
            assert.is_nil(Message.receipt({ run_generation = 1 }, "steer", "", false).last_message_disposition)
        end)

        it("marks a downgrade when told to", function()
            assert.is_true(Message.receipt({ run_generation = 1 }, "queue", "queued", true).last_message_downgraded)
        end)
    end)

    describe("handle target resolution", function()
        it("refuses a nil parent with 'no active session'", function()
            local res = run({ target = TARGET, message = "hi" }, false)
            assert.equals("no active session", res.error)
        end)

        it("refuses an unknown target", function()
            row()
            local res = run({ target = "child-missing", message = "hi" })
            assert.equals("sub-agent not found", res.error)
        end)

        it("refuses a child of another lineage", function()
            row({ parent_id = "someone-else" })
            local res = run({ target = TARGET, message = "hi" })
            assert.equals("sub-agent not found", res.error)
        end)

        it("refuses a non-entry key", function()
            row({ parent_id = PARENT_ID })
            Manifest.upsert("__meta", { parent_id = PARENT_ID })
            local res = run({ target = "__meta", message = "hi" })
            assert.equals("sub-agent not found", res.error)
        end)
    end)

    describe("host bridge wiring", function()
        -- The extension addresses the host by action name, and `handle_host` is
        -- the only place that name is dispatched: a rename on either side would
        -- otherwise fail silently (no tool, no error) and no unit test of
        -- `Message` alone could see it.
        it("routes the message_subagent action to Message.handle", function()
            row()
            local captured
            require("pi.subsessions").handle_host(
                parent(),
                '{"action":"message_subagent","params":{"target":"child-missing","message":"hi"}}',
                function(res)
                    captured = res
                end
            )
            assert.is_table(captured)
            assert.equals("sub-agent not found", captured.error)
        end)
    end)

    describe("delivery", function()
        it("sends immediately when _detached_busy is true (no get_state probe)", function()
            row({ run_generation = 1 })
            local rpc = fake_rpc({ { success = true, data = { disposition = "handled" } } })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi", mode = "steer" })
            assert.is_true(res.ok)
            assert.equals(TARGET, res.target)
            assert.equals("steer", res.mode)
            assert.equals("handled", res.disposition)
            assert.same({ "steer" }, types_of(rpc.sent))
        end)

        it("probes get_state once and delivers when the child is streaming", function()
            row({ run_generation = 1 })
            local rpc = fake_rpc({
                { success = true, data = { isStreaming = true } },
                { success = true, data = { disposition = "queued" } },
            })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = false })
            local res = run({ target = TARGET, message = "hi", mode = "queue" })
            assert.is_true(res.ok)
            assert.equals("queued", res.disposition)
            assert.same({ "get_state", "follow_up" }, types_of(rpc.sent))
        end)

        it("refuses an idle child instead of starting a run, after the probe", function()
            row({ run_generation = 1 })
            local rpc = fake_rpc({ { success = true, data = { isStreaming = false } } })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = false })
            local res = run({ target = TARGET, message = "hi" })
            assert.equals("sub-agent is not running", res.error)
            assert.is_truthy(res.hint:find("dispatch_subagents", 1, true))
            -- only the probe: no steer/follow_up/prompt follows a not-running answer
            assert.same({ "get_state" }, types_of(rpc.sent))
        end)

        it("refuses a child without an rpc and sends nothing", function()
            row({ run_generation = 1 })
            stub_child({ id = TARGET })
            local res = run({ target = TARGET, message = "hi" })
            assert.equals("sub-agent is not running", res.error)
            assert.is_truthy(res.hint:find("dispatch_subagents", 1, true))
        end)

        it("refuses a child whose rpc is not running and sends nothing", function()
            row({ run_generation = 1 })
            local rpc = fake_rpc()
            rpc.is_running = function()
                return false
            end
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi" })
            assert.equals("sub-agent is not running", res.error)
            assert.same({}, rpc.sent)
        end)

        it("downgrades a busy steer to exactly one follow_up", function()
            row({ run_generation = 1 })
            local rpc = fake_rpc({
                { success = false, error = BUSY_REJECTION },
                { success = true, data = { disposition = "queued" } },
            })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi", mode = "steer" })
            assert.is_true(res.ok)
            assert.equals("queue", res.mode)
            assert.is_true(res.downgraded)
            assert.same({ "steer", "follow_up" }, types_of(rpc.sent))
            -- the receipt reports the mode actually used, plus its downgrade flag
            local entry = Manifest.load()[TARGET]
            assert.equals("queue", entry.last_message_mode)
            assert.is_true(entry.last_message_downgraded)
        end)

        it("refuses without a retry when a non-busy failure comes back", function()
            row({ run_generation = 1 })
            local rpc = fake_rpc({ { success = false, error = "rpc channel closed" } })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi", mode = "steer" })
            assert.equals("message not accepted: rpc channel closed", res.error)
            assert.same({ "steer" }, types_of(rpc.sent))
        end)

        it("never sends a prompt, in any scenario", function()
            -- the invariant: a prompt on a settled child would START a run, which
            -- this module promises never to do
            local scenarios = {
                -- busy child, steer
                function(rpc)
                    stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
                    return { target = TARGET, message = "hi", mode = "steer" }
                end,
                -- busy child, queue
                function(rpc)
                    stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
                    return { target = TARGET, message = "hi", mode = "queue" }
                end,
                -- flag idle, backend streaming
                function(rpc)
                    stub_child({ id = TARGET, rpc = rpc, _detached_busy = false })
                    return { target = TARGET, message = "hi", mode = "steer" }
                end,
                -- flag idle, backend idle
                function(rpc)
                    stub_child({ id = TARGET, rpc = rpc, _detached_busy = false })
                    return { target = TARGET, message = "hi", mode = "queue" }
                end,
            }
            for i, setup_scenario in ipairs(scenarios) do
                Manifest._reset()
                Manifest.path = function()
                    return tmp
                end
                row({ run_generation = i })
                -- reply 1: get_state (streaming) for the probed scenarios;
                -- reply 2: a busy rejection so the downgrade path runs too
                local rpc = fake_rpc({
                    { success = true, data = { isStreaming = true } },
                    { success = false, error = BUSY_REJECTION },
                    { success = true, data = { disposition = "queued" } },
                })
                run(setup_scenario(rpc))
                assert.is_true(#rpc.sent > 0)
                for _, cmd in ipairs(rpc.sent) do
                    assert.are_not.equals("prompt", cmd.type)
                end
            end
        end)
    end)

    describe("receipt persisted by handle", function()
        it("patches the manifest row on success", function()
            row({ run_generation = 3, message_generation = 3, message_count_run = 1 })
            local rpc = fake_rpc({ { success = true, data = { disposition = "started" } } })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi", mode = "steer" })
            assert.is_true(res.ok)
            local entry = Manifest.load()[TARGET]
            assert.is_string(entry.last_message_at)
            assert.equals("steer", entry.last_message_mode)
            assert.equals("started", entry.last_message_disposition)
            assert.equals(2, entry.message_count_run)
            assert.equals(3, entry.message_generation)
            assert.is_nil(entry.last_message_downgraded)
        end)

        it("resets the count to 1 when the row belongs to an older run", function()
            row({ run_generation = 4, message_generation = 3, message_count_run = 7 })
            local rpc = fake_rpc({ { success = true, data = { disposition = "queued" } } })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi", mode = "queue" })
            assert.is_true(res.ok)
            local entry = Manifest.load()[TARGET]
            assert.equals(1, entry.message_count_run)
            assert.equals(4, entry.message_generation)
        end)
    end)

    describe("cap enforcement", function()
        it("refuses at subagent.max_messages_per_run and sends nothing", function()
            Config.options.subagent.max_messages_per_run = 2
            row({ run_generation = 1, message_generation = 1, message_count_run = 2 })
            local rpc = fake_rpc()
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi" })
            assert.equals("message limit reached for this run (2)", res.error)
            assert.is_string(res.hint)
            assert.same({}, rpc.sent)
        end)

        it("allows the message while under the cap", function()
            Config.options.subagent.max_messages_per_run = 2
            row({ run_generation = 1, message_generation = 1, message_count_run = 1 })
            local rpc = fake_rpc({ { success = true, data = { disposition = "handled" } } })
            stub_child({ id = TARGET, rpc = rpc, _detached_busy = true })
            local res = run({ target = TARGET, message = "hi" })
            assert.is_true(res.ok)
            assert.equals(2, Manifest.load()[TARGET].message_count_run)
        end)
    end)
end)
