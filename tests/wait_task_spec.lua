-- wait_task rendering (bundled bg-tasks extension) plus the model-facing
-- contract that lives in extensions/bg-tasks.ts. The renderer half runs against
-- a real history buffer; the .ts half is a source contract check, because the
-- tool itself only ever executes inside pi.

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Tasks = require("pi.tasks")
local Tools = require("pi.ui.chat.tools")

local TAB = 903

local function pump(ms)
    vim.wait(ms or 30)
end

local function lines_of(buf)
    return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
end

local function text_of(buf)
    return table.concat(lines_of(buf), "\n")
end

--- Rows (0-based) of every buffer line containing `sub` (plain match).
local function rows_with(buf, sub)
    local out = {}
    for i, l in ipairs(lines_of(buf)) do
        if l:find(sub, 1, true) then
            out[#out + 1] = i - 1
        end
    end
    return out
end

---@return string
local function repo_root()
    return vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
end

local function read_extension()
    local path = repo_root() .. "/extensions/bg-tasks.ts"
    local fh = assert(io.open(path, "r"))
    local text = fh:read("*a")
    fh:close()
    return text
end

--- Every inline virt_text chunk on the block header, in buffer order.
---@param h pi.ChatHistory
---@return string[]
local function header_virt(h)
    local out = {}
    for _, em in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), 0, -1, { details = true })) do
        local vt = (em[4] or {}).virt_text
        if vt then
            for _, chunk in ipairs(vt) do
                if type(chunk[1]) == "string" then
                    out[#out + 1] = chunk[1]
                end
            end
        end
    end
    return out
end

--- Whether any header virt text equals `want` (trimmed) — the status badge.
---@param h pi.ChatHistory
---@param want string
---@return boolean
local function has_badge(h, want)
    for _, chunk in ipairs(header_virt(h)) do
        if vim.trim(chunk) == want then
            return true
        end
    end
    return false
end

--- Register a background task the way the extension's `started` event does.
---@param id string
---@param command string
local function register_task(id, command)
    Tasks.upsert({
        id = id,
        command = command,
        status = "running",
        start_time = vim.uv.now(),
        session_id = "s1",
        tab = TAB,
    })
end

local function delete(h)
    pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
end

describe("wait_task renderer", function()
    before_each(function()
        Config.options.assistant_render = "classic"
    end)

    after_each(function()
        Config.options.assistant_render = "grouped"
    end)

    it("has a dedicated hourglass icon instead of the generic tool fallback", function()
        -- Blocks are read by their glyph: a generic dot makes a wait look like
        -- an unrecognized tool. nf-md-timer_sand, distinct from bash's terminal
        -- and from the sub-agent clock glyphs.
        assert.are.equal(vim.fn.nr2char(0xF051F, 1), Tools.get_tool_icon("wait_task"))
    end)

    it("renders as a block, not an inline one-liner", function()
        local renderer = Tools.get_renderer("wait_task")
        assert.is_table(renderer)
        -- The result body carries the backgrounded command's output — the only
        -- place it reaches the chat — so an inline renderer would hide it.
        assert.is_falsy(Tools.is_inline(renderer, { task_id = "b1" }))
        assert.is_true(renderer.output_visible > 0)
    end)

    it("shows the task id and the attach window as the block body", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt1", { task_id = "b3f2a1", timeout_ms = 60000 })
        pump(50)
        local buf = h:buf()
        assert.is_true(#rows_with(buf, "wait_task") == 1, "expected the tool name in the header")
        assert.is_true(#rows_with(buf, "b3f2a1") == 1, "expected the task id")
        assert.is_true(#rows_with(buf, "(timeout 60s)") == 1, "expected the attach window in seconds")
    end)

    it("shows the until needle in the block body", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wtu1", { task_id = "b3f2a1", timeout_ms = 60000, ["until"] = "listening on" })
        pump(50)
        -- A wait for a readiness line and a wait for the exit read identically
        -- without the needle, so the body has to say what is being waited for.
        assert.is_true(
            #rows_with(h:buf(), 'b3f2a1 (timeout 60s) · until "listening on"') == 1,
            table.concat(lines_of(h:buf()), "\n")
        )
        delete(h)

        -- Without an attach window the needle still follows the task label.
        local h2 = History.new(TAB)
        h2:on_tool_start("wait_task", "wtu2", { task_id = "b3f2a1", ["until"] = "READY" })
        pump(50)
        assert.is_true(#rows_with(h2:buf(), 'b3f2a1 · until "READY"') == 1, text_of(h2:buf()))
        delete(h2)
    end)

    it("omits a null-placeholder needle instead of echoing it", function()
        -- Models stringify an optional argument they mean to omit instead of
        -- dropping it: the author's session tree carries 130 `"until": "null"`
        -- and not one genuine needle. A body row reading `until "null"` is
        -- noise the reader cannot act on, so the placeholder reads as absent.
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wtn1", { task_id = "b3f2a1", timeout_ms = 60000, ["until"] = "null" })
        pump(50)
        local body = table.concat(lines_of(h:buf()), "\n")
        assert.is_true(#rows_with(h:buf(), "b3f2a1 (timeout 60s)") == 1, body)
        assert.is_true(#rows_with(h:buf(), "until") == 0, body)
        delete(h)

        -- `undefined` is the other serialization artifact, and the check trims
        -- and ignores case because the placeholder arrives as the model wrote it.
        local h2 = History.new(TAB)
        h2:on_tool_start("wait_task", "wtn2", { task_id = "b3f2a1", ["until"] = " UNDEFINED " })
        pump(50)
        assert.is_true(#rows_with(h2:buf(), "until") == 0, table.concat(lines_of(h2:buf()), "\n"))
        delete(h2)
    end)

    it("elides an over-long until needle", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wtu3", {
            task_id = "b3f2a1",
            timeout_ms = 60000,
            ["until"] = string.rep("x", 120),
        })
        pump(50)
        local buf = h:buf()
        local row = rows_with(buf, "b3f2a1")[1]
        assert.is_not_nil(row, "expected the body row")
        local line = lines_of(buf)[row + 1]
        assert.is_truthy(line:find("…", 1, true), "expected the needle to be elided")
        assert.is_nil(line:find(string.rep("x", 41), 1, true), "the needle must be cut to the display width")
        -- `b3f2a1 (timeout 60s) · until "` is 30 cells; the needle is clamped to
        -- 40 and the closing quote adds one. An untruncated 120-cell needle
        -- would make the row 151 cells wide.
        assert.is_true(vim.fn.strdisplaywidth(line) <= 30 + 40 + 1, line)
        delete(h)
    end)

    it("omits the window when the call did not pass one", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt2", { task_id = "b3f2a1" })
        pump(50)
        local buf = h:buf()
        assert.is_true(#rows_with(buf, "b3f2a1") == 1)
        assert.is_true(#rows_with(buf, "timeout") == 0)
    end)

    it("leads with the command the task runs, not just its id", function()
        Tasks._reset()
        register_task("b3f2a1", "npm run dev")
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt4", { task_id = "b3f2a1", timeout_ms = 30000 })
        pump(50)
        local buf = h:buf()
        -- The id alone says nothing about what is being waited on; the command
        -- comes from the registry the extension's `started` event populates.
        assert.is_true(#rows_with(buf, "npm run dev · b3f2a1 (timeout 30s)") == 1, table.concat(lines_of(buf), "\n"))
        delete(h)
        Tasks._reset()
    end)

    it("flattens and truncates an over-long command", function()
        Tasks._reset()
        register_task("b3f2a1", "echo one\necho " .. string.rep("x", 200))
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt5", { task_id = "b3f2a1" })
        pump(50)
        local buf = h:buf()
        local row = rows_with(buf, "echo one")[1]
        assert.is_not_nil(row, "expected the command row")
        local line = lines_of(buf)[row + 1]
        assert.is_truthy(line:find("…", 1, true), "expected the command to be elided")
        assert.is_true(vim.fn.strdisplaywidth(line) <= 80 + #" · b3f2a1", line)
        delete(h)
        Tasks._reset()
    end)

    it("badges a deadline hit as still running, not as an error", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt6", { task_id = "b3f2a1", timeout_ms = 3000 })
        pump(50)
        h:on_tool_end("wait_task", "wt6", {
            content = { { type = "text", text = "[still running] Task b3f2a1 has not exited after 3.0s." } },
            details = { taskId = "b3f2a1", status = "still_running", wallTimeSeconds = 3.0 },
        }, false)
        pump(60)
        assert.is_true(has_badge(h, "still running"), table.concat(header_virt(h), "|"))
        delete(h)
    end)

    it("badges a match as matched", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wtu4", { task_id = "b3f2a1", timeout_ms = 8000, ["until"] = "READY" })
        pump(50)
        h:on_tool_end("wait_task", "wtu4", {
            content = { { type = "text", text = '[matched] Task b3f2a1 printed "READY" after 1.2s.' } },
            details = {
                taskId = "b3f2a1",
                status = "matched",
                ["until"] = "READY",
                matchedLine = "READY",
                wallTimeSeconds = 1.2,
            },
        }, false)
        pump(60)
        local virt = table.concat(header_virt(h), "|")
        assert.is_true(has_badge(h, "matched"), virt)
        -- A match is not the task's result, so it must never read as an error.
        assert.is_false(has_badge(h, "exit 0"), virt)
        delete(h)
    end)

    it("badges a deadline hit while watching for text as pattern not seen", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wtu5", { task_id = "b3f2a1", timeout_ms = 3000, ["until"] = "NEVER" })
        pump(50)
        h:on_tool_end("wait_task", "wtu5", {
            content = {
                {
                    type = "text",
                    text = '[still running] Task b3f2a1 has not exited after 3.0s. The output never contained "NEVER".',
                },
            },
            details = { taskId = "b3f2a1", status = "still_running", ["until"] = "NEVER", wallTimeSeconds = 3.0 },
        }, false)
        pump(60)
        local virt = table.concat(header_virt(h), "|")
        -- `still running` would hide the interesting half: the text never appeared.
        assert.is_true(has_badge(h, "pattern not seen"), virt)
        assert.is_false(has_badge(h, "still running"), virt)
        delete(h)
    end)

    it("does not badge a null-placeholder needle as pattern not seen", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wtn3", { task_id = "b3f2a1", timeout_ms = 3000, ["until"] = "null" })
        pump(50)
        h:on_tool_end("wait_task", "wtn3", {
            content = {
                {
                    type = "text",
                    text = '[still running] Task b3f2a1 has not exited after 3.0s. The output never contained "null".',
                },
            },
            details = { taskId = "b3f2a1", status = "still_running", ["until"] = "null", wallTimeSeconds = 3.0 },
        }, false)
        pump(60)
        local virt = table.concat(header_virt(h), "|")
        -- The badge explains what a needle wait did not see, and this block does
        -- not show a needle — `pattern not seen` would name nothing. The result
        -- text still quotes the needle, so nothing is hidden that matters.
        assert.is_false(has_badge(h, "pattern not seen"), virt)
        assert.is_true(has_badge(h, "still running"), virt)
        delete(h)
    end)

    it("stays silent on a clean exit and badges a failure", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt7", { task_id = "b3f2a1" })
        pump(50)
        h:on_tool_end("wait_task", "wt7", {
            content = { { type = "text", text = "Task b3f2a1 exited with code 0 after 6.0s." } },
            details = { taskId = "b3f2a1", status = "exited", exitCode = 0, wallTimeSeconds = 6.0 },
        }, false)
        pump(60)
        assert.is_false(has_badge(h, "still running"))
        assert.is_false(has_badge(h, "exit 0"))
        delete(h)

        local h2 = History.new(TAB)
        h2:on_tool_start("wait_task", "wt8", { task_id = "b3f2a1" })
        pump(50)
        h2:on_tool_end("wait_task", "wt8", {
            content = { { type = "text", text = "Task b3f2a1 exited with code 2 after 1.0s." } },
            details = { taskId = "b3f2a1", status = "exited", exitCode = 2, wallTimeSeconds = 1.0 },
        }, true)
        pump(60)
        assert.is_true(has_badge(h2, "exit 2"), table.concat(header_virt(h2), "|"))
        delete(h2)
    end)

    it("badges a signal and a cancelled wait", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt9", { task_id = "b3f2a1" })
        pump(50)
        h:on_tool_end("wait_task", "wt9", {
            content = { { type = "text", text = "Task b3f2a1 was killed by SIGTERM." } },
            details = { taskId = "b3f2a1", status = "exited", signal = "SIGTERM", wallTimeSeconds = 1.0 },
        }, true)
        pump(60)
        assert.is_true(has_badge(h, "signal SIGTERM"), table.concat(header_virt(h), "|"))
        delete(h)

        local h2 = History.new(TAB)
        h2:on_tool_start("wait_task", "wt10", { task_id = "b3f2a1" })
        pump(50)
        h2:on_tool_end("wait_task", "wt10", {
            content = { { type = "text", text = "[cancelled] stopped waiting for task b3f2a1" } },
            details = { taskId = "b3f2a1", status = "cancelled", wallTimeSeconds = 1.0 },
        }, true)
        pump(60)
        assert.is_true(has_badge(h2, "wait cancelled"), table.concat(header_virt(h2), "|"))
        delete(h2)
    end)

    it("renders the waited task's output as the result body", function()
        local h = History.new(TAB)
        h:on_tool_start("wait_task", "wt3", { task_id = "b3f2a1" })
        pump(50)
        h:on_tool_end(
            "wait_task",
            "wt3",
            { content = { { type = "text", text = "Task b3f2a1 exited with code 0 after 6.0s.\n\nDONE-MARKER" } } },
            false
        )
        pump(60)
        local text = text_of(h:buf())
        assert.is_truthy(text:find("exited with code 0", 1, true), "expected the exit line")
        assert.is_truthy(text:find("DONE-MARKER", 1, true), "expected the task output")
    end)
end)

describe("stop_task / list_tasks renderer", function()
    before_each(function()
        Config.options.assistant_render = "classic"
    end)

    after_each(function()
        Config.options.assistant_render = "grouped"
    end)

    it("gives both tools their own glyph instead of the generic fallback", function()
        assert.are.equal(vim.fn.nr2char(0xF04DB, 1), Tools.get_tool_icon("stop_task"))
        assert.are.equal(vim.fn.nr2char(0xF0279, 1), Tools.get_tool_icon("list_tasks"))
    end)

    it("names the task a stop targets, with the grace window when one was given", function()
        Tasks._reset()
        register_task("b3f2a1", "npm run dev")
        local h = History.new(TAB)
        h:on_tool_start("stop_task", "st1", { task_id = "b3f2a1", timeout_ms = 5000 })
        pump(50)
        local buf = h:buf()
        assert.is_true(#rows_with(buf, "npm run dev · b3f2a1 (grace 5s)") == 1, table.concat(lines_of(buf), "\n"))
        delete(h)
        Tasks._reset()
    end)

    it("stays silent on a clean stop and badges an escalation", function()
        local h = History.new(TAB)
        h:on_tool_start("stop_task", "st2", { task_id = "b3f2a1" })
        pump(50)
        h:on_tool_end("stop_task", "st2", {
            content = { { type = "text", text = "Task b3f2a1 was stopped (signal SIGTERM) after 3.0s (stopped)." } },
            details = { taskId = "b3f2a1", status = "stopped", escalated = false },
        }, false)
        pump(60)
        assert.is_false(has_badge(h, "killed"))
        assert.is_false(has_badge(h, "still running"))
        delete(h)

        local h2 = History.new(TAB)
        h2:on_tool_start("stop_task", "st3", { task_id = "b3f2a1" })
        pump(50)
        h2:on_tool_end("stop_task", "st3", {
            content = {
                { type = "text", text = "Task b3f2a1 was SIGKILLed (it ignored SIGTERM) after 8.0s (stopped)." },
            },
            details = { taskId = "b3f2a1", status = "stopped", escalated = true },
        }, false)
        pump(60)
        assert.is_true(has_badge(h2, "killed"), table.concat(header_virt(h2), "|"))
        delete(h2)
    end)

    it("badges a stop that did not take as still running", function()
        local h = History.new(TAB)
        h:on_tool_start("stop_task", "st4", { task_id = "b3f2a1" })
        pump(50)
        h:on_tool_end("stop_task", "st4", {
            content = { { type = "text", text = "[still running] Task b3f2a1 did not exit" } },
            details = { taskId = "b3f2a1", status = "still_running", escalated = true },
        }, true)
        pump(60)
        assert.is_true(has_badge(h, "still running"), table.concat(header_virt(h), "|"))
        delete(h)
    end)

    it("renders the task list as the body, not as one collapsed line", function()
        -- An older session replays a `list_tasks` result from a transcript
        -- written before the extension sent `details.tasks`: the rows still
        -- have to reach the chat.
        local h = History.new(TAB)
        h:on_tool_start("list_tasks", "lt1", {})
        pump(50)
        h:on_tool_end("list_tasks", "lt1", {
            content = {
                {
                    type = "text",
                    text = '1 of 1 background task, 1 running:\n- b3f2a1 [running] 1m04s "npm run dev" (output: /tmp/pi-bash-b3f2a1.log)',
                },
            },
            details = { total = 1, running = 1, listed = 1 },
        }, false)
        pump(60)
        local text = text_of(h:buf())
        assert.is_truthy(text:find("npm run dev", 1, true), "expected the task row")
        assert.is_truthy(text:find("pi-bash-b3f2a1.log", 1, true), "expected the log path")
        delete(h)
    end)

    it("names each listed task command-first, the way wait_task names one", function()
        local h = History.new(TAB)
        h:on_tool_start("list_tasks", "lt2", { include_finished = true })
        pump(50)
        h:on_tool_end("list_tasks", "lt2", {
            -- The model-facing text leads with the id on purpose (recovering an
            -- id is the model's job); the block must not echo it.
            content = {
                {
                    type = "text",
                    text = '2 of 2 background tasks, 1 running:\n- b3f2a1 [running, stdin open] 1m04s "npm run dev" (output: /tmp/pi-bash-b3f2a1.log)\n- c0ffee1 [exited with code 0] 3.0s "make test" (output: /tmp/pi-bash-c0ffee1.log)',
                },
            },
            details = {
                total = 2,
                running = 1,
                listed = 2,
                tasks = {
                    { id = "b3f2a1", command = "npm run dev", state = "running, stdin open", elapsed = "1m04s" },
                    { id = "c0ffee1", command = "make test", state = "done", elapsed = "3.0s" },
                },
            },
        }, false)
        pump(60)
        local buf = h:buf()
        local lines = table.concat(lines_of(buf), "\n")
        assert.is_true(#rows_with(buf, "npm run dev · b3f2a1 · running, stdin open · 1m04s") == 1, lines)
        assert.is_true(#rows_with(buf, "make test · c0ffee1 · done · 3.0s") == 1, lines)
        -- The id leads the extension's own text; the row must not.
        assert.is_false(lines:find("[running, stdin open]", 1, true) ~= nil, lines)
        -- The include_finished flag no longer spends an input row; finished
        -- tasks are visible from their own state rows.
        assert.is_true(#rows_with(buf, "including finished tasks") == 0, lines)
        delete(h)
    end)

    it("flattens and truncates an over-long row command, keeping the id", function()
        local h = History.new(TAB)
        h:on_tool_start("list_tasks", "lt3", {})
        pump(50)
        h:on_tool_end("list_tasks", "lt3", {
            content = { { type = "text", text = "(model text)" } },
            details = {
                total = 1,
                running = 1,
                listed = 1,
                tasks = {
                    {
                        id = "b3f2a1",
                        command = "echo one\necho " .. string.rep("x", 200),
                        state = "running",
                        elapsed = "1.2s",
                    },
                },
            },
        }, false)
        pump(60)
        local buf = h:buf()
        local lines = table.concat(lines_of(buf), "\n")
        local row = nil
        for _, line in ipairs(lines_of(buf)) do
            if line:find("b3f2a1", 1, true) then
                row = line
            end
        end
        assert.is_not_nil(row, lines)
        -- One row, one line: the command's newline is flattened, and the elided
        -- command still ends with the ellipsis the block uses elsewhere.
        assert.is_truthy(row:find("^echo one echo ", 1), row)
        assert.is_truthy(row:find("… · b3f2a1 · running · 1.2s", 1, true), row)
        delete(h)
    end)

    it("keeps the text for an errored list and for a row without a command", function()
        local h = History.new(TAB)
        h:on_tool_start("list_tasks", "lt4", {})
        pump(50)
        h:on_tool_end("list_tasks", "lt4", {
            content = { { type = "text", text = "list_tasks failed: no task table" } },
            details = {
                total = 1,
                running = 1,
                listed = 1,
                tasks = { { id = "b3f2a1", command = "npm run dev", state = "running", elapsed = "1.2s" } },
            },
        }, true)
        pump(60)
        local lines = table.concat(lines_of(h:buf()), "\n")
        assert.is_truthy(lines:find("list_tasks failed: no task table", 1, true), lines)
        assert.is_nil(lines:find("npm run dev · b3f2a1", 1, true), lines)
        delete(h)

        -- A row with no command degrades to its id rather than to an empty line.
        local h2 = History.new(TAB)
        h2:on_tool_start("list_tasks", "lt5", {})
        pump(50)
        h2:on_tool_end("list_tasks", "lt5", {
            content = { { type = "text", text = "(model text)" } },
            details = {
                total = 1,
                running = 1,
                listed = 1,
                tasks = { { id = "b3f2a1", command = "", state = "running", elapsed = "1.2s" } },
            },
        }, false)
        pump(60)
        assert.is_true(#rows_with(h2:buf(), "b3f2a1 · running · 1.2s") == 1, table.concat(lines_of(h2:buf()), "\n"))
        delete(h2)
    end)
end)

describe("task_input renderer", function()
    before_each(function()
        Config.options.assistant_render = "classic"
    end)

    after_each(function()
        Config.options.assistant_render = "grouped"
    end)

    it("gives the tool its own glyph instead of the generic fallback", function()
        assert.are.equal(vim.fn.nr2char(0xF030C, 1), Tools.get_tool_icon("task_input"))
    end)

    it("names the task and quotes the line it wrote", function()
        Tasks._reset()
        register_task("b3f2a1", "npm run dev")
        local h = History.new(TAB)
        h:on_tool_start("task_input", "ti1", { task_id = "b3f2a1", data = "y" })
        pump(50)
        local buf = h:buf()
        assert.is_true(#rows_with(buf, "npm run dev · b3f2a1") == 1, table.concat(lines_of(buf), "\n"))
        assert.is_true(#rows_with(buf, "→ y") == 1, table.concat(lines_of(buf), "\n"))
        delete(h)
        Tasks._reset()
    end)

    it("flags a raw write and stays silent when the bytes landed", function()
        Tasks._reset()
        register_task("b3f2a1", "npm run dev")
        local h = History.new(TAB)
        h:on_tool_start("task_input", "ti2", { task_id = "b3f2a1", data = "x", newline = false })
        pump(50)
        assert.is_true(#rows_with(h:buf(), "(no newline)") == 1, table.concat(lines_of(h:buf()), "\n"))
        h:on_tool_end("task_input", "ti2", {
            content = { { type = "text", text = "Wrote 1 byte(s) to task b3f2a1's stdin." } },
            details = { taskId = "b3f2a1", status = "written", bytes = 1 },
        }, false)
        pump(60)
        assert.is_false(has_badge(h, "no stdin"))
        assert.is_false(has_badge(h, "already exited"))
        delete(h)
        Tasks._reset()
    end)

    it("badges a task that has no stdin, and one that already exited", function()
        local h = History.new(TAB)
        h:on_tool_start("task_input", "ti3", { task_id = "bdead1", data = "y" })
        pump(50)
        h:on_tool_end("task_input", "ti3", {
            content = {
                { type = "text", text = "Task bdead1 has no usable stdin: it was started without a stdin pipe" },
            },
            details = { taskId = "bdead1", status = "no_stdin" },
        }, true)
        pump(60)
        assert.is_true(has_badge(h, "no stdin"), table.concat(header_virt(h), "|"))
        delete(h)

        local h2 = History.new(TAB)
        h2:on_tool_start("task_input", "ti4", { task_id = "bdead2", data = "y" })
        pump(50)
        h2:on_tool_end("task_input", "ti4", {
            content = { { type = "text", text = "Task bdead2 exited with code 0 — its stdin is gone" } },
            details = { taskId = "bdead2", status = "exited" },
        }, true)
        pump(60)
        assert.is_true(has_badge(h2, "already exited"), table.concat(header_virt(h2), "|"))
        delete(h2)
    end)
end)

describe("bg-tasks extension contract", function()
    it("registers a wait_task tool and points bash at it", function()
        local src = read_extension()
        assert.is_truthy(src:find('name: "wait_task"', 1, true), "wait_task must be registered")
        assert.is_truthy(src:find("call wait_task", 1, true), "the bash result must offer wait_task")
        assert.is_truthy(src:find("run_in_background", 1, true))
    end)

    it("never tells the model to sleep, and authorizes ending the turn", function()
        local src = read_extension()
        assert.is_truthy(src:find("Never wait with `sleep`", 1, true))
        assert.is_truthy(src:find("ending your turn is correct", 1, true))
        assert.is_truthy(src:find("is not a failure", 1, true))
    end)

    it("hands an outlived foreground command to the background instead of killing it", function()
        local src = read_extension()
        assert.is_truthy(src:find("detachedByTimeout", 1, true), "detach must be reported in details")
        assert.is_truthy(
            src:find("keeps running as background task", 1, true),
            "the result must say the command survived"
        )
    end)

    it("marks the wake report as a system notification, not user input", function()
        local src = read_extension()
        assert.is_truthy(src:find("[SYSTEM NOTIFICATION - NOT USER INPUT]", 1, true))
    end)

    it("keeps completion delivery exactly-once through an observer lease", function()
        local src = read_extension()
        -- The lease is what stops a waited-on task from also producing a wake.
        assert.is_truthy(src:find("observers", 1, true))
        assert.is_truthy(src:find("task.observers > 0", 1, true))
    end)

    it("registers stop_task and list_tasks for the model, not only the panel", function()
        local src = read_extension()
        assert.is_truthy(src:find('name: "stop_task"', 1, true), "stop_task must be registered")
        assert.is_truthy(src:find('name: "list_tasks"', 1, true), "list_tasks must be registered")
        -- The chat renders `list_tasks` command-first, which needs the rows
        -- pre-split: the model-facing text leads with the id on purpose.
        assert.is_truthy(src:find("tasks: shown.map(taskRow)", 1, true), "list_tasks must send its rows")
        -- The model has to be told the affordance exists in the bash tool too.
        assert.is_truthy(src:find("is stopped with stop_task", 1, true))
        assert.is_truthy(src:find("list_tasks shows what is still running", 1, true))
    end)

    it("stops the whole process group, escalating SIGTERM to SIGKILL", function()
        local src = read_extension()
        -- A bare-pid kill leaves `node` under `npm` running and holding the port.
        assert.is_truthy(src:find("process.kill(-pid, signal)", 1, true), "must signal the group")
        assert.is_truthy(src:find("SIGTERM", 1, true))
        assert.is_truthy(src:find("SIGKILL", 1, true))
        assert.is_truthy(src:find("pid <= 1", 1, true), "pid 0/1 must never be signalled")
    end)

    it("takes the observer lease before signalling, so a stop is not also a wake", function()
        local src = read_extension()
        -- Order matters: attach, THEN signal. If the exit landed first the model
        -- would get a wake report for a task this call is describing itself.
        local attach_at = src:find("let waited = attachWait(task, { deadlineMs: grace, signal })", 1, true)
        local signal_at = src:find('signalProcessGroup(task.pid, "SIGTERM")', 1, true)
        assert.is_truthy(attach_at, "stop_task must attach before signalling")
        assert.is_truthy(signal_at, "stop_task must signal the group")
        assert.is_true(attach_at < signal_at, "the lease must be taken before the signal")
    end)

    it("identifies an adopted pid by its start time, not by its command line", function()
        local src = read_extension()
        -- A shell execs the last command of its `-c` script, so the recorded
        -- command text and the live command line routinely disagree; identity
        -- has to be the pid's start time. Text matching must not come back.
        assert.is_truthy(src:find("pidStartTime", 1, true), "adoption must record a start-time fingerprint")
        assert.is_truthy(src:find("/proc/", 1, true), "the fingerprint comes from the process table")
        assert.is_nil(src:find("pidMatchesCommand", 1, true), "a command line is not identity")
    end)

    it("wraps every report in one structured reminder block", function()
        local src = read_extension()
        -- ONE helper builds the block, so the single and the batched form cannot
        -- drift apart (a reader looks for the same wrapper either way).
        local _, wrap_defs = src:gsub("function wrapReminder%(", "")
        assert.are.equal(1, wrap_defs, "wrapReminder must be defined exactly once")
        assert.is_truthy(src:find("<system-reminder>", 1, true))
        assert.is_truthy(src:find("</system-reminder>", 1, true))
        assert.is_truthy(src:find("<background-task ", 1, true), "each task is one element")
        local wake_start = assert(src:find("function buildWakeNote", 1, true), "buildWakeNote must exist")
        local batch_start = assert(src:find("function buildBatchNote", wake_start, true), "buildBatchNote follows")
        local batch_end = src:find("function messageText", batch_start, true) or #src
        assert.is_truthy(
            src:sub(wake_start, batch_start):find("wrapReminder(", 1, true),
            "the single-task note must go through wrapReminder"
        )
        assert.is_truthy(
            src:sub(batch_start, batch_end):find("wrapReminder(", 1, true),
            "the batch note must go through wrapReminder"
        )
    end)

    it("carries the status in machine-readable attributes", function()
        local src = read_extension()
        assert.is_truthy(src:find("function reportStatus(", 1, true), "reportStatus must exist")
        for _, status in ipairs({ '"running"', '"completed"', '"failed"', '"stopped"' }) do
            assert.is_truthy(src:find(status, 1, true), "reportStatus must be able to say " .. status)
        end
        local start = assert(src:find("function taskAttrs", 1, true), "taskAttrs must exist")
        local stop = assert(src:find("function wrapReminder", start, true), "wrapReminder follows taskAttrs")
        local body = src:sub(start, stop)
        for _, attr in ipairs({ 'id="', 'status="', 'exit_code="', 'signal="', 'duration_ms="', 'output="' }) do
            assert.is_truthy(body:find(attr, 1, true), "taskAttrs must emit " .. attr)
        end
    end)

    it("lets the panel say a task's exit is unknown", function()
        local src = read_extension()
        -- The panel's vocabulary must carry the word the report uses.
        assert.is_truthy(
            src:find('kind: "started" | "completed" | "failed" | "stopped" | "unknown"', 1, true),
            "BgTaskDetails.kind must include `unknown`"
        )
        -- Ordering: an exit nobody observed is neither a signal nor a code, so
        -- the `exitUnknown` test must sit after the signal test and before the
        -- exit-code test, exactly like `reportStatus`. The panel's record is built
        -- in `panelDetails` (one payload for the live entry and the resume digest).
        local panel = assert(src:find("function panelDetails(", 1, true), "panelDetails must exist")
        local panel_body = src:sub(panel, assert(src:find("function reportPanel(", panel, true)))
        local unknown_at = assert(panel_body:find("task.exitUnknown", 1, true), "panelDetails must test exitUnknown")
        local code_at = assert(panel_body:find("task.exitCode === 0", 1, true), "panelDetails must test the exit code")
        assert.is_true(unknown_at < code_at, "exitUnknown must be tested before the exit code")
        -- The vanished-record reconcile path must reach the panel too, or a
        -- resumed session's unadoptable task would simply not exist there.
        local stale_at = assert(src:find("stale += 1;", 1, true), "the stale reclaim must exist")
        local stale_end = assert(src:find("continue;", stale_at, true), "the stale branch continues")
        local stale_block = src:sub(stale_at, stale_end)
        assert.is_truthy(stale_block:find("task.exitUnknown = true;", 1, true), "the stale reclaim is unknown")
        local stale_unknown = assert(stale_block:find("task.exitUnknown = true;", 1, true))
        local stale_panel =
            assert(stale_block:find("reportPanel(task);", 1, true), "the stale reclaim must report a panel row")
        assert.is_true(stale_unknown < stale_panel, "the row is reported after it is marked unknown")
        assert.is_truthy(
            stale_block:find('task.delivery = "confirmed"', 1, true),
            "an unknown exit still must not wake the model"
        )
    end)

    it("escapes the command, which is arbitrary shell text", function()
        local src = read_extension()
        assert.is_truthy(src:find("function escapeText(", 1, true), "escapeText must exist")
        assert.is_truthy(src:find("function escapeAttr(", 1, true), "escapeAttr must exist")
        -- One escaper for element text, one for attributes/prose: a single
        -- over-escaping helper is what made the output tail a hole.
        assert.is_nil(src:find("escapeMarkup", 1, true), "escapeMarkup must be gone, with no call sites")
        for _, entity in ipairs({ "&amp;", "&lt;", "&gt;", "&quot;" }) do
            assert.is_truthy(src:find(entity, 1, true), "the escapers must map to " .. entity)
        end
        -- `&` first, or `&lt;` would be escaped twice into `&amp;lt;`.
        local text_start = assert(src:find("function escapeText(", 1, true))
        local text_body = src:sub(text_start, assert(src:find("function escapeAttr(", text_start, true)))
        assert.is_true(
            assert(text_body:find('replace(/&/g, "&amp;")', 1, true))
                < assert(text_body:find('replace(/</g, "&lt;")', 1, true)),
            "`&` must be escaped before `<`"
        )
        assert.is_truthy(src:find("escapeAttr(task.command)", 1, true), "the quoted command must be escaped")
        assert.is_truthy(src:find("escapeAttr(task.outputFile)", 1, true), "an attribute value must be escaped")
    end)

    it("cannot let task output forge the report block", function()
        local src = read_extension()
        local wake_start = assert(src:find("function buildWakeNote", 1, true))
        local wake = src:sub(wake_start, assert(src:find("function buildBatchNote", wake_start, true)))
        -- The output tail is arbitrary program output: escaped as TEXT, it can
        -- no longer close </system-reminder> or forge a second element.
        assert.is_truthy(wake:find("escapeText(tail.text)", 1, true), "the tail must be escaped as text")
        assert.is_truthy(wake:find("escapeText(describeExit(task))", 1, true), "the exit summary must be escaped")
        assert.is_truthy(
            wake:find("Full output: ", 1, true),
            "a single-task report must still name the full output file"
        )
        assert.is_truthy(wake:find("wait_task ", 1, true), "and point at wait_task for the rest of it")

        local batch_start = assert(src:find("function buildBatchNote", 1, true))
        local batch = src:sub(batch_start, src:find("function messageText", batch_start, true) or #src)
        -- One element per task: a burst must not collapse into one element.
        assert.is_truthy(batch:find("batch.map(", 1, true), "the batch builds one element per task")
        assert.is_truthy(batch:find("<background-task ", 1, true), "each batch element is a task element")
        assert.is_truthy(batch:find("escapeText(task.command)", 1, true), "element text is escaped as text")
    end)

    it("reports an exit nobody watched as unknown, not as failed", function()
        local src = read_extension()
        local start = assert(src:find("function reportStatus(", 1, true))
        local stop = assert(src:find("function escapeText(", start, true))
        local body = src:sub(start, stop)
        assert.is_truthy(body:find('"unknown"', 1, true), "the union must allow an unknown status")
        local unknown_at = assert(body:find("task.exitUnknown", 1, true), "exitUnknown must be consulted")
        assert.is_true(
            unknown_at < assert(body:find("task.exitCode === 0", 1, true)),
            "the unknown branch must come before the exit-code tests"
        )
        assert.is_truthy(body:sub(unknown_at):find('return "unknown"', 1, true), "and return unknown")
    end)

    it("keeps the banner as the first line, ahead of the reminder block", function()
        local src = read_extension()
        local wake_start = assert(src:find("function buildWakeNote", 1, true))
        local wake = src:sub(wake_start, assert(src:find("function buildBatchNote", wake_start, true)))
        local banner_at = assert(
            wake:find("[SYSTEM NOTIFICATION - NOT USER INPUT]", 1, true),
            "the banner literal must be in buildWakeNote itself"
        )
        local block_at = assert(wake:find("wrapReminder(", 1, true), "buildWakeNote must open the block")
        assert.is_true(banner_at < block_at, "the banner must precede the <system-reminder> block")
    end)

    it("confirms a fallback injection only after a turn completes", function()
        local src = read_extension()
        -- The injected text lives in a per-request deep copy that is never
        -- persisted, so being injected proves nothing: a request that fails
        -- takes the report with it. Confirming at injection time loses it.
        local ctx_start = assert(src:find('pi.on("context"', 1, true), "the context handler must exist")
        local ctx_end = src:find("\n\tpi.on(", ctx_start + 1, true) or #src
        local ctx_handler = src:sub(ctx_start, ctx_end)
        local inject_at =
            assert(ctx_handler:find("buildBatchNote(missing)", 1, true), "the handler must inject the missing reports")
        assert.is_truthy(ctx_handler:find('markSent(task, "fallback", text)', 1, true), "the injection is recorded")
        assert.is_nil(
            ctx_handler:sub(inject_at):find("markConfirmed(", 1, true),
            "the fallback must not confirm an injection: the request may still fail"
        )
        -- The one legitimate confirm left in the handler is the receipt: the
        -- exact text observed in the outgoing payload.
        local _, confirms = ctx_handler:gsub("markConfirmed%(", "")
        assert.are.equal(1, confirms, "only the observed-text receipt confirms")
        assert.is_true(
            assert(ctx_handler:find("texts.has(task.sentText)", 1, true)) < inject_at,
            "the receipt must be the observed-text branch, not the injector"
        )

        -- `turn_end` carries the outcome of the request the injection went into.
        local turn_start = assert(src:find('pi.on("turn_end"', 1, true), "turn_end must be registered")
        local turn_end = src:find("\n\tpi.on(", turn_start + 1, true) or #src
        local turn_handler = src:sub(turn_start, turn_end)
        local outcome_at = assert(
            turn_handler:find('event.outcome === "completed"', 1, true),
            "confirmation must be gated on a completed turn"
        )
        local confirm_at = assert(
            turn_handler:find("confirmFallbackReports()", 1, true),
            "the completed turn must confirm the fallback reports"
        )
        assert.is_true(outcome_at < confirm_at, "the outcome check must gate the confirmation")
        assert.is_truthy(turn_handler:find("deliverAtBoundary(event)", 1, true), "the boundary still delivers")

        -- The helper must be narrow: only a report the fallback carried.
        local fn_start = assert(src:find("function confirmFallbackReports", 1, true), "helper must exist")
        local fn_end = src:find("\n\tfunction ", fn_start + 1, true) or #src
        local body = src:sub(fn_start, fn_end)
        assert.is_truthy(body:find('task.delivery === "sent"', 1, true), "only an unconfirmed report qualifies")
        assert.is_truthy(body:find('task.sentVia === "fallback"', 1, true), "only a fallback delivery qualifies")
        assert.is_truthy(body:find("markConfirmed(task)", 1, true), "the helper confirms it")
    end)

    it("coalesces same-tick completions into ONE wake", function()
        local src = read_extension()
        assert.is_truthy(src:find("const WAKE_COALESCE_MS", 1, true), "the coalescing window must be a named constant")

        -- ONE scheduler, and the flush happens inside its timer (so N completions
        -- in one tick cost one sendMessage).
        local sched_start = assert(src:find("function scheduleWake", 1, true), "scheduleWake must exist")
        local sched_end = src:find("\n\tfunction ", sched_start + 1, true) or #src
        local sched = src:sub(sched_start, sched_end)
        local timer_at = assert(sched:find("setTimeout(", 1, true), "scheduleWake must arm a timer")
        assert.is_truthy(sched:find("WAKE_COALESCE_MS", 1, true), "the timer must use the coalescing window")
        assert.is_truthy(
            sched:sub(timer_at):find("flushPending({ wake: true })", 1, true),
            "the wake must be flushed from the timer, not at schedule time"
        )

        -- The idle branch schedules, it does not flush: that is the bug (two
        -- same-tick exits each sent their own wake).
        local finish_start = assert(src:find("function finishTask", 1, true), "finishTask must exist")
        local finish_end = src:find("\n\tfunction ", finish_start + 1, true) or #src
        local finish = src:sub(finish_start, finish_end)
        assert.is_truthy(finish:find("scheduleWake()", 1, true), "finishTask's idle branch must schedule the wake")
        assert.is_nil(
            finish:find("flushPending({ wake: true })", 1, true),
            "finishTask must not flush directly: two exits in one tick would send two wakes"
        )

        -- A queued wake must not outlive the process that scheduled it.
        local exit_start = assert(src:find('process.on("exit"', 1, true), "the exit hook must exist")
        local exit_end = src:find("function formatSeconds", exit_start, true) or #src
        local hook = src:sub(exit_start, exit_end)
        assert.is_truthy(hook:find("clearTimeout(wakeTimer)", 1, true), "the exit hook must clear the pending wake")
        assert.is_truthy(hook:find("wakeTimer = undefined", 1, true), "and forget it")
    end)

    it("never wakes into a run that became active inside the window", function()
        local src = read_extension()
        local sched_start = assert(src:find("function scheduleWake", 1, true), "scheduleWake must exist")
        local sched_end = src:find("\n\tfunction ", sched_start + 1, true) or #src
        local sched = src:sub(sched_start, sched_end)
        local callback_at = assert(sched:find("setTimeout(", 1, true), "scheduleWake must arm a timer")
        local body = sched:sub(callback_at)
        local flush_at =
            assert(body:find("flushPending({ wake: true })", 1, true), "the wake must still be flushed from the timer")
        -- `triggerTurn` on a run that is already going queues a FOLLOW-UP TURN, so
        -- the report would not arrive at this run's next boundary: with a run
        -- active the reports must stay `none` for `deliverAtBoundary` (turn_end /
        -- agent_before_settle) or the next `agent_settled` to carry them.
        local busy_at = assert(body:find("if (busy)", 1, true), "the timer must look at the run state")
        assert.is_true(busy_at < flush_at, "the busy check must gate the flush")
        assert.is_truthy(
            body:sub(busy_at, flush_at):find("return", 1, true),
            "a run that became active must skip the wake, not queue a turn"
        )
    end)

    it("drops a queued wake when its session goes away", function()
        local src = read_extension()
        local shut_start = assert(src:find('pi.on("session_shutdown"', 1, true), "the shutdown handler must exist")
        local shut_end = src:find("\n\tpi.on(", shut_start + 1, true) or #src
        local shutdown = src:sub(shut_start, shut_end)
        local clear_at =
            assert(shutdown:find("clearTimeout(wakeTimer)", 1, true), "session_shutdown must clear the pending wake")
        assert.is_truthy(shutdown:find("wakeTimer = undefined", 1, true), "and forget it")
        -- Before anything else: the successor (a `/new`, a resume, a fork) would
        -- otherwise deliver the replaced session's report.
        local tasks_at = assert(
            shutdown:find("for (const task of tasks.values())", 1, true),
            "the handler still walks the task table"
        )
        assert.is_true(clear_at < tasks_at, "the timer must be cleared before the handler does its work")
    end)

    it("escapes the id and the exit status instead of trusting the record", function()
        local src = read_extension()
        local attrs_start = assert(src:find("function taskAttrs", 1, true), "taskAttrs must exist")
        local attrs = src:sub(attrs_start, assert(src:find("function wrapReminder", attrs_start, true)))
        -- A record FOLDED from a doctored transcript carries an id this extension
        -- never generated (`b` + 6 hex): interpolated raw it could close the
        -- attribute or forge a second element.
        for _, shape in ipairs({ 'id="${escapeAttr(', 'exit_code="${escapeAttr(', 'signal="${escapeAttr(' }) do
            assert.is_truthy(attrs:find(shape, 1, true), "taskAttrs must emit " .. shape)
        end

        -- The prose line and the `wait_task` pointer interpolate the id as TEXT.
        local wake_start = assert(src:find("function buildWakeNote", 1, true))
        local wake = src:sub(wake_start, assert(src:find("function buildBatchNote", wake_start, true)))
        assert.is_truthy(wake:find("Background task ${id}", 1, true), "the prose id must be escaped text")
        assert.is_truthy(wake:find("wait_task ${id}", 1, true), "and so must the wait_task pointer")
        assert.is_nil(wake:find("${task.taskId}", 1, true), "no raw task id may reach a report")

        -- The check-in note has the same hole and the same fix.
        local note_start = assert(src:find("function buildCheckInNote", 1, true))
        local note = src:sub(note_start, assert(src:find("function messageText", note_start, true)))
        assert.is_truthy(note:find('id="${escapeAttr(', 1, true), "a check-in id must be escaped")
        assert.is_truthy(note:find("Background task ${id}", 1, true), "its prose id too")
        assert.is_nil(note:find("${task.taskId}", 1, true), "no raw task id may reach a check-in")
    end)

    it("bounds the re-arm so a failing provider cannot loop forever", function()
        local src = read_extension()
        assert.is_truthy(src:find("rearmCount?: number", 1, true), "the task must count its re-arms")
        local cap = src:match("const MAX_REARMS = (%d+)")
        assert.is_truthy(cap, "the cap must be a named constant")
        assert.is_true(tonumber(cap) > 0 and tonumber(cap) <= 5, "the cap must be a small, finite bound")

        local fn_start = assert(src:find("function rearmLostFallbacks", 1, true), "the helper must exist")
        local fn_end = src:find("\n\tfunction ", fn_start + 1, true) or #src
        local body = src:sub(fn_start, fn_end)
        local guard_at =
            assert(body:find("task.rearmCount ?? 0) >= MAX_REARMS", 1, true), "the cap must gate the re-arm")
        assert.is_true(
            guard_at < assert(body:find('task.delivery = "none"', 1, true)),
            "the cap must be checked before the report is re-armed"
        )
        assert.is_truthy(
            body:find("task.rearmCount = (task.rearmCount ?? 0) + 1", 1, true),
            "every re-arm must be counted"
        )
    end)

    --- Count plain occurrences of `needle` in `text`.
    ---@param text string
    ---@param needle string
    ---@return integer
    local function count_occurrences(text, needle)
        local n, at = 0, 1
        while true do
            local found = text:find(needle, at, true)
            if not found then
                return n
            end
            n = n + 1
            at = found + #needle
        end
    end

    it("offers a deadline_ms bash parameter bounded by named constants", function()
        local src = read_extension()
        local params_start = assert(src:find("const bgBashParameters", 1, true), "the bash schema must exist")
        local params_end = assert(src:find("type BgBashParams", params_start, true), "the static shape follows")
        local params = src:sub(params_start, params_end)
        assert.is_truthy(params:find("deadline_ms", 1, true), "deadline_ms must be a bash parameter")
        assert.is_truthy(params:find("run_in_background", 1, true), "next to run_in_background")
        -- The inferred Static<> shape has to carry it, or the model-facing type lies.
        assert.is_truthy(params:find("deadline_ms: Type.TOptional<Type.TNumber>", 1, true), "in the Static<> shape too")
        assert.is_truthy(params:find("minimum: MIN_DEADLINE_MS", 1, true), "the schema must use the named minimum")
        assert.is_truthy(params:find("maximum: MAX_DEADLINE_MS", 1, true), "and the named maximum")

        for _, name in ipairs({
            "MIN_DEADLINE_MS",
            "MAX_DEADLINE_MS",
            "DEFAULT_MAX_LIFETIME_MS",
            "LIFETIME_ENV",
            "CHECK_IN_TAIL_LINES",
        }) do
            assert.is_truthy(src:find("const " .. name, 1, true), name .. " must be a named constant")
        end
        assert.is_truthy(src:find('const LIFETIME_ENV = "PI_BG_TASK_MAX_LIFETIME_MS"', 1, true))
        assert.is_truthy(
            src:find("const DEFAULT_MAX_LIFETIME_MS = 24 * 60 * 60 * 1000", 1, true),
            "the default lifetime cap is 24 hours"
        )

        -- The env var is read LAZILY, when a timer is armed, not at module load:
        -- a child process's environment only exists at arm time.
        local cap_start = assert(src:find("function lifetimeCapMs", 1, true), "lifetimeCapMs must exist")
        local cap_end = src:find("\nfunction ", cap_start + 1, true) or #src
        local cap = src:sub(cap_start, cap_end)
        assert.is_truthy(cap:find("process.env[LIFETIME_ENV]", 1, true), "the cap comes from the environment")
        assert.is_truthy(cap:find("Number.isFinite(value) && value > 0", 1, true), "any positive finite number wins")
        assert.is_truthy(cap:find("return DEFAULT_MAX_LIFETIME_MS", 1, true), "otherwise the default")
    end)

    it("checks in with a notify-only message, never a kill", function()
        local src = read_extension()

        -- One shot per task, so a long-lived task cannot flood the context.
        assert.is_truthy(src:find("deadlineNoted", 1, true), "the deadline check-in must be one-shot")
        assert.is_truthy(src:find("lifetimeNoted", 1, true), "the lifetime note must be one-shot")

        -- The note builder: both kinds, same block style, no killing in it.
        local note_start = assert(src:find("function buildCheckInNote", 1, true), "buildCheckInNote must exist")
        local note_end = assert(src:find("function messageText", note_start, true), "messageText follows it")
        local note = src:sub(note_start, note_end)
        assert.is_truthy(note:find('check_in="deadline"', 1, true), "a deadline check-in says so")
        assert.is_truthy(note:find('check_in="lifetime"', 1, true), "a lifetime note says so")
        assert.is_truthy(note:find("[SYSTEM NOTIFICATION - NOT USER INPUT]", 1, true), "banner first")
        assert.is_truthy(note:find("check-in, not a result", 1, true), "a check-in must not read like a result")
        assert.is_truthy(note:find("wrapReminder(", 1, true), "the block goes through wrapReminder")
        assert.is_truthy(note:find("escapeAttr(task.command)", 1, true), "the command is escaped")
        assert.is_truthy(note:find("escapeText(tail.text)", 1, true), "the tail is escaped as text")
        assert.is_truthy(note:find("CHECK_IN_TAIL_BYTES, CHECK_IN_TAIL_LINES", 1, true), "the tail is bounded")
        for _, forbidden in ipairs({ "killProcessGroup", "SIGTERM", "SIGKILL", "finishTask" }) do
            assert.is_nil(note:find(forbidden, 1, true), "a check-in note must never call " .. forbidden)
        end

        -- The sender: display:false, NO details (a check-in is not a panel row),
        -- and outside the delivery ladder.
        local send_start = assert(src:find("function sendCheckIn", 1, true), "sendCheckIn must exist")
        -- Slice to the function's own closing brace: the next function starts with
        -- its doc comment, and that comment talks about `finishTask` by name.
        local send_end = assert(src:find("\n\t}\n", send_start, true), "sendCheckIn must be closed") + 3
        local sender = src:sub(send_start, send_end)
        assert.is_truthy(sender:find("display: false", 1, true), "the check-in is display:false")
        assert.is_nil(sender:find("details:", 1, true), "and carries NO details: no phantom panel row")
        assert.is_truthy(
            sender:find('const mayWake = !busy && readWakePrefs().policy !== "never"', 1, true),
            "a wake only when the session is idle and the paid-turn policy allows one"
        )
        assert.is_truthy(
            sender:find("mayWake ? { triggerTurn: true } : { triggerTurn: false }", 1, true),
            "an idle check-in wakes; a busy/held one is stored without steering"
        )
        assert.is_truthy(sender:find("catch", 1, true), "a stale extension ctx must not throw into a timer")
        assert.is_nil(sender:find("markSent", 1, true), "a check-in is outside the delivery ladder")
        assert.is_nil(sender:find("markConfirmed", 1, true), "and must not touch a report's delivery state")
        assert.is_nil(sender:find("pendingReports", 1, true), "nor the report queue")
        for _, forbidden in ipairs({ "killProcessGroup", "SIGTERM", "SIGKILL", "finishTask" }) do
            assert.is_nil(sender:find(forbidden, 1, true), "the check-in path must never call " .. forbidden)
        end

        -- Both timers are unref'd and unarmed for an adopted task.
        local arm_start = assert(src:find("function armCheckIns", 1, true), "armCheckIns must exist")
        local arm_end = src:find("\n\t/**", arm_start + 1, true) or #src
        local arm = src:sub(arm_start, arm_end)
        assert.are.equal(2, count_occurrences(arm, ".unref?.()"), "both timers must be unref'd")
        assert.is_truthy(arm:find("task.adopted", 1, true), "an adopted task must never be armed")
    end)

    it("disarms both check-in timers when the task finishes", function()
        local src = read_extension()
        local finish_start = assert(src:find("function finishTask", 1, true), "finishTask must exist")
        local finish_end = src:find("\n\tfunction ", finish_start + 1, true) or #src
        local finish = src:sub(finish_start, finish_end)
        for _, timer in ipairs({ "task.deadlineTimer", "task.lifetimeTimer" }) do
            assert.is_truthy(finish:find("clearTimeout(" .. timer .. ")", 1, true), timer .. " must be cleared")
            assert.is_truthy(finish:find(timer .. " = undefined", 1, true), timer .. " must be forgotten")
        end
        assert.is_nil(finish:find("killProcessGroup", 1, true), "finishing a task must not kill anything")

        -- Armed exactly where a task BECOMES a background task: with the model's
        -- deadline on the run_in_background path, and without one where a
        -- foreground command detaches (there `timeout` was the attach window).
        assert.is_true(
            count_occurrences(src, "armCheckIns(task, clampDeadlineMs(") == 1,
            "the deadline arms on the run_in_background path"
        )
        assert.is_true(
            count_occurrences(src, "armCheckIns(task)") >= 2,
            "the lifetime note arms on the detach and the '&' paths"
        )
    end)

    it("offers until as an optional literal needle, with a bounded length", function()
        local src = read_extension()
        assert.is_truthy(src:find("until: Type.Optional(", 1, true), "`until` must be an optional parameter")
        -- Both ends of the needle are bounded: a whitespace-only one would match
        -- everything, and a huge one makes a byte scan pointless.
        assert.is_truthy(src:find('until.trim() === ""', 1, true), "an empty needle must be rejected")
        assert.is_truthy(src:find("const MAX_UNTIL_LENGTH = 512", 1, true), "the needle length must be capped")
        -- The watch polls on a named interval, and the constant is actually used.
        assert.is_truthy(src:find("const UNTIL_POLL_MS = 250", 1, true), "the text watch must poll")
        assert.is_true(
            count_occurrences(src, "UNTIL_POLL_MS") >= 2,
            "UNTIL_POLL_MS must be defined AND armed, not just declared"
        )
    end)

    it("reports a text watch with a fourth outcome: matched", function()
        local src = read_extension()
        assert.is_truthy(src:find('type WaitOutcome = "exited" | "deadline" | "aborted" | "matched";', 1, true))
        assert.is_truthy(
            src:find('status: "exited" | "still_running" | "cancelled" | "matched";', 1, true),
            "the details status the renderer badges from must allow a match"
        )
        -- The scanner is a real function that resumes from an offset, not an
        -- inline read of the tail: a line printed an hour ago still has to match.
        assert.is_truthy(src:find("function scanForNeedle(", 1, true), "scanForNeedle must exist")
        assert.is_truthy(src:find("offset: number", 1, true), "the scan must resume from an offset")
    end)

    it("does not consume the exit report when the text matches", function()
        local src = read_extension()
        -- The process is still running, so its exit report still has to arrive
        -- exactly once: `markConfirmed` in this branch would retire it forever.
        local matched_at = assert(src:find('outcome === "matched"', 1, true), "matched must have its own branch")
        local exited_at = assert(src:find('if (outcome === "exited")', matched_at, true), "exited follows it")
        -- Strip `//` comments first: the branch explains in prose that
        -- `markConfirmed` must NOT be called here, and that explanation is the
        -- point, not a violation.
        local matched = src:sub(matched_at, exited_at):gsub("//[^\n]*", "")
        assert.is_nil(matched:find("markConfirmed", 1, true), "a match must not consume the exit report")
        assert.is_truthy(matched:find("still running", 1, true), "the result must say the process keeps running")
        assert.is_truthy(matched:find("exit report still arrives exactly once", 1, true), "and promise the exit report")
        -- The exit branch still confirms, so the assertion above is a real
        -- difference and not just `markConfirmed` missing from the file.
        local aborted_at = assert(src:find('if (outcome === "aborted")', exited_at, true), "aborted follows exited")
        assert.is_truthy(src:sub(exited_at, aborted_at):find("markConfirmed", 1, true), "an exit still confirms")
    end)

    it("says whether the needle ever appeared, and carries it in the details", function()
        local src = read_extension()
        assert.is_truthy(src:find("never contained", 1, true), "a deadline result must state the negative")
        assert.is_truthy(src:find("was printed", 1, true), "an exit result must state the positive")
        -- The renderer badges from `details`, so a replayed block can only say
        -- `pattern not seen` if the needle it watched is in the payload.
        assert.is_truthy(src:find("until?: string;", 1, true), "WaitTaskDetails must carry the needle")
        assert.is_truthy(src:find("matchedLine?: string;", 1, true), "and the line it sat on")
        local matched_at = assert(src:find('outcome === "matched"', 1, true))
        local matched = src:sub(matched_at, assert(src:find('if (outcome === "exited")', matched_at, true)))
        assert.is_truthy(matched:find("matchedLine,", 1, true), "a matched result must report the matched line")
        -- The streaming update carries it too, so a live block knows what it waits for.
        local schema_at = assert(src:find("until: Type.Optional(", 1, true))
        local stream_at = assert(src:find("onUpdate%({\n", schema_at), "the wait must stream its progress")
        local stream = src:sub(stream_at, matched_at)
        assert.is_truthy(stream:find('status: "still_running"', 1, true), "the stream announces the wait")
        assert.is_truthy(stream:find("until,", 1, true), "and carries the needle")
    end)

    it("documents until in the tool description and the prompt guidelines", function()
        local src = read_extension()
        local decl_at = assert(src:find('name: "wait_task"', 1, true), "wait_task must be registered")
        local decl_end = assert(src:find("executionMode", decl_at, true), "the declaration ends at the mode")
        local decl = src:sub(decl_at, decl_end)
        assert.is_truthy(decl:find("`until`", 1, true), "the description must document `until`")
        assert.is_truthy(
            decl:find("still reported exactly once", 1, true),
            "and say the exit is still reported once after a match"
        )
        local guides_at = assert(decl:find("promptGuidelines", 1, true), "the guidelines are part of the declaration")
        assert.is_truthy(decl:sub(guides_at):find("`until`", 1, true), "a guideline must point at `until`")
    end)

    it("sweeps only its own stale logs, and only files it may touch", function()
        local src = read_extension()
        -- The import line is where `readdirSync` has to come from; a bare global
        -- would fail at runtime instead of at review.
        local import_at = assert(src:find('from "node:fs"', 1, true), "node:fs must be imported")
        local line_start = src:sub(1, import_at):match(".*()\n") or 1
        assert.is_truthy(src:sub(line_start, import_at):find("readdirSync", 1, true), "the sweep needs readdirSync")
        assert.is_truthy(src:find('const LOG_TTL_ENV = "PI_BG_TASK_LOG_TTL_MS"', 1, true), "the TTL env must exist")
        assert.is_truthy(
            src:find("const DEFAULT_LOG_TTL_MS = 7 * 24 * 60 * 60 * 1000", 1, true),
            "the default TTL is 7 days"
        )
        assert.is_truthy(
            src:find("const LOG_FILE_PATTERN = /^pi-bash-(b[0-9a-f]{6})\\.log$/", 1, true),
            "only this extension's log names may be touched"
        )
        local sweep_at = assert(src:find("function sweepLogFiles(", 1, true), "sweepLogFiles must exist")
        -- The sweep is bounded by the next top-level declaration; the body is
        -- where the two guards live.
        local body = src:sub(sweep_at, sweep_at + 2500)
        assert.is_truthy(body:find("if (tasks.has(", 1, true), "a task this process knows keeps its log")
        assert.is_truthy(body:find("unlinkSync(file)", 1, true), "an old unknown log is removed")
        assert.is_truthy(body:find("catch", 1, true), "a filesystem error must never throw out of the sweep")
    end)

    it("runs the log sweep once per process, after the transcript fold", function()
        local src = read_extension()
        local start = assert(src:find('pi.on("session_start"', 1, true), "session_start must be handled")
        local stop = assert(src:find('pi.on("session_shutdown"', start, true), "session_shutdown follows it")
        local handler = src:sub(start, stop)
        local fold_at = assert(handler:find("reconcileSession(ctx)", 1, true), "the handler folds the transcript")
        local sweep_at = assert(handler:find("sweepLogFiles()", 1, true), "and sweeps stale logs")
        -- Order matters: an adopted task is in the table only after the fold, so
        -- sweeping first would delete the log of a task that is still running.
        assert.is_true(fold_at < sweep_at, "the sweep must run AFTER the fold")
        assert.is_truthy(handler:find("if (!sweptLogs)", 1, true), "the sweep is once per process")
    end)
end)

-- A resumed session replays its transcript (`replay_messages`) instead of
-- receiving live events. The bg-tasks extension keeps the task table in the
-- transcript, so the frontend has to fold the same entries: without that fold
-- `pi.tasks` is empty and every replayed `wait_task` / `stop_task` /
-- `task_input` block falls back to a bare task id — precisely the shape a
-- resumed session sees, because the tasks in front of it have already exited.
describe("resumed session (history replay)", function()
    local Rpc = require("pi.rpc")
    local Sessions = require("pi.sessions.manager")
    local SessionsList = require("pi.ui.sessions")

    local real = {} ---@type table<string, function>
    local tab = nil ---@type integer?
    local session ---@type pi.Session?
    --- What the stubbed get_messages serves (nil = the whole transcript). A
    --- second replay can serve a narrower window, the way a compaction rebuild
    --- does.
    local served = nil ---@type table[]?

    --- The transcript of a resumed run: a background task started, the model
    --- waiting on it, and — because this is a resume — the task already exited.
    --- Entry shapes are copied from a real `pi --mode rpc` get_messages
    --- snapshot (`role="custom"`, `customType="pi2_bg_task"`, details payload).
    ---@return table[]
    local function transcript()
        return {
            { role = "user", content = { { type = "text", text = "go" } }, timestamp = 1 },
            {
                role = "assistant",
                content = {
                    {
                        type = "toolCall",
                        toolCallId = "call_1",
                        toolName = "bash",
                        arguments = { command = "echo quick-done", run_in_background = true },
                    },
                },
                timestamp = 2,
            },
            {
                role = "toolResult",
                toolCallId = "call_1",
                toolName = "bash",
                content = { { type = "text", text = "Task b3f2a1 running in background (output: /tmp/x.log)" } },
                timestamp = 3,
            },
            {
                role = "custom",
                customType = "pi2_bg_task",
                content = "[Background task b3f2a1 started]",
                display = false,
                timestamp = 4,
                details = {
                    kind = "started",
                    taskId = "b3f2a1",
                    command = "echo quick-done",
                    pid = 424242,
                    startedAt = 4,
                    sessionId = "sess-1",
                },
            },
            {
                role = "assistant",
                content = {
                    {
                        type = "toolCall",
                        toolCallId = "call_2",
                        toolName = "wait_task",
                        arguments = { task_id = "b3f2a1", timeout_ms = 30000 },
                    },
                },
                timestamp = 5,
            },
            {
                role = "toolResult",
                toolCallId = "call_2",
                toolName = "wait_task",
                content = { { type = "text", text = "Task b3f2a1 exited with code 0 after 0.3s.\n\nquick-done" } },
                timestamp = 6,
            },
            {
                role = "custom",
                customType = "pi2_bg_task",
                content = "[Background task b3f2a1 completed]",
                display = false,
                timestamp = 7,
                details = { kind = "completed", taskId = "b3f2a1", command = "echo quick-done", exitCode = 0 },
            },
        }
    end

    before_each(function()
        Tasks._reset()
        Config.setup({ assistant_render = "classic" })
        real = {
            start = Rpc.start,
            stop = Rpc.stop,
            send = Rpc.send,
            log_unhandled = Rpc.log_unhandled,
            request_refresh = SessionsList.request_refresh,
        }
        Rpc.start = function(self)
            self._job_id = 999
            return true
        end
        Rpc.stop = function(self)
            self._job_id = nil
            self._pending = {}
        end
        Rpc.send = function(_, cmd, callback)
            if cmd.type == "get_messages" then
                local messages = served or transcript()
                vim.schedule(function()
                    callback({ success = true, data = { messages = messages } })
                end)
            elseif cmd.type == "get_commands" then
                vim.schedule(function()
                    callback({ success = true, data = { commands = {} } })
                end)
            end
            return true
        end
        Rpc.log_unhandled = function() end
        SessionsList.request_refresh = function() end

        vim.cmd("tabnew")
        tab = vim.api.nvim_get_current_tabpage()
        session = Sessions.get_or_create({ layout = "split" })
        assert.truthy(session, "session creation failed")
        served = nil
    end)

    after_each(function()
        if tab then
            local tabs = vim.api.nvim_list_tabpages()
            if #tabs > 1 then
                vim.api.nvim_set_current_tabpage(tabs[1])
            end
            pcall(vim.api.nvim_tabpage_close, tab)
            tab = nil
        end
        session = nil
        Rpc.start = real.start
        Rpc.stop = real.stop
        Rpc.send = real.send
        Rpc.log_unhandled = real.log_unhandled
        SessionsList.request_refresh = real.request_refresh
        Tasks._reset()
        Config.options.assistant_render = "grouped"
    end)

    it("names the command of a task that already exited in a previous process", function()
        assert.truthy(session, "session missing")
        Sessions.reload_messages(session)
        local h = session.chat._history
        local found = vim.wait(2000, function()
            return #rows_with(h:buf(), "echo quick-done · b3f2a1") == 1
        end, 20)
        assert.is_true(
            found,
            "the replayed wait_task block must lead with the command, not the bare id:\n" .. text_of(h:buf())
        )

        -- ...and the fold is the frontend's copy of the table, not a one-off
        -- label: a later live call (or `:PiTasks`) sees the same record.
        local task = Tasks.get("b3f2a1")
        assert.is_table(task)
        assert.are.equal("echo quick-done", task.command)
        assert.are.equal("completed", task.status)
    end)

    it("keeps a finished task finished when a replay window drops its terminal entry", function()
        assert.truthy(session, "session missing")
        Sessions.reload_messages(session)
        local h = session.chat._history
        assert.is_true(
            vim.wait(2000, function()
                return #rows_with(h:buf(), "echo quick-done · b3f2a1") == 1
            end, 20),
            text_of(h:buf())
        )
        assert.are.equal("completed", Tasks.get("b3f2a1").status)

        -- A compaction rebuild (or :PiTree) replays a narrower window that can
        -- hold the `started` entry without the terminal one. Folding that again
        -- must not resurrect the row as running.
        served = {}
        for _, m in ipairs(transcript()) do
            served[#served + 1] = m
            if m.role == "custom" and type(m.details) == "table" and m.details.kind == "started" then
                break
            end
        end
        Sessions.reload_messages(session)
        vim.wait(300)
        assert.are.equal("completed", Tasks.get("b3f2a1").status)
        assert.are.equal("echo quick-done", Tasks.get("b3f2a1").command)
    end)
end)

describe("bg-tasks completion-wake gate contract", function()
    it("gates both paid channels behind one explicit decision", function()
        local src = read_extension()
        assert.is_truthy(src:find("function completionWakeHold(", 1, true))
        assert.is_truthy(src:find('const PREFS_ENV = "PI_NVIM_BG_TASKS_FILE"', 1, true))
        -- A boundary with nothing left and an idle completion both buy a turn,
        -- so both ask the same gate. A boundary with natural tool work does not.
        assert.is_truthy(src:find('completionWakeHold(pending, prefs, "boundary")', 1, true))
        assert.is_truthy(src:find('completionWakeHold(pending, readWakePrefs(), "idle")', 1, true))
        -- One paid continuation per run, reset when the run starts.
        assert.is_truthy(src:find('if (channel === "boundary" && continuedThisRun)', 1, true))
        assert.is_truthy(src:find("continuedThisRun = false", 1, true))
    end)

    it("names every reason a paid turn can be held", function()
        local src = read_extension()
        assert.is_truthy(
            src:find(
                'type HoldReason = "policy" | "absent" | "cache" | "stale" | "failure" | "continuation" | "budget"',
                1,
                true
            ),
            "each rule must be nameable in the panel and in list_tasks"
        )
    end)

    it("defaults to never, with budgeted/failure/always available", function()
        local src = read_extension()
        assert.is_truthy(src:find('const DEFAULT_WAKE_POLICY: WakePolicy = "never"', 1, true))
        assert.is_truthy(src:find('const WAKE_POLICIES = ["never", "budgeted", "failure", "always"] as const', 1, true))
        assert.is_truthy(src:find("const DEFAULT_WAKE_BUDGET = 2", 1, true))
        assert.is_truthy(src:find("const DEFAULT_WAKE_CACHE_WINDOW_MS = 5 * 60 * 1000", 1, true))
        -- No frontend file (plain TUI / SDK) must mean "someone may be reading".
        assert.is_truthy(src:find("present: true,", 1, true))
    end)

    it("treats the bash timeout as seconds, not milliseconds", function()
        local src = read_extension()
        -- pi's bash schema is seconds; clamping the raw value as ms turned
        -- `timeout: 120` into a 1 s attach window and made every call detach.
        local start = assert(src:find("function clampAttachWindow", 1, true))
        local stop = assert(src:find("function clampWaitWindow", start, true))
        local fn = src:sub(start, stop)
        assert.is_truthy(fn:find("Math.round(timeoutSeconds * 1000)", 1, true), "seconds are converted to ms")
        assert.is_nil(fn:find("Math.floor(timeout)", 1, true), "the raw seconds value must not be clamped as ms")
    end)

    it("replenishes the budget and refreshes the cache clock from real activity", function()
        local src = read_extension()
        assert.is_truthy(src:find('pi.on("input"', 1, true))
        assert.is_truthy(src:find('if (event.source === "extension")', 1, true))
        assert.is_truthy(src:find("wakesThisTurn = 0", 1, true))
        assert.is_truthy(src:find("lastUserAt = Date.now()", 1, true))
        assert.is_truthy(src:find("lastRequestAt = Date.now()", 1, true))
    end)

    it("defers by leaving the report pending, not with a second channel", function()
        local src = read_extension()
        -- The deferred report rides the boundary / `context` path that already
        -- exists; a second channel would deliver it twice.
        assert.is_nil(src:find('deliverAs: "nextTurn"', 1, true))
        assert.is_truthy(src:find("task.held = undefined", 1, true), "an actual delivery clears the hold")
        assert.is_truthy(src:find("report held (${task.held})", 1, true), "list_tasks must explain the hold")
        assert.is_truthy(src:find("held: task.held", 1, true), "the panel must explain the hold")
    end)
end)

-- The renderers read optional arguments through one guard, so the rule that
-- keeps a stringified null out of the chat is pinned in one place: the two
-- serialization artifacts are absent, ordinary words are values.
describe("Tools.optional_arg", function()
    it("treats a missing, blank or null-placeholder argument as absent", function()
        assert.is_nil(Tools.optional_arg(nil))
        assert.is_nil(Tools.optional_arg(vim.NIL))
        assert.is_nil(Tools.optional_arg(2000))
        assert.is_nil(Tools.optional_arg(""))
        assert.is_nil(Tools.optional_arg("   "))
        assert.is_nil(Tools.optional_arg("null"))
        assert.is_nil(Tools.optional_arg(" Null "))
        assert.is_nil(Tools.optional_arg("undefined"))
    end)

    it("keeps a real value, including words that merely look like one", function()
        -- `none` / `nil` are ordinary words a needle, a path or a filter may
        -- legitimately carry; widening the list would silently swallow them.
        assert.are.equal("listening on", Tools.optional_arg("listening on"))
        assert.are.equal("none", Tools.optional_arg("none"))
        assert.are.equal("nil", Tools.optional_arg("nil"))
        assert.are.equal("nulls", Tools.optional_arg("nulls"))
        assert.are.equal(" lua/pi ", Tools.optional_arg(" lua/pi "))
    end)
end)
