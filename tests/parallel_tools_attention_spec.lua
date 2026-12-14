-- Parallel tool calls — attention foreground dialog slot (L1 case 9, I4).
--
-- Two extension_ui_request selects arriving in one tick (the two concurrent
-- subagent tool calls) must not both open: at most one blocking dialog is on
-- screen globally, the second queues, and answering/closing the first
-- auto-opens the second. Counts include the shown (active) request plus queued
-- ones exactly once; clear_session cancels its queue and frees the slot;
-- on_hide frees the slot without popping a different dialog and keeps the
-- minimized request hidden with its draft.

describe("parallel tool calls: attention single slot", function()
    local Attention = require("pi.attention")
    local Config = require("pi.config")
    local Sessions = require("pi.sessions.manager")
    local Dialog = require("pi.ui.dialog")
    local Diff = require("pi.ui.diff")

    local dialog_calls
    local dialog_events
    local ask_open_calls
    local ask_decode_calls
    local diff_open
    local orig_select
    local orig_confirm
    local orig_input
    local orig_diff_open
    local orig_diff_is_open
    local orig_notify

    ---@param id string
    ---@param title string
    ---@param options? string[]
    ---@return pi.RpcEvent
    local function select_event(id, title, options)
        return {
            id = id,
            method = "select",
            title = title,
            options = options or { "a", "b" },
        }
    end

    ---@param id string
    ---@param title? string
    ---@param timeout? integer
    ---@return pi.RpcEvent
    local function confirm_event(id, title, timeout)
        return {
            id = id,
            method = "confirm",
            title = title or "Confirm?",
            message = "Proceed?",
            timeout = timeout,
        }
    end

    ---@param id string
    ---@param title? string
    ---@param timeout? integer
    ---@return pi.RpcEvent
    local function input_event(id, title, timeout)
        return {
            id = id,
            method = "input",
            title = title or "Input",
            timeout = timeout,
        }
    end

    ---@param id string
    ---@return pi.RpcEvent
    local function diff_event(id)
        return {
            id = id,
            method = "select",
            title = vim.json.encode({
                prompt = "write x",
                toolName = "write",
                toolInput = { path = "x", content = "new" },
            }),
        }
    end

    ---@param id string
    ---@return pi.RpcEvent
    local function ask_event(id)
        return {
            id = id,
            method = "select",
            title = "__pi_ask__",
            options = { vim.json.encode({ v = 1, questions = { { id = "q1", question = "Q?" } } }) },
        }
    end

    ---@param opts? { id?: string, focused?: boolean, tab?: integer?, detached?: boolean, running?: boolean }
    ---@return pi.Session
    local function make_session(opts)
        opts = opts or {}
        local sent = {} ---@type pi.RpcCommand[]
        local tab = vim.api.nvim_get_current_tabpage()
        if opts.detached then
            tab = nil
        elseif opts.tab ~= nil then
            tab = opts.tab
        end
        ---@type pi.Session
        local session = {
            id = opts.id or "sess-par-1",
            attached_tab = nil,
            tab = tab,
            chat = nil,
            rpc = {
                is_running = function()
                    return opts.running ~= false
                end,
                send = function(_, cmd, cb)
                    sent[#sent + 1] = cmd
                    if cb then
                        cb({ success = true })
                    end
                    return true
                end,
                stop = function() end,
            },
            attention = { pending = {} },
            startup_announcements = {},
            system_errors = {},
            cwd = vim.fn.getcwd(),
            changed_files = {},
            _sent_cmds = sent,
        }
        if opts.focused then
            session.chat = {
                has_prompt_focus = function()
                    return true
                end,
                has_draft = function()
                    return false
                end,
            }
        end
        Sessions._register_for_test(session)
        return session
    end

    ---@param decode_ok? boolean
    local function stub_ask(decode_ok)
        ask_open_calls = {}
        ask_decode_calls = {}
        local stub = {
            decode = function(payload)
                ask_decode_calls[#ask_decode_calls + 1] = payload
                if decode_ok == false then
                    return nil, "bad payload"
                end
                return {
                    v = 1,
                    questions = { { id = "q1", header = "Q", question = "Pick", options = { { label = "A" } } } },
                },
                    nil
            end,
            open = function(req, opts)
                ask_open_calls[#ask_open_calls + 1] = { req = req, opts = opts }
                return true
            end,
            focus_current = function()
                return false
            end,
        }
        package.loaded["pi.ui.ask"] = stub
        package.preload["pi.ui.ask"] = function()
            return stub
        end
    end

    local function unstub_ask()
        package.loaded["pi.ui.ask"] = nil
        package.preload["pi.ui.ask"] = nil
    end

    before_each(function()
        Sessions._reset()
        Attention._reset()
        Config.setup({})
        dialog_calls = {}
        dialog_events = {}
        ask_open_calls = {}
        ask_decode_calls = {}
        diff_open = false

        orig_notify = vim.notify
        vim.notify = function() end

        ---@param kind string
        ---@param label string
        ---@param opts table
        ---@param cb function
        ---@return pi.DialogHandle
        local function record_dialog(kind, label, opts, cb)
            local call = { kind = kind, label = label, opts = opts, callback = cb, closed = false }
            dialog_calls[#dialog_calls + 1] = call
            dialog_events[#dialog_events + 1] = "open:" .. kind .. ":" .. label
            return {
                close = function()
                    if not call.closed then
                        call.closed = true
                        dialog_events[#dialog_events + 1] = "close:" .. kind .. ":" .. label
                    end
                end,
            }
        end

        orig_select = Dialog.select
        Dialog.select = function(opts, cb)
            return record_dialog("select", tostring(opts.message or opts.title), opts, cb)
        end
        orig_confirm = Dialog.confirm
        Dialog.confirm = function(opts, cb)
            return record_dialog("confirm", tostring(opts.title), opts, cb)
        end
        orig_input = Dialog.input
        Dialog.input = function(opts, cb)
            return record_dialog("input", tostring(opts.title), opts, cb)
        end

        orig_diff_open = Diff.open
        orig_diff_is_open = Diff.is_open
        Diff.is_open = function()
            return diff_open
        end
        Diff.open = function(payload, cb, opts)
            local handle = record_dialog("diff", tostring(payload.toolName), opts, cb)
            if diff_open then
                return false, nil
            end
            diff_open = true
            local base_close = handle.close
            return true,
                {
                    close = function()
                        base_close()
                        diff_open = false
                    end,
                }
        end
    end)

    after_each(function()
        if orig_select then
            Dialog.select = orig_select
        end
        if orig_confirm then
            Dialog.confirm = orig_confirm
        end
        if orig_input then
            Dialog.input = orig_input
        end
        if orig_diff_open then
            Diff.open = orig_diff_open
        end
        if orig_diff_is_open then
            Diff.is_open = orig_diff_is_open
        end
        if orig_notify then
            vim.notify = orig_notify
        end
        unstub_ask()
        Attention._reset()
        Sessions._reset()
        Config.setup({})
    end)

    it("opens one dialog for two same-tick selects, queues the second and auto-opens it", function()
        local session = make_session({ id = "sess-two-selects", focused = true })
        assert.is_true(Attention.present(session, select_event("r1", "First")))
        assert.is_true(Attention.present(session, select_event("r2", "Second")))

        -- Exactly one foreground dialog; the second waits in the FIFO queue.
        assert.are.equal(1, #dialog_calls)
        assert.are.equal("First", dialog_calls[1].opts.message)
        assert.are.same({ id = "r1", kind = "select" }, session.attention.active)
        assert.are.equal(1, #session.attention.pending)
        assert.are.equal("r2", session.attention.pending[1].id)
        assert.are.equal(0, #session._sent_cmds)

        -- Counts include active + queued exactly once, no phantom double count.
        local state = Attention.state()
        assert.are.equal(2, state.total_count)
        assert.are.equal(2, state.current_tab_count)
        assert.are.same({ count = 2, ask = 0 }, Attention.session_kinds(session))

        -- Answering the first sends its response and auto-opens the second.
        dialog_calls[1].callback("yes")
        assert.are.equal(1, #session._sent_cmds)
        assert.are.equal("r1", session._sent_cmds[1].id)
        assert.are.equal("yes", session._sent_cmds[1].value)
        assert.are.equal(2, #dialog_calls)
        assert.are.equal("Second", dialog_calls[2].opts.message)
        assert.are.same({ id = "r2", kind = "select" }, session.attention.active)
        assert.are.equal(0, #session.attention.pending)
        assert.are.equal(1, Attention.state().total_count)
        assert.are.same({ count = 1, ask = 0 }, Attention.session_kinds(session))

        -- Answering the second clears the slot: the next present opens at once.
        dialog_calls[2].callback("no")
        assert.are.equal(2, #session._sent_cmds)
        assert.is_nil(session.attention.active)
        assert.are.equal(0, Attention.state().total_count)
        assert.are.same({ count = 0, ask = 0 }, Attention.session_kinds(session))

        assert.is_true(Attention.present(session, select_event("r3", "Third")))
        assert.are.equal(3, #dialog_calls)
        assert.are.equal("Third", dialog_calls[3].opts.message)
        assert.are.same({ id = "r3", kind = "select" }, session.attention.active)
        dialog_calls[3].callback(nil)
        assert.is_nil(session.attention.active)
    end)

    it("on_hide frees the slot without popping another dialog and re-queues hidden with draft", function()
        stub_ask(true)
        local session = make_session({ id = "sess-hide", focused = true })

        assert.is_true(Attention.present(session, ask_event("ask1")))
        assert.are.equal(1, #ask_open_calls)
        assert.are.same({ id = "ask1", kind = "ask" }, session.attention.active)

        -- A second request queues behind the shown ask.
        assert.is_true(Attention.present(session, select_event("s2", "Second")))
        assert.are.equal(0, #dialog_calls)
        assert.are.equal(1, #session.attention.pending)
        assert.are.equal(2, Attention.state().total_count)

        local draft = { { id = "q1", answered = true, selected = { 1 }, labels = { "A" } } }
        ask_open_calls[1].opts.on_hide(draft)

        -- Slot freed, but no different dialog popped over the user's window.
        assert.is_nil(session.attention.active)
        assert.are.equal(1, #ask_open_calls)
        assert.are.equal(0, #dialog_calls)
        assert.are.equal(2, #session.attention.pending)
        local hidden_entry, queued_select
        for _, entry in ipairs(session.attention.pending) do
            if entry.id == "ask1" then
                hidden_entry = entry
            elseif entry.id == "s2" then
                queued_select = entry
            end
        end
        assert.is_truthy(hidden_entry)
        assert.is_truthy(queued_select)
        assert.is_true(hidden_entry.hidden == true)
        assert.are.same(draft, hidden_entry.draft)

        -- Hidden + queued both count, minimized once, no active phantom.
        local state = Attention.state()
        assert.are.equal(2, state.total_count)
        assert.are.equal(1, state.hidden_count)
        assert.are.same({ count = 2, ask = 1 }, Attention.session_kinds(session))

        -- The auto-open path skips the hidden ask and opens the visible select.
        assert.is_true(Attention.open_next_for_tab(session.tab))
        assert.are.equal(1, #dialog_calls)
        assert.are.equal("Second", dialog_calls[1].opts.message)
        assert.are.same({ id = "s2", kind = "select" }, session.attention.active)
        assert.are.equal(2, Attention.state().total_count)
        assert.are.equal(1, Attention.state().hidden_count)

        -- Answer the select: auto-advance still skips the hidden ask.
        dialog_calls[1].callback("pick")
        assert.is_nil(session.attention.active)
        assert.are.equal(1, #ask_open_calls)
        assert.are.equal(1, #session.attention.pending)

        -- An explicit :PiAttention reopens the hidden ask with its draft.
        assert.is_true(Attention.open_next())
        assert.are.equal(2, #ask_open_calls)
        assert.are.same(draft, ask_open_calls[2].opts.answers)
        assert.are.same({ id = "ask1", kind = "ask" }, session.attention.active)
        assert.are.equal(0, #session.attention.pending)

        ask_open_calls[2].opts.on_done({ v = 1, cancelled = true })
        assert.is_nil(session.attention.active)
        assert.are.equal(0, Attention.total_count())
    end)

    it("clear_session cancels its queued requests, frees its slot and advances another session", function()
        local session_a = make_session({ id = "sess-a", focused = true })
        local session_b = make_session({ id = "sess-b", focused = true })

        assert.is_true(Attention.present(session_a, select_event("a1", "A first")))
        assert.is_true(Attention.present(session_a, select_event("a2", "A second")))
        assert.is_true(Attention.present(session_b, select_event("b1", "B first")))
        assert.are.equal(1, #dialog_calls)
        assert.are.equal("A first", dialog_calls[1].opts.message)
        assert.are.same({ id = "a1", kind = "select" }, session_a.attention.active)
        assert.are.equal(1, #session_a.attention.pending)
        assert.are.equal(1, #session_b.attention.pending)

        Attention.clear_session(session_a)

        -- A's queue is cancelled; A's active slot is free.
        assert.are.equal(0, #session_a.attention.pending)
        assert.is_nil(session_a.attention.active)
        assert.are.equal(1, #session_a._sent_cmds)
        assert.are.equal("a2", session_a._sent_cmds[1].id)
        assert.is_true(session_a._sent_cmds[1].cancelled)

        -- B's queued request auto-opens into the freed slot.
        assert.are.equal(2, #dialog_calls)
        assert.are.equal("B first", dialog_calls[2].opts.message)
        assert.are.same({ id = "b1", kind = "select" }, session_b.attention.active)
        assert.are.equal(0, #session_b.attention.pending)
        assert.are.equal(1, Attention.state().total_count)
        assert.are.same({ count = 1, ask = 0 }, Attention.session_kinds(session_b))
        assert.are.same({ count = 0, ask = 0 }, Attention.session_kinds(session_a))

        dialog_calls[2].callback("ok")
        assert.is_nil(session_b.attention.active)
        assert.are.equal(1, #session_b._sent_cmds)
        assert.are.equal("b1", session_b._sent_cmds[1].id)
        assert.are.equal(0, Attention.total_count())
    end)

    it("preserves session-transition visibility gating", function()
        local session = make_session({ id = "sess-transition" })

        assert.is_true(Attention.present(session, select_event("old", "Old")))
        assert.are.equal(1, #session.attention.pending)
        assert.are.equal(1, Attention.state().total_count)

        Attention.begin_session_transition(session)
        assert.is_true(Attention.present(session, select_event("new", "New")))
        assert.are.equal(2, #session.attention.pending)

        -- The pre-transition request is hidden while the transition is in flight.
        assert.are.equal(1, Attention.state().total_count)
        assert.are.same({ count = 1, ask = 0 }, Attention.session_kinds(session))

        Attention.end_session_transition(session, true)
        assert.are.equal(1, #session.attention.pending)
        assert.are.equal("new", session.attention.pending[1].id)
        assert.are.equal(1, Attention.state().total_count)
    end)

    it("never leaves the slot occupied when an ask payload cannot be decoded", function()
        stub_ask(false)
        local session = make_session({ id = "sess-bad-ask", focused = true })

        assert.is_true(Attention.present(session, ask_event("bad")))
        assert.are.equal(0, #ask_open_calls)
        assert.is_nil(session.attention.active)
        assert.are.equal(0, #session.attention.pending)
        assert.are.equal(1, #session._sent_cmds)
        assert.are.equal("bad", session._sent_cmds[1].id)

        assert.is_true(Attention.present(session, select_event("after", "After")))
        assert.are.equal(1, #dialog_calls)
        assert.are.equal("After", dialog_calls[1].opts.message)
        assert.are.same({ id = "after", kind = "select" }, session.attention.active)
        dialog_calls[1].callback(nil)
        assert.is_nil(session.attention.active)
    end)

    it("clear_session silently closes the shown dialog and cancels the queued same-session request", function()
        local session = make_session({ id = "sess-abort-open", focused = true })

        assert.is_true(Attention.present(session, select_event("a1", "A first")))
        assert.is_true(Attention.present(session, select_event("a2", "A second")))
        assert.are.equal(1, #dialog_calls)
        assert.are.equal(1, #session.attention.pending)

        Attention.clear_session(session)

        -- The on-screen dialog was closed silently (no answer callback fired).
        assert.is_true(dialog_calls[1].closed)
        -- No response for A's shown request; only the queued B was cancelled.
        assert.are.equal(1, #session._sent_cmds)
        assert.are.equal("a2", session._sent_cmds[1].id)
        assert.is_true(session._sent_cmds[1].cancelled)
        assert.is_nil(session.attention.active)
        assert.are.equal(0, #session.attention.pending)
        assert.are.equal(1, #dialog_calls)
        assert.are.equal(0, Attention.total_count())

        -- A stale answer arriving after abort must not send a response.
        dialog_calls[1].callback("stale")
        assert.are.equal(1, #session._sent_cmds)
    end)

    it("closes session 1's dialog before auto-advancing session 2's queued request", function()
        local session_1 = make_session({ id = "sess-abort-1", focused = true })
        local session_2 = make_session({ id = "sess-abort-2", focused = true })

        assert.is_true(Attention.present(session_1, select_event("s1", "Session 1")))
        assert.is_true(Attention.present(session_2, select_event("s2", "Session 2")))
        assert.are.equal(1, #dialog_calls)
        assert.are.equal(1, #session_2.attention.pending)
        dialog_events = {}

        Attention.clear_session(session_1)

        assert.are.equal(2, #dialog_calls)
        assert.are.equal("Session 2", dialog_calls[2].opts.message)
        assert.are.same({ id = "s2", kind = "select" }, session_2.attention.active)
        -- The closed event must precede the next dialog opening (I4).
        assert.are.same({
            "close:select:Session 1",
            "open:select:Session 2",
        }, dialog_events)

        dialog_calls[2].callback("ok")
        assert.is_nil(session_2.attention.active)
        assert.are.equal(1, #session_2._sent_cmds)
        assert.are.equal("s2", session_2._sent_cmds[1].id)
    end)

    it("input timeout frees the slot and auto-advances the next queued request", function()
        local session = make_session({ id = "sess-input-timeout", focused = true })

        assert.is_true(Attention.present(session, input_event("in1", "Name", 10000)))
        assert.is_true(Attention.present(session, select_event("after-input", "After input")))
        assert.are.equal(1, #dialog_calls)
        assert.are.equal("input", dialog_calls[1].kind)

        dialog_calls[1].opts.on_timeout()

        assert.are.equal(0, #session._sent_cmds)
        assert.are.equal(2, #dialog_calls)
        assert.are.equal("After input", dialog_calls[2].opts.message)
        assert.are.same({ id = "after-input", kind = "select" }, session.attention.active)
        dialog_calls[2].callback(nil)
        assert.is_nil(session.attention.active)
    end)

    it("confirm timeout expires the shown request, frees the slot and advances", function()
        local session = make_session({ id = "sess-confirm-timeout", focused = true })

        assert.is_true(Attention.present(session, confirm_event("c1", "Timeout?", 5)))
        assert.is_true(Attention.present(session, select_event("after-confirm", "After confirm")))
        assert.are.equal(1, #dialog_calls)
        assert.are.equal("confirm", dialog_calls[1].kind)

        -- Let the extension-side timeout lapse, then deliver the stale answer.
        vim.wait(20, function()
            return false
        end)
        dialog_calls[1].callback(false)

        assert.are.equal(0, #session._sent_cmds)
        assert.are.equal(2, #dialog_calls)
        assert.are.equal("After confirm", dialog_calls[2].opts.message)
        assert.are.same({ id = "after-confirm", kind = "select" }, session.attention.active)
        dialog_calls[2].callback(nil)
        assert.is_nil(session.attention.active)
    end)

    it("keeps a diff request queued when Diff.is_open() is true without leaking the slot", function()
        local session = make_session({ id = "sess-diff-is-open", focused = true })
        diff_open = true

        assert.is_true(Attention.present(session, diff_event("d1")))

        assert.is_nil(session.attention.active)
        assert.are.equal(1, #session.attention.pending)
        assert.are.equal("d1", session.attention.pending[1].id)
        assert.are.equal(0, #dialog_calls)
        assert.are.equal(1, Attention.total_count())
        assert.are.equal(0, #session._sent_cmds)
    end)

    it("re-queues a diff request when Diff.open refuses with false and frees the slot", function()
        local session = make_session({ id = "sess-diff-refused", focused = true })
        diff_open = false
        local saved_open = Diff.open
        Diff.open = function(payload, cb, opts)
            dialog_calls[#dialog_calls + 1] = {
                kind = "diff",
                payload = payload,
                callback = cb,
                opts = opts,
                closed = false,
            }
            return false
        end

        assert.is_true(Attention.present(session, diff_event("d2")))
        Diff.open = saved_open

        assert.is_nil(session.attention.active)
        assert.are.equal(1, #session.attention.pending)
        assert.are.equal("d2", session.attention.pending[1].id)
        assert.are.equal(1, Attention.total_count())
        assert.are.equal(0, #session._sent_cmds)
    end)

    it("Ask silent close hides the float without calling on_done/on_hide", function()
        unstub_ask()
        local Ask = require("pi.ui.ask")
        local done, hidden = 0, 0
        local opened, _, handle = Ask.open({
            questions = {
                { id = "q1", header = "Q", question = "Pick", options = { { label = "A" }, { label = "B" } } },
            },
        }, {
            on_done = function()
                done = done + 1
            end,
            on_hide = function()
                hidden = hidden + 1
            end,
        })
        assert.is_true(opened)
        assert.is_truthy(handle)
        assert.is_true(Ask.is_showing())

        handle.close()

        assert.is_false(Ask.is_showing())
        assert.are.equal(0, done)
        assert.are.equal(0, hidden)
    end)
end)
