-- ANSI leak regression coverage across every display surface.
--
-- The History write helpers are the single choke point for chat content;
-- direct/virt-text paths and non-history panels sanitize at their own write
-- boundaries; output-like text preserves SGR colours as PiAnsi extmarks; and
-- the writable diff proposed buffer stays byte-identical.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tools = require("pi.ui.chat.tools")
local Ansi = require("pi.ui.chat.ansi")

local next_tab = 2400

local function new_tab_id()
    next_tab = next_tab + 1
    return next_tab
end

local function pump(ms)
    vim.wait(ms or 80)
end

local function lines_of_buf(buf)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function lines_of(h)
    return lines_of_buf(h:buf())
end

local function escape_free_buf(buf)
    for _, line in ipairs(lines_of_buf(buf)) do
        if line:find("\27", 1, true) then
            return false, line
        end
    end
    return true
end

local function escape_free(h)
    return escape_free_buf(h:buf())
end

local function buf_text(buf)
    return table.concat(lines_of_buf(buf), "\n")
end

local function row_of(h, text)
    for i, line in ipairs(lines_of(h)) do
        if line == text then
            return i - 1
        end
    end
    return nil
end

local function ansi_marks(h)
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), 0, -1, { details = true })) do
        local hl = m[4] and m[4].hl_group
        if type(hl) == "string" and hl:match("^PiAnsi") then
            out[#out + 1] = m
        end
    end
    return out
end

local function find_buf_by_name(fragment)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_loaded(b) and vim.api.nvim_buf_get_name(b):find(fragment, 1, true) then
            return b
        end
    end
    return nil
end

local function assert_buffer_clean(h)
    local clean, dirty = escape_free(h)
    assert.is_true(clean, "raw ESC in buffer line: " .. tostring(dirty))
end

--- Every extmark in the history namespace must stay inside its row and carry
--- no escape bytes in virt_text / virt_lines (or any other string detail).
local function assert_extmarks_clean(h)
    local lines = lines_of(h)
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), 0, -1, { details = true })) do
        local row = m[2]
        local line = lines[row + 1] or ""
        local details = m[4] or {}
        if type(details.end_col) == "number" then
            assert.is_true(
                details.end_col <= #line,
                ("extmark end_col %d exceeds line length %d on row %d: %q"):format(details.end_col, #line, row, line)
            )
        end
        local function scan(value)
            if type(value) == "string" then
                assert.is_nil(value:find("\27", 1, true), "raw ESC in extmark detail: " .. value)
            elseif type(value) == "table" then
                for _, item in pairs(value) do
                    scan(item)
                end
            end
        end
        scan(details)
    end
end

local function close_extra_tabs(base)
    for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
        if tab ~= base and vim.api.nvim_tabpage_is_valid(tab) then
            vim.api.nvim_set_current_tabpage(tab)
            pcall(vim.cmd, "tabclose")
        end
    end
    if base and vim.api.nvim_tabpage_is_valid(base) then
        vim.api.nvim_set_current_tabpage(base)
    end
end

local function press(key)
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "x", false)
    vim.wait(20)
end

