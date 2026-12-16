-- Integration: pi.terminal_status wired into config, attention and the session
-- manager lifecycle. Drives the real manager against a stubbed Rpc and captures
-- OSC 7501 writes through the injected writer (no pi process, no env, no tty).

local Attention = require("pi.attention")
local Config = require("pi.config")
local Rpc = require("pi.rpc")
local Sessions = require("pi.sessions.manager")
local SessionsList = require("pi.ui.sessions")
local TerminalStatus = require("pi.terminal_status")

Config.setup({})

local real_rpc = {
    start = Rpc.start,
    stop = Rpc.stop,
    send = Rpc.send,
    log_unhandled = Rpc.log_unhandled,
}
local real_request_refresh = SessionsList.request_refresh
local real_notify = vim.notify

--- OSC 7501 payloads written during the current test.
local emitted = {} ---@type string[]

--- Decode one OSC 7501 sequence written by the module into its fields.
---@param seq string
---@return table<string, string>?
local function decode_report(seq)
    local body = seq:match("\27%]7501;(.-)\27\\")
    if not body then
        return nil
    end
    local report = {} ---@type table<string, string>
    for key, value in body:gmatch("([%w_]+)=([^:]*)") do
        report[key] = value
    end
    if report.msg then
        report.msg = vim.base64.decode(report.msg)
    end
    return report
end

---@return table<string, string>?
local function last_report()
    for i = #emitted, 1, -1 do
        local report = decode_report(emitted[i])
        if report then
            return report
        end
    end
    return nil
end

---@param pred fun(): boolean
---@param what string
local function wait_for(pred, what)
    assert(vim.wait(2000, pred, 10), what)
end

---@param state string
---@return table<string, string>
local function wait_state(state)
    wait_for(function()
        local report = last_report()
        return report ~= nil and report.state == state
    end, "expected terminal status " .. state .. ", got " .. tostring(last_report() and last_report().state))
    return assert(last_report())
end

local function install_stubs()
    Rpc.start = function(self)
        self._job_id = 999
        return true
    end
    Rpc.stop = function(self)
        self._job_id = nil
        self._pending = {}
    end
    Rpc.send = function(self, cmd, callback)
        if cmd.type == "get_messages" and callback then
            vim.schedule(function()
                callback({ success = true, data = { messages = {} } })
            end)
        end
        return true
    end
    Rpc.log_unhandled = function() end
    SessionsList.request_refresh = function() end
    vim.notify = function() end
end

local function restore_stubs()
    Rpc.start = real_rpc.start
    Rpc.stop = real_rpc.stop
    Rpc.send = real_rpc.send
    Rpc.log_unhandled = real_rpc.log_unhandled
    SessionsList.request_refresh = real_request_refresh
    vim.notify = real_notify
end

--- Feed events through the manager's installed RPC handler.
---@param session pi.Session
---@param msg pi.RpcEvent
local function feed(session, msg)
    local handler = session.rpc._handler
    assert.truthy(handler, "handler not installed")
    handler(msg)
end

