local Attention = require("pi.attention")
local Config = require("pi.config")
local Sessions = require("pi.sessions.manager")
local TerminalStatus = require("pi.terminal_status")

---@class TestTerminalStatusSession
---@field id string
---@field parent_id? string
---@field tab? integer
---@field chat? table
---@field _detached_busy? boolean
---@field _detached_compacting? boolean
---@field _detached_retrying? boolean

---@param opts? table
---@return TestTerminalStatusSession
local function make_session(opts)
    opts = opts or {}
    return {
        id = opts.id or "sess-1",
        parent_id = opts.parent_id,
        tab = opts.tab,
        chat = opts.chat,
        _detached_busy = opts.busy,
        _detached_compacting = opts.compacting,
        _detached_retrying = opts.retrying,
    }
end

---@param report table
---@return string
local function expected_b64(report)
    return vim.base64.encode(report)
end

---@param payload string
---@return table<string, string>
local function decode_wezterm_vars(payload)
    local vars = {}
    for name, encoded in payload:gmatch("\27%]1337;SetUserVar=([^=]+)=([^\27]*)\27\\") do
        vars[name] = vim.base64.decode(encoded)
    end
    return vars
end

---@param args string[]
---@param option string
---@return integer?
local function option_index(args, option)
    for i, value in ipairs(args) do
        if value == option then
            return i
        end
    end
    return nil
end

---@param args string[]
---@param option string
---@return boolean
local function has_unset(args, option)
    local index = option_index(args, option)
    if not index then
        return false
    end
    for i = math.max(1, index - 4), index - 1 do
        if args[i] == "-u" then
            return true
        end
    end
    return false
end