describe("ANSI leaks: history choke point and direct paths", function()
    local function new_history()
        return History.new(new_tab_id())
    end

    before_each(function()
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "classic"
        require("pi.ui.render")._reset()
        Ansi._reset()
    end)

    after_each(function()
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "grouped"
        require("pi.ui.render")._reset()
        Ansi._reset()
    end)

    it("sanitizes assistant prose, including an escape split across deltas", function()
        local h = new_history()
        h:on_agent_start()
        pump(40)
        h:on_text_delta("split \27")
        h:_flush_stream_text()
        h:on_text_delta("[31mcolour\27[0m ok")
        h:on_agent_end()
        pump()

        assert.is_true(escape_free(h), "assistant prose must be escape-free")
        local text = buf_text(h:buf())
        assert.is_truthy(text:find("split colour ok", 1, true))
        assert.is_nil(text:find("[31m", 1, true), "split escape parameters must not leak")
    end)

    it("completes a split escape across direct write-helper chunks", function()
        local h = new_history()
        h:_append_text("foo\27")
        h:_append_text("[31mbar\27[0m")
        assert.is_true(escape_free(h))
        assert.is_not_nil(row_of(h, "foobar"))

        local h2 = new_history()
        h2:_append_lines({ "prefix" })
        h2:_insert_stream_text_at(1, "a\27")
        h2:_insert_stream_text_at(1, "[32mb\27[0m")
        assert.is_true(escape_free(h2))
        assert.is_not_nil(row_of(h2, "prefixab"))
    end)

    it("sanitizes user messages", function()
        local h = new_history()
        h:add_user_message("hello \27[31muser\27[0m", nil)
        pump()
        assert.is_true(escape_free(h))
        assert.is_truthy(buf_text(h:buf()):find("hello user", 1, true))
    end)

    it("sanitizes error and system-error lines", function()
        local h = new_history()
        h:add_user_message("seed", nil)
        pump()
        h:on_error("boom \27[31mred\27[0m")
        pump()
        h:on_system_error("system \27[32mgreen\27[0m")
        pump()
        assert.is_true(escape_free(h))
        local text = buf_text(h:buf())
        assert.is_truthy(text:find("boom red", 1, true))
        assert.is_truthy(text:find("system green", 1, true))

        -- Startup errors render through _apply_startup_block, not _append_lines.
        local startup = new_history()
        startup:on_system_error("startup \27[31mboom\27[0m")
        pump()
        assert.is_true(escape_free(startup))
        assert.is_truthy(buf_text(startup:buf()):find("startup boom", 1, true))
    end)

    it("sanitizes compaction summaries", function()
        local h = new_history()
        h._blocks_expanded = true
        h:append_compaction_summary("\27[31mcompact\27[0m summary", 1234)
        pump()
        assert.is_true(escape_free(h))
        assert.is_truthy(buf_text(h:buf()):find("compact summary", 1, true))
    end)

    it("sanitizes bash/codemode tool input and keeps codemode output colours", function()
        local h = new_history()
        h._blocks_expanded = true

        h:on_tool_start("bash", "t-bash", { command = "echo \27[31mhi\27[0m" })
        pump()
        h:on_tool_end("bash", "t-bash", {
            content = { { type = "text", text = "\27[32mbash ok\27[0m" } },
        }, false)
        pump()
        assert.is_true(escape_free(h))
        assert.is_not_nil(row_of(h, "echo hi"), "bash tool input must be stripped")
        local bash_row = row_of(h, "bash ok")
        assert.is_not_nil(bash_row, "normal bash result stays visible")
        assert.is_true(#ansi_marks(h) > 0, "normal bash result keeps PiAnsi spans")

        h:on_tool_start("codemode", "t-codemode", { code = 'const a = "\27[31mred\27[0m";' })
        pump()
        local result = {
            content = {
                { type = "text", text = "Script completed\nWall time 0.1 seconds\nOutput:\n" },
                { type = "text", text = "==> text 1/1 <==\n\27[31mred output\27[0m" },
            },
            details = { calls = {} },
            isError = false,
        }
        h:on_tool_end("codemode", "t-codemode", result, false)
        pump()

        assert.is_true(escape_free(h))
        assert.is_not_nil(row_of(h, 'const a = "red";'), "codemode input must be stripped")
        local out_row = row_of(h, "red output")
        assert.is_not_nil(out_row, "codemode output row rendered")
        local coloured = false
        for _, m in ipairs(ansi_marks(h)) do
            if m[2] == out_row then
                coloured = true
            end
        end
        assert.is_true(coloured, "codemode output row must carry PiAnsi extmarks")
    end)

    it("sanitizes the thinking preview and expanded thinking block", function()
        local h = new_history()
        h._show_thinking = true
        h:on_thinking_start()
        pump(40)
        h:on_thinking_delta("secret \27[31mthought\27[0m")
        h:_flush_stream_thinking()
        pump(40)

        assert.is_true(escape_free(h))
        local preview_hit = false
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), 0, -1, { details = true })) do
            local vt = m[4] and m[4].virt_text
            if vt then
                for _, chunk in ipairs(vt) do
                    if type(chunk[1]) == "string" and chunk[1]:find("secret", 1, true) then
                        preview_hit = true
                        assert.is_nil(chunk[1]:find("\27", 1, true), "preview virt_text must be escape-free")
                    end
                end
            end
        end
        assert.is_true(preview_hit, "thinking preview virt_text rendered")

        h:on_thinking_end()
        pump()
        h:set_blocks_expanded(true)
        pump()
        assert.is_true(escape_free(h))
        assert.is_truthy(buf_text(h:buf()):find("secret thought", 1, true))
    end)

    it("sanitizes and colours direct ! bash output and flattens status lines", function()
        local h = new_history()
        h:on_bash_start("b1", "ls --color", false)
        pump(40)
        h:on_bash_output("b1", "\27[31mred\27[0m\n")
        pump()

        assert.is_true(escape_free(h))
        local row = row_of(h, "red")
        assert.is_not_nil(row, "streamed bash output rendered")
        local stream_hit = false
        for _, m in ipairs(ansi_marks(h)) do
            if m[2] == row then
                stream_hit = true
            end
        end
        assert.is_true(stream_hit, "streamed ! bash output keeps its colour")

        h:on_bash_end("b1", {
            output = "\27[32mgreen\27[0m\n",
            exitCode = 0,
            truncated = true,
            fullOutputPath = "/tmp/full\27[31m\npath.log",
        })
        pump()

        assert.is_true(escape_free(h))
        local green_row = row_of(h, "green")
        assert.is_not_nil(green_row, "finalized bash output rendered")
        local final_hit = false
        for _, m in ipairs(ansi_marks(h)) do
            if m[2] == green_row then
                final_hit = true
            end
        end
        assert.is_true(final_hit, "finalized ! bash output keeps its colour")
        local found_path = false
        for _, line in ipairs(lines_of(h)) do
            assert.is_nil(line:find("\n", 1, true), "a status row must stay one buffer line")
            if line:find("/tmp/full path.log", 1, true) then
                found_path = true
                assert.is_nil(line:find("\27", 1, true))
            end
        end
        assert.is_true(found_path, "sanitized fullOutputPath rendered")

        -- RPC error status text with ESC + newline must become one clean row.
        local h2 = new_history()
        h2:on_bash_start("b2", "cmd", false)
        pump(40)
        h2:on_bash_end("b2", { error = "bad \27[31merr\27[0m\nline" })
        pump()
        assert.is_true(escape_free(h2))
        assert.is_not_nil(row_of(h2, "bad err line"), "rpc error status flattened onto one line")
    end)
