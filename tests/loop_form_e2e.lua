-- Headless e2e for the Loop Builder form (lua/pi/ui/loop_form.lua), driven
-- through the REAL plugin: the real Chat `/loop` interception, the real
-- `:PiLoop form` command, the real `pi.loop.validate_start_opts` / `pi.loop.start`
-- engine and the real `/loop stop <id>` grammar. Only two seams are stubbed:
--
--   * `pi.ui.dialog` select/input — the form's sub-dialogs, i.e. the "keys" a
--     human presses to answer one field (their own specs cover the widgets);
--   * `chat._agent.send` — otherwise the first round would call a model and
--     write a real transcript.
--
-- Every option the form collects is still validated and started by the real
-- `pi.loop` module, so this file covers the form -> validate -> start -> send ->
-- stop path end to end, plus the rejection path (no loop, error on the form,
-- `q` leaves no trace) and the insert-mode open/cancel contract.
--
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/loop_form_e2e.lua
-- Isolated (G17/G18) before `require("pi")`; the real sessions dir is counted
-- before/after and the temp agent dir must contain no *.jsonl (stubbed send).

local real_sessions_dir = vim.fn.expand("~/.pi/agent/sessions")
--- @param dir string
--- @return integer
local function count_jsonl(dir)
    return #vim.fn.globpath(dir, "**/*.jsonl", false, true)
end

local real_sessions_before = count_jsonl(real_sessions_dir)
local agent_dir = vim.fn.tempname()
local project_dir = vim.fn.tempname()
vim.fn.mkdir(project_dir, "p")

vim.env.PI_CODING_AGENT_DIR = agent_dir
vim.env.PI_OFFLINE = "1"
vim.env.PI_NVIM_BG_TASKS_FILE = nil
require("pi.prompt_history")._set_base_dir(vim.fn.tempname())
require("pi.draft")._set_path(vim.fn.tempname() .. "/draft.txt")
local loop_store_dir = vim.fn.tempname()
require("pi.loop_store")._set_base_dir(loop_store_dir)

local failures = {}

---@param name string
---@param ok boolean
---@param detail? string
local function check(name, ok, detail)
    print(string.format("[%s] %s%s", ok and "PASS" or "FAIL", name, detail and (" — " .. detail) or ""))
    if not ok then
        failures[#failures + 1] = name
    end
end

---@param label string
---@param detail string
local function note(label, detail)
    print(string.format("[NOTE] %s — %s", label, detail))
end

---@param ft string
---@return integer?
local function find_buf(ft)
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
        if vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == ft then
            return b
        end
    end
end

---@param ft string
---@return integer?, integer?
local function find_win_buf(ft)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(win) then
            local b = vim.api.nvim_win_get_buf(win)
            if vim.bo[b].filetype == ft then
                return win, b
            end
        end
    end
end

---@param buf integer
---@return string
local function buffer_text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

---@param pred fun(): boolean
---@param ms? integer
---@return boolean
local function wait_until(pred, ms)
    return vim.wait(ms or 10000, pred, 20)
end

---@return integer?
local function form_win()
    local win = find_win_buf("pi-loop-form")
    return win
end

---@return boolean
local function form_open()
    return form_win() ~= nil
end

---@return string
local function form_text()
    local _, buf = find_win_buf("pi-loop-form")
    if buf == nil then
        return ""
    end
    return buffer_text(buf)
end

--- Does the form buffer hold a line matching `pattern` (anchors are per line)?
---@param pattern string
---@return boolean
local function has_line(pattern)
    for line in form_text():gmatch("[^\n]+") do
        if line:match(pattern) then
            return true
        end
    end
    return false
end

--- The first form line matching `pattern`, for readable check details.
---@param pattern string
---@return string
local function form_line(pattern)
    for line in form_text():gmatch("[^\n]+") do
        if line:match(pattern) then
            return line
        end
    end
    return "(no form line matches " .. pattern .. ")"
end

---@param lhs string
---@param count? integer
local function press(lhs, count)
    for _ = 1, count or 1 do
        vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "x", false)
        vim.wait(10)
    end
end

