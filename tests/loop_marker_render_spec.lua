-- Self-paced loop marker rendering/replay integration (issue #145).
--
-- Hermetic: real History/Chat/manager against headless buffers and fake RPC
-- transport; isolated agent dir and no real pi process/session files.

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Chat = require("pi.ui.chat")
local Manager = require("pi.sessions.manager")

local marker_loaded_at_require = package.loaded["pi.loop_marker"]

local TAB = 2711
local CHAT_TAB = 2712
local REPLAY_TAB = 2713

local function pump(ms)
    vim.wait(ms or 30)
end

local function marker()
    return require("pi.loop_marker")
end

local function buffer_lines(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function buffer_text(h)
    return table.concat(buffer_lines(h), "\n")
end

---@param h pi.ChatHistory
---@param needle string
---@return integer?
local function row_with(h, needle)
    for i, line in ipairs(buffer_lines(h)) do
        if line:find(needle, 1, true) then
            return i - 1
        end
    end
    return nil
end

---@param h pi.ChatHistory
---@return string?
local function last_assistant_copy(h)
    local lines = buffer_lines(h)
    for row = #lines - 1, 0, -1 do
        local target = h:copy_target_at(row)
        if target and target.kind == "assistant" then
            return target.text
        end
    end
    return nil
end

---@param h pi.ChatHistory
---@param text string
---@param opts? { self_paced?: boolean, loop_meta?: table }
local function start_self_paced_turn(h, text, opts)
    opts = opts or {}
    local meta = opts.loop_meta
    if meta == nil and opts.self_paced ~= false then
        meta = { self_paced = true }
    end
    h:add_user_message(text or "run the check", nil, nil, nil, meta)
    pump(30)
    h:on_agent_start(nil)
    pump(30)
end

---@param h pi.ChatHistory
---@param text string
---@param opts? { self_paced?: boolean }
local function stream_assistant_turn(h, text, opts)
    opts = opts or {}
    start_self_paced_turn(h, "loop prompt", opts)
    h:on_text_delta(text)
    pump(20)
    h:on_agent_end("Completed")
    pump(40)
end

local function teardown_chat(chat)
    pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
    pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
end

describe("self-paced loop marker rendering and replay", function()
    local saved_render, saved_align, saved_flush_ms

    before_each(function()
        saved_render = Config.options.render
        saved_align = Config.options.user_message_align
        saved_flush_ms = History._stream_flush_ms
        Config.options.render = { engine = "builtin" }
        Config.options.user_message_align = "left"
        History._stream_flush_ms = 1
        require("pi.ui.render")._reset()
    end)

    after_each(function()
        Config.options.render = saved_render
        Config.options.user_message_align = saved_align
        History._stream_flush_ms = saved_flush_ms
        require("pi.ui.render")._reset()
        isolate_env.check(iso)
    end)

    it("does not load the marker module at startup/require time", function()
        assert.is_nil(marker_loaded_at_require)
    end)

    describe("Chat:submit_loop_prompt", function()
        local sent

        before_each(function()
            sent = {}
        end)

        it("keeps fixed loops byte-identical and sends clean text plus meta", function()
            local chat = Chat.new(CHAT_TAB, "side", {
                send = function(cmd)
                    sent[#sent + 1] = cmd
                    return true
                end,
            })
            local calls = {}
            local orig_add = chat._history.add_user_message
            chat._history.add_user_message = function(self, msg, ts, images, queue_type, meta)
                calls[#calls + 1] = { msg = msg, meta = meta }
                return orig_add(self, msg, ts, images, queue_type, meta)
            end

            local ok = chat:submit_loop_prompt("check deploy", { loop_id = "ab12cd34", iteration = 2 })
            assert.is_true(ok)
            assert.are.equal(1, #sent)
            assert.are.equal("prompt", sent[1].type)
            assert.are.equal("check deploy", sent[1].message)
            assert.are.equal("check deploy", calls[1].msg)
            assert.are.equal("ab12cd34", calls[1].meta.id)
            assert.are.equal(2, calls[1].meta.iteration)
            assert.is_false(calls[1].meta.self_paced)

            teardown_chat(chat)
        end)

        it("appends the instruction suffix outbound for self-paced loops only", function()
            local Marker = marker()
            local chat = Chat.new(CHAT_TAB, "side", {
                send = function(cmd)
                    sent[#sent + 1] = cmd
                    return true
                end,
            })
            local calls = {}
            local orig_add = chat._history.add_user_message
            chat._history.add_user_message = function(self, msg, ts, images, queue_type, meta)
                calls[#calls + 1] = { msg = msg, meta = meta }
                return orig_add(self, msg, ts, images, queue_type, meta)
            end

            local ok =
                chat:submit_loop_prompt("check deploy", { loop_id = "ab12cd34", iteration = 3, self_paced = true })
            assert.is_true(ok)
            assert.are.equal(1, #sent)
            assert.are.equal("check deploy" .. Marker.INSTRUCTION_SUFFIX, sent[1].message)
            assert.are.equal("check deploy", calls[1].msg)
            assert.are.equal("ab12cd34", calls[1].meta.id)
            assert.are.equal(3, calls[1].meta.iteration)
            assert.is_true(calls[1].meta.self_paced)

            teardown_chat(chat)
        end)
    end)

    describe("History live streaming", function()
        local h

        before_each(function()
            h = History.new(TAB)
        end)

        after_each(function()
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end)

        it("hides a marker split across every delta boundary and drops it from copy", function()
            local text = 'Visible answer.\n<!-- pi-loop next=3m reason="waiting for CI" -->'
            local clean = "Visible answer."

            for cut = 0, #text do
                h:add_user_message("run the check", nil, nil, nil, { self_paced = true })
                pump(15)
                h:on_agent_start(nil)
                pump(15)

                local first = text:sub(1, cut)
                local rest = text:sub(cut + 1)
                if first ~= "" then
                    h:on_text_delta(first)
                    pump(8)
                    local buf_mid = buffer_text(h)
                    assert.is_nil(buf_mid:find("pi-loop", 1, true), "marker leaked to buffer at cut=" .. cut)
                    local chunks_mid = table.concat(h._agent_text_chunks or {})
                    assert.is_nil(chunks_mid:find("pi-loop", 1, true), "marker leaked to chunks at cut=" .. cut)
                end
                if rest ~= "" then
                    h:on_text_delta(rest)
                    pump(8)
                    local buf_mid = buffer_text(h)
                    assert.is_nil(buf_mid:find("pi-loop", 1, true), "marker leaked after split at cut=" .. cut)
                    local chunks_mid = table.concat(h._agent_text_chunks or {})
                    assert.is_nil(chunks_mid:find("pi-loop", 1, true), "chunks leaked after split at cut=" .. cut)
                end

                h:on_agent_end("Completed")
                pump(25)
                local buf = buffer_text(h)
                assert.is_nil(buf:find("pi-loop", 1, true), "marker leaked to final buffer at cut=" .. cut)
                assert.is_truthy(buf:find(clean, 1, true) ~= nil, "visible text missing at cut=" .. cut)
                local copied = last_assistant_copy(h)
                assert.are.equal(clean, copied, "copy source mismatch at cut=" .. cut)
                -- Reset the history turn before the next cut.
                h:clear()
                pump(10)
            end
        end)

        it("hides a marker streamed one byte at a time without intermediate flushes", function()
            local text = "Done in one stream.\n<!-- pi-loop next=90s -->"
            start_self_paced_turn(h, "loop prompt")
            for i = 1, #text do
                h:on_text_delta(text:sub(i, i))
            end
            pump(30)
            assert.is_nil(buffer_text(h):find("pi-loop", 1, true))
            assert.is_nil(table.concat(h._agent_text_chunks or {}):find("pi-loop", 1, true))
            h:on_agent_end("Completed")
            pump(40)
            assert.are.equal("Done in one stream.", last_assistant_copy(h))
        end)

        it("flushes invalid, multiple, not-at-end and unclosed markers unchanged", function()
            local cases = {
                "Done <!-- pi-loop next=3m",
                "Done <!-- pi-loop bogus -->",
                "Done <!-- pi-loop next=3m --> trailing",
                "Done <!-- pi-loop next=1m -->\n<!-- pi-loop next=2m -->",
            }
            for _, text in ipairs(cases) do
                h:clear()
                pump(10)
                stream_assistant_turn(h, text, { self_paced = true })
                local buf = buffer_text(h)
                assert.is_truthy(buf:find("Done", 1, true) ~= nil, "text missing for " .. text)
                assert.is_truthy(buf:find("<!-- pi-loop", 1, true) ~= nil, "invalid marker hidden for " .. text)
                local copied = last_assistant_copy(h)
                assert.are.equal(text, copied, "copy mismatch for " .. text)
            end
        end)

        it("leaves normal non-self-paced turns and HTML comments untouched", function()
            local text = "Answer <!-- pi-loop next=3m -->\n<!-- ordinary note -->"
            stream_assistant_turn(h, text, { self_paced = false })
            local buf = buffer_text(h)
            assert.is_truthy(buf:find("<!-- pi-loop next=3m -->", 1, true) ~= nil)
            assert.is_truthy(buf:find("<!-- ordinary note -->", 1, true) ~= nil)
            assert.are.equal(text, last_assistant_copy(h))
        end)

        it("excludes hidden markers from whole-message and partial-range copies", function()
            local text = "alpha\nbeta\n<!-- pi-loop next=1m -->"
            start_self_paced_turn(h, "loop prompt")
            h:on_text_delta(text)
            pump(20)
            h:on_agent_end("Completed")
            pump(40)

            local whole = last_assistant_copy(h)
            assert.are.equal("alpha\nbeta", whole)
            assert.is_nil(whole:find("pi-loop", 1, true))

            local beta_row = row_with(h, "beta")
            assert.is_not_nil(beta_row)
            local partial = h:copy_range_text(beta_row + 1, beta_row + 1)
            assert.is_false(partial.whole)
            assert.is_truthy(partial.text:find("beta", 1, true) ~= nil)
            assert.is_nil(partial.text:find("pi-loop", 1, true))
        end)

        it("flushes a pending marker unchanged at a structural tool boundary", function()
            start_self_paced_turn(h, "loop prompt")
            h:on_text_delta("Before tool\n<!-- pi-loop next=2m -->")
            pump(20)
            assert.is_nil(buffer_text(h):find("pi-loop", 1, true))

            h:on_tool_start("read", "tool-1", { path = "x.lua" })
            pump(30)
            h:on_tool_end("read", "tool-1", "body", false)
            pump(30)
            assert.is_truthy(buffer_text(h):find("<!-- pi-loop next=2m -->", 1, true) ~= nil)

            h:on_agent_start(nil)
            pump(20)
            h:on_text_delta("After tool\n<!-- pi-loop next=30s -->")
            pump(20)
            h:on_agent_end("Completed")
            pump(40)
            local buf = buffer_text(h)
            assert.is_truthy(buf:find("After tool", 1, true) ~= nil)
            assert.is_nil(buf:find("next=30s", 1, true))
        end)

        it("resets the self-paced flag on the next user message", function()
            stream_assistant_turn(h, "first\n<!-- pi-loop next=2m -->", { self_paced = true })
            assert.is_true(h._loop_self_paced)
            assert.is_nil(buffer_text(h):find("pi-loop", 1, true))

            stream_assistant_turn(h, "second <!-- pi-loop next=1m -->", { self_paced = false })
            assert.is_false(h._loop_self_paced)
            assert.is_truthy(buffer_text(h):find("<!-- pi-loop next=1m -->", 1, true) ~= nil)
            assert.are.equal("second <!-- pi-loop next=1m -->", last_assistant_copy(h))
        end)
    end)

    describe("replay path", function()
        local h

        before_each(function()
            h = History.new(TAB)
        end)

        after_each(function()
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end)

        it("strips the instruction suffix from replayed user messages and marks the turn self-paced", function()
            local Marker = marker()
            h:add_user_message("replayed prompt" .. Marker.INSTRUCTION_SUFFIX, 1700000000000)
            pump(40)
            assert.is_true(h._loop_self_paced)
            assert.is_truthy(buffer_text(h):find("replayed prompt", 1, true) ~= nil)
            assert.is_nil(buffer_text(h):find("pi-loop-instruction", 1, true))
            local user_row = row_with(h, "replayed prompt")
            local target = h:copy_target_at(user_row)
            assert.are.equal("user", target.kind)
            assert.are.equal("replayed prompt", target.text)
        end)

        it("filters replayed assistant text through on_text_delta and on_agent_end", function()
            h:add_user_message("replayed prompt", 1700000000000, nil, nil, { self_paced = true })
            pump(30)
            h:on_agent_start(1700000001000)
            pump(30)
            h:on_text_delta("Replay answer.\n<!-- pi-loop ")
            h:on_text_delta("next=45s -->")
            pump(30)
            h:on_agent_end()
            pump(50)
            local buf = buffer_text(h)
            assert.is_truthy(buf:find("Replay answer.", 1, true) ~= nil)
            assert.is_nil(buf:find("pi-loop", 1, true))
            assert.are.equal("Replay answer.", last_assistant_copy(h))
        end)

        it("filters manager.replay_messages user suffix and assistant marker end-to-end", function()
            local Marker = marker()
            local messages = {
                {
                    role = "user",
                    timestamp = 1700000000000,
                    content = { { type = "text", text = "check status" .. Marker.INSTRUCTION_SUFFIX } },
                },
                {
                    role = "assistant",
                    timestamp = 1700000001000,
                    content = { { type = "text", text = "Everything is green.\n<!-- pi-loop next=5m -->" } },
                },
            }
            local chat = Chat.new(REPLAY_TAB, "side", {
                send = function()
                    return true
                end,
            })
            chat.show_startup_block = function() end
            chat.ensure_shown_and_focus_prompt = function() end
            local session = {
                id = "loop-marker-replay-spec",
                cwd = vim.fn.getcwd(),
                chat = chat,
                attention = { pending = {} },
                startup_announcements = {},
                system_errors = {},
                changed_files = {},
                rpc = {
                    send = function(_, cmd, cb)
                        if cmd.type == "get_messages" then
                            vim.schedule(function()
                                if cb then
                                    cb({ success = true, data = { messages = messages } })
                                end
                            end)
                            return true
                        end
                        if cmd.type == "get_commands" then
                            if cb then
                                cb({ success = true, data = { commands = {} } })
                            end
                            return true
                        end
                        if cmd.type == "get_state" then
                            if cb then
                                cb({ success = true, data = {} })
                            end
                            return true
                        end
                        return true
                    end,
                },
            }

            local saved_fetch = require("pi.cache.commands").fetch
            local saved_refresh = Manager.refresh_state
            local saved_loop_store = package.loaded["pi.loop_store"]
            require("pi.cache.commands").fetch = function(_, cb)
                if cb then
                    cb({})
                end
            end
            Manager.refresh_state = function() end
            package.loaded["pi.loop_store"] = {
                keys_for_session = function()
                    return {}
                end,
            }

            Manager.reload_messages(session)
            local ok = vim.wait(2000, function()
                return chat._history:buf()
                    and vim.api.nvim_buf_is_valid(chat._history:buf())
                    and buffer_text(chat._history):find("Everything is green.", 1, true) ~= nil
                    and chat._history._entries
                    and #chat._history._entries >= 2
            end, 20)
            pump(80)

            local buf = buffer_text(chat._history)
            local passed = ok
                and buf:find("check status", 1, true) ~= nil
                and buf:find("pi-loop-instruction", 1, true) == nil
                and buf:find("pi-loop", 1, true) == nil
                and chat._history._loop_self_paced == true
                and last_assistant_copy(chat._history) == "Everything is green."

            require("pi.cache.commands").fetch = saved_fetch
            Manager.refresh_state = saved_refresh
            package.loaded["pi.loop_store"] = saved_loop_store
            teardown_chat(chat)

            assert.is_true(passed, "manager replay did not strip/filter markers:\n" .. buf)
        end)
    end)
end)
