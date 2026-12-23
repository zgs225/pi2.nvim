-- Timed-loop statusline component: single active round (title/configurable max
-- + round/status/elapsed), waiting countdown, paused/closed summaries, compact
-- multi-active breakdown, fixed highlights, and no pollution of parent metrics.
--
-- Hermetic: headless buffer, temp isolated env, no backend or real sessions.

local isolate_env = require("isolate_env")
local iso = isolate_env.setup()

local Config = require("pi.config")
local StatusLine = require("pi.ui.chat.statusline")

local ns = vim.api.nvim_create_namespace("pi-statusline")

describe("loop statusline component", function()
    local buf
    local sl
    local saved_statusline

    local function status_row()
        local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
        assert.are.equal(1, #marks, "expected one statusline extmark")
        local virt_lines = marks[1][4].virt_lines
        assert.is_table(virt_lines)
        local text = ""
        for _, chunk in ipairs(virt_lines[#virt_lines]) do
            text = text .. chunk[1]
        end
        return text
    end

    before_each(function()
        saved_statusline = Config.options.statusline
        Config.setup({})
        buf = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_win_set_buf(0, buf)
        sl = StatusLine.new(buf, 1, function()
            return 0
        end)
    end)

    after_each(function()
        Config.options.statusline = saved_statusline
        Config.setup({})
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
        isolate_env.check(iso)
    end)

    it("shows the fixed task title, R N/M, status and elapsed for one running round", function()
        local now = 1000000
        local started = now - (3 * 60 + 12) * 1000
        local summary = {
            total = 1,
            running = 1,
            waiting = 0,
            paused = 0,
            now_ms = now,
            active_round = {
                iteration = 2,
                max_iterations = 5,
                status = "running",
                title = "Deploy watch",
                started_at = started,
            },
        }
        local text, hl = StatusLine._builtin.loop({ loop_summary = summary })
        assert.are.equal("⏵ Deploy watch · R2/5 · running 03:12", text)
        assert.are.equal("PiLoopRoundRunning", hl)

        sl:update_state({
            model = { provider = "anthropic", id = "claude-sonnet", contextWindow = 200000, reasoning = true },
            thinkingLevel = "high",
        })
        sl:add_usage({ input = 1000, output = 200 })
        sl:set_loop_summary(summary)
        local row = status_row()
        assert.is_truthy(row:find("⏵ Deploy watch · R2/5 · running 03:12", 1, true), row)
        -- Parent session model/context metrics stay intact beside the loop.
        assert.is_truthy(row:find("claude-sonnet", 1, true), row)
        assert.is_truthy(row:find("0.6%/200k", 1, true), row)
        assert.is_truthy(row:find("high", 1, true), row)
        assert.is_nil(row:find("anthropic/claude-loop", 1, true), row)
    end)

    it("shows waiting with a next-round countdown and paused explicitly", function()
        local now = 2000000
        local waiting, hl = StatusLine._builtin.loop({
            loop_summary = {
                total = 1,
                running = 0,
                waiting = 1,
                paused = 0,
                next_due_at = now + (2 * 60 + 30) * 1000,
                now_ms = now,
            },
        })
        assert.is_truthy(waiting:find("waiting", 1, true), waiting)
        assert.is_truthy(waiting:find("next 02:30", 1, true), waiting)
        assert.are.equal("PiLoopCardMeta", hl)

        local paused, paused_hl = StatusLine._builtin.loop({
            loop_summary = { total = 1, running = 0, waiting = 0, paused = 1 },
        })
        assert.is_truthy(paused:find("paused", 1, true), paused)
        assert.are.equal("PiLoopCardWarn", paused_hl)

        local all_paused, all_hl = StatusLine._builtin.loop({
            loop_summary = { total = 2, running = 0, waiting = 0, paused = 2 },
        })
        assert.are.equal("⏸ 2 paused", all_paused)
        assert.are.equal("PiLoopCardWarn", all_hl)
    end)

    it("ignores closed loops and keeps only active counts", function()
        local closed = StatusLine._builtin.loop({
            loop_summary = { total = 1, running = 0, waiting = 0, paused = 0, closed = true },
        })
        assert.is_nil(closed)
        local closed_only = StatusLine._builtin.loop({
            loop_summary = { total = 0, running = 0, waiting = 0, paused = 0, closed = 2 },
        })
        assert.is_nil(closed_only)
        local mixed = StatusLine._builtin.loop({
            loop_summary = { total = 2, running = 1, waiting = 0, paused = 0, closed = 1 },
        })
        assert.is_truthy(mixed:find("1 active", 1, true), mixed)
        assert.is_nil(mixed:find("2 active", 1, true), mixed)
    end)

    it("summarizes multiple active loops with per-state counts", function()
        local glyph = Config.options.labels.loop_message
        local text, hl = StatusLine._builtin.loop({
            loop_summary = { total = 2, running = 1, waiting = 1, paused = 0 },
        })
        assert.are.equal(glyph .. " 2 active · 1 running · 1 waiting", text)
        assert.are.equal("PiLoopRoundRunning", hl)

        local waiting_paused = StatusLine._builtin.loop({
            loop_summary = { total = 2, running = 0, waiting = 1, paused = 1 },
        })
        assert.are.equal(glyph .. " 2 active · 1 waiting · 1 paused", waiting_paused)

        local running_only = StatusLine._builtin.loop({
            loop_summary = { total = 1, running = 1, waiting = 0, paused = 0 },
        })
        assert.are.equal(glyph .. " 1 active · 1 running", running_only)
    end)

    it("omits a missing title/started_at gracefully and includes max rounds when known", function()
        local text = StatusLine._builtin.loop({
            loop_summary = {
                total = 0,
                running = 0,
                waiting = 0,
                paused = 0,
                active_round = { iteration = 23, status = "running" },
            },
        })
        assert.is_truthy(text:find("R23 running", 1, true), text)
        assert.is_nil(text:find(" · ", 1, true), text)

        local with_max = StatusLine._builtin.loop({
            loop_summary = {
                total = 1,
                running = 1,
                active_round = { iteration = 4, status = "running", title = "Watch" },
                max_iterations = 10,
            },
        })
        assert.is_truthy(with_max:find("Watch · R4/10 · running", 1, true), with_max)
    end)
end)
