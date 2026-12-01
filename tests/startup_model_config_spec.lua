-- `models.default` / `models.thinking` are applied to a session that starts
-- FRESH: never to a resumed session, never over a model someone else already
-- pinned, and never at all when both keys are nil — with both unset the
-- observable behaviour has to be exactly what it was before the apply existed.
--
-- The apply runs after the session's first `get_state`, model first (the level
-- list depends on the model), fire-and-forget: success is silent, a failure
-- warns once and never aborts the session start. These specs drive the session
-- manager against a stubbed Rpc: no real pi process, no provider call.

local Config = require("pi.config")
local Rpc = require("pi.rpc")
local Sessions = require("pi.sessions.manager")

Config.setup({})

local real_rpc = { start = Rpc.start, stop = Rpc.stop, send = Rpc.send }

--- Commands sent through the stub, in order.
local sent = {}
--- type -> fun(cmd): pi.RpcEvent; nil responder = never answered.
local responders = {}
--- vim.notify spy records.
local notes = {}

--- The backend's own choice for a brand-new conversation.
local STATE = {
    type = "response",
    success = true,
    data = {
        model = { provider = "qwen", id = "qwen3-max" },
        thinkingLevel = "off",
        messageCount = 0,
    },
}

--- Models the engine reports for a bare-id `models.default`.
local AVAILABLE = {
    { provider = "prov", id = "a", name = "Prov A" },
    { provider = "prov", id = "b", name = "Prov B" },
}