describe("terminal_status", function()
    local orig_attention_state
    local written
    local tmux_calls

    local function capture_transport()
        written = {}
        tmux_calls = {}
        TerminalStatus._set_writer(function(seq)
            written[#written + 1] = seq
        end)
        TerminalStatus._set_tmux_runner(function(args, opts)
            tmux_calls[#tmux_calls + 1] = { args = vim.deepcopy(args), opts = vim.deepcopy(opts) }
        end)
    end

    before_each(function()
        TerminalStatus._reset()
        Sessions._reset()
        Config.setup({})
        orig_attention_state = Attention.state
        Attention.state = function()
            return { total_count = 0 }
        end
        capture_transport()
        TerminalStatus._set_env({})
    end)

    after_each(function()
        Attention.state = orig_attention_state
        TerminalStatus._reset()
        Sessions._reset()
        Config.setup({})
    end)

    describe("_encode", function()
        it("encodes working reports with exact OSC 7501 + ST bytes", function()
            local seq = TerminalStatus._encode({ state = "working", app = "pi", msg = "Agent is working" })
            assert.equals("\27]7501;state=working:app=pi:msg=QWdlbnQgaXMgd29ya2luZw==\27\\", seq)
        end)

        it("encodes blocked permission reports with kind, app and base64 msg", function()
            local msg = "Agent needs confirmation — :PiAttention"
            local seq = TerminalStatus._encode({
                state = "blocked",
                kind = "permission",
                app = "pi",
                msg = msg,
            })
            assert.equals("\27]7501;state=blocked:kind=permission:app=pi:msg=" .. expected_b64(msg) .. "\27\\", seq)
        end)

        it("encodes error, idle and clear reports exactly", function()
            assert.equals(
                "\27]7501;state=error:app=pi:msg=" .. expected_b64("Agent failed: boom") .. "\27\\",
                TerminalStatus._encode({ state = "error", app = "pi", msg = "Agent failed: boom" })
            )
            assert.equals(
                "\27]7501;state=idle:app=pi:msg=SWRsZQ==\27\\",
                TerminalStatus._encode({ state = "idle", app = "pi", msg = "Idle" })
            )
            assert.equals("\27]7501;state=clear\27\\", TerminalStatus._encode({ state = "clear", app = "ignored" }))
        end)

        it("omits kind on non-blocked reports", function()
            local seq = TerminalStatus._encode({
                state = "done",
                kind = "permission",
                app = "pi",
                msg = "Agent finished — waiting for your input",
            })
            assert.is_nil(seq:find("kind=", 1, true))
        end)

        it("replaces control characters and newlines with spaces", function()
            local seq = TerminalStatus._encode({
                state = "error",
                app = "pi",
                msg = "\nline1\tline2\r\x00\x7fend  ",
            })
            local payload = seq:sub(11, -3) -- strip OSC prefix and ST
            local encoded = payload:match("msg=(.*)$")
            local decoded = vim.base64.decode(encoded)
            assert.equals("line1 line2   end", decoded)
            assert.is_nil(decoded:find("[%z\1-\31\127]"))
        end)

        it("replaces UTF-8 C1 controls without corrupting valid UTF-8", function()
            local msg = "中文 €\194\128\194\159 end"
            local seq = TerminalStatus._encode({ state = "idle", app = "pi", msg = msg })
            local encoded = seq:match("msg=(.-)\27\\$")
            local decoded = vim.base64.decode(encoded)
            assert.equals("中文 €   end", decoded)
            assert.is_truthy(decoded:find("中文", 1, true))
            assert.is_truthy(decoded:find("€", 1, true))
        end)

        it("truncates long messages on a UTF-8 boundary to at most 2048 bytes", function()
            local seq = TerminalStatus._encode({ state = "idle", app = "pi", msg = string.rep("a", 3000) })
            local decoded = vim.base64.decode(seq:match("msg=(.-)\27\\$"))
            assert.equals(2048, #decoded)
            assert.is_truthy(decoded:sub(-3) == "…")

            local cjk = string.rep("中", 1000)
            local seq_cjk = TerminalStatus._encode({ state = "idle", app = "pi", msg = cjk })
            local decoded_cjk = vim.base64.decode(seq_cjk:match("msg=(.-)\27\\$"))
            assert.is_true(#decoded_cjk <= 2048)
            assert.equals(string.rep("中", 681) .. "…", decoded_cjk)
        end)

        it("falls back to app=pi for invalid or missing app values", function()
            for _, app in ipairs({ "bad app!", "", string.rep("a", 33), "slash/app" }) do
                local seq = TerminalStatus._encode({ state = "idle", app = app, msg = "Idle" })
                assert.is_truthy(seq:find(":app=pi:msg=", 1, true))
            end
            local nil_app = TerminalStatus._encode({ state = "idle", msg = "Idle" })
            assert.is_truthy(nil_app:find(":app=pi:msg=", 1, true))
            local valid_app = TerminalStatus._encode({ state = "idle", app = "my-app_1.2+x", msg = "Idle" })
            assert.is_truthy(valid_app:find(":app=my-app_1.2+x:msg=", 1, true))
        end)
    end)

    describe("snapshot and state mapping", function()
        it("returns clear when there are no live sessions", function()
            local report = TerminalStatus.snapshot()
            assert.equals("clear", report.state)
            assert.is_nil(report.app)
        end)

        it("maps blocked permission kinds (diff/confirm) with the right labels", function()
            Sessions._register_for_test(make_session())
            Attention.state = function()
                return { total_count = 1, kinds = { diff = 1 } }
            end
            local diff = TerminalStatus.snapshot()
            assert.equals("blocked", diff.state)
            assert.equals("permission", diff.kind)
            assert.equals("Agent needs diff review — :PiAttention", diff.msg)

            Attention.state = function()
                return { total_count = 1, kinds = { confirm = 1, diff = 1 } }
            end
            local confirm = TerminalStatus.snapshot()
            assert.equals("blocked", confirm.state)
            assert.equals("permission", confirm.kind)
            assert.equals("Agent needs confirmation — :PiAttention", confirm.msg)
        end)

        it("maps blocked question kinds to the first present label in order", function()
            Sessions._register_for_test(make_session())
            local cases = {
                { kinds = { ask = 1, select = 1 }, label = "answers to questions" },
                { kinds = { select = 1, input = 1 }, label = "selection" },
                { kinds = { input = 1, editor = 1 }, label = "input" },
                { kinds = { editor = 1 }, label = "editor input" },
                { kinds = nil, label = "input" },
            }
            for _, case in ipairs(cases) do
                Attention.state = function()
                    return { total_count = 1, kinds = case.kinds }
                end
                local report = TerminalStatus.snapshot()
                assert.equals("blocked", report.state)
                assert.equals("question", report.kind)
                assert.equals("Agent needs " .. case.label .. " — :PiAttention", report.msg)
            end
        end)

        it("uses the multi-pending message and includes hidden attention requests", function()
            Sessions._register_for_test(make_session())
            Attention.state = function()
                return { total_count = 3, hidden_count = 1, kinds = { diff = 1, ask = 2 } }
            end
            local report = TerminalStatus.snapshot()
            assert.equals("blocked", report.state)
            assert.equals("permission", report.kind)
            assert.equals("Agent needs input (3 pending) — :PiAttention", report.msg)

            Attention.state = function()
                return { total_count = 1, hidden_count = 1, kinds = { ask = 1 } }
            end
            local hidden = TerminalStatus.snapshot()
            assert.equals("blocked", hidden.state)
            assert.equals("question", hidden.kind)
        end)

        it("reports working for detached busy/compacting/retrying flags and chat busy states", function()
            for _, flag in ipairs({ "busy", "compacting", "retrying" }) do
                Sessions._reset()
                Sessions._register_for_test(make_session({ [flag] = true }))
                local report = TerminalStatus.snapshot()
                assert.equals("working", report.state)
                assert.equals("Agent is working", report.msg)
            end

            local chat = {
                streaming = true,
                compacting = false,
                retrying = false,
                is_streaming = function(self)
                    return self.streaming
                end,
                is_compacting = function(self)
                    return self.compacting
                end,
                is_retrying = function(self)
                    return self.retrying
                end,
            }
            Sessions._reset()
            Sessions._register_for_test(make_session({ chat = chat }))
            assert.equals("working", TerminalStatus.snapshot().state)
            chat.streaming = false
            assert.equals("idle", TerminalStatus.snapshot().state)
            chat.compacting = true
            assert.equals("working", TerminalStatus.snapshot().state)
            chat.compacting = false
            chat.retrying = true
            assert.equals("working", TerminalStatus.snapshot().state)
        end)

        it("ignores chat busy states while history replay is active", function()
            local chat = {
                _history = { _replaying = true },
                is_streaming = function()
                    return true
                end,
                is_compacting = function()
                    return true
                end,
                is_retrying = function()
                    return true
                end,
            }
            Sessions._register_for_test(make_session({ chat = chat }))
            local report = TerminalStatus.snapshot()
            assert.equals("idle", report.state)
            assert.equals("Idle", report.msg)
        end)

        it("tracks unseen errors and done for top-level sessions", function()
            local session = make_session()
            Sessions._register_for_test(session)
            TerminalStatus.on_run_settle(session, { error = true, error_message = "boom\nsecond line" })
            local err = TerminalStatus.snapshot()
            assert.equals("error", err.state)
            assert.equals("Agent failed: boom", err.msg)

            TerminalStatus.on_run_settle(session, { error = true })
            local bare = TerminalStatus.snapshot()
            assert.equals("error", bare.state)
            assert.equals("Agent failed", bare.msg)

            TerminalStatus.on_run_settle(session, {})
            local done = TerminalStatus.snapshot()
            assert.equals("done", done.state)
            assert.equals("Agent finished — waiting for your input", done.msg)
        end)

        it("does not mark done when looking at the session, and clears unseen on run start", function()
            local current_tab = vim.api.nvim_get_current_tabpage()
            local focused = false
            local session = make_session({
                tab = current_tab,
                chat = {
                    has_focus = function()
                        return focused
                    end,
                },
            })
            Sessions._register_for_test(session)
            focused = true
            TerminalStatus.on_run_settle(session, {})
            assert.equals("idle", TerminalStatus.snapshot().state)

            focused = false
            TerminalStatus.on_run_settle(session, {})
            assert.equals("done", TerminalStatus.snapshot().state)
            TerminalStatus.on_run_start(session)
            assert.equals("idle", TerminalStatus.snapshot().state)
        end)

        it("treats aborted settles as idle and ignores subagent done/error", function()
            local top = make_session({ id = "top" })
            Sessions._register_for_test(top)
            TerminalStatus.on_run_settle(top, { aborted = true })
            assert.equals("idle", TerminalStatus.snapshot().state)

            local child = make_session({ id = "child", parent_id = "top" })
            Sessions._reset()
            Sessions._register_for_test(child)
            TerminalStatus.on_run_settle(child, {})
            assert.equals("idle", TerminalStatus.snapshot().state)
            TerminalStatus.on_run_settle(child, { error = true, error_message = "child failed" })
            assert.equals("idle", TerminalStatus.snapshot().state)

            local busy_child = make_session({ id = "child-busy", parent_id = "top", busy = true })
            Sessions._reset()
            Sessions._register_for_test(busy_child)
            assert.equals("working", TerminalStatus.snapshot().state)
        end)

        it("applies priority blocked > error > done > working > idle", function()
            local current_tab = vim.api.nvim_get_current_tabpage()
            local error_session = make_session({ id = "err", tab = current_tab })
            local done_session = make_session({ id = "done" })
            local busy_session = make_session({ id = "busy", busy = true })
            Sessions._register_for_test(error_session)
            Sessions._register_for_test(done_session)
            Sessions._register_for_test(busy_session)
            TerminalStatus.on_run_settle(error_session, { error = true, error_message = "bad" })
            TerminalStatus.on_run_settle(done_session, {})
            assert.equals("error", TerminalStatus.snapshot().state)

            Attention.state = function()
                return { total_count = 1, kinds = { ask = 1 } }
            end
            assert.equals("blocked", TerminalStatus.snapshot().state)

            Attention.state = function()
                return { total_count = 0 }
            end
            Sessions._reset()
            Sessions._register_for_test(done_session)
            Sessions._register_for_test(busy_session)
            TerminalStatus.on_run_settle(done_session, {})
            assert.equals("done", TerminalStatus.snapshot().state)

            Sessions._reset()
            Sessions._register_for_test(busy_session)
            Sessions._register_for_test(make_session({ id = "idle" }))
            assert.equals("working", TerminalStatus.snapshot().state)
        end)

        it("reads app from config at call time and falls back to pi", function()
            Sessions._register_for_test(make_session())
            Config.setup({ terminal_status = { app = "my-app_1.2" } })
            assert.equals("my-app_1.2", TerminalStatus.snapshot().app)
            Config.setup({ terminal_status = { app = "bad app!" } })
            assert.equals("pi", TerminalStatus.snapshot().app)
        end)
    end)

    describe("transport", function()
        it("writes the OSC 7501 payload through the injected writer", function()
            local session = make_session()
            Sessions._register_for_test(session)
            local report = TerminalStatus.refresh()
            assert.equals(1, #written)
            assert.equals("idle", report.state)
            assert.equals(TerminalStatus._encode(report), written[1])
            assert.is_truthy(written[1]:find("\27]7501;state=idle:app=pi:msg=SWRsZQ==\27\\", 1, true))
        end)

        it("deduplicates identical consecutive reports", function()
            local session = make_session()
            Sessions._register_for_test(session)
            TerminalStatus.refresh()
            TerminalStatus.refresh()
            assert.equals(1, #written)

            session._detached_busy = true
            TerminalStatus.refresh()
            TerminalStatus.refresh()
            assert.equals(2, #written)
            assert.is_truthy(written[2]:find("state=working", 1, true))
            local key = TerminalStatus._encode({ state = "working", app = "pi", msg = "Agent is working" })
            assert.equals(key, written[2])
        end)

        it("skips clear before anything was emitted and emits it after sessions close", function()
            TerminalStatus.refresh()
            assert.equals(0, #written)

            local session = make_session()
            Sessions._register_for_test(session)
            TerminalStatus.refresh()
            assert.equals(1, #written)

            Sessions._reset()
            TerminalStatus.refresh()
            assert.equals(2, #written)
            assert.equals("\27]7501;state=clear\27\\", written[2])
            TerminalStatus.refresh()
            assert.equals(2, #written)
        end)

        it("emits nothing when terminal_status.enabled is false", function()
            Config.setup({ terminal_status = { enabled = false } })
            Sessions._register_for_test(make_session())
            local report = TerminalStatus.refresh()
            assert.equals("idle", report.state)
            assert.equals(0, #written)
            assert.equals(0, #tmux_calls)
        end)

        it("still clears on shutdown when disabled after an earlier emit", function()
            Sessions._register_for_test(make_session())
            TerminalStatus.refresh()
            assert.equals(1, #written)
            Config.setup({ terminal_status = { enabled = false } })
            TerminalStatus.shutdown()
            assert.equals(2, #written)
            assert.equals("\27]7501;state=clear\27\\", written[2])
        end)

        it("wraps tmux passthrough with doubled ESC and calls the tmux runner", function()
            TerminalStatus._set_env({
                TMUX = "/tmp/tmux-1000/default,1,0",
                TMUX_PANE = "%7",
            })
            Sessions._register_for_test(make_session())
            local report = TerminalStatus.refresh()
            local raw = TerminalStatus._encode(report)
            assert.equals(1, #written)
            local payload = written[1]
            assert.equals(raw, payload:sub(1, #raw))
            local wrapped = "\27Ptmux;" .. raw:gsub("\27", "\27\27") .. "\27\\"
            assert.equals(raw .. wrapped, payload)

            assert.equals(1, #tmux_calls)
            local call = tmux_calls[1]
            assert.is_false(call.opts.sync)
            local args = call.args
            assert.equals("tmux", args[1])
            assert.equals("set-option", args[2])
            assert.is_true(vim.tbl_contains(args, ";"))
            assert.is_truthy(option_index(args, "@pi_status"))
            assert.is_truthy(option_index(args, "@pi_app"))
            assert.is_truthy(option_index(args, "@pi_msg"))
            assert.is_true(has_unset(args, "@pi_kind"))
            assert.is_truthy(vim.tbl_contains(args, "%7"))
        end)

        it("sends raw only when nested inside a Neovim terminal", function()
            TerminalStatus._set_env({
                TMUX = "/tmp/tmux-1000/default,1,0",
                TMUX_PANE = "%7",
                NVIM = "/tmp/nvim.sock",
                WEZTERM_PANE = "1",
            })
            Sessions._register_for_test(make_session())
            local report = TerminalStatus.refresh()
            local raw = TerminalStatus._encode(report)
            assert.equals(1, #written)
            assert.equals(raw, written[1])

            TerminalStatus._reset()
            Sessions._reset()
            capture_transport()
            TerminalStatus._set_env({
                TMUX = "/tmp/tmux-1000/default,1,0",
                TMUX_PANE = "%7",
                VIM_TERMINAL = "/dev/pts/9",
            })
            Sessions._register_for_test(make_session())
            TerminalStatus.refresh()
            assert.equals(TerminalStatus._encode(TerminalStatus.snapshot()), written[1])
        end)

        it("appends WezTerm SetUserVar OSC 1337 sequences with base64 values", function()
            TerminalStatus._set_env({ WEZTERM_PANE = "1" })
            Sessions._register_for_test(make_session())
            local report = TerminalStatus.refresh()
            local payload = written[1]
            assert.equals(1, #written)
            local vars = decode_wezterm_vars(payload)
            assert.equals("idle", vars.pi_status)
            assert.equals("", vars.pi_kind)
            assert.equals("Idle", vars.pi_msg)
            assert.is_truthy(payload:find("\27]1337;SetUserVar=pi_status=", 1, true))
            assert.equals(TerminalStatus._encode(report), payload:sub(1, #TerminalStatus._encode(report)))
        end)

        it("detects WezTerm via TERM_PROGRAM too and includes kind/msg for blocked", function()
            Attention.state = function()
                return { total_count = 1, kinds = { diff = 1 } }
            end
            TerminalStatus._set_env({ TERM_PROGRAM = "WezTerm" })
            Sessions._register_for_test(make_session())
            TerminalStatus.refresh()
            local vars = decode_wezterm_vars(written[1])
            assert.equals("blocked", vars.pi_status)
            assert.equals("permission", vars.pi_kind)
            assert.equals("Agent needs diff review — :PiAttention", vars.pi_msg)
        end)

        it("unsets empty tmux options and clears all four on clear", function()
            TerminalStatus._set_env({
                TMUX = "/tmp/tmux-1000/default,1,0",
                TMUX_PANE = "%7",
            })
            Sessions._register_for_test(make_session())
            TerminalStatus.refresh()
            local idle_args = tmux_calls[1].args
            assert.equals("tmux", idle_args[1])
            assert.equals("set-option", idle_args[2])
            assert.is_true(has_unset(idle_args, "@pi_kind"))
            assert.is_false(has_unset(idle_args, "@pi_msg"))
            assert.is_false(has_unset(idle_args, "@pi_status"))

            Sessions._reset()
            TerminalStatus.refresh()
            assert.equals(2, #tmux_calls)
            local clear_args = tmux_calls[2].args
            assert.equals("tmux", clear_args[1])
            assert.equals("set-option", clear_args[2])
            for _, option in ipairs({ "@pi_status", "@pi_kind", "@pi_msg", "@pi_app" }) do
                assert.is_true(has_unset(clear_args, option), option .. " must be unset")
            end
        end)

        it("skips the tmux wrapper and tmux runner when terminal_status.tmux is false", function()
            Config.setup({ terminal_status = { tmux = false } })
            TerminalStatus._set_env({
                TMUX = "/tmp/tmux-1000/default,1,0",
                TMUX_PANE = "%7",
            })
            Sessions._register_for_test(make_session())
            local report = TerminalStatus.refresh()
            assert.equals(1, #written)
            assert.equals(TerminalStatus._encode(report), written[1])
            assert.equals(0, #tmux_calls)
        end)

        it("emits no OSC 1337 SetUserVar when terminal_status.wezterm is false", function()
            Config.setup({ terminal_status = { wezterm = false } })
            TerminalStatus._set_env({ WEZTERM_PANE = "1" })
            Sessions._register_for_test(make_session())
            local report = TerminalStatus.refresh()
            assert.equals(1, #written)
            assert.equals(TerminalStatus._encode(report), written[1])
            assert.is_nil(written[1]:find("1337", 1, true))
            assert.is_nil(written[1]:find("SetUserVar", 1, true))
        end)

        it("default writer is a safe no-op in the headless test child", function()
            TerminalStatus._set_writer(nil)
            TerminalStatus._set_env({})
            assert.equals(0, #vim.api.nvim_list_uis())
            Sessions._register_for_test(make_session())
            local report
            local ok, err = pcall(function()
                report = TerminalStatus.refresh()
            end)
            assert.is_true(ok, tostring(err))
            assert.equals("idle", report.state)
            assert.equals(0, #written)
        end)

        it("shutdown emits a clear report and synchronously clears tmux options", function()
            TerminalStatus._set_env({
                TMUX = "/tmp/tmux-1000/default,1,0",
                TMUX_PANE = "%7",
            })
            Sessions._register_for_test(make_session())
            TerminalStatus.refresh()
            assert.equals(1, #written)
            assert.equals(1, #tmux_calls)

            TerminalStatus.shutdown()
            assert.equals(2, #written)
            local clear_raw = "\27]7501;state=clear\27\\"
            assert.equals(clear_raw, written[2]:sub(1, #clear_raw))
            assert.equals(2, #tmux_calls)
            assert.is_true(tmux_calls[2].opts.sync)
            assert.equals("tmux", tmux_calls[2].args[1])
            for _, option in ipairs({ "@pi_status", "@pi_kind", "@pi_msg", "@pi_app" }) do
                assert.is_true(has_unset(tmux_calls[2].args, option), option .. " must be unset")
            end

            TerminalStatus.refresh()
            assert.equals(2, #written)
        end)

        it("shutdown is a no-op when nothing was emitted", function()
            TerminalStatus.shutdown()
            assert.equals(0, #written)
            assert.equals(0, #tmux_calls)
        end)
    end)

    describe("focus and lifecycle", function()
        it("clears unseen done on TabEnter for the current tab's session", function()
            local current_tab = vim.api.nvim_get_current_tabpage()
            local session = make_session({ tab = current_tab })
            Sessions._register_for_test(session)
            TerminalStatus.on_run_settle(session, {})
            assert.equals("done", TerminalStatus.snapshot().state)

            TerminalStatus._on_focus_change("TabEnter")
            assert.equals("idle", TerminalStatus.snapshot().state)
        end)

        it("clears unseen on WinEnter only when the session's chat has focus", function()
            local current_tab = vim.api.nvim_get_current_tabpage()
            local focused = false
            local session = make_session({
                tab = current_tab,
                chat = {
                    has_focus = function()
                        return focused
                    end,
                },
            })
            Sessions._register_for_test(session)
            TerminalStatus.on_run_settle(session, {})
            assert.equals("done", TerminalStatus.snapshot().state)

            TerminalStatus._on_focus_change("WinEnter")
            assert.equals("done", TerminalStatus.snapshot().state)

            focused = true
            TerminalStatus._on_focus_change("WinEnter")
            assert.equals("idle", TerminalStatus.snapshot().state)
        end)

        it("setup_autocmds creates the group, is idempotent and emits nothing", function()
            TerminalStatus.setup_autocmds()
            assert.equals(0, #written)
            assert.equals(0, #tmux_calls)
            local autocmds = vim.api.nvim_get_autocmds({ group = "PiTerminalStatus" })
            local count = #autocmds
            assert.is_true(count >= 3)
            local events = {}
            for _, autocmd in ipairs(autocmds) do
                events[autocmd.event] = true
            end
            assert.is_true(events.TabEnter and events.WinEnter and events.VimLeavePre)

            TerminalStatus.setup_autocmds()
            assert.equals(count, #vim.api.nvim_get_autocmds({ group = "PiTerminalStatus" }))
        end)

        it("WinEnter autocmd clears unseen through the installed group", function()
            local current_tab = vim.api.nvim_get_current_tabpage()
            local focused = false
            local session = make_session({
                tab = current_tab,
                chat = {
                    has_focus = function()
                        return focused
                    end,
                },
            })
            Sessions._register_for_test(session)
            TerminalStatus.setup_autocmds()
            TerminalStatus.on_run_settle(session, {})
            assert.equals("done", TerminalStatus.snapshot().state)
            focused = true
            vim.api.nvim_exec_autocmds("WinEnter", { group = "PiTerminalStatus" })
            assert.equals("idle", TerminalStatus.snapshot().state)
        end)

        it("schedule coalesces synchronous refreshes into one emitted report", function()
            Sessions._register_for_test(make_session())
            TerminalStatus.schedule()
            TerminalStatus.schedule()
            assert.equals(0, #written)
            assert.is_true(vim.wait(1000, function()
                return #written == 1
            end, 5))
            assert.equals(1, #written)
            assert.is_truthy(written[1]:find("state=idle", 1, true))
        end)
    end)
end)