--- Move the form's selection onto the row whose label matches `pattern`, using
--- the real `j`/`k` buffer-local maps (the form is the thing under test).
---@param pattern string
---@return boolean
local function goto_row(pattern)
    if not form_open() then
        return false
    end
    vim.api.nvim_set_current_win(form_win())
    vim.wait(10)
    local target
    for index, line in ipairs(vim.api.nvim_buf_get_lines(0, 0, -1, false)) do
        if line:match(pattern) then
            target = index
            break
        end
    end
    if target == nil then
        return false
    end
    local current = vim.api.nvim_win_get_cursor(0)[1]
    for _ = 1, math.abs(target - current) do
        press(target > current and "j" or "k")
    end
    return vim.api.nvim_win_get_cursor(0)[1] == target
end

--- Fill one field through the real form keymap: select the row, open the field
--- dialog with `<CR>` (answered by the stubbed dialog), and let the form apply it.
---@param label string Field label, e.g. "Interval"
---@return boolean
local function fill_field(label)
    local pattern = "^" .. label:gsub("%-", "%%-") .. ":"
    if not goto_row(pattern) then
        return false
    end
    press("<CR>")
    return true
end

--- Close every remaining pi-loop-form window (scenario isolation).
---@return nil
local function reset_form()
    pcall(function()
        require("pi.ui.loop_form")._reset()
    end)
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(win) then
            local b = vim.api.nvim_win_get_buf(win)
            if vim.bo[b].filetype == "pi-loop-form" then
                pcall(vim.api.nvim_win_close, win, true)
            end
        end
    end
    vim.cmd("stopinsert")
end

---@param year integer
---@param month integer
---@param day integer
---@param hour integer
---@param min integer
---@param sec? integer
---@return integer
local function utc_epoch(year, month, day, hour, min, sec)
    local y = year
    if month <= 2 then
        y = y - 1
    end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = month > 2 and month - 3 or month + 9
    local doy = math.floor((153 * mp + 2) / 5) + day - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return days * 86400 + hour * 3600 + (min or 0) * 60 + (sec or 0)
end

---@param offset integer
---@return table
local function make_fixed_tz(offset)
    return {
        zone = offset == 0 and "UTC" or "fixed",
        offset_at = function()
            return offset
        end,
        epoch_to_local = function(epoch_sec)
            local dt = os.date("!*t", math.floor(epoch_sec) + offset)
            return {
                year = dt.year,
                month = dt.month,
                day = dt.day,
                hour = dt.hour,
                min = dt.min,
                sec = dt.sec,
            }
        end,
        local_to_epochs = function(year, month, day, hour, min, sec)
            return { utc_epoch(year, month, day, hour, min, sec or 0) - offset }
        end,
    }
end

