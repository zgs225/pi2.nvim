-- Structured loop event cards, gL console keymap and active-round statusline.
-- Hermetic: real History/Chat/StatusLine against headless buffers, fake agent,
-- isolated agent dir; no real pi process or user data is touched.

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local History = require("pi.ui.chat.history")
local Chat = require("pi.ui.chat")
local StatusLine = require("pi.ui.chat.statusline")

local TAB = 2811

local function pump(ms)
    vim.wait(ms or 80)
end

local function lines_of(h)
    return vim.api.nvim_buf_get_lines(h:buf(), 0, -1, false)
end

local function text_of(h)
    return table.concat(lines_of(h), "\n")
end

---@param h pi.ChatHistory
---@param needle string
---@return integer?
local function row_with(h, needle)
    for i, line in ipairs(lines_of(h)) do
        if line:find(needle, 1, true) then
            return i - 1
        end
    end
    return nil
end

---@param h pi.ChatHistory
---@param row integer
---@return string[], boolean
local function marks_at(h, row)
    local groups = {} ---@type string[]
    local rail = false
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), { row, 0 }, { row, -1 }, { details = true })) do
        local d = mark[4] or {}
        if type(d.hl_group) == "string" then
            groups[#groups + 1] = d.hl_group
        end
        if type(d.virt_text) == "table" then
            for _, chunk in ipairs(d.virt_text) do
                if chunk[2] == "PiErrorRail" then
                    rail = true
                end
            end
        end
    end
    return groups, rail
end

local function has_group(groups, name)
    for _, group in ipairs(groups) do
        if group == name then
            return true
        end
    end
    return false
end

local function all_groups(h)
    local out = {} ---@type table<string, boolean>
    for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), 0, -1, { details = true })) do
        local hl = type(mark[4]) == "table" and mark[4].hl_group or nil
        if type(hl) == "string" then
            out[hl] = true
        end
    end
    return out
end

