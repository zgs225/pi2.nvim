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
    local View = require("pi.loop_view")

    local function wall_ms()
        local uv = vim.uv or vim.loop
        local sec, usec = uv.gettimeofday()
        return math.floor(sec * 1000 + usec / 1000)
    end

    ---@param overrides table?
    ---@return pi.LoopView
    local function view(overrides)
        local now = wall_ms()
        local input = {
            live = true,
            loop = {
                id = "abcd1234",
                title = "Loop alpha",
                prompt = "/loop 5m run the checks",
                context = "fresh",
                state = "running",
                iterations = 1,
                max_iterations = 3,
                round_status = "running",
                last_started_at = now - 60000,
                consecutive_failures = 0,
            },
            rounds = {},
            now = now,
        }
        for k, v in pairs(overrides or {}) do
            if k == "loop" then
                for lk, lv in pairs(v) do
                    input.loop[lk] = lv
                end
            else
                input[k] = v
            end
        end
        return View.build(input, { now = now })
    end

    local function all_groups()
        local out = {} ---@type table<string, boolean>
        for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(h:buf(), h:ns(), 0, -1, { details = true })) do
            local hl = type(mark[4]) == "table" and mark[4].hl_group or nil
            if type(hl) == "string" then
                out[hl] = true
            end
        end
        return out
    end

    local function count_of(needle)
        local n = 0
        for _, line in ipairs(lines_of(h)) do
            if line:find(needle, 1, true) then
                n = n + 1
            end
        end
        return n
    end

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

    it("renders one card per loop with the fixed card highlight groups", function()
        h:add_loop_event({
            at = 1,
            loop_id = "abcd1234",
            kind = "started",
            severity = "info",
            message = "Loop alpha started",
        }, { view = view() })
        h:add_loop_event({
            at = 2,
            loop_id = "abcd1234",
            kind = "round_failed",
            severity = "error",
            message = "Loop alpha · Round #1 failed after 5s: boom",
        }, {
            view = view({
                loop = { iterations = 1, round_status = "failed" },
                rounds = {
                    { loop_id = "abcd1234", iteration = 1, status = "failed", duration_ms = 5000, error = "boom" },
                },
            }),
        })
        pump(120)

        assert.are.equal(1, count_of("Loop alpha"), "one card, never a new line per event")
        local groups = all_groups(h)
        assert.is_true(groups.PiLoopCardTitle or false, "title group")
        assert.is_true(groups.PiLoopCardMeta or false, "meta group")
        assert.is_true(groups.PiLoopCardError or false, "error group")
        assert.is_true(groups.PiLoopCardMuted or false, "muted hint group")
        assert.is_falsy(groups.PiLoopEventStarted, "old flat event groups are gone")
        assert.is_falsy(groups.PiCompactionHint, "loop cards must not reuse PiCompactionHint")
        assert.is_nil(text_of(h):find("abcd1234", 1, true), "no bare loop id on the card")
        assert.is_nil(text_of(h):find("/loop", 1, true), "full prompt is not repeated")
    end)

    it("hard-wraps a long result summary to the history width with aligned continuation lines", function()
        win = vim.api.nvim_open_win(h:buf(), false, {
            relative = "editor",
            row = 0,
            col = 0,
            width = 40,
            height = 12,
            style = "minimal",
        })
        h:set_win(win)
        local detail = string.rep("headline words ", 20)
        h:add_loop_event({
            at = 1,
            loop_id = "abcd1234",
            kind = "round_finished",
            severity = "ok",
            message = "a long round finished",
        }, {
            view = view({
                rounds = {
                    {
                        loop_id = "abcd1234",
                        iteration = 1,
                        status = "completed",
                        duration_ms = 3000,
                        headline = detail,
                    },
                },
            }),
        })
        pump()

        local lines = lines_of(h)
        assert.is_true(#lines > 2, "long summary should wrap to multiple rows")
        local width = h:_history_width() - 2
        for i, line in ipairs(lines) do
            assert.is_true(vim.fn.strdisplaywidth(line) <= width, "line exceeds width: " .. line)
            if i >= 2 then
                assert.is_true(line:sub(1, 2) == "  ", "card rows stay indented (row " .. i .. ")")
            end
        end
    end)

    it("does not duplicate the same event and keeps one card per loop for equal prompts", function()
        h:add_user_message("hello there", nil)
        pump()
        local event = {
            at = 1,
            loop_id = "abcd1234",
            kind = "started",
            severity = "info",
            message = "same loop event",
        }
        h:add_loop_event(event, { view = view() })
        h:add_loop_event(event, { view = view() })
        local other = vim.deepcopy(event)
        other.loop_id = "ef567890"
        h:add_loop_event(other, {
            view = view({ loop = { id = "ef567890", title = "Loop beta" } }),
        })
        pump(120)

        assert.are.equal(1, count_of("Loop alpha"), "same loop event renders one card")
        assert.are.equal(1, count_of("Loop beta"), "a second loop with the same prompt/message keeps its own card")
        for _, entry in ipairs(h._entries) do
            assert.is_nil((entry.text or ""):find("Loop alpha", 1, true))
        end
    end)

    it("clears the loading placeholder and loading startup row on empty history", function()
        h:show_loading_placeholder({ { { "Hi! Ask me anything", "PiWelcome" } } })
        assert.is_false(h:has_conversation_content())
        h:add_loop_event({
            at = 1,
            loop_id = "abcd1234",
            kind = "started",
            severity = "info",
            message = "first event",
        }, { view = view() })
        pump()
        assert.is_true(h:has_conversation_content())
        assert.is_nil(h._placeholder_extmark)
        assert.is_nil(h._placeholder_mode)
        assert.is_nil(text_of(h):find("Hi! Ask me anything", 1, true))
        assert.is_not_nil(row_with(h, "Loop alpha"))

        h:clear()
        h:show_loading_startup()
        assert.is_truthy(text_of(h):find("Loading resources…", 1, true), "loading startup shows only the loading row")
        assert.is_nil(text_of(h):find("Hi! Ask me anything", 1, true), "no welcome text in the loading startup row")
        h:add_loop_event({
            at = 2,
            loop_id = "abcd1234",
            kind = "started",
            severity = "info",
            message = "second event",
        }, { view = view({ loop = { title = "Loop second" } }) })
        pump()
        assert.is_nil(text_of(h):find("Hi! Ask me anything", 1, true))
        assert.is_not_nil(row_with(h, "Loop second"))
    end)

    it("renders the startup block as one compact row, loading row, or nothing", function()
        local saved_expand = Config.options.expand_startup_details
        local function fresh()
            Config.options.expand_startup_details = false
            local hh = History.new(TAB + 77)
            return hh
        end
        -- loading: only the loading row, no welcome text
        local h1 = fresh()
        h1:show_loading_startup()
        pump()
        local txt1 = text_of(h1)
        assert.is_nil(txt1:find("Hi! Ask me anything", 1, true), "no welcome text while loading")
        assert.is_truthy(txt1:find("Loading resources…", 1, true), "loading row shown")
        assert.is_false(txt1:find("PiToggleStartupDetails", 1, true) ~= nil, "no long toggle hint")

        -- loaded compact: exactly one summary row for the block
        local h2 = fresh()
        h2:show_startup_block({
            sections = {
                { header = "[Skills]", items = { "alpha", "beta" } },
                { header = "[Prompts]", items = { "p1" } },
            },
        })
        pump()
        local lines2 = lines_of(h2)
        local nonblank = {}
        for _, l in ipairs(lines2) do
            if l ~= "" then
                nonblank[#nonblank + 1] = l
            end
        end
        assert.are.equal(1, #nonblank, "compact startup is a single row: " .. table.concat(lines2, "|"))
        assert.are.equal("▸ Loaded resources: 2 skills, 1 prompts", nonblank[1])
        assert.is_nil(text_of(h2):find("Hi! Ask me anything or describe", 1, true), "no welcome sentence")
        assert.is_nil(text_of(h2):find("PiToggleStartupDetails to expand", 1, true), "no long toggle hint")
        local groups2, _ = marks_at(h2, row_with(h2, "Loaded resources"))
        assert.is_true(has_group(groups2, "PiStartupDetail"), "compact row uses PiStartupDetail")

        -- expanded: first row is the open fold, sections follow
        assert.is_true(h2:toggle_startup_block(false), "startup toggles to expanded")
        pump()
        local lines2e = lines_of(h2)
        assert.are.equal("▾ Loaded resources:", lines2e[1])
        assert.is_truthy(text_of(h2):find("[Skills]", 1, true), "expanded shows sections")
        assert.is_truthy(text_of(h2):find("alpha", 1, true), "expanded shows items")

        -- loaded with no sections: block clears (no empty rows left behind)
        local h3 = fresh()
        h3:show_startup_block({ sections = {} })
        pump()
        for _, l in ipairs(lines_of(h3)) do
            assert.are.equal("", l, "loaded-without-sections renders no startup row")
        end
        assert.is_false(h3:toggle_startup_block(false), "nothing to toggle when no sections")
        Config.options.expand_startup_details = saved_expand
        for _, hh in ipairs({ h1, h2, h3 }) do
            pcall(vim.api.nvim_buf_delete, hh:buf(), { force = true })
        end
    end)

    it("binds gL on the chat history buffer and opens the loop console", function()
        local calls = {}
        local saved_console = package.loaded["pi.ui.loop_console"]
        package.loaded["pi.ui.loop_console"] = {
            open = function(target, opts)
                calls[#calls + 1] = { target = target, opts = opts }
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
            assert.are.equal(1, #calls)
            assert.is_nil(calls[1].opts, "off a card gL opens the console without a loop target")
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
        assert.are.equal("PiLoopRoundRunning", hl)
        assert.is_not_nil(text:find("R23", 1, true), text)
        assert.is_not_nil(text:find("running", 1, true), text)
        assert.is_not_nil(text:find("38:00", 1, true), text)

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
        assert.are.equal(glyph .. " 2 active · 1 running · 1 waiting", old)
        local waiting = loop({ loop_summary = { total = 2, waiting = 1, running = 0, paused = 1 } })
        assert.are.equal(glyph .. " 2 active · 1 waiting · 1 paused", waiting)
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