local function install_stub()
    sent = {}
    responders = {}
    notes = {}

    Rpc.start = function(self)
        self._job_id = 999
        return true
    end
    Rpc.stop = function(self)
        self._job_id = nil
        self._pending = {}
    end
    Rpc.send = function(self, cmd, callback)
        if not self._job_id then
            return false
        end
        if not cmd.id then
            cmd.id = self._tab .. ":" .. self._req_id
            self._req_id = self._req_id + 1
        end
        sent[#sent + 1] = vim.deepcopy(cmd)
        local responder = responders[cmd.type]
        if callback and responder then
            local res = responder(cmd)
            vim.schedule(function()
                callback(res)
            end)
        end
        return true
    end

    vim.notify = function(msg, level)
        notes[#notes + 1] = { msg = msg, level = level }
    end

    responders.get_commands = function()
        return { type = "response", success = true, data = { commands = {} } }
    end
    responders.get_state = function()
        return vim.deepcopy(STATE)
    end
    responders.get_available_models = function()
        return { type = "response", success = true, data = { models = AVAILABLE } }
    end
    responders.get_available_thinking_levels = function()
        return { type = "response", success = true, data = { levels = { "off", "low", "high" } } }
    end
    responders.set_model = function(cmd)
        return { type = "response", success = true, data = { provider = cmd.provider, id = cmd.modelId } }
    end
    responders.set_thinking_level = function()
        return { type = "response", success = true }
    end
end

local function restore_stub()
    Sessions.stop()
    Rpc.start = real_rpc.start
    Rpc.stop = real_rpc.stop
    Rpc.send = real_rpc.send
end

--- Wait until fn() is truthy; fail the spec with `what` otherwise.
local function wait_or_fail(fn, what)
    assert(vim.wait(3000, fn, 10), what)
end

--- Every request of `kind`, in send order.
---@param kind string
---@return table[]
local function requests(kind)
    local out = {}
    for _, cmd in ipairs(sent) do
        if cmd.type == kind then
            out[#out + 1] = cmd
        end
    end
    return out
end

--- Position of the first request of `kind` in the send log.
---@param kind string
---@return integer?
local function position(kind)
    for i, cmd in ipairs(sent) do
        if cmd.type == kind then
            return i
        end
    end
    return nil
end

--- Messages the plugin warned with.
---@return string[]
local function warnings()
    local out = {}
    for _, note in ipairs(notes) do
        if note.level == vim.log.levels.WARN then
            out[#out + 1] = note.msg
        end
    end
    return out
end

--- Create a fresh session and wait for its first `get_state` to be handled.
local function start_session()
    local session = Sessions.get_or_create()
    assert.is_not_nil(session)
    wait_or_fail(function()
        return session.pinned_model ~= nil
    end, "the session's first get_state was never handled")
    return session
end

describe("startup model config", function()
    before_each(function()
        install_stub()
        Config.setup({})
    end)

    after_each(function()
        restore_stub()
    end)

    it("applies nothing when both keys are unset", function()
        local session = start_session()
        assert.is_not_nil(session)
        assert.are.same({}, requests("set_model"))
        assert.are.same({}, requests("set_thinking_level"))
        assert.are.same({}, warnings())
    end)

    it("never applies anything from setup()", function()
        require("pi").setup({ models = { default = "prov/a", thinking = "high" } })
        assert.are.same({}, sent)
    end)

    it("sends the canonical provider/modelId form without a model-list round trip", function()
        Config.setup({ models = { default = "prov/a" } })
        local session = start_session()

        local reqs = requests("set_model")
        assert.are.same(1, #reqs)
        assert.are.same({ id = reqs[1].id, type = "set_model", provider = "prov", modelId = "a" }, reqs[1])
        -- No model-list round trip to resolve the id: the only list fetch is the
        -- post-switch provider-ambiguity refresh, i.e. it comes after.
        local model_at = position("set_model")
        local list_at = position("get_available_models")
        assert.is_true(
            list_at == nil or model_at < list_at,
            "the canonical provider/modelId form took a model-list round trip"
        )
        assert.are.same({}, requests("set_thinking_level"))
        assert.are.same({}, warnings())
        -- The pin follows the applied model, so :PiNewSession keeps it.
        wait_or_fail(function()
            return session.pinned_model and session.pinned_model.id == "a"
        end, "the applied model was not pinned")
    end)

    it("resolves a bare model id against the engine's model list", function()
        Config.setup({ models = { default = "b" } })
        start_session()

        local reqs = requests("set_model")
        assert.are.same(1, #reqs)
        assert.are.equal("prov", reqs[1].provider)
        assert.are.equal("b", reqs[1].modelId)
        assert.are.same({}, warnings())
    end)

    it("applies the thinking level after the model", function()
        Config.setup({ models = { default = "prov/a", thinking = "high" } })
        start_session()

        wait_or_fail(function()
            return position("set_thinking_level") ~= nil
        end, "the thinking level was never sent")

        local model_at = position("set_model")
        local thinking_at = position("set_thinking_level")
        assert.is_not_nil(model_at)
        assert.is_true(model_at < thinking_at, "the thinking level was sent before the model")

        local level = requests("set_thinking_level")[1]
        assert.are.equal("high", level.level)
        assert.are.same({}, warnings())
    end)

    it("applies a thinking level on its own", function()
        Config.setup({ models = { thinking = "low" } })
        start_session()

        wait_or_fail(function()
            return position("set_thinking_level") ~= nil
        end, "the thinking level was never sent")
        assert.are.same({}, requests("set_model"))
        assert.are.equal("low", requests("set_thinking_level")[1].level)
        assert.are.same({}, warnings())
    end)

    it("warns once for a model that matches nothing and still applies the level", function()
        Config.setup({ models = { default = "no-such-model", thinking = "high" } })
        local session = start_session()

        wait_or_fail(function()
            return position("set_thinking_level") ~= nil
        end, "the thinking level was never sent")
        assert.are.same({}, requests("set_model"))

        local warns = warnings()
        assert.are.same(1, #warns)
        assert.matches("Configured model not found", warns[1])
        -- The engine's own model stays in place.
        assert.are.same({ provider = "qwen", id = "qwen3-max" }, session.pinned_model)
    end)

    it("warns once with the valid levels for an unknown thinking level", function()
        Config.setup({ models = { thinking = "bogus" } })
        start_session()

        wait_or_fail(function()
            return #warnings() > 0
        end, "the unknown level was not reported")

        local warns = warnings()
        assert.are.same(1, #warns)
        assert.matches("Unknown thinking level", warns[1])
        assert.matches("off, low, high", warns[1])
        assert.are.same({}, requests("set_thinking_level"))
    end)

    it("never touches a resumed session", function()
        Config.setup({ models = { default = "prov/a", thinking = "high" } })
        local session = Sessions.get_or_create()
        assert.is_not_nil(session)
        -- `load_session` records the resumed file before its first get_state;
        -- the stub answers on the next tick, so this is the same window.
        session.session_file = vim.fn.tempname()
        wait_or_fail(function()
            return session.pinned_model ~= nil
        end, "the session's first get_state was never handled")

        assert.are.same({}, requests("set_model"))
        assert.are.same({}, requests("set_thinking_level"))
        assert.are.same({ provider = "qwen", id = "qwen3-max" }, session.pinned_model)
    end)

    it("never overrides a model its spawner already pinned", function()
        Config.setup({ models = { default = "prov/a", thinking = "high" } })
        local session = Sessions.get_or_create()
        assert.is_not_nil(session)
        session.pinned_config = { model = { provider = "parent", id = "inherited" } }
        wait_or_fail(function()
            return session.pinned_model ~= nil
        end, "the session's first get_state was never handled")

        assert.are.same({}, requests("set_model"))
        assert.are.same({}, requests("set_thinking_level"))
    end)

    it("warns once and keeps the session usable when set_model fails", function()
        Config.setup({ models = { default = "prov/gone" } })
        responders.set_model = function()
            return { type = "response", success = false, error = "Model not found: prov/gone" }
        end

        local session = start_session()
        wait_or_fail(function()
            return #warnings() > 0
        end, "the failed set_model was not reported")

        local warns = warnings()
        assert.are.same(1, #warns)
        assert.matches("Model not found: prov/gone", warns[1])
        -- Not a fatal path: the process keeps running and no pin was adopted.
        assert.is_true(session.rpc:is_running())
        assert.are.same({ provider = "qwen", id = "qwen3-max" }, session.pinned_model)
        -- The warning is not repeated by a later event.
        assert.is_false(vim.wait(100, function()
            return #warnings() > 1
        end))
    end)
end)
