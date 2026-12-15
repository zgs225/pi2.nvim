-- Parallel tool calls — wiring (S3, DESIGN.md §5.5).
--
-- pi runs the N tool calls of one assistant message concurrently: every
-- `tool_execution_start` arrives in source order, `tool_execution_end` in
-- completion order. The manager is where a plugin-side consumer first learns
-- which call was EMITTED first, so the cross-call side effects are pinned here:
--
--   * `tool_execution_start` hands a per-session monotonic emission seq to
--     `pi.quickfix`, and the quickfix list end-to-end belongs to the
--     latest-emitted call (I5 / Q1) whatever order the ends arrive in.
--   * the todo mirror is keyed by `toolCallId` and owned by the
--     latest-emitted todo call; replayed `toolResult` messages (source order,
--     no seq) still apply unconditionally.
--   * abort / aborted-settle cancel the session's queued extension-UI
--     requests (I4) and drop the per-call stash.
--   * (record of pre-existing behaviour, NOT changed here) the assistant header
--     booleans reset at the message boundary, so a continuation message's text
--     after the previous message's tools gets a header, and consecutive
--     tool-only messages keep sharing one (N=1).

describe("parallel tool calls: manager wiring", function()
    local Attention = require("pi.attention")
    local Config = require("pi.config")
    local Manager = require("pi.sessions.manager")
    local Quickfix = require("pi.quickfix")

    local real_quickfix_start
    local quickfix_starts
    local real_attention_clear
    local attention_clears

    --- A chat stub: the manager only forwards tool lifecycle + status to it.
    ---@return table
    local function chat_stub()
        local seen = {}
        return {
            seen = seen,
            on_tool_start = function(_, name, id)
                seen[#seen + 1] = "start:" .. id
            end,
            on_tool_end = function(_, _, id)
                seen[#seen + 1] = "end:" .. id
            end,
            on_message_end = function() end,
            set_status = function() end,
        }
    end

    ---@param opts? { id?: string, chat?: table? }
    ---@return pi.Session
    local function make_session(opts)
        opts = opts or {}
        ---@type pi.Session
        local session = {
            id = opts.id or "sess-wiring",
            tab = vim.api.nvim_get_current_tabpage(),
            chat = opts.chat ~= nil and opts.chat or chat_stub(),
            rpc = {
                is_running = function()
                    return true
                end,
                send = function()
                    return true
                end,
                stop = function() end,
            },
            attention = { pending = {} },
            startup_announcements = {},
            system_errors = {},
            cwd = vim.fn.getcwd(),
            changed_files = {},
        }
        Manager._register_for_test(session)
        return session
    end

    ---@param tool_call_id string
    ---@param tool_name? string
    ---@param args? table
    ---@return pi.RpcEvent
    local function start_event(tool_call_id, tool_name, args)
        return {
            type = "tool_execution_start",
            toolName = tool_name or "grep",
            toolCallId = tool_call_id,
            args = args or { pattern = tool_call_id },
        }
    end

    ---@param tool_call_id string
    ---@param text string
    ---@param tool_name? string
    ---@return pi.RpcEvent
    local function end_event(tool_call_id, text, tool_name)
        return {
            type = "tool_execution_end",
            toolName = tool_name or "grep",
            toolCallId = tool_call_id,
            result = { content = { { type = "text", text = text } } },
            isError = false,
        }
    end

    before_each(function()
        Manager._reset()
        Attention._reset()
        Config.setup({})
        Quickfix._reset()
        vim.fn.setqflist({}, "r")
        quickfix_starts = {}
        attention_clears = {}

        -- Spy on the emission seq the manager hands the quickfix module while
        -- keeping its real behaviour (the precedence is asserted end-to-end).
        real_quickfix_start = Quickfix.on_tool_start
        Quickfix.on_tool_start = function(tool_name, tool_call_id, args, seq)
            quickfix_starts[#quickfix_starts + 1] = { id = tool_call_id, seq = seq }
            return real_quickfix_start(tool_name, tool_call_id, args, seq)
        end

        real_attention_clear = Attention.clear_session
        Attention.clear_session = function(session)
            attention_clears[#attention_clears + 1] = session
        end
    end)

    after_each(function()
        Quickfix.on_tool_start = real_quickfix_start
        Attention.clear_session = real_attention_clear
        Quickfix._reset()
        Attention._reset()
        Manager._reset()
        Config.setup({})
        vim.fn.setqflist({}, "r")
    end)

    it("resets the manager seq and pi.quickfix together, so a fresh seq 1 still writes", function()
        local session = make_session()
        for i = 1, 5 do
            Manager.handle_event(session, start_event("call_" .. i, "grep", { pattern = "OLD" .. i }))
        end
        Manager.handle_event(session, end_event("call_5", "src/old.lua:1: OLD5"))
        assert.is_true(
            vim.wait(10000, function()
                return #vim.fn.getqflist() == 1
            end, 5),
            "baseline quickfix list was never filled"
        )

        -- Reset the manager only: its hook must reset pi.quickfix's global
        -- last_applied_seq too, otherwise the restarted seq 1 is dropped.
        Manager._reset()
        vim.fn.setqflist({}, "r")
        quickfix_starts = {}

        local fresh = make_session({ id = "sess-fresh" })
        Manager.handle_event(fresh, start_event("call_new", "grep", { pattern = "NEW" }))
        assert.are.equal(1, quickfix_starts[1].seq, "seq restarts at 1 after _reset")
        Manager.handle_event(fresh, end_event("call_new", "src/new.lua:1: NEW"))
        assert.is_true(
            vim.wait(10000, function()
                return #vim.fn.getqflist() == 1
            end, 5),
            "a fresh seq 1 after _reset must still write the quickfix list"
        )
        assert.are.equal("pi grep: NEW", vim.fn.getqflist({ title = 1 }).title)
        assert.are.equal("NEW", vim.fn.getqflist()[1].text)
    end)

    it("hands each start a rising emission seq and keeps the latest-emitted quickfix list", function()
        local session = make_session()

        Manager.handle_event(session, start_event("call_a", "grep", { pattern = "AAA" }))
        Manager.handle_event(session, start_event("call_b", "grep", { pattern = "BBB" }))
        assert.are.equal(2, #quickfix_starts)
        assert.are.equal("call_a", quickfix_starts[1].id)
        assert.are.equal("call_b", quickfix_starts[2].id)
        assert.is_number(quickfix_starts[1].seq)
        assert.is_number(quickfix_starts[2].seq)
        assert.is_true(quickfix_starts[2].seq > quickfix_starts[1].seq, "seq must rise with emission order")

        -- Ends arrive in COMPLETION order: b first, a last.
        Manager.handle_event(session, end_event("call_b", "src/b.lua:1: BBB"))
        Manager.handle_event(session, end_event("call_a", "src/a.lua:1: AAA"))

        assert.is_true(
            vim.wait(10000, function()
                return #vim.fn.getqflist() == 1
            end, 5),
            "quickfix list was never filled"
        )
        assert.are.equal("pi grep: BBB", vim.fn.getqflist({ title = 1 }).title)
        local list = vim.fn.getqflist()
        assert.are.equal(1, #list)
        assert.is_truthy(vim.fn.fnamemodify(vim.fn.bufname(list[1].bufnr), ":t") == "b.lua")
        -- The per-call stash is consumed by the end, whatever the order.
        assert.is_nil(session._tool_calls)
    end)

    describe("todo mirror ownership", function()
        local ToolUi = require("pi.todo.tool_ui")
        local Todo = require("pi.todo")

        local real_is_todo_tool
        local real_result_details
        local real_update
        local applied ---@type table[]

        before_each(function()
            applied = {}
            real_is_todo_tool = ToolUi.is_todo_tool
            real_result_details = ToolUi.result_details
            real_update = Todo.update_from_details
            ToolUi.is_todo_tool = function(tool_name)
                return tool_name == "todo_write"
            end
            ToolUi.result_details = function(result)
                return result and result.details or nil
            end
            -- The mirror is the manager's only hand-off to the panel: spy on
            -- it instead of rendering one.
            Todo.update_from_details = function(details)
                applied[#applied + 1] = details.marker
            end
        end)

        after_each(function()
            ToolUi.is_todo_tool = real_is_todo_tool
            ToolUi.result_details = real_result_details
            Todo.update_from_details = real_update
        end)

        ---@param tool_call_id string
        ---@param marker string
        ---@return pi.RpcEvent
        local function todo_end(tool_call_id, marker)
            return {
                type = "tool_execution_end",
                toolName = "todo_write",
                toolCallId = tool_call_id,
                result = { details = { marker = marker, todos = {} } },
                isError = false,
            }
        end

        it("applies the latest-emitted todo call, not the last one to finish", function()
            local session = make_session()

            Manager.handle_event(session, start_event("todo_1", "todo_write", { todos = {} }))
            Manager.handle_event(session, start_event("todo_2", "todo_write", { todos = {} }))
            -- Out-of-order completion: the later-emitted call reports first.
            Manager.handle_event(session, todo_end("todo_2", "second"))
            Manager.handle_event(session, todo_end("todo_1", "first"))

            assert.are.same({ "second" }, applied)
            assert.are.equal(2, session._todo_seq)
            assert.is_nil(session._tool_calls)
        end)

        it("resolves the call by id, so the name stashed on start decides", function()
            local session = make_session()

            -- The end event carries a name the start never had: the stash wins,
            -- which is what makes the mirror id-keyed rather than name-keyed.
            Manager.handle_event(session, start_event("todo_1", "todo_write", { todos = {} }))
            Manager.handle_event(session, {
                type = "tool_execution_end",
                toolName = "read",
                toolCallId = "todo_1",
                result = { details = { marker = "from-stash", todos = {} } },
                isError = false,
            })

            assert.are.same({ "from-stash" }, applied)
        end)

        it("keeps the replay path working: source-order results apply without a seq", function()
            local session = make_session()

            Manager.handle_event(session, start_event("todo_1", "todo_write", { todos = {} }))
            Manager.handle_event(session, start_event("todo_2", "todo_write", { todos = {} }))
            Manager.handle_event(session, todo_end("todo_2", "second"))
            assert.are.same({ "second" }, applied)

            -- Replayed toolResult messages arrive in assistant source order and
            -- carry no seq: they must still reach the mirror (as before).
            Manager._update_todo_mirror("todo_write", { details = { marker = "replayed", todos = {} } }, session)
            assert.are.same({ "second", "replayed" }, applied)
        end)
    end)

    it("cancels the session's dialogs and drops the stash when the run is aborted", function()
        local session = make_session()
        Manager.handle_event(session, start_event("call_a"))
        assert.is_not_nil(session._tool_calls)

        Manager.handle_event(session, {
            type = "message_end",
            message = { role = "assistant", content = {}, stopReason = "aborted" },
        })

        assert.are.equal(1, #attention_clears)
        assert.are.equal(session, attention_clears[1])
        assert.is_nil(session._tool_calls)
    end)

    it("cancels dialogs on an aborted settle but keeps them across a normal settle", function()
        local session = make_session()
        Manager.handle_event(session, {
            type = "agent_settled",
            aborted = false,
        })
        assert.are.equal(0, #attention_clears, "a normal settle must not cancel a pending dialog")

        Manager.handle_event(session, start_event("call_a"))
        Manager.handle_event(session, {
            type = "agent_settled",
            aborted = true,
        })
        assert.are.equal(1, #attention_clears)
        assert.are.equal(session, attention_clears[1])
        assert.is_nil(session._tool_calls)
    end)
end)

describe("parallel tool calls: assistant header boundary", function()
    local Chat = require("pi.ui.chat")
    local Config = require("pi.config")

    local TAB = 991
    local ts1 = os.time({ year = 2026, month = 8, day = 4, hour = 16, min = 49, sec = 0 }) * 1000
    local ts2 = os.time({ year = 2026, month = 8, day = 4, hour = 16, min = 50, sec = 0 }) * 1000

    local chat

    --- Flush the scheduled history rendering.
    ---@param ms integer?
    local function pump(ms)
        vim.wait(ms or 80)
    end

    ---@return string[]
    local function lines()
        return vim.api.nvim_buf_get_lines(chat._history:buf(), 0, -1, false)
    end

    --- Number of buffer rows containing `sub` (the agent label carries the
    --- message timestamp, so one row per rendered header).
    ---@param sub string
    ---@return integer
    local function count(sub)
        local n = 0
        for _, line in ipairs(lines()) do
            if line:find(sub, 1, true) then
                n = n + 1
            end
        end
        return n
    end

    ---@param text string
    ---@return integer?
    local function row_of(text)
        for i, line in ipairs(lines()) do
            if line:find(text, 1, true) then
                return i
            end
        end
        return nil
    end

    --- One assistant message, tool calls only.
    ---@param id string
    ---@param command string
    ---@param timestamp integer
    local function tool_only_message(id, command, timestamp)
        chat:on_message_start({ message = { role = "assistant", content = {}, timestamp = timestamp } })
        chat:on_tool_start("bash", id, { command = command })
        pump()
        chat:on_tool_end("bash", id, { content = { { type = "text", text = command } } }, false)
        pump(150)
        chat:on_message_end({ message = { role = "assistant", content = {}, stopReason = "toolUse" } })
        chat:on_message_start({
            message = { role = "toolResult", toolCallId = id, toolName = "bash", content = {} },
        })
        chat:on_message_end({ message = { role = "toolResult", content = {} } })
    end

    before_each(function()
        -- This spec pins the per-message assistant header latch; that layout is
        -- the classic one (grouped labels the assistant once per turn).
        Config.setup({ assistant_render = "classic" })
        chat = Chat.new(TAB, "side", {
            send = function()
                return true
            end,
        })
    end)

    after_each(function()
        pcall(chat._disarm_abort_esc, chat)
        pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
        Config.setup({})
    end)

    it("pins existing behaviour: a continuation message's text gets its own header", function()
        chat:on_agent_start(nil)
        pump()
        tool_only_message("t1", "echo one", ts1)
        assert.are.equal(1, count("16:49"), "one header for the tool-only message")

        -- Existing message-boundary reset (unchanged by parallel tool calls):
        -- the continuation message is a NEW assistant message, so its first
        -- text delta renders a header of its own instead of appending under
        -- the tool block.
        chat:on_message_start({ message = { role = "assistant", content = {}, timestamp = ts2 } })
        assert.is_false(chat._assistant_message_header_rendered)
        assert.is_false(chat._assistant_block_open)
        chat:on_text_delta("Continuation text here.")
        pump(200)

        assert.is_true(chat._assistant_message_header_rendered)
        assert.are.equal(1, count("16:49"))
        assert.are.equal(1, count("16:50"), "the continuation text got its own header")
        local text_row = row_of("Continuation text here.")
        assert.is_not_nil(text_row)
        assert.is_not_nil(row_of("16:50"))
        assert.is_true(row_of("16:50") < text_row, "the header sits above the continuation text")
    end)

    it("pins existing behaviour: consecutive tool-only messages share one header", function()
        chat:on_agent_start(nil)
        pump()
        tool_only_message("t1", "echo one", ts1)
        tool_only_message("t2", "echo two", ts2)
        pump(200)

        assert.are.equal(1, count("16:49"), "the shared header is rendered once")
        assert.are.equal(0, count("16:50"), "a second tool-only message does not repeat the header")
        assert.is_not_nil(row_of("echo one"))
        assert.is_not_nil(row_of("echo two"))
        assert.is_true(row_of("echo one") < row_of("echo two"), "the second block lands below the first")
    end)
end)
