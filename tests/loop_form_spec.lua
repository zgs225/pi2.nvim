-- The Loop Builder form float (lua/pi/ui/loop_form.lua), driven through its real
-- buffer-local keymaps: j/k move between the visible rows, <CR> opens the
-- select/input dialog for the selected field, s starts, q/<Esc> cancel without
-- side effects.
--
-- `pi.loop` is stubbed (validate_start_opts / start) so this file owns the form
-- and not the loop engine: it asserts the options the form BUILDS (the numbers,
-- the omission of `prompt`/`tz`, the cron/at switch) and what it does with the
-- engine's answers. The dialogs are stubbed too — they have their own specs, and
-- what matters here is the value the form takes back.

local Config = require("pi.config")
local Dialog = require("pi.ui.dialog")
local Highlights = require("pi.ui.highlights")
local LoopForm = require("pi.ui.loop_form")
local Notify = require("pi.notify")

describe("loop form float", function()
    local real_select = Dialog.select
    local real_input = Dialog.input
    local real_warn = Notify.warn

    ---@class pi.TestLoopFormCalls
    ---@field select table[]
    ---@field input table[]
    ---@field validated table[]
    ---@field starts { opts: table, session: any }[]
    ---@field warnings string[]
    ---@field select_answer string|nil
    ---@field input_answer any

    ---@type pi.TestLoopFormCalls
    local calls

    local UNIT_MS = { s = 1000, m = 60000, h = 3600000, d = 86400000 }

    ---@param text any
    ---@return integer|nil
    local function parse_duration(text)
        local amount, unit = tostring(text):match("^%s*(%d+%.?%d*)%s*([smhd])%s*$")
        if amount == nil then
            return nil
        end
        return math.floor(tonumber(amount) * (UNIT_MS[unit] or 0))
    end

    -- Stand-in for the core's normalizer: enough shape for the summary line
    -- (interval_ms / cron / expires_in_ms / warnings) and the two typed values.
    ---@param opts table
    ---@return table
    local function default_validate(opts)
        local normalized = {
            warnings = {},
            pace = opts.pace or "fixed",
            context = opts.context or "reuse",
            expires_in_ms = 30 * 86400000,
        }
        if opts.interval ~= nil then
            normalized.interval_ms = parse_duration(opts.interval) or 600000
        elseif opts.cron ~= nil then
            normalized.cron = opts.cron
        elseif opts.at ~= nil then
            normalized.cron = opts.at
        else
            normalized.interval_ms = 600000
        end
        if opts.tz ~= nil then
            normalized.tz = opts.tz
        end
        if opts.max_iterations ~= nil then
            normalized.max_iterations = opts.max_iterations
        end
        if opts.duration ~= nil then
            normalized.expires_in_ms = parse_duration(opts.duration) or normalized.expires_in_ms
        end
        if opts.until_marker ~= nil then
            normalized.until_marker = opts.until_marker
        end
        if opts.prompt ~= nil then
            normalized.prompt = opts.prompt
        end
        return normalized
    end

    --- Install the `pi.loop` stub (validate/start) with optional overrides.
    ---@param overrides? table
    local function stub_loop(overrides)
        local stub = {
            validate_start_opts = function(opts)
                calls.validated[#calls.validated + 1] = opts
                return default_validate(opts)
            end,
            start = function(session, opts)
                calls.starts[#calls.starts + 1] = { opts = opts, session = session }
                return { id = "loop1" }
            end,
        }
        for key, value in pairs(overrides or {}) do
            stub[key] = value
        end
        package.loaded["pi.loop"] = stub
    end

    ---@return integer[]
    local function floats()
        local out = {}
        for _, win in ipairs(vim.api.nvim_list_wins()) do
            if vim.api.nvim_win_get_config(win).relative ~= "" then
                out[#out + 1] = win
            end
        end
        return out
    end

    ---@param lhs string
    ---@param count? integer
    local function press(lhs, count)
        for _ = 1, count or 1 do
            vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "x", false)
            vim.wait(10)
        end
    end

    ---@return string
    local function body()
        return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    end

    ---@return integer
    local function cursor_row()
        return vim.api.nvim_win_get_cursor(0)[1]
    end

    --- The full form row whose label matches `pattern` (label + value, padded).
    ---@param pattern string
    ---@return string
    local function row_text(pattern)
        for _, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
            if line:match(pattern) then
                return line
            end
        end
        return ""
    end

    --- Move the selection to the row whose label matches `pattern`, using the
    --- real j/k maps (the point of the spec is the keymap, not a setter).
    ---@param pattern string
    local function select_line(pattern)
        local target
        for index, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
            if line:match(pattern) then
                target = index
                break
            end
        end
        assert.is_not_nil(target, "no form row matches " .. pattern)
        local current = cursor_row()
        for _ = 1, math.abs(target - current) do
            press(target > current and "j" or "k")
        end
        assert.equals(target, cursor_row())
    end

    ---@param win integer
    ---@return string
    local function title_text(win)
        local config = vim.api.nvim_win_get_config(win)
        if type(config.title) == "string" then
            return config.title
        end
        local parts = {}
        for _, chunk in ipairs(config.title or {}) do
            parts[#parts + 1] = chunk[1]
        end
        return table.concat(parts)
    end

    before_each(function()
        Config.setup({})
        calls = {
            select = {},
            input = {},
            validated = {},
            starts = {},
            warnings = {},
            select_answer = nil,
            input_answer = nil,
        }
        stub_loop()
        Dialog.select = function(opts, callback)
            calls.select[#calls.select + 1] = opts
            callback(calls.select_answer)
        end
        Dialog.input = function(opts, callback)
            calls.input[#calls.input + 1] = opts
            local answer = calls.input_answer
            if type(answer) == "function" then
                answer = answer(opts)
            end
            callback(answer)
        end
        Notify.warn = function(msg)
            calls.warnings[#calls.warnings + 1] = msg
        end
    end)

    after_each(function()
        LoopForm._reset()
        for _, win in ipairs(floats()) do
            pcall(vim.api.nvim_win_close, win, true)
        end
        vim.cmd("stopinsert")
        Dialog.select = real_select
        Dialog.input = real_input
        Notify.warn = real_warn
        package.loaded["pi.loop"] = nil
        Config.setup({})
    end)

    it("opens a pi-loop-form float showing the config defaults", function()
        local opened = LoopForm.open({ session = {} })
        assert.is_true(opened)
        assert.equals("pi-loop-form", vim.bo.filetype)
        assert.matches("Loop Builder", title_text(vim.api.nvim_get_current_win()))
        assert.equals(Highlights.LOOP_FORM_WINHIGHLIGHT, vim.wo.winhighlight)
        local text = body()
        assert.matches("Schedule:%s*interval", text)
        assert.matches("Interval:%s*10m", text)
        assert.matches("Pace:%s*fixed", text)
        assert.matches("Context:%s*reuse", text)
        assert.matches("Start loop", text)
        -- The summary names what will start, in full (two lines, not truncated).
        assert.matches("every 10m · pace fixed · context reuse", text)
        assert.matches("max none · expires 30d · until none · prompt default", text)
        -- The dialog rows are on screen, not scrolled out of the window.
        assert.is_true(vim.api.nvim_win_get_height(0) >= #vim.api.nvim_buf_get_lines(0, 0, -1, false))
    end)

    it("takes the context default from the live config", function()
        Config.setup({ loop = { context = "fresh" } })
        assert.is_true(LoopForm.open({ session = {} }))
        assert.matches("Context:%s*fresh", body())
    end)

    it("prefills a sub-second interval the duration grammar accepts", function()
        Config.setup({ loop = { default_interval_ms = 90001 } })
        assert.is_true(LoopForm.open({ session = {} }))
        -- `90001ms` would be rejected by `parse_duration_token` (no `ms` unit),
        -- so the prefill is decimal seconds and the form opens ready to submit.
        assert.matches("^Interval:%s*90%.001s$", row_text("^Interval:"))
        local text = body()
        assert.is_nil(text:match("Error:"))
        assert.is_nil(text:match("Warning:"))
        assert.matches("every 90%.001s", text)

        press("s")
        assert.equals(1, #calls.starts)
        assert.equals("90.001s", calls.starts[1].opts.interval)
    end)

    it("clamps a below-minimum config default to one minute", function()
        Config.setup({ loop = { default_interval_ms = 30000 } })
        assert.is_true(LoopForm.open({ session = {} }))
        assert.matches("^Interval:%s*1m$", row_text("^Interval:"))
        local text = body()
        assert.is_nil(text:match("Error:"))
        assert.is_nil(text:match("Warning:"))
        assert.matches("every 1m", text)

        press("s")
        assert.equals("1m", calls.starts[1].opts.interval)
    end)

    it("refuses to open without a session", function()
        local opened, reason = LoopForm.open()
        assert.is_false(opened)
        assert.equals("no_session", reason)
        assert.same({ "No active session" }, calls.warnings)
        assert.equals(0, #floats())
    end)

    it("focuses the open form instead of opening a second one", function()
        local origin = vim.api.nvim_get_current_win()
        assert.is_true(LoopForm.open({ session = {} }))
        local form_win = vim.api.nvim_get_current_win()
        vim.api.nvim_set_current_win(origin)

        local opened, reason = LoopForm.open({ session = {} })
        assert.is_false(opened)
        assert.equals("busy", reason)
        assert.equals(1, #floats())
        assert.equals(form_win, vim.api.nvim_get_current_win())
    end)

    it("moves between the visible rows and the start row without wrapping", function()
        assert.is_true(LoopForm.open({ session = {} }))
        assert.equals(1, cursor_row())
        press("k")
        assert.equals(1, cursor_row())
        press("j", 3)
        assert.equals(4, cursor_row())
        press("j", 50)
        assert.equals(9, cursor_row())
        press("j")
        assert.equals(9, cursor_row())
        press("k")
        assert.equals(8, cursor_row())
    end)

    it("cancels with q and Esc without starting a loop", function()
        local origin = vim.api.nvim_get_current_win()
        assert.is_true(LoopForm.open({ session = {} }))
        press("q")
        assert.equals(0, #floats())
        assert.equals(origin, vim.api.nvim_get_current_win())
        assert.equals(0, #calls.starts)

        assert.is_true(LoopForm.open({ session = {} }))
        press("<Esc>")
        assert.equals(0, #floats())
        assert.equals(origin, vim.api.nvim_get_current_win())
        assert.equals(0, #calls.starts)
    end)

    it("submits the edited interval and omits the untouched prompt", function()
        assert.is_true(LoopForm.open({ session = {} }))
        select_line("^Interval:")
        calls.input_answer = "5m"
        press("<CR>")
        assert.equals(1, #calls.input)
        assert.equals("Loop: Interval", calls.input[1].title)
        assert.matches("Interval:%s*5m", body())
        assert.matches("every 5m", body())

        press("s")
        assert.equals(1, #calls.starts)
        local opts = calls.starts[1].opts
        assert.equals("5m", opts.interval)
        assert.is_nil(opts.prompt)
        assert.is_nil(opts.tz)
        assert.equals("fixed", opts.pace)
        assert.equals("reuse", opts.context)
        assert.equals(0, #floats())
    end)

    it("edits the prompt in multiline mode and passes the raw text", function()
        assert.is_true(LoopForm.open({ session = {} }))
        select_line("^Prompt:")
        calls.input_answer = "line one\nline two"
        press("<CR>")
        assert.equals(1, #calls.input)
        assert.is_true(calls.input[1].multiline)
        -- The row stays one line: newlines are sanitized on display.
        local text = body()
        assert.matches("Prompt:%s*line one line two", text)
        assert.is_nil(text:match("line one\n"))

        press("s")
        assert.equals("line one\nline two", calls.starts[1].opts.prompt)
    end)

    it("switches to cron: rows and pace follow the schedule", function()
        assert.is_true(LoopForm.open({ session = {} }))
        calls.select_answer = "cron — five-field cron expression"
        press("<CR>")
        assert.equals(1, #calls.select)
        assert.equals("Loop: Schedule", calls.select[1].title)
        assert.same({
            "interval — repeat every duration",
            "cron — five-field cron expression",
            "at — daily HH:MM",
        }, calls.select[1].options)

        local text = body()
        assert.matches("Cron:", text)
        assert.is_nil(text:match("Interval:"))
        assert.matches("Time zone:", text)
        assert.matches("Pace:%s*fixed", text)

        -- cron/at are never self-paced: the select only offers fixed.
        select_line("^Pace:")
        calls.select_answer = nil
        press("<CR>")
        assert.same({ "fixed — same delay every round" }, calls.select[#calls.select].options)

        select_line("^Context:")
        calls.select_answer = "fresh — clean child session per round"
        press("<CR>")
        assert.matches("Context:%s*fresh", body())

        select_line("^Cron:")
        calls.input_answer = "*/15 * * * *"
        press("<CR>")
        select_line("^Time zone:")
        calls.input_answer = "Asia/Shanghai"
        press("<CR>")
        assert.matches("cron %*/15 %* %* %* %*", body())

        press("s")
        local opts = calls.starts[1].opts
        assert.equals("*/15 * * * *", opts.cron)
        assert.equals("Asia/Shanghai", opts.tz)
        assert.is_nil(opts.interval)
        assert.equals("fixed", opts.pace)
        assert.equals("fresh", opts.context)
    end)

    it("switches to at and keeps the time zone", function()
        assert.is_true(LoopForm.open({ session = {} }))
        calls.select_answer = "at — daily HH:MM"
        press("<CR>")
        local text = body()
        assert.matches("At:", text)
        assert.is_nil(text:match("Cron:"))

        select_line("^At:")
        calls.input_answer = "09:30"
        press("<CR>")
        select_line("^Time zone:")
        calls.input_answer = "America/New_York"
        press("<CR>")
        press("s")
        local opts = calls.starts[1].opts
        assert.equals("09:30", opts.at)
        assert.equals("America/New_York", opts.tz)
        assert.is_nil(opts.cron)
        assert.is_nil(opts.interval)
    end)

    it("converts max, expires-in and until into the typed options", function()
        assert.is_true(LoopForm.open({ session = {} }))
        calls.input_answer = function(opts)
            if opts.title == "Loop: Max rounds" then
                return "5"
            elseif opts.title == "Loop: Expires in" then
                return "2d"
            elseif opts.title == "Loop: Until marker" then
                return "DONE"
            end
            return nil
        end
        select_line("^Max rounds:")
        press("<CR>")
        select_line("^Expires in:")
        press("<CR>")
        select_line("^Until marker:")
        press("<CR>")
        local text = body()
        assert.matches("Max rounds:%s*5", text)
        assert.matches("Expires in:%s*2d", text)
        assert.matches("Until marker:%s*DONE", text)

        press("s")
        local opts = calls.starts[1].opts
        assert.equals(5, opts.max_iterations)
        assert.equals("2d", opts.duration)
        assert.equals("DONE", opts.until_marker)
    end)

    it("hands a non-numeric max over as text for the engine to reject", function()
        assert.is_true(LoopForm.open({ session = {} }))
        select_line("^Max rounds:")
        calls.input_answer = "many"
        press("<CR>")
        press("s")
        assert.equals("many", calls.starts[1].opts.max_iterations)
    end)

    it("shows a validation error and refuses to start", function()
        stub_loop({
            validate_start_opts = function(opts)
                calls.validated[#calls.validated + 1] = opts
                return nil, "interval must be at least 1m"
            end,
        })
        assert.is_true(LoopForm.open({ session = {} }))
        assert.matches("Error: interval must be at least 1m", body())
        press("s")
        assert.equals(0, #calls.starts)
        assert.equals(1, #floats())

        -- A valid form becomes submit-able again.
        package.loaded["pi.loop"].validate_start_opts = function(opts)
            calls.validated[#calls.validated + 1] = opts
            return default_validate(opts)
        end
        select_line("^Interval:")
        calls.input_answer = "5m"
        press("<CR>")
        assert.is_nil(body():match("Error:"))
        press("s")
        assert.equals(1, #calls.starts)
        assert.equals(0, #floats())
    end)

    it("rejects an until marker containing whitespace", function()
        assert.is_true(LoopForm.open({ session = {} }))
        select_line("^Until marker:")
        calls.input_answer = "two words"
        press("<CR>")
        assert.matches("Error: until must be a single token without whitespace", body())
        press("s")
        assert.equals(0, #calls.starts)

        calls.input_answer = "DONE"
        select_line("^Until marker:")
        press("<CR>")
        assert.is_nil(body():match("Error:"))
        press("s")
        assert.equals("DONE", calls.starts[1].opts.until_marker)
    end)

    it("keeps the form open when start fails", function()
        stub_loop({
            start = function()
                return nil, "cron unavailable"
            end,
        })
        assert.is_true(LoopForm.open({ session = {} }))
        press("s")
        assert.equals(1, #floats())
        assert.matches("Error: cron unavailable", body())
    end)

    it("closes and reports the loop when start succeeds", function()
        local started = {}
        assert.is_true(LoopForm.open({
            session = {},
            on_started = function(loop)
                started[#started + 1] = loop
            end,
        }))
        press("s")
        assert.equals(1, #calls.starts)
        assert.equals(0, #floats())
        assert.equals(1, #started)
        assert.equals("loop1", started[1].id)
    end)

    it("starts from the action row with <CR>", function()
        assert.is_true(LoopForm.open({ session = {} }))
        press("j", 50)
        assert.equals(9, cursor_row())
        press("<CR>")
        assert.equals(1, #calls.starts)
        assert.equals(0, #floats())
    end)

    --- A `Dialog.input` stand-in that behaves like the real float: it takes
    --- focus, answers, and closes. That sequence is what rewrote the form
    --- window's "previous window" in the real editor (the form took focus back
    --- from the dialog, so the dialog's neighbour became the remembered one).
    ---@param value string
    local function nested_input(value)
        Dialog.input = function(opts, callback)
            calls.input[#calls.input + 1] = opts
            local buf = vim.api.nvim_create_buf(false, true)
            local win = vim.api.nvim_open_win(buf, true, {
                relative = "editor",
                row = 2,
                col = 2,
                width = 20,
                height = 1,
                style = "minimal",
                border = "rounded",
            })
            callback(value)
            pcall(vim.api.nvim_win_close, win, true)
            pcall(vim.api.nvim_buf_delete, buf, { force = true })
        end
    end

    --- Give the tab a second window and leave it as the form's remembered
    --- neighbour (visiting it while the form is current is the poisoning step).
    ---@param origin integer
    ---@param form_win integer
    ---@return integer other
    local function park_other_window(origin, form_win)
        vim.api.nvim_set_current_win(origin)
        vim.cmd("vsplit")
        local other = vim.api.nvim_get_current_win()
        vim.api.nvim_set_current_win(form_win)
        return other
    end

    it("returns focus to the origin window after a nested input dialog", function()
        local origin = vim.api.nvim_get_current_win()
        assert.is_true(LoopForm.open({ session = {} }))
        local form_win = vim.api.nvim_get_current_win()
        local other = park_other_window(origin, form_win)
        assert.is_true(vim.api.nvim_win_is_valid(origin))

        press("j") -- Interval
        nested_input("5m")
        press("<CR>")
        assert.matches("Interval:%s*5m", body())
        assert.equals(form_win, vim.api.nvim_get_current_win())

        press("q")
        assert.equals(0, #floats())
        assert.is_true(vim.api.nvim_win_is_valid(other))
        -- Not `other`: nvim's own restore would pick the form's remembered
        -- neighbour, which the nested dialog left pointing at the split.
        assert.equals(origin, vim.api.nvim_get_current_win())
        vim.api.nvim_win_close(other, true)
    end)

    it("returns focus to the origin after an invalid form was cancelled", function()
        local origin = vim.api.nvim_get_current_win()
        assert.is_true(LoopForm.open({ session = {} }))
        local form_win = vim.api.nvim_get_current_win()
        local other = park_other_window(origin, form_win)

        select_line("^Until marker:")
        nested_input("two words")
        press("<CR>")
        assert.matches("Error: until must be a single token", body())
        assert.equals(form_win, vim.api.nvim_get_current_win())

        press("<Esc>")
        assert.equals(0, #floats())
        assert.equals(origin, vim.api.nvim_get_current_win())
        vim.api.nvim_win_close(other, true)
    end)

    it("returns focus to the origin after a commit", function()
        local origin = vim.api.nvim_get_current_win()
        local started = {}
        assert.is_true(LoopForm.open({
            session = {},
            on_started = function(loop)
                -- `on_started` runs after the focus hand-back, so the caller
                -- sees the editor back on the origin window.
                started[#started + 1] = { loop = loop, win = vim.api.nvim_get_current_win() }
            end,
        }))
        local form_win = vim.api.nvim_get_current_win()
        local other = park_other_window(origin, form_win)

        press("s")
        assert.equals(0, #floats())
        assert.equals(1, #started)
        assert.equals("loop1", started[1].loop.id)
        assert.equals(origin, started[1].win)
        assert.equals(origin, vim.api.nvim_get_current_win())
        vim.api.nvim_win_close(other, true)
    end)

    it("does not throw when the origin window is gone", function()
        local origin = vim.api.nvim_get_current_win()
        assert.is_true(LoopForm.open({ session = {} }))
        local form_win = vim.api.nvim_get_current_win()
        local other = park_other_window(origin, form_win)
        vim.api.nvim_set_current_win(form_win)
        vim.api.nvim_win_close(origin, true)
        assert.is_false(vim.api.nvim_win_is_valid(origin))

        press("q")
        vim.wait(50)
        assert.equals(0, #floats())
        assert.is_true(vim.api.nvim_win_is_valid(other))
        assert.is_true(vim.api.nvim_win_is_valid(vim.api.nvim_get_current_win()))
    end)

    it("refuses insert mode so a late startinsert cannot break the keys", function()
        assert.is_true(LoopForm.open({ session = {} }))
        vim.cmd("startinsert")
        vim.wait(100)
        assert.equals("n", vim.fn.mode())
        press("j")
        assert.equals(2, cursor_row())
    end)

    it("_reset closes the form and clears its state", function()
        assert.is_true(LoopForm.open({ session = {} }))
        LoopForm._reset()
        assert.equals(0, #floats())
        assert.is_true(LoopForm.open({ session = {} }))
        assert.equals(1, #floats())
    end)

    it("registers the form highlight groups", function()
        Highlights.setup()
        for _, name in ipairs({
            "PiLoopFormTitle",
            "PiLoopFormLabel",
            "PiLoopFormValue",
            "PiLoopFormHint",
            "PiLoopFormSelected",
            "PiLoopFormError",
            "PiLoopFormSummary",
        }) do
            assert.equals(1, vim.fn.hlexists(name), name)
        end
        assert.equals(
            "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiLoopFormTitle",
            Highlights.LOOP_FORM_WINHIGHLIGHT
        )
    end)

    it("keeps the float width and column fixed while the selection moves", function()
        assert.is_true(LoopForm.open({ session = {} }))
        local win = vim.api.nvim_get_current_win()
        local cfg = vim.api.nvim_win_get_config(win)
        local width, col = cfg.width, cfg.col
        local moves = vim.api.nvim_buf_line_count(0) - 1
        for _ = 1, moves do
            press("j")
            local next_cfg = vim.api.nvim_win_get_config(win)
            assert.equals(width, next_cfg.width)
            assert.equals(col, next_cfg.col)
            assert.equals(width, vim.api.nvim_win_get_width(0))
        end
        for _ = 1, moves do
            press("k")
            local next_cfg = vim.api.nvim_win_get_config(win)
            assert.equals(width, next_cfg.width)
            assert.equals(col, next_cfg.col)
            assert.equals(width, vim.api.nvim_win_get_width(0))
        end
    end)

    it("shows every hint in full at the default width", function()
        assert.is_true(LoopForm.open({ session = {} }))
        assert.is_nil(body():find("…", 1, true))
        local moves = vim.api.nvim_buf_line_count(0) - 1
        for _ = 1, moves do
            press("j")
            assert.is_nil(body():find("…", 1, true))
        end
        for _ = 1, moves do
            press("k")
            assert.is_nil(body():find("…", 1, true))
        end
    end)

    it("clamps the width to dialog.max_width and keeps every row inside it", function()
        Config.setup({ dialog = { max_width = 0.3 } })
        local cap = math.max(20, math.floor(vim.o.columns * 0.3))
        assert.is_true(LoopForm.open({ session = {} }))
        local win = vim.api.nvim_get_current_win()
        local cfg = vim.api.nvim_win_get_config(win)
        assert.equals(cap, cfg.width)
        for _, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
            assert.is_true(vim.fn.strdisplaywidth(line) <= cap, line)
        end
        local width, col = cfg.width, cfg.col
        for _ = 1, vim.api.nvim_buf_line_count(0) - 1 do
            press("j")
            local next_cfg = vim.api.nvim_win_get_config(win)
            assert.equals(width, next_cfg.width)
            assert.equals(col, next_cfg.col)
        end
    end)

    it("grows once for an error that needs more room and never shrinks back", function()
        assert.is_true(LoopForm.open({ session = {} }))
        local win = vim.api.nvim_get_current_win()
        local w0 = vim.api.nvim_win_get_config(win).width

        stub_loop({
            validate_start_opts = function(opts)
                calls.validated[#calls.validated + 1] = opts
                return nil, string.rep("long error detail ", 6)
            end,
        })
        press("j")
        local grown = vim.api.nvim_win_get_config(win).width
        assert.equals(math.max(20, math.floor(vim.o.columns * 0.8)), grown)
        assert.is_true(grown >= w0)

        stub_loop()
        press("j")
        assert.equals(grown, vim.api.nvim_win_get_config(win).width)

        press("q")
        assert.equals(0, #floats())
        assert.is_true(LoopForm.open({ session = {} }))
        assert.equals(w0, vim.api.nvim_win_get_config(vim.api.nvim_get_current_win()).width)
    end)

    it("re-measures the width on VimResized", function()
        assert.is_true(LoopForm.open({ session = {} }))
        local win = vim.api.nvim_get_current_win()
        local w0 = vim.api.nvim_win_get_config(win).width
        Config.setup({ dialog = { max_width = 0.4 } })
        vim.cmd("doautocmd VimResized")
        local expected = math.max(20, math.floor(vim.o.columns * 0.4))
        local cfg = vim.api.nvim_win_get_config(win)
        assert.equals(expected, cfg.width)
        assert.equals(math.max(0, math.floor((vim.o.columns - expected) / 2)), cfg.col)
        assert.is_true(w0 > 0)
        press("j")
        local after = vim.api.nvim_win_get_config(win)
        assert.equals(expected, after.width)
        assert.equals(cfg.col, after.col)
    end)
end)