describe("terminal status integration", function()
    local tab = nil ---@type integer?
    local session ---@type pi.Session?

    before_each(function()
        Sessions._reset()
        Attention._reset()
        TerminalStatus._reset()
        emitted = {}
        TerminalStatus._set_writer(function(seq)
            emitted[#emitted + 1] = seq
        end)
        TerminalStatus._set_env({})
        TerminalStatus.setup_autocmds()
        install_stubs()

        local tabs = vim.api.nvim_list_tabpages()
        vim.cmd("tabnew")
        tab = vim.api.nvim_get_current_tabpage()
        assert.is_true(#vim.api.nvim_list_tabpages() > #tabs, "tab must be created")
        session = Sessions.get_or_create({ layout = "split" })
        assert.truthy(session, "session creation failed")
    end)

    after_each(function()
        TerminalStatus._reset()
        Attention._reset()
        Sessions._reset()
        restore_stubs()
        if tab then
            local tabs = vim.api.nvim_list_tabpages()
            if #tabs > 1 then
                vim.api.nvim_set_current_tabpage(tabs[1])
            end
            pcall(vim.api.nvim_tabpage_close, tab)
        end
    end)

    it("reports idle when a session is opened before the first agent event", function()
        local report = wait_state("idle")
        assert.are.equal("Idle", report.msg)
    end)

    it("reports idle when a detached session is created", function()
        wait_state("idle")
        Sessions.close_session(session)
        wait_state("clear")

        local child = Sessions.create_detached(tab, { subagent = true })
        assert.truthy(child, "detached session creation failed")
        local report = wait_state("idle")
        assert.are.equal("Idle", report.msg)

        Sessions.close_session(child)
        wait_state("clear")
    end)

    it("reports working, blocked permission/question, and returns to working", function()
        assert.is_true(Config.options.terminal_status.enabled)
        assert.are.equal("pi", Config.options.terminal_status.app)

        feed(session, { type = "agent_start" })
        local working = wait_state("working")
        assert.are.equal("pi", working.app)

        Attention.present(session, {
            id = "req-confirm",
            method = "confirm",
            title = "Confirm?",
            message = "Proceed?",
        }, { force_queue = true })
        assert.are.equal(1, Attention.state().kinds.confirm)

        local blocked = wait_state("blocked")
        assert.are.equal("permission", blocked.kind)
        assert.truthy(blocked.msg:find("Agent needs confirmation", 1, true))

        Attention.clear_session(session)
        wait_state("working")

        Attention.present(session, {
            id = "req-select",
            method = "select",
            title = "Pick one",
            options = { "a", "b" },
        }, { force_queue = true })
        assert.are.equal(1, Attention.state().kinds.select)

        blocked = wait_state("blocked")
        assert.are.equal("question", blocked.kind)
        assert.truthy(blocked.msg:find("Agent needs selection", 1, true))

        Attention.clear_session(session)
        wait_state("working")
    end)

    it("reports an errored settle with the decoded error message and clears on a new run", function()
        feed(session, { type = "agent_start" })
        wait_state("working")

        feed(session, {
            type = "message_end",
            message = { role = "assistant", content = {}, stopReason = "error", errorMessage = "boom" },
        })
        feed(session, { type = "agent_end", messages = {} })
        feed(session, { type = "agent_settled" })

        local report = wait_state("error")
        assert.truthy(report.msg:find("boom", 1, true), "error message must decode into the report")

        feed(session, { type = "agent_start" })
        wait_state("working")
    end)

    it("reports done for an unseen settled session and idle after tab focus", function()
        feed(session, { type = "agent_start" })
        wait_state("working")

        feed(session, { type = "agent_end", messages = {} })
        feed(session, { type = "agent_settled" })
        local report = wait_state("done")
        assert.truthy(report.msg:find("Agent finished", 1, true))

        TerminalStatus._on_focus_change("TabEnter")
        wait_state("idle")
    end)

    it("does not report done when the run was aborted", function()
        feed(session, { type = "agent_start" })
        wait_state("working")

        feed(session, { type = "agent_end", messages = {} })
        feed(session, { type = "agent_settled", aborted = true })
        wait_state("idle")
        for _, seq in ipairs(emitted) do
            local report = decode_report(seq)
            if report then
                assert.are_not.equal("done", report.state, "aborted settle must not mark done")
            end
        end
    end)

    it("reports clear after close_session", function()
        feed(session, { type = "agent_start" })
        wait_state("working")

        Sessions.close_session(session)
        wait_state("clear")
    end)

    it("reports clear after stop()", function()
        feed(session, { type = "agent_start" })
        wait_state("working")

        Sessions.stop()
        wait_state("clear")
    end)

    it("reports clear after the backend process exits", function()
        feed(session, { type = "agent_start" })
        wait_state("working")

        feed(session, { type = "_process_exit", code = 0 })
        wait_state("clear")
    end)

    it("emits clear on VimLeavePre", function()
        feed(session, { type = "agent_start" })
        wait_state("working")

        vim.api.nvim_exec_autocmds("VimLeavePre", {})
        wait_state("clear")
    end)
end)