describe("loop event cards", function()
    local saved_render, saved_align, saved_assistant_render
    local h
    local win

    before_each(function()
        saved_render = Config.options.render
        saved_align = Config.options.user_message_align
        saved_assistant_render = Config.options.assistant_render
        Config.options.render = { engine = "builtin" }
        Config.options.user_message_align = "left"
        Config.options.assistant_render = "grouped"
        require("pi.ui.render")._reset()
        require("pi.ui.highlights").setup()
        h = History.new(TAB)
    end)

    after_each(function()
        if win and vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_close, win, true)
        end
        win = nil
        if h and h:buf() and vim.api.nvim_buf_is_valid(h:buf()) then
            pcall(vim.api.nvim_buf_delete, h:buf(), { force = true })
        end
        Config.options.render = saved_render
        Config.options.user_message_align = saved_align
        Config.options.assistant_render = saved_assistant_render
        require("pi.ui.render")._reset()
        isolate_env.check(iso)
    end)

    it("renders each severity with its new highlight group and no compaction hint", function()
        local cases = {
            { severity = "info", kind = "started", hl = "PiLoopEventStarted", message = "loop alpha started" },
            {
                severity = "ok",
                kind = "round_finished",
                hl = "PiLoopEventFinished",
                message = "loop alpha round finished",
            },
            { severity = "warn", kind = "round_aborted", hl = "PiLoopEventAborted", message = "loop alpha aborted" },
            { severity = "warn", kind = "stopped", hl = "PiLoopEventStopped", message = "loop alpha stopped" },
            { severity = "error", kind = "round_failed", hl = "PiLoopEventFailed", message = "loop alpha failed" },
        }
        for _, c in ipairs(cases) do
            h:add_loop_event({ at = 1, loop_id = "abcd1234", kind = c.kind, severity = c.severity, message = c.message })
        end
        pump(120)

        for _, c in ipairs(cases) do
            local row = row_with(h, c.message)
            assert.is_not_nil(row, "missing event row: " .. c.message)
            local groups, rail = marks_at(h, row)
            assert.is_true(has_group(groups, c.hl), "expected " .. c.hl .. " on " .. c.message)
            if c.severity == "error" then
                assert.is_true(rail, "error event should carry the error rail")
            end
        end
        assert.is_falsy(all_groups(h).PiCompactionHint, "loop events must not reuse PiCompactionHint")
    end)

    it("hard-wraps a long message to the history width with aligned continuation lines", function()
        win = vim.api.nvim_open_win(h:buf(), false, {
            relative = "editor",
            row = 0,
            col = 0,
            width = 40,
            height = 12,
            style = "minimal",
        })
        h:set_win(win)
        local message = string.rep("loop event detail ", 30):gsub("%s+$", "")
        h:add_loop_event({ at = 1, loop_id = "abcd1234", kind = "started", severity = "info", message = message })
        pump()

        local lines = lines_of(h)
        assert.is_true(#lines > 1, "long loop event should wrap to multiple rows")
        local width = h:_history_width()
        for _, line in ipairs(lines) do
            assert.is_true(vim.fn.strdisplaywidth(line) <= width, "line exceeds history width: " .. line)
        end
        assert.is_truthy(lines[1]:find("↻ ", 1, true) == 1)
        for i = 2, #lines do
            assert.is_truthy(lines[i]:sub(1, 2) == "  ", "continuation line must stay indented")
        end
    end)

    it("does not duplicate the same message and stays UI-only", function()
        h:add_user_message("hello there", nil)
        pump()
        local before = #h._entries
        local event = {
            at = 1,
            loop_id = "abcd1234",
            kind = "started",
            severity = "info",
            message = "unique loop event one",
        }
        h:add_loop_event(event)
        h:add_loop_event(event)
        pump(120)

        local occurrences = 0
        for _, line in ipairs(lines_of(h)) do
            if line:find(event.message, 1, true) then
                occurrences = occurrences + 1
            end
        end
        assert.are.equal(1, occurrences)
        assert.are.equal(before, #h._entries)
        for _, entry in ipairs(h._entries) do
            assert.is_nil((entry.text or ""):find(event.message, 1, true))
        end
        local row = row_with(h, event.message)
        assert.is_not_nil(row)
        local target = h:copy_target_at(row)
        if target then
            assert.is_nil((target.text or ""):find(event.message, 1, true))
        end
    end)

    it("clears the loading placeholder and welcome startup header on empty history", function()
        h:show_loading_placeholder({ { { "Hi! Ask me anything", "PiWelcome" } } })
        assert.is_false(h:has_conversation_content())
        h:add_loop_event({ at = 1, loop_id = "abcd1234", kind = "started", severity = "info", message = "first event" })
        pump()
        assert.is_true(h:has_conversation_content())
        assert.is_nil(h._placeholder_extmark)
        assert.is_nil(h._placeholder_mode)
        assert.is_nil(text_of(h):find("Hi! Ask me anything", 1, true))
        assert.is_not_nil(row_with(h, "first event"))

        h:clear()
        h:show_loading_startup()
        assert.is_truthy(text_of(h):find("Hi! Ask me anything", 1, true))
        h:add_loop_event({ at = 2, loop_id = "abcd1234", kind = "started", severity = "info", message = "second event" })
        pump()
        assert.is_nil(text_of(h):find("Hi! Ask me anything", 1, true))
        assert.are.same({ "↻ second event" }, lines_of(h))
    end)

    it("binds gL on the chat history buffer and opens the loop console", function()
        local calls = 0
        local saved_console = package.loaded["pi.ui.loop_console"]
        package.loaded["pi.ui.loop_console"] = {
            open = function()
                calls = calls + 1
            end,
        }
        local chat = Chat.new(TAB, "side", {
            send = function()
                return true
            end,
        })
        local ok, err = pcall(function()
            win = vim.api.nvim_open_win(chat._history:buf(), true, {
                relative = "editor",
                row = 0,
                col = 0,
                width = 60,
                height = 10,
                style = "minimal",
            })
            chat:_set_keymaps()
            local mapping = vim.fn.maparg("gL", "n", false, true)
            assert.is_table(mapping)
            assert.are.equal(1, mapping.buffer)
            assert.are.equal("Open Loop Console", mapping.desc)

            vim.api.nvim_feedkeys("gL", "x", false)
            pump(80)
            assert.are.equal(1, calls)
        end)
        package.loaded["pi.ui.loop_console"] = saved_console
        pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
        assert.is_true(ok, tostring(err))
    end)

    it("warns when the loop console module is unavailable", function()
        local saved_console = package.loaded["pi.ui.loop_console"]
        local saved_notify = vim.notify
        local notices = {}
        vim.notify = function(msg)
            notices[#notices + 1] = msg
        end
        package.loaded["pi.ui.loop_console"] = {}
        local chat = Chat.new(TAB, "side", {
            send = function()
                return true
            end,
        })
        local ok, err = pcall(function()
            win = vim.api.nvim_open_win(chat._history:buf(), true, {
                relative = "editor",
                row = 0,
                col = 0,
                width = 60,
                height = 10,
                style = "minimal",
            })
            chat:_set_keymaps()
            vim.api.nvim_feedkeys("gL", "x", false)
            pump(80)
            assert.is_true(#notices > 0)
        end)
        vim.notify = saved_notify
        package.loaded["pi.ui.loop_console"] = saved_console
        pcall(vim.api.nvim_buf_delete, chat._history:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._prompt:buf(), { force = true })
        pcall(vim.api.nvim_buf_delete, chat._attachments:buf(), { force = true })
        assert.is_true(ok, tostring(err))
    end)
end)

describe("loop active-round statusline", function()
    local saved_statusline
    local buf
    local sl

    before_each(function()
        saved_statusline = Config.options.statusline
        buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_win_set_buf(0, buf)
        sl = StatusLine.new(buf, TAB, function()
            return 0
        end)
    end)

    after_each(function()
        Config.options.statusline = saved_statusline
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        isolate_env.check(iso)
    end)

    it("builtin.loop prioritizes active_round and keeps old output without it", function()
        local loop = StatusLine._builtin.loop
        local now = (vim.uv or vim.loop).hrtime() / 1e6
        local text, hl = loop({
            loop_summary = {
                total = 0,
                waiting = 0,
                running = 0,
                paused = 0,
                active_round = { iteration = 23, status = "running", started_at = now - 38 * 60 * 1000 },
            },
        })
        assert.are.equal("PiLoopStatus", hl)
        assert.is_not_nil(text:find("R23", 1, true), text)
        assert.is_not_nil(text:find("running", 1, true), text)
        assert.is_not_nil(text:find("38m", 1, true), text)

        local missing_start, _ = loop({
            loop_summary = {
                total = 0,
                waiting = 0,
                running = 0,
                paused = 0,
                active_round = { iteration = 23, status = "running" },
            },
        })
        assert.is_not_nil(missing_start:find("R23 running", 1, true))
        assert.is_nil(missing_start:find(" · ", 1, true))

        local glyph = Config.options.labels.loop_message
        local old = loop({ loop_summary = { total = 2, waiting = 1, running = 1, paused = 0 } })
        assert.are.equal(glyph .. " 2 active · running", old)
        local waiting = loop({ loop_summary = { total = 2, waiting = 1, running = 0, paused = 1 } })
        assert.are.equal(glyph .. " 2 active · 1 paused", waiting)
        local paused = loop({ loop_summary = { total = 2, waiting = 0, running = 0, paused = 2 } })
        assert.are.equal("⏸ 2 paused", paused)
    end)

    it("redraws when active_round fields change and skips unchanged summaries", function()
        local base = {
            total = 1,
            waiting = 0,
            running = 1,
            paused = 0,
            active_round = { iteration = 23, status = "running", started_at = 1000, title = "alpha" },
        }
        local calls = 0
        local orig_render = sl.render
        sl.render = function(self)
            calls = calls + 1
            return orig_render(self)
        end
        sl:set_loop_summary(base)
        assert.are.equal(1, calls)
        sl:set_loop_summary(vim.deepcopy(base))
        assert.are.equal(1, calls)

        local changed = vim.deepcopy(base)
        changed.active_round.iteration = 24
        sl:set_loop_summary(vim.deepcopy(changed))
        assert.are.equal(2, calls)

        changed.active_round.status = "completed"
        sl:set_loop_summary(vim.deepcopy(changed))
        assert.are.equal(3, calls)

        changed.active_round.started_at = 2000
        sl:set_loop_summary(vim.deepcopy(changed))
        assert.are.equal(4, calls)

        changed.active_round.title = "beta"
        sl:set_loop_summary(vim.deepcopy(changed))
        assert.are.equal(5, calls)
    end)
end)
