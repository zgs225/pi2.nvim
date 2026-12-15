-- Thinking level selection against the backend's available levels (issue #81).
--
-- The picker used to hardcode the six-level list. RPC now exposes
-- `get_available_thinking_levels`; the picker lists only what the current
-- model supports, falls back to the built-in list when the fetch fails, and
-- warns without opening a picker when the model supports no thinking levels.

local Thinking = require("pi.thinking")
local Sessions = require("pi.sessions.manager")

---@type string[]
local sent = {}
---@type table<string, fun(cmd: table): table>
local responders = {}
---@type { msg: string, level: integer }[]
local notes = {}
---@type pi.Session[]
local refreshed = {}
local refresh_state_stub_installed = false
local original_refresh_state = nil

local fake_rpc = {
    send = function(_, cmd, callback)
        sent[#sent + 1] = vim.deepcopy(cmd)
        local responder = responders[cmd.type]
        if callback and responder then
            local res = responder(cmd)
            vim.schedule(function()
                callback(res)
            end)
        end
        return true
    end,
}

---@return table a minimal session whose rpc answers from `responders`
local function fake_session()
    return { rpc = fake_rpc }
end

local function reset()
    sent = {}
    responders = {}
    notes = {}
    refreshed = {}
    vim.notify = function(msg, level)
        notes[#notes + 1] = { msg = msg, level = level }
    end
    if not refresh_state_stub_installed then
        original_refresh_state = Sessions.refresh_state
        Sessions.refresh_state = function(session)
            refreshed[#refreshed + 1] = session
        end
        refresh_state_stub_installed = true
    end
end

local function restore_refresh_state()
    if refresh_state_stub_installed then
        Sessions.refresh_state = original_refresh_state
        refresh_state_stub_installed = false
    end
end

--- Wait until fn() is truthy; fail the spec with `what` otherwise.
local function wait_or_fail(fn, what)
    assert(vim.wait(3000, fn, 10), what)
end

--- Install a vim.ui.select stub that records calls and resolves via fn.
---@return { calls: table[], answer: fun(choice: string?) }
local function stub_select()
    local calls = {}
    local pending = nil ---@type fun(choice: string?)?
    local original = vim.ui.select
    vim.ui.select = function(items, opts, on_choice)
        calls[#calls + 1] = { items = items, opts = opts, on_choice = on_choice }
        pending = on_choice
    end
    return {
        calls = calls,
        answer = function(choice)
            local cb = pending
            pending = nil
            if cb then
                cb(choice)
            end
        end,
        restore = function()
            vim.ui.select = original
        end,
    }
end

describe("thinking levels", function()
    before_each(reset)
    after_each(restore_refresh_state)

    describe("with_available", function()
        it("calls fn with the backend's levels on success", function()
            responders.get_available_thinking_levels = function()
                return { type = "response", success = true, data = { levels = { "off", "medium", "high" } } }
            end
            local got
            Thinking.with_available(fake_session(), function(levels)
                got = levels
            end)
            wait_or_fail(function()
                return got ~= nil
            end, "with_available callback did not run")
            assert.are.same({ "off", "medium", "high" }, got)
        end)

        it("falls back to the built-in list when the fetch fails", function()
            responders.get_available_thinking_levels = function()
                return { type = "response", success = false, error = "boom" }
            end
            local got
            Thinking.with_available(fake_session(), function(levels)
                got = levels
            end)
            wait_or_fail(function()
                return got ~= nil
            end, "with_available callback did not run")
            assert.are.same({ "off", "minimal", "low", "medium", "high", "xhigh" }, got)
            assert.equal(1, #notes)
            assert.matches("boom", notes[1].msg)
            assert.matches("using defaults", notes[1].msg)
        end)

        it("warns and skips fn when the model supports no thinking levels", function()
            responders.get_available_thinking_levels = function()
                return { type = "response", success = true, data = { levels = {} } }
            end
            local called = false
            Thinking.with_available(fake_session(), function()
                called = true
            end)
            wait_or_fail(function()
                return #notes > 0
            end, "no warning was emitted")
            assert.is_false(called)
            assert.matches("does not support thinking", notes[1].msg)
        end)
    end)

    describe("select", function()
        it("opens the picker with the backend's levels and sends set_thinking_level", function()
            responders.get_available_thinking_levels = function()
                return { type = "response", success = true, data = { levels = { "off", "medium", "high" } } }
            end
            responders.set_thinking_level = function()
                return { type = "response", success = true }
            end
            local stub = stub_select()
            Thinking.select(fake_session())

            wait_or_fail(function()
                return #stub.calls > 0
            end, "picker did not open")
            assert.are.same({ "off", "medium", "high" }, stub.calls[1].items)
            assert.equal("Thinking level", stub.calls[1].opts.prompt)
            assert.equal("pi-thinking-level", stub.calls[1].opts.kind)

            stub.answer("high")
            assert.equal("set_thinking_level", sent[#sent].type)
            assert.equal("high", sent[#sent].level)
            stub.restore()
        end)

        it("falls back to the built-in list when the fetch fails", function()
            responders.get_available_thinking_levels = function()
                return { type = "response", success = false, error = "boom" }
            end
            local stub = stub_select()
            Thinking.select(fake_session())

            wait_or_fail(function()
                return #stub.calls > 0
            end, "picker did not open")
            assert.are.same({ "off", "minimal", "low", "medium", "high", "xhigh" }, stub.calls[1].items)
            stub.restore()
        end)

        it("does not open a picker when the model supports no thinking levels", function()
            responders.get_available_thinking_levels = function()
                return { type = "response", success = true, data = { levels = {} } }
            end
            local stub = stub_select()
            Thinking.select(fake_session())
            wait_or_fail(function()
                return #notes > 0
            end, "no warning was emitted")
            assert.equal(0, #stub.calls)
            assert.matches("does not support thinking", notes[1].msg)
            stub.restore()
        end)
    end)

    describe("cycle", function()
        it("pins the returned level and refreshes state on success", function()
            responders.cycle_thinking_level = function()
                return { type = "response", success = true, data = { level = "high" } }
            end
            local session = fake_session()
            Thinking.cycle(session)
            wait_or_fail(function()
                return #refreshed > 0
            end, "refresh_state was not called")
            assert.equal("cycle_thinking_level", sent[1].type)
            assert.equal("high", session.pinned_config.thinking_level)
            assert.equal(session, refreshed[1])
            assert.equal(0, #notes)
        end)

        it("warns and leaves the pin untouched when the cycle fails", function()
            responders.cycle_thinking_level = function()
                return { type = "response", success = false, error = "nope" }
            end
            local session = fake_session()
            session.pinned_config = { thinking_level = "low" }
            Thinking.cycle(session)
            wait_or_fail(function()
                return #notes > 0
            end, "no warning was emitted")
            assert.matches("does not support thinking", notes[1].msg)
            assert.equal("low", session.pinned_config.thinking_level)
            assert.equal(0, #refreshed)
        end)

        it("warns and leaves the pin untouched when data is nil", function()
            responders.cycle_thinking_level = function()
                return { type = "response", success = true }
            end
            local session = fake_session()
            session.pinned_config = { thinking_level = "low" }
            Thinking.cycle(session)
            wait_or_fail(function()
                return #notes > 0
            end, "no warning was emitted")
            assert.matches("does not support thinking", notes[1].msg)
            assert.equal("low", session.pinned_config.thinking_level)
            assert.equal(0, #refreshed)
        end)
    end)

    describe("set", function()
        it("sends set_thinking_level, pins the level, and refreshes state on success", function()
            responders.set_thinking_level = function()
                return { type = "response", success = true }
            end
            local session = fake_session()
            Thinking.set(session, "medium")
            wait_or_fail(function()
                return #refreshed > 0
            end, "refresh_state was not called")
            assert.equal("set_thinking_level", sent[1].type)
            assert.equal("medium", sent[1].level)
            assert.equal("medium", session.pinned_config.thinking_level)
            assert.equal(session, refreshed[1])
            assert.equal(0, #notes)
        end)

        it("warns and leaves the pin untouched when the set fails", function()
            responders.set_thinking_level = function()
                return { type = "response", success = false, error = "nope" }
            end
            local session = fake_session()
            session.pinned_config = { thinking_level = "low" }
            Thinking.set(session, "high")
            wait_or_fail(function()
                return #notes > 0
            end, "no warning was emitted")
            assert.matches("does not support thinking", notes[1].msg)
            assert.equal("low", session.pinned_config.thinking_level)
            assert.equal(0, #refreshed)
        end)
    end)
end)