end)

describe("ANSI leaks: non-history panels", function()
    before_each(function()
        Config.setup({})
    end)

    after_each(function()
        Config.setup({})
    end)

    it("sanitizes tasks list and preview rows", function()
        local Tasks = require("pi.tasks")
        local Panel = require("pi.ui.tasks")
        local Sidebar = require("pi.ui.sidebar")
        local old_panel = vim.deepcopy(Config.options.tasks_panel)
        local tmp = vim.fn.tempname()
        vim.fn.mkdir(tmp, "p")
        local log = tmp .. "/out.log"
        vim.fn.writefile({ "\27[32mOUT\27[0m" }, log)

        Tasks._reset()
        Panel._reset()
        Panel._resubscribe()
        Sidebar._reset()
        Config.options.tasks_panel = vim.tbl_deep_extend(
            "force",
            {},
            Config.options.tasks_panel or {},
            { mode = "float" }
        )
        Panel._set_session_resolver(function()
            return nil
        end)
        Tasks.upsert({
            id = "t1",
            command = "echo \27[31mRED\27[0m",
            status = "completed",
            exit_code = 0,
            start_time = (vim.uv or vim.loop).now() - 2000,
            end_time = (vim.uv or vim.loop).now() - 1000,
            output_file = log,
        })
        Panel.open()
        pump(60)

        local win = Panel.win(vim.api.nvim_get_current_tabpage())
        assert.is_not_nil(win, "tasks panel window opened")
        local buf = vim.api.nvim_win_get_buf(win)
        local list_clean, dirty = escape_free_buf(buf)
        assert.is_true(list_clean, tostring(dirty))
        assert.is_truthy(buf_text(buf):find("echo RED", 1, true))

        press("p")
        local pbuf = find_buf_by_name("pi://task-preview/t1")
        assert.is_not_nil(pbuf, "task preview buffer opened")
        local preview_clean, pdirty = escape_free_buf(pbuf)
        assert.is_true(preview_clean, tostring(pdirty))
        assert.is_truthy(buf_text(pbuf):find("OUT", 1, true))

        pcall(Panel.close)
        Panel._reset()
        Sidebar._reset()
        Tasks._reset()
        Config.options.tasks_panel = old_panel
        pcall(vim.fn.delete, tmp, "rf")
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_is_valid(b) and vim.api.nvim_buf_get_name(b):find("pi://task-preview/", 1, true) then
                pcall(vim.api.nvim_buf_delete, b, { force = true })
            end
        end
    end)

    it("sanitizes sessions picker row and group lines", function()
        local SessionList = require("pi.ui.sessions")
        local line, chunks = SessionList.format_line({
            status = "idle",
            attention = 0,
            name = "name \27[31mred\27[0m",
            subtitle = "model \27[32mgreen\27[0m",
            worktree = "wt\27[34mblue\27[0m",
            forked_from = "orig\27[35mmagenta\27[0m",
        }, 0)
        assert.is_nil(line:find("\27", 1, true), "row line escape-free")
        assert.is_truthy(line:find("name red", 1, true))
        assert.is_truthy(line:find("model green", 1, true))
        for _, chunk in ipairs(chunks) do
            assert.is_true(chunk[2] <= #line, "chunk end_col stays within sanitized line")
        end

        local gline, gchunks = SessionList.format_group_line({
            is_group = true,
            collapsed = false,
            worktree = "wt\27[31mred\27[0m",
            worktree_path = "~/p\27[32mgreen\27[0m",
        })
        assert.is_nil(gline:find("\27", 1, true), "group line escape-free")
        assert.is_truthy(gline:find("wtred", 1, true))
        assert.is_truthy(gline:find("~/pgreen", 1, true))
        for _, chunk in ipairs(gchunks) do
            assert.is_true(chunk[2] <= #gline)
        end
    end)

    it("sanitizes ask and dialog buffers", function()
        local Ask = require("pi.ui.ask")
        local Dialog = require("pi.ui.dialog")

        local opened = Ask.open({
            questions = {
                {
                    id = "q1",
                    header = "DB\27[31mhdr\27[0m",
                    question = "Pick \27[32mone\27[0m?",
                    options = {
                        { label = "A\27[33mopt\27[0m", description = "desc \27[34mhere\27[0m" },
                        { label = "B" },
                    },
                },
            },
        }, { on_done = function() end, on_hide = function() end })
        assert.is_true(opened)
        local ask_buf = vim.api.nvim_get_current_buf()
        local ask_clean, adirty = escape_free_buf(ask_buf)
        assert.is_true(ask_clean, tostring(adirty))
        assert.is_truthy(buf_text(ask_buf):find("Pick one?", 1, true))
        pcall(vim.api.nvim_win_close, vim.api.nvim_get_current_win(), true)

        Dialog.info({
            title = "Info \27[31mtitle\27[0m",
            lines = { "line \27[31mred\27[0m", "plain" },
        })
        local info_buf = vim.api.nvim_get_current_buf()
        local info_clean, idirty = escape_free_buf(info_buf)
        assert.is_true(info_clean, tostring(idirty))
        assert.is_truthy(buf_text(info_buf):find("line red", 1, true))
        pcall(vim.api.nvim_win_close, vim.api.nvim_get_current_win(), true)

        local saved = vim.ui.select
        local captured = nil
        vim.ui.select = function(items, opts)
            captured = { items = items, opts = opts }
        end
        Dialog.select({ title = "Pick \27[31mone\27[0m", message = "msg\27[32mx", options = { "a" } }, function() end)
        vim.ui.select = saved
        assert.is_not_nil(captured)
        assert.is_nil(captured.opts.prompt:find("\27", 1, true))
        assert.is_truthy(captured.opts.prompt:find("Pick one", 1, true))
    end)

    it("sanitizes todo formatting and viewer todo panel lines", function()
        local TodoToolUi = require("pi.todo.tool_ui")
        local Viewer = require("pi.ui.subsession_viewer")
        local details = {
            todos = {
                { content = "done \27[31mred\27[0m", status = "completed" },
                { content = "x", activeForm = "doing \27[32mgreen\27[0m", status = "in_progress" },
            },
            completed = 1,
            total = 2,
        }
        local lines = TodoToolUi.format_lines(details)
        for _, line in ipairs(lines) do
            assert.is_nil(line:find("\27", 1, true), "todo line escape-free")
        end
        assert.is_truthy(table.concat(lines, "\n"):find("done red", 1, true))
        local panel_lines = Viewer._todo_panel_lines(details, 20)
        for _, line in ipairs(panel_lines) do
            assert.is_nil(line:find("\27", 1, true), "viewer todo panel escape-free")
        end
    end)

    it("sanitizes subsession viewer replay content", function()
        local Viewer = require("pi.ui.subsession_viewer")
        Config.options.assistant_render = "classic"
        local h = History.new(-987)
        local messages = {
            { role = "user", content = "user \27[31mred\27[0m" },
            {
                role = "assistant",
                content = {
                    { type = "thinking", thinking = "think \27[32mgreen\27[0m" },
                    { type = "text", text = "prose \27[34mblue\27[0m" },
                    {
                        type = "toolCall",
                        toolCallId = "call_1",
                        toolName = "bash",
                        arguments = { command = "echo \27[35mmagenta\27[0m" },
                    },
                },
            },
            {
                role = "toolResult",
                toolCallId = "call_1",
                toolName = "bash",
                content = "\27[33myellow out\27[0m",
                isError = false,
            },
            { role = "compactionSummary", summary = "compacted \27[31mstuff\27[0m", tokensBefore = 42 },
            { role = "bashExecution", command = "ls \27[31mcmd\27[0m", output = "\27[32mout\27[0m\n", exitCode = 0 },
        }
        Viewer._replay(h, messages)
        pump(150)
        local clean, dirty = escape_free(h)
        assert.is_true(clean, tostring(dirty))
        local text = buf_text(h:buf())
        assert.is_truthy(text:find("user red", 1, true))
        assert.is_truthy(text:find("prose blue", 1, true))
        assert.is_truthy(text:find("yellow out", 1, true))
        h:clear()
        pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
    end)

    it("sanitizes select display via format_item without changing option values", function()
        local Dialog = require("pi.ui.dialog")
        local options = { "plain", "bad \27[31mopt\27[0m" }
        local calls = {}
        local chosen = nil
        local saved = vim.ui.select
        vim.ui.select = function(items, opts, on_choice)
            calls[#calls + 1] = { items = items, opts = opts, on_choice = on_choice }
        end
        local ok, err = pcall(function()
            Dialog.select({
                title = "Pick \27[31mone\27[0m",
                message = "m\27[32mx",
                options = options,
                kind = "pi-test",
            }, function(choice)
                chosen = choice
            end)
        end)
        vim.ui.select = saved
        assert.is_true(ok, tostring(err))
        assert.are.equal(1, #calls)
        local call = calls[1]
        assert.is_true(call.items == options, "original options array must be passed through untouched")
        assert.are.equal("pi-test", call.opts.kind)
        assert.is_nil(call.opts.prompt:find("\27", 1, true))
        assert.is_truthy(call.opts.prompt:find("Pick one", 1, true))
        assert.is_function(call.opts.format_item)
        local displayed = call.opts.format_item(options[2])
        assert.is_nil(displayed:find("\27", 1, true), "format_item display must be escape-free")
        assert.are.equal("bad opt", displayed)
        assert.is_nil(call.opts.format_item(options[1]):find("\27", 1, true))
        call.on_choice(options[2])
        assert.are.equal(options[2], chosen, "callback receives the original option value")
        assert.is_truthy(chosen:find("\27", 1, true))
    end)

    it("leaves the diff proposed buffer byte-identical", function()
        local Diff = require("pi.ui.diff")
        local base_tab = vim.api.nvim_get_current_tabpage()
        local dir = vim.fn.resolve(vim.fn.tempname())
        vim.fn.mkdir(dir, "p")
        local path = dir .. "/ansi.txt"
        local proposed = "\27[31mkept\27[0m\nplain"
        vim.fn.writefile({ "old line" }, path)
        Diff._reset()
        local ok = Diff.open({
            prompt = "write " .. path,
            toolName = "write",
            toolInput = { path = path, content = proposed .. "\n" },
        }, function() end)
        assert.is_true(ok)
        local after_buf = vim.fn.bufnr("pi://review" .. path)
        assert.is_true(after_buf > 0, "proposed buffer exists")
        local got = vim.api.nvim_buf_get_lines(after_buf, 0, -1, false)
        assert.are.same({ "\27[31mkept\27[0m", "plain" }, got, "proposed bytes must not be stripped")
        close_extra_tabs(base_tab)
        for _, b in ipairs(vim.api.nvim_list_bufs()) do
            if vim.api.nvim_buf_get_name(b):find("pi://review", 1, true) then
                pcall(vim.api.nvim_buf_delete, b, { force = true })
            end
        end
        Diff._reset()
        pcall(vim.fn.delete, dir, "rf")
    end)
end)

describe("ANSI leaks: ESC in config labels", function()
    local saved_labels

    before_each(function()
        Config.setup({})
        Config.options.render = { engine = "builtin" }
        Config.options.assistant_render = "classic"
        require("pi.ui.render")._reset()
        Ansi._reset()
        saved_labels = vim.deepcopy(Config.options.labels)
        local labels = Config.options.labels
        labels.agent_response = "BOT\27[31m!"
        labels.system_error = "SYS\27[32m!"
        labels.user_message = "U\27[33m!"
        labels.steer_message = "ST\27[34m!"
        labels.follow_up_message = "FU\27[35m!"
        labels.thinking = "TH\27[31mINK"
        labels.tool_success = "OK\27[32m!"
        labels.tool_failure = "FAIL\27[31m!"
        labels.compaction = "CMP\27[36m!"
        labels.error = "ERR\27[31m!"
        labels.vision_pending = "VIS\27[34m!"
        labels.attachments = "ATT\27[35m!"
        labels.tool = "TOOL\27[31m"
    end)

    after_each(function()
        Config.options.labels = vim.deepcopy(saved_labels)
        Config.setup({})
        require("pi.ui.render")._reset()
        Ansi._reset()
    end)

    local function run_ok(fn)
        local ok, err = pcall(function()
            fn()
            pump(80)
        end)
        assert.is_true(ok, tostring(err))
    end

    it("sanitizes ESC labels on agent, user, error, system-error and pending paths", function()
        local h = History.new(new_tab_id())
        run_ok(function()
            h:add_user_message("hello", nil, 1, "steer")
            h:add_user_message("follow", nil, nil, "follow_up")
            h:on_agent_start()
            h:on_text_delta("reply")
            h:on_agent_end()
        end)
        assert_buffer_clean(h)
        assert_extmarks_clean(h)
        local text = buf_text(h:buf())
        assert.is_truthy(text:find("U!", 1, true))
        assert.is_truthy(text:find("ST!", 1, true))
        assert.is_truthy(text:find("FU!", 1, true))
        assert.is_truthy(text:find("ATT!", 1, true))
        assert.is_truthy(text:find("BOT!", 1, true))

        local h2 = History.new(new_tab_id())
        run_ok(function()
            h2:add_user_message("seed", nil)
            h2:on_error("boom")
            h2:on_system_error("sys")
            h2:on_error("note", { notice = true })
        end)
        assert_buffer_clean(h2)
        assert_extmarks_clean(h2)
        local t2 = buf_text(h2:buf())
        assert.is_truthy(t2:find("ERR!", 1, true))
        assert.is_truthy(t2:find("SYS!", 1, true))
        assert.is_truthy(t2:find("CMP!", 1, true))

        local h3 = History.new(new_tab_id())
        run_ok(function()
            h3:on_system_error("startup")
        end)
        assert_buffer_clean(h3)
        assert_extmarks_clean(h3)
        assert.is_truthy(buf_text(h3:buf()):find("SYS!", 1, true))

        local h4 = History.new(new_tab_id())
        run_ok(function()
            h4:add_pending_queue_entry("steer", "queued one", "queued one")
            h4:add_pending_queue_entry("follow_up", "queued two", "queued two")
            h4:set_vision_pending({ text = "", model = "m", image_count = 1 })
        end)
        assert_buffer_clean(h4)
        assert_extmarks_clean(h4)
        local t4 = buf_text(h4:buf())
        assert.is_truthy(t4:find("ST!", 1, true))
        assert.is_truthy(t4:find("FU!", 1, true))
        assert.is_truthy(t4:find("VIS!", 1, true))
        assert.is_truthy(t4:find("ATT!", 1, true))

        local h5 = History.new(new_tab_id())
        run_ok(function()
            h5:on_tool_start("custom_unknown_tool", "id1", {})
            h5:on_tool_end("custom_unknown_tool", "id1", {
                content = { { type = "text", text = "fail" } },
            }, true)
            h5:on_tool_start("custom_unknown_tool", "id2", {})
            h5:on_tool_end("custom_unknown_tool", "id2", {
                content = { { type = "text", text = "ok" } },
            }, false)
        end)
        assert_buffer_clean(h5)
        assert_extmarks_clean(h5)
        local t5 = buf_text(h5:buf())
        assert.is_truthy(t5:find("TOOL", 1, true))
        assert.is_truthy(t5:find("FAIL!", 1, true))
    end)

    it("sanitizes ESC thinking labels on start, preview and expanded block", function()
        local h = History.new(new_tab_id())
        h._show_thinking = true
        run_ok(function()
            h:on_thinking_start()
        end)
        assert_buffer_clean(h)
        assert_extmarks_clean(h)
        assert.is_truthy(buf_text(h:buf()):find("THINK Thinking", 1, true))

        run_ok(function()
            h:on_thinking_delta("deep thought")
            h:_flush_stream_thinking()
        end)
        assert_buffer_clean(h)
        assert_extmarks_clean(h)

        run_ok(function()
            h:on_thinking_end()
        end)
        assert_buffer_clean(h)
        assert_extmarks_clean(h)
        assert.is_truthy(buf_text(h:buf()):find("THINK Thought", 1, true))

        run_ok(function()
            h:set_blocks_expanded(true)
        end)
        assert_buffer_clean(h)
        assert_extmarks_clean(h)
        local text = buf_text(h:buf())
        assert.is_truthy(text:find("THINK Thought", 1, true))
        assert.is_truthy(text:find("deep thought", 1, true))
    end)
end)