local ok_body, err = pcall(function()
    require("pi").show({ layout = "side", cwd = project_dir })
    wait_until(function()
        return find_buf("pi-chat-prompt") ~= nil and find_buf("pi-chat-history") ~= nil
    end)

    local session = require("pi.sessions.manager").get()
    check("session created", session ~= nil)
    if not session or not session.chat then
        return
    end
    local chat = session.chat
    local manager = require("pi.sessions.manager")
    local Loop = require("pi.loop")
    local LoopForm = require("pi.ui.loop_form")
    local Dialog = require("pi.ui.dialog")
    local real_select, real_input = Dialog.select, Dialog.input

    local sent, callbacks = {}, {}
    chat._agent.send = function(cmd, cb)
        sent[#sent + 1] = cmd
        callbacks[#callbacks + 1] = cb
        return true
    end

    -- Deterministic clock: an interval loop's first round is due immediately,
    -- the next one 5 minutes later, so nothing fires on its own mid-test.
    local clock = 5000000
    local wall = utc_epoch(2026, 1, 1, 0, 0, 0) * 1000
    Loop._reset()
    -- Loop._reset clears the store test override too.
    require("pi.loop_store")._set_base_dir(loop_store_dir)
    Loop._set_clock(function()
        return clock
    end)
    Loop._set_wall_clock(function()
        return wall
    end)
    Loop._set_random(function()
        return 0
    end)
    local utc_provider = make_fixed_tz(0)
    Loop._set_tz_provider(function(zone)
        if zone == nil or zone == "local" or zone == "UTC" then
            return utc_provider
        end
        return nil, "unknown zone " .. tostring(zone)
    end)

    -- The form's sub-dialogs, answered from a script: the next select answer and
    -- a per-title input answer (an unmapped field keeps its current value, which
    -- is what the dialog's default prefill does for a bare `<CR>`).
    local select_calls, input_calls = {}, {}
    local select_answer
    local input_answers = {}
    Dialog.select = function(opts, callback)
        select_calls[#select_calls + 1] = opts
        callback(select_answer)
    end
    Dialog.input = function(opts, callback)
        input_calls[#input_calls + 1] = opts
        local value = input_answers[opts.title]
        if value == nil then
            value = opts.default
        end
        callback(value)
    end

    ---@param session_any any
    ---@param loop any
    local function finish_round(session_any, loop)
        local index = #callbacks
        if index == 0 then
            return
        end
        callbacks[index]({ success = true, data = { disposition = "started" } })
        vim.wait(50)
        manager.handle_event(session_any, { type = "agent_settled", aborted = false })
        wait_until(function()
            local s = Loop.status(session_any, loop.id)
            return s ~= nil and s.state == "waiting"
        end)
    end

    local pbuf = chat._prompt:buf()

    -- ---------------------------------------------------------------------
    -- 1. Bare `/loop` in the real Chat: opens the form, sends nothing, and `q`
    --    cancels it without leaving anything behind.
    -- ---------------------------------------------------------------------
    reset_form()
    local sent_before = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop" })
    chat:_send_message(nil)
    check("bare /loop clears the prompt", chat._prompt:text() == "", "got=" .. tostring(chat._prompt:text()))
    check(
        "bare /loop opens the pi-loop-form float",
        wait_until(function()
            local win = form_win()
            return win ~= nil and vim.api.nvim_win_get_config(win).relative ~= ""
        end)
    )
    check("bare /loop submits no prompt", #sent == sent_before, "got=" .. (#sent - sent_before) .. " want=0")
    check("bare /loop creates no loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))
    check("the form shows the default schedule", has_line("^Schedule:"), form_line("^Schedule:"))
    if form_open() then
        press("q")
        check(
            "q cancels the form",
            wait_until(function()
                return not form_open()
            end)
        )
    end
    check("cancel leaves no pi-loop-form buffer", find_buf("pi-loop-form") == nil)
    check("cancel leaves no loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))

    -- ---------------------------------------------------------------------
    -- 2. `:PiLoop form` (real commands.setup) opens the same form.
    -- ---------------------------------------------------------------------
    reset_form()
    require("pi.commands").setup()
    local origin = vim.api.nvim_get_current_win()
    vim.cmd("PiLoop form")
    check(":PiLoop form opens the pi-loop-form float", form_open())
    local form_win_id = form_win()
    if form_win_id then
        check(
            "the form is a float window",
            vim.api.nvim_win_get_config(form_win_id).relative ~= "",
            "relative=" .. tostring(vim.api.nvim_win_get_config(form_win_id).relative)
        )
        check(
            "the form buffer is the current buffer",
            vim.api.nvim_get_current_buf() == vim.api.nvim_win_get_buf(form_win_id)
        )
    end
    press("q")
    check(
        ":PiLoop form cancels with q",
        wait_until(function()
            return not form_open()
        end)
    )
    check("q returns focus to the previous window", vim.api.nvim_get_current_win() == origin)

    -- ---------------------------------------------------------------------
    -- 3. Fill an interval loop through the form and start it: the real
    --    validate/start path, the first round sent through the stubbed agent,
    --    then the real `/loop stop <id>` grammar.
    -- ---------------------------------------------------------------------
    reset_form()
    local sent_before_interval = #sent
    require("pi.commands").setup()
    vim.cmd("PiLoop form")
    check("form reopened for the interval loop", form_open())

    select_answer = "interval"
    input_answers = {
        ["Loop: Interval"] = "5m",
        ["Loop: Max rounds"] = "2",
        ["Loop: Prompt"] = "form e2e run",
    }
    check("selected the Interval row", fill_field("Interval"))
    check(
        "the interval answer reached the dialog",
        input_calls[#input_calls] and input_calls[#input_calls].title == "Loop: Interval"
    )
    check("the form shows the edited interval", form_text():find("every 5m", 1, true) ~= nil, form_line("^every 5m"))
    check("selected the Max rounds row", fill_field("Max rounds"))
    check("the form shows max 2", form_text():find("max 2", 1, true) ~= nil, form_line("^max 2"))
    check("selected the Prompt row", fill_field("Prompt"))
    check(
        "the form shows the literal prompt summary",
        form_text():find("prompt custom", 1, true) ~= nil,
        form_line("prompt custom")
    )

    if form_open() then
        press("s")
    end
    check(
        "s closes the form after a successful start",
        wait_until(function()
            return not form_open()
        end)
    )
    check(
        "the first round reached the agent",
        wait_until(function()
            return #sent == sent_before_interval + 1
        end),
        "got=" .. (#sent - sent_before_interval) .. " want=1"
    )
    local interval_loops = Loop.list(session)
    check("the form registered exactly one loop", #interval_loops == 1, "got=" .. #interval_loops)
    local interval_loop = interval_loops[1]
    if interval_loop then
        check(
            "loop snapshot: interval_ms=300000",
            interval_loop.interval_ms == 300000,
            "got=" .. tostring(interval_loop.interval_ms)
        )
        check(
            "loop snapshot: prompt/prompt_source=literal",
            interval_loop.prompt == "form e2e run" and interval_loop.prompt_source == "literal",
            "prompt=" .. tostring(interval_loop.prompt) .. " source=" .. tostring(interval_loop.prompt_source)
        )
        check(
            "loop snapshot: max_iterations=2",
            interval_loop.max_iterations == 2,
            "got=" .. tostring(interval_loop.max_iterations)
        )
        check(
            "loop snapshot: pace fixed / context reuse",
            interval_loop.pace == "fixed" and interval_loop.context == "reuse"
        )
    end
    if #sent >= sent_before_interval + 1 then
        check(
            "the first round sent the form prompt",
            sent[sent_before_interval + 1].type == "prompt" and sent[sent_before_interval + 1].message == "form e2e run",
            "got=" .. tostring(sent[sent_before_interval + 1].message)
        )
    end
    if interval_loop then
        finish_round(session, interval_loop)
        check(
            "the loop settled back to waiting",
            Loop.status(session, interval_loop.id) ~= nil and Loop.status(session, interval_loop.id).state == "waiting",
            "state="
                .. tostring(Loop.status(session, interval_loop.id) and Loop.status(session, interval_loop.id).state)
        )
        vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. interval_loop.id })
        chat:_send_message(nil)
        check(
            "/loop stop removes the form-started loop",
            wait_until(function()
                return #Loop.list(session) == 0
            end),
            "got=" .. #Loop.list(session) .. " want=0"
        )
    end

    -- ---------------------------------------------------------------------
    -- 4. Rejection: cron with an empty expression. `s` must not create a loop,
    --    the form stays open with the backend's error, and `q` is a no-op cancel.
    -- ---------------------------------------------------------------------
    reset_form()
    local sent_before_reject = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop" })
    chat:_send_message(nil)
    check("form reopened for the cron rejection", wait_until(form_open))
    select_answer = "cron"
    check("selected the Schedule row", fill_field("Schedule"))
    check("the schedule switch shows the Cron row", has_line("^Cron:"), form_line("^Cron:"))
    if form_open() then
        press("s")
    end
    check("an invalid cron does not create a loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))
    check(
        "an invalid cron sends nothing",
        #sent == sent_before_reject,
        "got=" .. (#sent - sent_before_reject) .. " want=0"
    )
    check("the form stays open after the rejected start", form_open())
    check(
        "the form shows the backend error",
        form_text():find("Error: cron must be a non-empty string", 1, true) ~= nil,
        form_line("^Error:")
    )
    if form_open() then
        press("q")
    end
    check(
        "q cancels after a rejected start",
        wait_until(function()
            return not form_open()
        end)
    )
    check("the cancelled rejection left no loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))
    check("the cancelled rejection sent nothing", #sent == sent_before_reject, "got=" .. (#sent - sent_before_reject))
    check("the cancelled rejection left no form buffer", find_buf("pi-loop-form") == nil)

    -- ---------------------------------------------------------------------
    -- 5. Rejection: an unparsable interval, then `q` — same no-side-effect
    --    contract on the interval branch.
    -- ---------------------------------------------------------------------
    reset_form()
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop" })
    chat:_send_message(nil)
    check("form reopened for the interval rejection", wait_until(form_open))
    select_answer = "interval"
    input_answers = { ["Loop: Interval"] = "soon" }
    check("selected the Interval row for the bad value", fill_field("Interval"))
    if form_open() then
        press("s")
    end
    check("an invalid interval does not create a loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))
    check("the form stays open after the invalid interval", form_open())
    check(
        "the form shows the interval error",
        form_text():find("Error: invalid interval", 1, true) ~= nil,
        form_line("^Error:")
    )
    if form_open() then
        press("q")
    end
    check(
        "q cancels after the invalid interval",
        wait_until(function()
            return not form_open()
        end)
    )
    check("the interval rejection left no loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))

    -- ---------------------------------------------------------------------
    -- 6. Fix the rejection: cron + tz are normalized by the real engine and the
    --    loop starts (cron waits for its first occurrence, so nothing is sent).
    -- ---------------------------------------------------------------------
    reset_form()
    local sent_before_cron = #sent
    vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop" })
    chat:_send_message(nil)
    check("form reopened for the cron fix", wait_until(form_open))
    select_answer = "cron"
    input_answers = {
        ["Loop: Cron"] = "* * * * *",
        ["Loop: Time zone"] = "UTC",
        ["Loop: Prompt"] = "cron form e2e",
    }
    check("selected the Schedule row for the cron fix", fill_field("Schedule"))
    check("the cron form shows the Cron row", has_line("^Cron:"), form_line("^Cron:"))
    check("selected the Cron row", fill_field("Cron"))
    check("selected the Time zone row", fill_field("Time zone"))
    check(
        "the form shows the tz on the Time zone row",
        form_text():find("Time zone:%s+UTC") ~= nil,
        form_line("^Time zone:")
    )
    check("selected the Prompt row for the cron loop", fill_field("Prompt"))
    if form_open() then
        press("s")
    end
    check(
        "s closes the cron form after the fixed start",
        wait_until(function()
            return not form_open()
        end)
    )
    local cron_loops = Loop.list(session)
    check("the fixed cron start registered one loop", #cron_loops == 1, "got=" .. #cron_loops)
    local cron_loop = cron_loops[1]
    if cron_loop then
        check("cron loop is normalized by the engine", cron_loop.cron ~= nil, "cron=" .. tostring(cron_loop.cron))
        check("cron loop keeps tz=UTC", cron_loop.tz == "UTC", "tz=" .. tostring(cron_loop.tz))
        check(
            "cron loop has a next wall occurrence",
            type(cron_loop.next_wall_ms) == "number",
            "next_wall_ms=" .. tostring(cron_loop.next_wall_ms)
        )
        check(
            "cron loop carries the literal prompt",
            cron_loop.prompt == "cron form e2e" and cron_loop.prompt_source == "literal",
            "prompt=" .. tostring(cron_loop.prompt)
        )
        check(
            "cron loop waits for its first occurrence (nothing sent yet)",
            #sent == sent_before_cron,
            "got=" .. (#sent - sent_before_cron) .. " want=0"
        )
        vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop stop " .. cron_loop.id })
        chat:_send_message(nil)
        check(
            "/loop stop removes the cron loop",
            wait_until(function()
                return #Loop.list(session) == 0
            end),
            "got=" .. #Loop.list(session) .. " want=0"
        )
    end

    -- ---------------------------------------------------------------------
    -- 7. Opened from an insert-mode Chat, the form still owns the keyboard, and
    --    cancelling it restores the editor without residue or errors.
    -- ---------------------------------------------------------------------
    reset_form()
    local prompt_win
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(win) then
            local b = vim.api.nvim_win_get_buf(win)
            if vim.bo[b].filetype == "pi-chat-prompt" then
                prompt_win = win
            end
        end
    end
    check("chat prompt window found", prompt_win ~= nil)
    if prompt_win then
        require("pi.commands").setup()
        vim.api.nvim_set_current_win(prompt_win)
        vim.cmd("startinsert")
        vim.wait(80)
        local insert_ok = vim.api.nvim_get_mode().mode:match("^i") ~= nil
        if insert_ok then
            check("the chat prompt accepted insert mode", true)
        else
            note("chat prompt insert mode", "headless kept the editor in normal mode; continuing")
        end
        local errmsg_before = vim.v.errmsg
        vim.api.nvim_buf_set_lines(pbuf, 0, -1, false, { "/loop" })
        chat:_send_message(nil)
        check("the form opened from the insert-mode prompt", wait_until(form_open))
        check("opening the form raised no error", vim.v.errmsg == errmsg_before, vim.v.errmsg)
        check(
            "the form took the keyboard out of insert mode",
            vim.api.nvim_get_mode().mode:match("^i") == nil,
            "mode=" .. vim.api.nvim_get_mode().mode
        )
        if form_open() then
            press("q")
        end
        check(
            "q closes the form opened from insert mode",
            wait_until(function()
                return not form_open()
            end)
        )
        vim.wait(200)
        check("no pi-loop-form buffer survives the cancel", find_buf("pi-loop-form") == nil)
        check("cancelling raised no error", vim.v.errmsg == errmsg_before, vim.v.errmsg)
        check(
            "focus returned to the chat prompt window",
            vim.api.nvim_get_current_win() == prompt_win,
            "current=" .. tostring(vim.api.nvim_get_current_win())
        )
        check("cancelling created no loop", #Loop.list(session) == 0, "got=" .. #Loop.list(session))
        check(
            "the prompt is still empty after the cancel",
            chat._prompt:text() == "",
            "got=" .. tostring(chat._prompt:text())
        )
        check("the prompt buffer is still modifiable", vim.bo[pbuf].modifiable == true)
        vim.cmd("stopinsert")
    end

    Dialog.select = real_select
    Dialog.input = real_input
end)

if not ok_body then
    check("e2e body completed without error", false, tostring(err))
end

-- Cleanup: close every form/float, stop every loop, drop the temp dirs.
pcall(function()
    require("pi.ui.loop_form")._reset()
end)
pcall(function()
    local session = require("pi.sessions.manager").get()
    local loop = require("pi.loop")
    if session then
        for _, item in ipairs(loop.list(session)) do
            pcall(loop.stop, session, item.id)
        end
    end
end)
check(
    "cleanup stopped every loop",
    (function()
        local session = require("pi.sessions.manager").get()
        if session == nil then
            return true
        end
        return #require("pi.loop").list(session) == 0
    end)(),
    "left="
        .. (function()
            local session = require("pi.sessions.manager").get()
            return session and tostring(#require("pi.loop").list(session)) or "no-session"
        end)()
)
for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative ~= "" then
        pcall(vim.api.nvim_win_close, win, true)
    end
end
pcall(function()
    require("pi").stop()
end)
pcall(function()
    require("pi.ui.loops")._reset()
end)
pcall(function()
    require("pi.loop")._reset()
end)
pcall(vim.fn.delete, loop_store_dir, "rf")
pcall(vim.fn.delete, project_dir, "rf")

-- G18: stubbed send => no transcript.
local real_sessions_after = count_jsonl(real_sessions_dir)
check(
    "G18: real sessions dir jsonl count unchanged",
    real_sessions_after == real_sessions_before,
    ("got=%d want=%d delta=%+d dir=%s"):format(
        real_sessions_after,
        real_sessions_before,
        real_sessions_after - real_sessions_before,
        real_sessions_dir
    )
)
local temp_jsonl = vim.fn.globpath(agent_dir, "**/*.jsonl", false, true)
check(
    "G18: temp agent dir has no session transcript",
    #temp_jsonl == 0,
    ("got=%d want=0 dir=%s"):format(#temp_jsonl, agent_dir)
)

if #failures > 0 then
    print("LOOP FORM E2E: " .. #failures .. " failed — " .. table.concat(failures, ", "))
    vim.cmd("cq 1")
else
    print("loop form e2e: OK")
    vim.cmd("cq 0")
end
