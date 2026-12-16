local Viewer = require("pi.ui.subsession_viewer")
local History = require("pi.ui.chat.history")
local Manifest = require("pi.subsessions.manifest")
local Sessions = require("pi.sessions.manager")
local Read = require("pi.subsessions.read")
local Subsessions = require("pi.subsessions")
local Notify = require("pi.notify")
local Config = require("pi.config")

local function pump(ms)
    vim.wait(ms or 50, function()
        return false
    end, 10)
end

--- Concatenated text of a float's footer chunks ("" when it has none), so a
--- spec can assert on the badge without caring about chunk boundaries.
---@param win integer
---@return string
local function footer_of(win)
    local cfg = vim.api.nvim_win_get_config(win)
    local text = ""
    for _, chunk in ipairs(cfg.footer or {}) do
        text = text .. chunk[1]
    end
    return text
end

describe("pi.ui.subsession_viewer", function()
    local tmp_dir = nil

    before_each(function()
        tmp_dir = vim.fn.tempname()
        vim.fn.mkdir(tmp_dir, "p")
        Viewer.close()
        Config.options.assistant_render = "classic"
    end)

    after_each(function()
        Viewer.close()
        Config.options.assistant_render = "grouped"
        if tmp_dir and vim.fn.isdirectory(tmp_dir) == 1 then
            vim.fn.delete(tmp_dir, "rf")
        end
    end)

    it("reports not open when idle", function()
        assert.is_false(Viewer.is_open())
        assert.is_nil(Viewer.viewed_child_id())
    end)

    it("parses dormant session JSONL entries including session_info and compaction_summary", function()
        local file_path = tmp_dir .. "/session.jsonl"
        local lines = {
            vim.json.encode({ type = "session", sessionId = "sess-123", cwd = "/tmp/some-worktree" }),
            vim.json.encode({ type = "session_info", name = "Test Worker Session" }),
            vim.json.encode({ type = "message", message = { role = "user", content = "Hello world" } }),
            vim.json.encode({
                type = "message",
                message = {
                    role = "assistant",
                    content = {
                        { type = "text", text = "Hi there" },
                        {
                            type = "toolCall",
                            toolCallId = "call_1",
                            toolName = "read",
                            arguments = { path = "foo.lua" },
                        },
                    },
                },
            }),
            vim.json.encode({
                type = "message",
                message = { role = "toolResult", toolCallId = "call_1", content = "file content", isError = false },
            }),
            vim.json.encode({
                type = "compaction_summary",
                summary = "Compacted previous context",
                tokensBefore = 4500,
            }),
            "invalid json line that should be ignored",
            "",
        }

        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(table.concat(lines, "\n"))
        f:close()

        local msgs, session_name, status = Viewer._load_messages_from_jsonl(file_path)
        assert.equals("Test Worker Session", session_name)
        assert.equals("/tmp/some-worktree", status.cwd)
        assert.equals(4, #msgs)
        assert.equals("user", msgs[1].role)
        assert.equals("Hello world", msgs[1].content)
        assert.equals("assistant", msgs[2].role)
        assert.equals("toolResult", msgs[3].role)
        assert.equals("compactionSummary", msgs[4].role)
        assert.equals("Compacted previous context", msgs[4].summary)
        assert.equals(4500, msgs[4].tokensBefore)
    end)

    it("replays messages into ChatHistory without error", function()
        local h = History.new(-999)
        local messages = {
            { role = "user", content = "Please inspect files" },
            {
                role = "assistant",
                content = {
                    { type = "thinking", thinking = "Thinking step 1" },
                    { type = "text", text = "I will check the directory." },
                    {
                        type = "toolCall",
                        toolCallId = "call_read_1",
                        toolName = "read",
                        arguments = { path = "init.lua" },
                    },
                },
            },
            {
                role = "toolResult",
                toolCallId = "call_read_1",
                toolName = "read",
                content = "return {}",
                isError = false,
            },
            {
                role = "compactionSummary",
                summary = "Compacted 1000 tokens",
                tokensBefore = 1000,
            },
            {
                role = "bashExecution",
                command = "ls -la",
                output = "total 0\n",
                exitCode = 0,
            },
        }

        Viewer._replay(h, messages)
        pump(100)

        local buf = h:buf()
        local line_count = vim.api.nvim_buf_line_count(buf)
        assert.is_true(line_count > 1)

        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("Please inspect files", 1, true))
        assert.is_truthy(text:find("I will check the directory.", 1, true))
        assert.is_truthy(text:find("ls -la", 1, true))

        h:clear()
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end)

    it("merges replayed assistant messages into one grouped run with derived duration", function()
        Config.options.assistant_render = "grouped"
        local h = History.new(-998)
        local BASE = 1750000000000
        local T1 = BASE
        local T2 = BASE + 20000
        local messages = {
            { role = "user", content = "Run the checks.", timestamp = BASE - 5000 },
            {
                role = "assistant",
                timestamp = T1,
                durationMs = 12000,
                content = {
                    { type = "thinking", thinking = "first thought" },
                    {
                        type = "toolCall",
                        toolCallId = "call_1",
                        toolName = "bash",
                        arguments = { command = "first command --one" },
                    },
                },
            },
            {
                role = "toolResult",
                toolCallId = "call_1",
                toolName = "bash",
                content = "ok one",
                isError = false,
                timestamp = BASE + 14000,
            },
            {
                role = "assistant",
                timestamp = T2,
                durationMs = 8000,
                content = {
                    { type = "thinking", thinking = "second thought" },
                    {
                        type = "toolCall",
                        toolCallId = "call_2",
                        toolName = "bash",
                        arguments = { command = "second command --two" },
                    },
                },
            },
            {
                role = "toolResult",
                toolCallId = "call_2",
                toolName = "bash",
                content = "ok two",
                isError = false,
                timestamp = BASE + 35400,
            },
        }

        Viewer._replay(h, messages)
        pump(200)

        assert.are.equal(1, #h._runs, "viewer replay merges the two assistant messages into one run")
        local text = table.concat(vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false), "\n")
        assert.is_truthy(
            text:find("4 steps · 2 bash · 2 thoughts · 35.4s", 1, true),
            "viewer replay derives the run duration, got:\n" .. text
        )
        assert.is_nil(text:find("0ms", 1, true), "viewer replay never renders 0ms")

        h:clear()
        pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
    end)

    it("opens dormant subsession in a centered float with expected title, options, and keymaps", function()
        local child_id = "child-dormant-1"
        local file_path = tmp_dir .. "/dormant.jsonl"
        local lines = {
            vim.json.encode({ type = "message", message = { role = "user", content = "Task prompt" } }),
            vim.json.encode({ type = "message", message = { role = "assistant", content = "Completed task" } }),
        }
        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(table.concat(lines, "\n"))
        f:close()

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return {
                [child_id] = {
                    name = "Worker Alpha",
                    status = "dormant",
                    task_prompt = "Task prompt",
                    parent_id = "p-1",
                    config = { model = { provider = "anthropic", id = "claude-3-5-sonnet" } },
                    reported = true,
                    created_at = "now",
                    last_active_at = "now",
                },
            }
        end
        Read.find_path = function(id)
            if id == child_id then
                return file_path
            end
            return nil
        end
        Sessions.get_by_id = function()
            return nil
        end

        local closed_called = false
        Viewer.open(child_id, {
            on_close = function()
                closed_called = true
            end,
        })

        Manifest.load = orig_load
        Read.find_path = orig_find_path
        Sessions.get_by_id = orig_get_by_id

        assert.is_true(Viewer.is_open())
        assert.equals(child_id, Viewer.viewed_child_id())

        local win = Viewer._win()
        assert.is_not_nil(win)
        assert.is_true(vim.api.nvim_win_is_valid(win))

        local cfg = vim.api.nvim_win_get_config(win)
        assert.is_table(cfg.border)
        assert.equals("╭", cfg.border[1])
        assert.equals(" Worker Alpha ", cfg.title[1][1])
        local expected_w = math.max(20, math.min(vim.o.columns - 4, math.floor(vim.o.columns * 0.7)))
        local expected_h = math.max(
            5,
            math.min(vim.o.lines - vim.o.cmdheight - 3, math.floor((vim.o.lines - vim.o.cmdheight - 1) * 0.75))
        )
        assert.equals(expected_w, cfg.width)
        assert.equals(expected_h, cfg.height)

        -- Window options
        assert.is_true(vim.wo[win].wrap)
        assert.is_false(vim.wo[win].number)
        assert.is_false(vim.wo[win].relativenumber)
        assert.equals("no", vim.wo[win].signcolumn)
        assert.is_false(vim.wo[win].foldenable)

        local history = Viewer._history()
        assert.is_not_nil(history)
        local buf = history:buf()
        assert.equals("pi-chat-history", vim.bo[buf].filetype)
        assert.equals("nofile", vim.bo[buf].buftype)

        pump(100)
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("Task prompt", 1, true))
        assert.is_truthy(text:find("Completed task", 1, true))

        -- Close
        Viewer.close()
        assert.is_false(Viewer.is_open())
        assert.is_nil(Viewer.viewed_child_id())
        assert.is_false(vim.api.nvim_win_is_valid(win))
        assert.is_false(vim.api.nvim_buf_is_valid(buf))
        assert.is_true(closed_called)
    end)

    it("respects custom width, height, and border from subagent.viewer config and opts", function()
        local child_id = "child-dim-1"
        local file_path = tmp_dir .. "/dim.jsonl"
        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(vim.json.encode({ type = "message", message = { role = "user", content = "dim test" } }))
        f:close()

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        Manifest.load = function()
            return {
                [child_id] = {
                    name = "Dim Worker",
                    status = "dormant",
                    task_prompt = "dim test",
                    parent_id = "p-1",
                    config = { model = { provider = "anthropic", id = "claude-3-5-sonnet" } },
                    reported = true,
                    created_at = "now",
                    last_active_at = "now",
                },
            }
        end
        Read.find_path = function()
            return file_path
        end

        -- 1. Test via config options
        Config.setup({
            subagent = {
                viewer = {
                    width = 60,
                    height = 20,
                    border = "single",
                },
            },
        })

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())
        local win = Viewer._win()
        local win_cfg = vim.api.nvim_win_get_config(win)
        assert.equals(60, win_cfg.width)
        assert.equals(20, win_cfg.height)
        assert.equals("┌", win_cfg.border[1])
        Viewer.close()

        -- 2. Test via opts override
        Viewer.open(child_id, {
            width = 45,
            height = 15,
            border = "double",
        })
        assert.is_true(Viewer.is_open())
        win = Viewer._win()
        win_cfg = vim.api.nvim_win_get_config(win)
        assert.equals(45, win_cfg.width)
        assert.equals(15, win_cfg.height)
        assert.equals("╔", win_cfg.border[1])
        Viewer.close()

        Manifest.load = orig_load
        Read.find_path = orig_find_path
        Config.setup({})
    end)

    it("promotes on <CR> keymap", function()
        local child_id = "child-promote-1"
        local file_path = tmp_dir .. "/promote.jsonl"
        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(vim.json.encode({ type = "message", message = { role = "user", content = "hi" } }))
        f:close()

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        local orig_switch_to = Subsessions.switch_to

        local switched_child = nil
        Manifest.load = function()
            return {
                [child_id] = {
                    name = "Worker Beta",
                    status = "dormant",
                    task_prompt = "hi",
                    parent_id = "p-1",
                    config = { model = { provider = "anthropic", id = "claude-3-5-sonnet" } },
                    reported = true,
                    created_at = "now",
                    last_active_at = "now",
                },
            }
        end
        Read.find_path = function()
            return file_path
        end
        Subsessions.switch_to = function(target, cb)
            switched_child = target
            if cb then
                cb(true)
            end
        end

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())

        local history = Viewer._history()
        local buf = history:buf()

        -- Trigger <CR> keymap on buffer
        local keymaps = vim.api.nvim_buf_get_keymap(buf, "n")
        local cr_map = nil
        for _, m in ipairs(keymaps) do
            if m.lhs == "<CR>" then
                cr_map = m
                break
            end
        end
        assert.is_not_nil(cr_map)
        cr_map.callback()

        Manifest.load = orig_load
        Read.find_path = orig_find_path
        Subsessions.switch_to = orig_switch_to

        assert.equals(child_id, switched_child)
        assert.is_false(Viewer.is_open())
    end)

    it("warns and returns when dormant session file is not found", function()
        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        local orig_get_by_id = Sessions.get_by_id
        local orig_warn = Notify.warn

        local warned = false
        Manifest.load = function()
            return {}
        end
        Read.find_path = function()
            return nil
        end
        Sessions.get_by_id = function()
            return nil
        end
        Notify.warn = function(msg)
            if msg:find("Session file not found", 1, true) then
                warned = true
            end
        end

        Viewer.open("nonexistent-child")

        Manifest.load = orig_load
        Read.find_path = orig_find_path
        Sessions.get_by_id = orig_get_by_id
        Notify.warn = orig_warn

        assert.is_true(warned)
        assert.is_false(Viewer.is_open())
    end)

    it("opens live session and queries RPC get_messages", function()
        local child_id = "child-live-1"

        local rpc_sent = false
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_sent = true
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return {
                [child_id] = {
                    name = "Live Worker",
                    status = "active",
                    task_prompt = "run live",
                    parent_id = "p-1",
                    config = { model = { provider = "anthropic", id = "claude-3-5-sonnet" } },
                    reported = false,
                    created_at = "now",
                    last_active_at = "now",
                },
            }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)

        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id

        assert.is_true(Viewer.is_open())
        assert.is_true(rpc_sent)
        assert.is_not_nil(rpc_cb)

        -- Deliver response
        rpc_cb({
            success = true,
            data = {
                messages = {
                    { role = "user", content = "Live input prompt" },
                    { role = "assistant", content = "Live output response" },
                },
            },
        })

        pump(100)

        local history = Viewer._history()
        local buf = history:buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("Live input prompt", 1, true))
        assert.is_truthy(text:find("Live output response", 1, true))

        Viewer.close()
        assert.is_false(Viewer.is_open())
    end)

    it("re-opening closes previous viewer without leaking buffers or windows", function()
        local file_1 = tmp_dir .. "/s1.jsonl"
        local file_2 = tmp_dir .. "/s2.jsonl"
        local f1 = io.open(file_1, "w")
        assert.is_not_nil(f1)
        f1:write(vim.json.encode({ type = "message", message = { role = "user", content = "s1 text" } }))
        f1:close()
        local f2 = io.open(file_2, "w")
        assert.is_not_nil(f2)
        f2:write(vim.json.encode({ type = "message", message = { role = "user", content = "s2 text" } }))
        f2:close()

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return {
                ["child-1"] = { name = "Child 1", status = "dormant" },
                ["child-2"] = { name = "Child 2", status = "dormant" },
            }
        end
        Read.find_path = function(id)
            return id == "child-1" and file_1 or file_2
        end
        Sessions.get_by_id = function()
            return nil
        end

        Viewer.open("child-1")
        local win1 = Viewer._win()
        local buf1 = Viewer._history():buf()
        assert.equals("child-1", Viewer.viewed_child_id())

        Viewer.open("child-2")
        local win2 = Viewer._win()
        local buf2 = Viewer._history():buf()
        assert.equals("child-2", Viewer.viewed_child_id())

        Manifest.load = orig_load
        Read.find_path = orig_find_path
        Sessions.get_by_id = orig_get_by_id

        assert.is_not_equal(win1, win2)
        assert.is_false(vim.api.nvim_win_is_valid(win1))
        assert.is_false(vim.api.nvim_buf_is_valid(buf1))
        assert.is_true(vim.api.nvim_win_is_valid(win2))
        assert.is_true(vim.api.nvim_buf_is_valid(buf2))

        Viewer.close()
    end)

    it("handles q and Esc to close the viewer", function()
        local file_path = tmp_dir .. "/keys.jsonl"
        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(vim.json.encode({ type = "message", message = { role = "user", content = "hello" } }))
        f:close()

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return { ["c-keys"] = { name = "Worker Keys", status = "dormant" } }
        end
        Read.find_path = function()
            return file_path
        end
        Sessions.get_by_id = function()
            return nil
        end

        Viewer.open("c-keys")
        assert.is_true(Viewer.is_open())
        local buf = Viewer._history():buf()

        local keymaps = vim.api.nvim_buf_get_keymap(buf, "n")
        local q_map = nil
        local esc_map = nil
        for _, m in ipairs(keymaps) do
            if m.lhs == "q" then
                q_map = m
            elseif m.lhs == "<Esc>" then
                esc_map = m
            end
        end
        assert.is_not_nil(q_map)
        assert.is_not_nil(esc_map)

        q_map.callback()
        assert.is_false(Viewer.is_open())

        -- Reopen to test Esc
        Viewer.open("c-keys")
        assert.is_true(Viewer.is_open())
        esc_map.callback()
        assert.is_false(Viewer.is_open())

        Manifest.load = orig_load
        Read.find_path = orig_find_path
        Sessions.get_by_id = orig_get_by_id
    end)

    it("ignores RPC response if viewer was closed before response arrives", function()
        local child_id = "child-race"
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    rpc_cb = cb
                    return true
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return { [child_id] = { name = "Live Race", status = "active" } }
        end
        Sessions.get_by_id = function()
            return mock_session
        end

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())
        assert.is_not_nil(rpc_cb)

        -- Close before RPC completes
        Viewer.close()
        assert.is_false(Viewer.is_open())

        -- Deliver response after close - should not throw
        rpc_cb({
            success = true,
            data = { messages = { { role = "user", content = "late message" } } },
        })
        pump(50)

        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("updates buffer on live streaming events", function()
        local child_id = "child-stream-1"
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return { [child_id] = { name = "Stream Worker", status = "active" } }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())
        assert.is_not_nil(rpc_cb)

        -- Initial load finishes
        rpc_cb({
            success = true,
            data = { messages = { { role = "user", content = "Initial prompt" } } },
        })
        pump(100)

        -- Stream events arrive
        Viewer.on_session_event(mock_session, { type = "agent_start" })
        Viewer.on_session_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "thinking_start" },
        })
        Viewer.on_session_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "thinking_delta", delta = "Thinking deeply..." },
        })
        Viewer.on_session_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "thinking_end" },
        })
        Viewer.on_session_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = "I found the answer." },
        })
        Viewer.on_session_event(mock_session, {
            type = "tool_execution_start",
            toolName = "read",
            toolCallId = "call_99",
            args = { path = "foo.lua" },
        })
        Viewer.on_session_event(mock_session, {
            type = "tool_execution_end",
            toolName = "read",
            toolCallId = "call_99",
            result = "file content",
            isError = false,
        })
        Viewer.on_session_event(mock_session, { type = "agent_end" })
        pump(150)

        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("Initial prompt", 1, true))
        assert.is_truthy(text:find("I found the answer.", 1, true))
        assert.is_truthy(text:find("foo.lua", 1, true))

        Viewer.close()
        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("buffers events arriving during get_messages loading and flushes them in order", function()
        local child_id = "child-buffer-1"
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return { [child_id] = { name = "Buffer Worker", status = "active" } }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        assert.is_true(Viewer.is_open())
        assert.is_true(Viewer._loading())

        -- Arrive while loading
        Viewer.on_session_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = "first queued chunk" },
        })
        Viewer.on_session_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = " second queued chunk" },
        })

        local queue = Viewer._event_queue()
        assert.is_not_nil(queue)
        assert.equals(2, #queue)

        -- Deliver response
        rpc_cb({
            success = true,
            data = { messages = { { role = "user", content = "Queued base prompt" } } },
        })
        pump(100)

        assert.is_false(Viewer._loading())
        assert.is_nil(Viewer._event_queue())

        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("Queued base prompt", 1, true))
        assert.is_truthy(text:find("first queued chunk second queued chunk", 1, true))

        Viewer.close()
        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("keeps the title free of run status across agent_start and agent_end", function()
        local child_id = "child-title-1"
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            -- A real child manifest row always carries its parent lineage.
            return { [child_id] = { name = "Title Worker", status = "idle", parent_id = "p-1" } }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        rpc_cb({ success = true, data = { messages = {} } })
        pump(100)

        local win = Viewer._win()
        local cfg = vim.api.nvim_win_get_config(win)
        assert.equals(" Title Worker ", cfg.title[1][1])

        -- The title carries the checkout, never the run state: a preview shows
        -- the conversation, which answers "is it still running" by itself.
        Viewer.on_session_event(mock_session, { type = "agent_start" })
        pump(100)
        cfg = vim.api.nvim_win_get_config(win)
        assert.equals(" Title Worker ", cfg.title[1][1])

        Viewer.on_session_event(mock_session, { type = "agent_end" })
        pump(100)
        cfg = vim.api.nvim_win_get_config(win)
        assert.equals(" Title Worker ", cfg.title[1][1])

        Viewer.close()
        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("ignores events for a different session id or after viewer is closed", function()
        local child_id = "child-target-1"
        local other_id = "child-other-2"
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }
        local other_session = {
            id = other_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function()
                    return true
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return { [child_id] = { name = "Target Worker", status = "active" } }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        rpc_cb({
            success = true,
            data = { messages = { { role = "user", content = "Target only" } } },
        })
        pump(100)

        -- Event for different session should be ignored
        Viewer.on_session_event(other_session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = "UNWANTED_OTHER" },
        })
        pump(100)

        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_nil(text:find("UNWANTED_OTHER", 1, true))

        -- Close viewer and send event for target session
        Viewer.close()
        Viewer.on_session_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = "UNWANTED_CLOSED" },
        })
        pump(100)

        assert.is_false(Viewer.is_open())
        assert.is_false(Viewer.is_open_for(child_id))

        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("Sessions.handle_event forwards live events to subsession viewer", function()
        local child_id = "child-fwd-1"
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return { [child_id] = { name = "Forward Worker", status = "active" } }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        rpc_cb({
            success = true,
            data = { messages = { { role = "user", content = "Start forward test" } } },
        })
        pump(100)

        -- Dispatch through Sessions.handle_event
        Sessions.handle_event(mock_session, {
            type = "message_update",
            assistantMessageEvent = { type = "text_delta", delta = "forwarded stream text" },
        })
        pump(100)

        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("forwarded stream text", 1, true))

        Viewer.close()
        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("handles live user message_start and aborted message_end", function()
        local child_id = "child-user-msg-1"
        local rpc_cb = nil
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    if payload.type == "get_messages" then
                        rpc_cb = cb
                        return true
                    end
                    return false
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id

        Manifest.load = function()
            return { [child_id] = { name = "User Msg Worker", status = "active" } }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        rpc_cb({ success = true, data = { messages = {} } })
        pump(100)

        -- Live user message arrives
        Viewer.on_session_event(mock_session, {
            type = "message_start",
            message = { role = "user", content = "Subsequent user instruction" },
        })
        pump(100)

        -- Tool starts then gets aborted
        Viewer.on_session_event(mock_session, {
            type = "tool_execution_start",
            toolName = "bash",
            toolCallId = "call_abort_1",
            args = { command = "sleep 10" },
        })
        Viewer.on_session_event(mock_session, {
            type = "message_end",
            message = { role = "assistant", stopReason = "aborted" },
        })
        pump(100)

        local buf = Viewer._history():buf()
        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        assert.is_truthy(text:find("Subsequent user instruction", 1, true))
        assert.is_truthy(text:find("sleep 10", 1, true))

        Viewer.close()
        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("formats statusline chunks with context, model, and thinking level", function()
        local chunks, plain = Viewer._format_statusline({
            model_id = "claude-3-5-sonnet",
            model_provider = "anthropic",
            model_context_window = 200000,
            thinking_level = "high",
            context_tokens = 25000,
        })
        assert.is_table(chunks)
        assert.is_truthy(plain:find("claude-3-5-sonnet", 1, true))
        assert.is_truthy(plain:find("12.5%/200k · claude-3-5-sonnet · high", 1, true), plain)
        assert.is_nil(plain:find("󰌵", 1, true))
        assert.is_nil(plain:find("󰚩", 1, true))

        -- Thinking off
        local _, plain_off = Viewer._format_statusline({
            model_id = "gpt-4o",
            thinking_level = "off",
        })
        assert.is_truthy(plain_off:find("gpt-4o · off", 1, true), plain_off)
        assert.is_nil(plain_off:find("󰹏", 1, true))

        -- Tokens only without context window
        local _, plain_tokens = Viewer._format_statusline({
            model_id = "deepseek",
            context_tokens = 15000,
        })
        assert.is_truthy(plain_tokens:find("15k", 1, true))

        -- High context warning thresholds
        local chunks_warn = Viewer._format_statusline({
            model_id = "claude",
            model_context_window = 100000,
            context_tokens = 75000, -- 75% > 70% warn
        })
        local found_warn_hl = false
        for _, c in ipairs(chunks_warn) do
            if c[2] == "PiStatusLineWarning" then
                found_warn_hl = true
            end
        end
        assert.is_true(found_warn_hl)

        -- High context error thresholds
        local chunks_err = Viewer._format_statusline({
            model_id = "claude",
            model_context_window = 100000,
            context_tokens = 95000, -- 95% > 90% error
        })
        local found_err_hl = false
        for _, c in ipairs(chunks_err) do
            if c[2] == "PiStatusLineError" then
                found_err_hl = true
            end
        end
        assert.is_true(found_err_hl)

        -- Unknown context (nothing reported yet, or after a compaction):
        -- `?/200k` like the chat statusline and :PiSessionStats, never a word.
        local _, plain_unknown = Viewer._format_statusline({
            model_id = "claude",
            model_context_window = 200000,
        })
        assert.is_truthy(plain_unknown:find("?/200k", 1, true))
    end)

    it("renders the ambiguity suffix attached by default and hides it with provider=never", function()
        local saved = Config.options.statusline
        local ok, err = pcall(function()
            local _, plain = Viewer._format_statusline({
                model_id = "deepseek-flash",
                model_provider = "cliproxyapi",
                model_ambiguity_suffix = "@cpa",
            })
            assert.is_truthy(plain:find("deepseek-flash@cpa", 1, true), plain)
            assert.is_nil(plain:find("[cpa]", 1, true))

            Config.options.statusline = vim.tbl_deep_extend("force", {}, saved, {
                components = { model = { provider = "never" } },
            })
            local _, hidden = Viewer._format_statusline({
                model_id = "deepseek-flash",
                model_provider = "cliproxyapi",
                model_ambiguity_suffix = "@cpa",
            })
            assert.is_truthy(hidden:find("deepseek-flash", 1, true))
            assert.is_nil(hidden:find("@cpa", 1, true))
        end)
        Config.options.statusline = saved
        if not ok then
            error(err)
        end
    end)

    it("renders provider=always as the @alias suffix attached without brackets", function()
        local saved = Config.options.statusline
        Config.options.statusline = vim.tbl_deep_extend("force", {}, saved, {
            components = { model = { provider = "always" } },
        })
        local ok, err = pcall(function()
            local _, plain = Viewer._format_statusline({
                model_id = "deepseek-flash",
                model_provider = "cliproxyapi",
            })
            assert.is_truthy(plain:find("deepseek-flash@cpa", 1, true), plain)
            assert.is_nil(plain:find("[", 1, true))
        end)
        Config.options.statusline = saved
        if not ok then
            error(err)
        end
    end)

    it("renders thinking as lowercase words with the level highlight by default", function()
        local chunks, plain = Viewer._format_statusline({
            model_id = "claude-3-5-sonnet",
            thinking_level = "high",
        })
        assert.is_truthy(plain:find("claude-3-5-sonnet · high", 1, true), plain)
        assert.is_nil(plain:find("󰌵", 1, true))
        local found = false
        for _, chunk in ipairs(chunks) do
            if chunk[1] == "high" then
                assert.are.equal("PiThinkingHigh", chunk[2])
                found = true
            end
        end
        assert.is_true(found)
    end)

    it("leads the statusline with the viewed session's worktree badge", function()
        local chunks, plain = Viewer._format_statusline({
            model_id = "claude-3-5-sonnet",
            worktree_name = "wt-isolation",
        })
        assert.is_table(chunks)
        -- chunks[1] is the leading pad, so the badge is the first component.
        assert.are.equal("󰙅 wt-isolation", chunks[2][1])
        assert.are.equal("PiSessionsListWorktree", chunks[2][2])
        assert.is_truthy(plain:find("󰙅 wt-isolation", 1, true))
        -- It leads: which checkout is a constant, tokens/model are not.
        assert.is_true(plain:find("󰙅", 1, true) < plain:find("claude-3-5-sonnet", 1, true))

        -- A session with no worktree keeps the footer it had: no empty badge.
        local _, plain_none = Viewer._format_statusline({ model_id = "gpt-4o" })
        assert.is_nil(plain_none:find("󰙅", 1, true))

        -- subagent.viewer.worktree = false drops the badge, never the footer.
        local orig_worktree = Config.options.subagent.viewer.worktree
        Config.options.subagent.viewer.worktree = false
        local ok, err = pcall(function()
            local dropped, plain_dropped = Viewer._format_statusline({
                model_id = "gpt-4o",
                worktree_name = "wt-isolation",
            })
            assert.is_table(dropped)
            assert.is_nil(plain_dropped:find("󰙅", 1, true))
            assert.is_truthy(plain_dropped:find("gpt-4o", 1, true))
        end)
        Config.options.subagent.viewer.worktree = orig_worktree
        if not ok then
            error(err)
        end
    end)

    it("parses model, thinking, and usage from dormant JSONL file", function()
        local file_path = tmp_dir .. "/status_session.jsonl"
        local lines = {
            vim.json.encode({ type = "session", sessionId = "sess-status-1" }),
            vim.json.encode({ type = "model_change", modelId = "gemini-flash", provider = "google" }),
            vim.json.encode({ type = "thinking_level_change", thinkingLevel = "medium" }),
            vim.json.encode({
                type = "message",
                message = {
                    role = "assistant",
                    usage = { input = 4000, output = 1000, cacheRead = 500, cacheWrite = 0 },
                },
            }),
        }
        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(table.concat(lines, "\n"))
        f:close()

        local msgs, session_name, status = Viewer._load_messages_from_jsonl(file_path)
        assert.equals(1, #msgs)
        assert.equals("gemini-flash", status.model_id)
        assert.equals("google", status.model_provider)
        assert.equals("medium", status.thinking_level)
        assert.equals(5500, status.context_tokens)
    end)

    it("displays statusline in float footer when opening dormant session", function()
        local child_id = "dormant-status-1"
        local file_path = tmp_dir .. "/dormant_status.jsonl"
        local lines = {
            vim.json.encode({ type = "session", sessionId = child_id }),
            vim.json.encode({ type = "session_info", name = "Status Worker" }),
            vim.json.encode({ type = "model_change", modelId = "claude-3-7-sonnet" }),
            vim.json.encode({ type = "thinking_level_change", thinkingLevel = "high" }),
            vim.json.encode({
                type = "message",
                message = {
                    role = "assistant",
                    usage = { input = 10000, output = 2000, cacheRead = 0, cacheWrite = 0 },
                },
            }),
        }
        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(table.concat(lines, "\n"))
        f:close()

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        Manifest.load = function()
            return {
                [child_id] = {
                    name = "Status Worker",
                    status = "dormant",
                    config = { model = { id = "claude-3-7-sonnet" }, thinking_level = "high" },
                },
            }
        end
        Read.find_path = function(id)
            if id == child_id then
                return file_path
            end
            return nil
        end

        Viewer.open(child_id)
        pump(100)

        assert.is_true(Viewer.is_open())
        local win = Viewer._win()
        local cfg = vim.api.nvim_win_get_config(win)
        assert.is_table(cfg.footer)
        local footer_text = ""
        for _, chunk in ipairs(cfg.footer) do
            footer_text = footer_text .. chunk[1]
        end
        assert.is_truthy(footer_text:find("claude-3-7-sonnet", 1, true))
        assert.is_truthy(footer_text:find("12k · claude-3-7-sonnet · high", 1, true), footer_text)
        assert.is_truthy(footer_text:find("12k", 1, true))
        -- The float window's local 'statusline' must stay untouched: under
        -- 'laststatus' = 3 it feeds the global statusline and would duplicate
        -- the footer at the bottom of the screen.
        assert.is_nil(vim.wo[win].statusline:find("claude-3-7-sonnet", 1, true))
        assert.is_nil(vim.wo[win].statusline:find("12k", 1, true))

        Viewer.close()
        Manifest.load = orig_load
        Read.find_path = orig_find_path
    end)

    it("respects statusline = false in subagent.viewer config and opts", function()
        local child_id = "status-disabled-1"
        local file_path = tmp_dir .. "/status_off.jsonl"
        local lines = {
            vim.json.encode({ type = "session", sessionId = child_id }),
            vim.json.encode({ type = "model_change", modelId = "claude-3-7-sonnet" }),
        }
        local f = io.open(file_path, "w")
        assert.is_not_nil(f)
        f:write(table.concat(lines, "\n"))
        f:close()

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        Manifest.load = function()
            return { [child_id] = { name = "Worker", status = "dormant" } }
        end
        Read.find_path = function()
            return file_path
        end

        Viewer.open(child_id, { statusline = false })
        pump(100)

        local win = Viewer._win()
        local cfg = vim.api.nvim_win_get_config(win)
        assert.is_nil(cfg.footer)

        Viewer.close()
        Manifest.load = orig_load
        Read.find_path = orig_find_path
    end)

    it("badges the footer with the worktree the list row forwarded", function()
        local child_id = "dormant-worktree-1"
        local file_path = tmp_dir .. "/dormant_worktree.jsonl"
        vim.fn.writefile({
            vim.json.encode({ type = "session", sessionId = child_id }),
            vim.json.encode({ type = "session_info", name = "Worktree Worker" }),
            vim.json.encode({ type = "model_change", modelId = "claude-3-7-sonnet" }),
        }, file_path)

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        Manifest.load = function()
            return { [child_id] = { name = "Worktree Worker", status = "dormant" } }
        end
        Read.find_path = function()
            return file_path
        end

        Viewer.open(child_id, { worktree = "wt-assigned" })
        pump(100)

        assert.is_true(Viewer.is_open())
        assert.are.equal("wt-assigned", Viewer._status().worktree_name)
        local text = footer_of(Viewer._win())
        assert.is_truthy(text:find("󰙅 wt-assigned", 1, true))
        assert.is_truthy(text:find("claude-3-7-sonnet", 1, true))

        Viewer.close()
        Manifest.load = orig_load
        Read.find_path = orig_find_path
    end)

    it("detects the worktree from the transcript cwd when the row forwards none", function()
        local child_id = "dormant-worktree-detect-1"
        local file_path = tmp_dir .. "/dormant_worktree_detect.jsonl"
        local session_cwd = tmp_dir .. "/wt-detected"
        vim.fn.writefile({
            vim.json.encode({ type = "session", sessionId = child_id, cwd = session_cwd }),
            vim.json.encode({ type = "model_change", modelId = "claude-3-7-sonnet" }),
        }, file_path)

        local orig_load = Manifest.load
        local orig_find_path = Read.find_path
        local real_worktree = package.loaded["pi.worktree"]
        Manifest.load = function()
            return { [child_id] = { name = "Detected Worker", status = "dormant" } }
        end
        Read.find_path = function()
            return file_path
        end
        -- The real detector is a filesystem read; stub it so this spec needs no
        -- git repository at all (tests/worktree_spec.lua covers the real one).
        local function stub_detect(info)
            package.loaded["pi.worktree"] = {
                detect = function(cwd)
                    return cwd == session_cwd and info or nil
                end,
            }
        end

        local ok, err = pcall(function()
            stub_detect({ kind = "linked", name = "wt-detected", path = session_cwd })
            Viewer.open(child_id)
            pump(100)
            assert.are.equal("wt-detected", Viewer._status().worktree_name)
            assert.is_truthy(footer_of(Viewer._win()):find("󰙅 wt-detected", 1, true))
            Viewer.close()

            -- A session in the repository's *main* checkout gets no badge: the
            -- badge means "not the checkout your buffers are in", exactly like
            -- the chat title's.
            stub_detect({ kind = "main", name = "repo", path = session_cwd })
            Viewer.open(child_id)
            pump(100)
            assert.is_nil(Viewer._status().worktree_name)
            assert.is_nil(footer_of(Viewer._win()):find("󰙅", 1, true))
            Viewer.close()
        end)

        Manifest.load = orig_load
        Read.find_path = orig_find_path
        package.loaded["pi.worktree"] = real_worktree
        if not ok then
            error(err)
        end
    end)

    it("updates statusline when live RPC get_state, get_messages, and live events arrive", function()
        local child_id = "child-live-status-1"
        local rpc_cbs = {}
        local mock_session = {
            id = child_id,
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(self, payload, cb)
                    rpc_cbs[payload.type] = cb
                    return true
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id
        Manifest.load = function()
            return { [child_id] = { name = "Live Status Worker", status = "active" } }
        end
        Sessions.get_by_id = function(id)
            if id == child_id then
                return mock_session
            end
            return nil
        end

        Viewer.open(child_id)
        assert.is_not_nil(rpc_cbs["get_state"])
        assert.is_not_nil(rpc_cbs["get_messages"])

        -- get_state responds
        rpc_cbs["get_state"]({
            success = true,
            data = {
                model = { id = "gpt-4o", provider = "openai", contextWindow = 128000 },
                thinkingLevel = "low",
            },
        })
        pump(50)

        local st = Viewer._status()
        assert.equals("gpt-4o", st.model_id)
        assert.equals("openai", st.model_provider)
        assert.equals(128000, st.model_context_window)
        assert.equals("low", st.thinking_level)

        -- get_messages responds with usage
        rpc_cbs["get_messages"]({
            success = true,
            data = {
                messages = {
                    {
                        role = "assistant",
                        usage = { input = 20000, output = 5600, cacheRead = 0, cacheWrite = 0 },
                    },
                },
            },
        })
        pump(50)

        assert.equals(25600, Viewer._status().context_tokens)
        local win = Viewer._win()
        local cfg = vim.api.nvim_win_get_config(win)
        local footer_text = ""
        for _, chunk in ipairs(cfg.footer) do
            footer_text = footer_text .. chunk[1]
        end
        assert.is_truthy(footer_text:find("gpt-4o", 1, true))
        assert.is_truthy(footer_text:find("20.0%/128k · gpt-4o · low", 1, true), footer_text)
        assert.is_truthy(footer_text:find("20.0%/128k", 1, true))

        -- Live event: message_end with higher usage
        Viewer.on_session_event(mock_session, {
            type = "message_end",
            message = {
                role = "assistant",
                usage = { input = 50000, output = 14000, cacheRead = 0, cacheWrite = 0 },
            },
        })
        pump(50)
        assert.equals(64000, Viewer._status().context_tokens)

        -- Live event: thinking_level_change
        Viewer.on_session_event(mock_session, {
            type = "thinking_level_change",
            thinkingLevel = "high",
        })
        pump(50)
        assert.equals("high", Viewer._status().thinking_level)

        -- Live event: model_change
        Viewer.on_session_event(mock_session, {
            type = "model_change",
            modelId = "claude-3-5",
            contextWindow = 200000,
        })
        pump(50)
        assert.equals("claude-3-5", Viewer._status().model_id)
        assert.equals(200000, Viewer._status().model_context_window)

        Viewer.close()
        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
    end)

    it("resolves the ambiguity suffix from cached models and clears it on model_change", function()
        local child_id = "child-live-ambiguity-1"
        local rpc_cbs = {}
        local mock_session = {
            id = child_id,
            _models_cache = {
                fetched_at = os.time(),
                list = {
                    { id = "deepseek-flash", provider = "cliproxyapi", baseUrl = "https://a.example/v1" },
                    { id = "deepseek-flash", provider = "openrouter", baseUrl = "https://b.example/v1" },
                },
            },
            rpc = {
                is_running = function()
                    return true
                end,
                send = function(_, payload, cb)
                    rpc_cbs[payload.type] = cb
                    return true
                end,
            },
        }

        local orig_load = Manifest.load
        local orig_get_by_id = Sessions.get_by_id
        local orig_list_all = Sessions.list_all
        Manifest.load = function()
            return { [child_id] = { name = "Ambiguity Worker", status = "active" } }
        end
        Sessions.get_by_id = function(id)
            return id == child_id and mock_session or nil
        end
        Sessions.list_all = function()
            return { mock_session }
        end

        local ok, err = pcall(function()
            Viewer.open(child_id)
            rpc_cbs["get_state"]({
                success = true,
                data = {
                    model = {
                        id = "deepseek-flash",
                        provider = "cliproxyapi",
                        baseUrl = "https://a.example/v1",
                        contextWindow = 128000,
                    },
                    thinkingLevel = "medium",
                },
            })
            rpc_cbs["get_messages"]({ success = true, data = { messages = {} } })
            pump(50)

            local st = Viewer._status()
            assert.equals("https://a.example/v1", st.model_base_url)
            assert.equals("@cpa", st.model_ambiguity_suffix)
            assert.is_truthy(footer_of(Viewer._win()):find("deepseek-flash@cpa", 1, true))

            Viewer.on_session_event(mock_session, {
                type = "model_change",
                modelId = "claude-3-5",
                provider = "anthropic",
                contextWindow = 200000,
            })
            pump(50)

            st = Viewer._status()
            assert.equals("claude-3-5", st.model_id)
            assert.is_nil(st.model_ambiguity_suffix)
            assert.is_nil(st.model_base_url)
            local text = footer_of(Viewer._win())
            assert.is_truthy(text:find("claude-3-5", 1, true))
            assert.is_nil(text:find("@cpa", 1, true))
        end)

        Viewer.close()
        Manifest.load = orig_load
        Sessions.get_by_id = orig_get_by_id
        Sessions.list_all = orig_list_all
        if not ok then
            error(err)
        end
    end)

    describe("viewer for non-child sessions", function()
        ---@type table<string, any>
        local orig = {}
        ---@type pi.TabId[]
        local tabs = {}

        before_each(function()
            orig = {
                manifest_load = Manifest.load,
                find_path = Read.find_path,
                get_by_id = Sessions.get_by_id,
                list = Sessions.list,
                get_for_tab = Sessions.get_for_tab,
                switch_to = Subsessions.switch_to,
                switch_to_parent = Subsessions.switch_to_parent,
                warn = Notify.warn,
                error = Notify.error,
            }
            tabs = {}
        end)

        after_each(function()
            Viewer.close()
            Manifest.load = orig.manifest_load
            Read.find_path = orig.find_path
            Sessions.get_by_id = orig.get_by_id
            Sessions.list = orig.list
            Sessions.get_for_tab = orig.get_for_tab
            Subsessions.switch_to = orig.switch_to
            Subsessions.switch_to_parent = orig.switch_to_parent
            Notify.warn = orig.warn
            Notify.error = orig.error
            for _, tab in ipairs(tabs) do
                if vim.api.nvim_tabpage_is_valid(tab) then
                    pcall(vim.cmd, "tabclose " .. vim.api.nvim_tabpage_get_number(tab))
                end
            end
            tabs = {}
        end)

        --- An RPC double that records the callback per request type.
        ---@param calls table<string, fun(res: table)>
        ---@return table
        local function make_rpc(calls)
            return {
                is_running = function()
                    return true
                end,
                send = function(_, payload, cb)
                    calls[payload.type] = cb
                    return true
                end,
            }
        end

        ---@param buf integer
        ---@param lhs string
        ---@return table?
        local function find_keymap(buf, lhs)
            for _, map in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
                if map.lhs == lhs then
                    return map
                end
            end
            return nil
        end

        --- Create an extra tabpage, leave it current-inactive, and record it for cleanup.
        ---@return pi.TabId
        local function new_tab()
            vim.cmd("tabnew")
            local tab = vim.api.nvim_get_current_tabpage()
            tabs[#tabs + 1] = tab
            vim.cmd("tabprevious")
            return tab
        end

        ---@param path string
        ---@param lines table[]
        local function write_jsonl(path, lines)
            local f = io.open(path, "w")
            assert.is_not_nil(f)
            f:write(table.concat(lines, "\n"))
            f:close()
        end

        ---@param buf integer
        ---@return string
        local function buf_text(buf)
            return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
        end

        ---@param win integer
        ---@return string
        local function win_title(win)
            local cfg = vim.api.nvim_win_get_config(win)
            return cfg.title[1][1]
        end

        it("opens a live non-child session, replays RPC state, and titles it by id or opts.name", function()
            local parent_id = "parent-live-1"
            local calls = {}
            local mock_session = { id = parent_id, rpc = make_rpc(calls) }

            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function(id)
                if id == parent_id then
                    return mock_session
                end
                return nil
            end

            Viewer.open(parent_id)
            pump(50)

            assert.is_true(Viewer.is_open())
            assert.equals(parent_id, Viewer.viewed_child_id())
            assert.is_true(Viewer.is_open_for(parent_id))
            assert.is_true(Viewer.is_open_for_session(mock_session))
            assert.is_not_nil(calls["get_state"])
            assert.is_not_nil(calls["get_messages"])

            calls["get_state"]({
                success = true,
                data = {
                    model = { id = "gpt-4o", provider = "openai", contextWindow = 128000 },
                    thinkingLevel = "low",
                },
            })
            calls["get_messages"]({
                success = true,
                data = {
                    messages = {
                        { role = "user", content = "Parent prompt" },
                        { role = "assistant", content = "Parent reply" },
                    },
                },
            })
            pump(150)

            local st = Viewer._status()
            assert.equals("gpt-4o", st.model_id)
            assert.equals("openai", st.model_provider)
            assert.equals("low", st.thinking_level)

            local text = buf_text(Viewer._history():buf())
            assert.is_truthy(text:find("Parent prompt", 1, true))
            assert.is_truthy(text:find("Parent reply", 1, true))

            -- No manifest entry and no opts.name -> the raw id is the display name.
            assert.equals(" " .. parent_id .. " ", win_title(Viewer._win()))

            -- Re-open with an explicit override.
            Viewer.close()
            Viewer.open(parent_id, { name = "Given Parent" })
            calls["get_messages"]({ success = true, data = { messages = {} } })
            pump(80)
            assert.equals(" Given Parent ", win_title(Viewer._win()))

            Viewer.close()
            assert.is_false(Viewer.is_open_for_session(mock_session))
        end)

        it("applies opts.name over the manifest entry and over the JSONL session_info name", function()
            local id = "parent-name-1"
            local file_path = tmp_dir .. "/name_precedence.jsonl"
            write_jsonl(file_path, {
                vim.json.encode({ type = "session_info", name = "JSONL Name" }),
                vim.json.encode({ type = "message", message = { role = "user", content = "name test" } }),
            })

            Manifest.load = function()
                return { [id] = { name = "Manifest Name", status = "dormant", parent_id = "p-1" } }
            end
            Read.find_path = function()
                return file_path
            end
            Sessions.get_by_id = function()
                return nil
            end

            Viewer.open(id, { name = "Override Name" })
            pump(50)
            assert.equals(" Override Name ", win_title(Viewer._win()))
            Viewer.close()

            -- Manifest entry name still beats the JSONL session_info name.
            Viewer.open(id)
            pump(50)
            assert.equals(" Manifest Name ", win_title(Viewer._win()))
            Viewer.close()

            -- Without either, the JSONL session_info name is used.
            Manifest.load = function()
                return {}
            end
            Viewer.open(id)
            pump(50)
            assert.equals(" JSONL Name ", win_title(Viewer._win()))
            Viewer.close()
        end)

        it("streams live events for a non-child id through Sessions.handle_event", function()
            local parent_id = "parent-stream-1"
            local calls = {}
            local mock_session = { id = parent_id, rpc = make_rpc(calls) }

            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function(id)
                if id == parent_id then
                    return mock_session
                end
                return nil
            end

            Viewer.open(parent_id)
            calls["get_messages"]({
                success = true,
                data = { messages = { { role = "user", content = "stream base" } } },
            })
            pump(150)
            assert.is_false(Viewer._loading())

            Sessions.handle_event(mock_session, {
                type = "message_update",
                assistantMessageEvent = { type = "text_delta", delta = "parent stream text" },
            })
            pump(150)

            local text = buf_text(Viewer._history():buf())
            assert.is_truthy(text:find("parent stream text", 1, true))
            Viewer.close()
        end)

        it("opens a dormant non-child session from session_file and parses its status", function()
            local parent_id = "parent-dormant-1"
            local file_path = tmp_dir .. "/parent_dormant.jsonl"
            write_jsonl(file_path, {
                vim.json.encode({ type = "session_info", name = "Dormant Parent" }),
                vim.json.encode({ type = "model_change", modelId = "gemini-flash", provider = "google" }),
                vim.json.encode({ type = "thinking_level_change", thinkingLevel = "medium" }),
                vim.json.encode({
                    type = "message",
                    message = {
                        role = "assistant",
                        usage = { input = 4000, output = 1000, cacheRead = 500, cacheWrite = 0 },
                    },
                }),
                vim.json.encode({ type = "message", message = { role = "user", content = "Dormant parent prompt" } }),
            })

            Manifest.load = function()
                return {}
            end
            Read.find_path = function()
                return nil
            end
            Sessions.get_by_id = function()
                return {
                    id = parent_id,
                    session_file = file_path,
                    rpc = {
                        is_running = function()
                            return false
                        end,
                    },
                }
            end

            Viewer.open(parent_id)
            pump(80)

            assert.is_true(Viewer.is_open())
            assert.is_false(Viewer.is_open_for_session({ id = parent_id }))

            local st = Viewer._status()
            assert.equals("gemini-flash", st.model_id)
            assert.equals("google", st.model_provider)
            assert.equals("medium", st.thinking_level)
            assert.equals(5500, st.context_tokens)
            assert.equals(" Dormant Parent ", win_title(Viewer._win()))

            local text = buf_text(Viewer._history():buf())
            assert.is_truthy(text:find("Dormant parent prompt", 1, true))
            Viewer.close()
        end)

        it("warns without opening a window when a non-child session has no file", function()
            local warned = nil
            local errored = nil

            Manifest.load = function()
                return {}
            end
            Read.find_path = function()
                return nil
            end
            Sessions.get_by_id = function()
                return nil
            end
            Notify.warn = function(msg)
                warned = msg
            end
            Notify.error = function(msg)
                errored = msg
            end

            Viewer.open("missing-parent")

            assert.is_truthy((warned or ""):find("Session file not found", 1, true))
            assert.is_nil(errored)
            assert.is_false(Viewer.is_open())
            assert.is_nil(Viewer._win())
        end)

        it("jumps to the non-child session's tab and focuses its prompt on <CR>", function()
            local parent_id = "parent-jump-1"
            local switch_to_called = false
            local focused = false
            local chat = {}
            function chat:ensure_shown_and_focus_prompt()
                focused = true
            end
            local mock_session = {
                id = parent_id,
                chat = chat,
                rpc = {
                    is_running = function()
                        return true
                    end,
                    send = function()
                        return true
                    end,
                },
            }

            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function(id)
                if id == parent_id then
                    return mock_session
                end
                return nil
            end
            Sessions.list = function()
                return {}
            end
            Subsessions.switch_to = function()
                switch_to_called = true
            end

            local target_tab = new_tab()
            mock_session.attached_tab = target_tab
            Sessions.get_for_tab = function(tab)
                if tab == target_tab then
                    return mock_session
                end
                return nil
            end

            Viewer.open(parent_id)
            assert.is_true(Viewer.is_open())

            local cr_map = find_keymap(Viewer._history():buf(), "<CR>")
            assert.is_not_nil(cr_map)
            assert.equals("Open this session in chat", cr_map.desc)
            cr_map.callback()

            assert.is_false(switch_to_called)
            assert.is_true(focused)
            assert.is_false(Viewer.is_open())
            assert.equals(target_tab, vim.api.nvim_get_current_tabpage())
        end)

        it("switches a child view back to the non-child parent before focusing on <CR>", function()
            local parent_id = "parent-detached-1"
            local parent_focused = false
            local parent_chat = {}
            function parent_chat:ensure_shown_and_focus_prompt()
                parent_focused = true
            end

            local parent_session = {
                id = parent_id,
                chat = parent_chat,
                rpc = {
                    is_running = function()
                        return true
                    end,
                    send = function()
                        return true
                    end,
                },
            }
            local child_bound = {
                id = "child-in-tab-1",
                view_parent_id = parent_id,
                chat = { ensure_shown_and_focus_prompt = function() end },
            }

            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function(id)
                if id == parent_id then
                    return parent_session
                end
                return nil
            end
            Subsessions.switch_to = function()
                error("switch_to must not run for a non-child session")
            end

            local target_tab = new_tab()
            child_bound.attached_tab = target_tab

            local bound_now = child_bound
            Sessions.list = function()
                return { child_bound }
            end
            Sessions.get_for_tab = function()
                return bound_now
            end

            local parent_switch_called = false
            Subsessions.switch_to_parent = function(cb)
                parent_switch_called = true
                bound_now = parent_session
                cb(true)
            end

            Viewer.open(parent_id)
            local cr_map = find_keymap(Viewer._history():buf(), "<CR>")
            assert.is_not_nil(cr_map)
            cr_map.callback()

            assert.is_true(parent_switch_called)
            assert.is_true(parent_focused)
            assert.is_false(Viewer.is_open())
            assert.equals(target_tab, vim.api.nvim_get_current_tabpage())
        end)

        it("warns and keeps the viewer open when the non-child session has no tab", function()
            local parent_id = "parent-detached-2"
            local warned = nil
            local mock_session = {
                id = parent_id,
                rpc = {
                    is_running = function()
                        return true
                    end,
                    send = function()
                        return true
                    end,
                },
            }

            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function(id)
                if id == parent_id then
                    return mock_session
                end
                return nil
            end
            Sessions.list = function()
                return {}
            end
            Notify.warn = function(msg)
                warned = msg
            end

            Viewer.open(parent_id)
            assert.is_true(Viewer.is_open())

            local cr_map = find_keymap(Viewer._history():buf(), "<CR>")
            assert.is_not_nil(cr_map)
            cr_map.callback()

            assert.is_truthy((warned or ""):find("not attached to a tab", 1, true))
            assert.is_true(Viewer.is_open())
            Viewer.close()
        end)

        it("warns and keeps the viewer open when the non-child session is not running", function()
            local parent_id = "parent-stopped-1"
            local file_path = tmp_dir .. "/stopped_parent.jsonl"
            write_jsonl(file_path, {
                vim.json.encode({ type = "message", message = { role = "user", content = "stopped prompt" } }),
            })

            local warned = nil
            Manifest.load = function()
                return {}
            end
            Read.find_path = function()
                return nil
            end
            Sessions.get_by_id = function()
                return {
                    id = parent_id,
                    session_file = file_path,
                    rpc = {
                        is_running = function()
                            return false
                        end,
                    },
                }
            end
            Notify.warn = function(msg)
                warned = msg
            end

            Viewer.open(parent_id)
            assert.is_true(Viewer.is_open())

            local cr_map = find_keymap(Viewer._history():buf(), "<CR>")
            assert.is_not_nil(cr_map)
            cr_map.callback()

            assert.is_truthy((warned or ""):find("the session process is not running", 1, true))
            assert.is_true(Viewer.is_open())
            Viewer.close()
        end)

        it("keeps a non-child title unchanged across agent_end and agent_settled", function()
            local parent_id = "parent-title-1"
            local calls = {}
            local mock_session = { id = parent_id, rpc = make_rpc(calls) }

            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function(id)
                if id == parent_id then
                    return mock_session
                end
                return nil
            end

            Viewer.open(parent_id)
            calls["get_messages"]({ success = true, data = { messages = {} } })
            pump(150)

            local win = Viewer._win()
            assert.equals(" " .. parent_id .. " ", win_title(win))

            Viewer.on_session_event(mock_session, { type = "agent_start" })
            pump(60)
            assert.equals(" " .. parent_id .. " ", win_title(win))

            Viewer.on_session_event(mock_session, { type = "agent_end" })
            pump(60)
            assert.equals(" " .. parent_id .. " ", win_title(win))

            Viewer.on_session_event(mock_session, { type = "agent_settled" })
            pump(60)
            assert.equals(" " .. parent_id .. " ", win_title(win))

            Viewer.close()
        end)

        it("keeps receiving events for a non-child session after its id migrates", function()
            local tmp_id = "tmp-9"
            local calls = {}
            local mock_session = { id = tmp_id, rpc = make_rpc(calls) }

            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function(id)
                if id == tmp_id then
                    return mock_session
                end
                return nil
            end

            Viewer.open(tmp_id)
            calls["get_messages"]({
                success = true,
                data = { messages = { { role = "user", content = "before migration" } } },
            })
            pump(150)

            assert.is_true(Viewer.is_open_for(tmp_id))
            mock_session.id = "real-42"
            -- The captured string gate no longer matches the migrated id; the
            -- object-identity gate still does (that is what the manager uses).
            assert.is_false(Viewer.is_open_for("real-42"))
            assert.is_true(Viewer.is_open_for_session(mock_session))

            Sessions.handle_event(mock_session, {
                type = "message_update",
                assistantMessageEvent = { type = "text_delta", delta = "after migration text" },
            })
            pump(150)

            local text = buf_text(Viewer._history():buf())
            assert.is_truthy(text:find("after migration text", 1, true))
            Viewer.close()
            assert.is_false(Viewer.is_open_for_session(mock_session))
        end)
    end)

    describe("title branch badge", function()
        ---@type table<string, any>
        local orig = {}

        before_each(function()
            orig = {
                manifest_load = Manifest.load,
                find_path = Read.find_path,
                get_by_id = Sessions.get_by_id,
            }
            Manifest.load = function()
                return {}
            end
            Sessions.get_by_id = function()
                return nil
            end
        end)

        after_each(function()
            Viewer.close()
            Manifest.load = orig.manifest_load
            Read.find_path = orig.find_path
            Sessions.get_by_id = orig.get_by_id
        end)

        --- `<root>/.git/HEAD` fixture: the reader never runs git, the file *is* the
        --- state (same shape as tests/git_branch_spec.lua). The content must be a
        --- single writefile item *without* an embedded newline — writefile turns a
        --- NL inside an item into a NUL byte, which would end up in the label.
        ---@param head string raw `HEAD` text (no trailing newline)
        ---@return string root
        local function repo(head)
            local root = vim.fn.tempname()
            vim.fn.mkdir(root .. "/.git", "p")
            vim.fn.writefile({ head }, root .. "/.git/HEAD")
            return vim.uv.fs_realpath(root) or root
        end

        --- Open a dormant viewer for a session whose transcript records `cwd`.
        ---@param id string
        ---@param cwd string
        local function open_dormant(id, cwd)
            local path = vim.fn.tempname() .. ".jsonl"
            vim.fn.writefile({
                vim.json.encode({ type = "session", sessionId = id, cwd = cwd }),
                vim.json.encode({ type = "session_info", name = "Branch Worker" }),
                vim.json.encode({ type = "message", message = { role = "user", content = "hi" } }),
            }, path)
            Read.find_path = function()
                return path
            end
            Viewer.open(id)
            pump(80)
        end

        ---@param win integer
        ---@return string
        local function win_title(win)
            return vim.api.nvim_win_get_config(win).title[1][1]
        end

        it("badges the checkout's branch, like the chat history title", function()
            open_dormant("child-branch-1", repo("ref: refs/heads/feat/login-ui"))
            assert.equals(" Branch Worker 󰘬 feat/login-ui ", win_title(Viewer._win()))
            assert.equals("feat/login-ui", Viewer._status().branch_name)
        end)

        it("renders the short sha for a detached HEAD", function()
            open_dormant("child-branch-2", repo("3db087b2a1c4d5e6f708192a3b4c5d6e7f809a1b"))
            assert.equals(" Branch Worker 󰘬 3db087b ", win_title(Viewer._win()))
        end)

        it("draws no badge outside a repository and never borrows the editor's", function()
            local plain = vim.uv.fs_realpath(tmp_dir) or tmp_dir
            open_dormant("child-branch-3", plain)
            assert.equals(" Branch Worker ", win_title(Viewer._win()))
            assert.is_nil(Viewer._status().branch_name)
        end)

        it("follows a HEAD switch while open and releases the watcher on close", function()
            local root = repo("ref: refs/heads/main")
            local GitBranch = require("pi.git_branch")
            local before = GitBranch._active_watches()

            open_dormant("child-branch-4", root)
            assert.equals(before + 1, GitBranch._active_watches())
            assert.equals(" Branch Worker 󰘬 main ", win_title(Viewer._win()))

            vim.fn.writefile({ "ref: refs/heads/feat/next" }, root .. "/.git/HEAD")
            local switched = vim.wait(10000, function()
                return win_title(Viewer._win()) == " Branch Worker 󰘬 feat/next "
            end, 20)
            assert.is_true(switched)

            Viewer.close()
            assert.equals(before, GitBranch._active_watches())
        end)
    end)
end)
