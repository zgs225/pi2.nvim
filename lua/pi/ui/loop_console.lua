--- Loop Console — the loop task center.
---
--- A grouped task list (running / waiting-or-paused / closed) and the selected
--- task's detail: phase, iteration, close reason, elapsed/next-due, context,
--- schedule, full prompt and the round log with the selected round's summary,
--- error and usage. Wide layouts (>= 120 columns) show both columns side by
--- side in one floating buffer; narrow layouts drill down (`<CR>` opens the
--- detail, `q`/`<Esc>`/`<BS>` returns to the list).
---
--- Every line is derived from the shared `pi.loop.views(session)` projection
--- (`pi.LoopView`): one call per render, no per-loop `Loop.rounds` calls, and
--- no raw event text replay (the activity audit prints a human-readable event
--- kind plus round/clock only). Read-only except the explicit loop controls
--- (pause/resume, run now, stop with confirmation, new-loop form); a round
--- opens the read-only subsession viewer and nothing here ever spawns or
--- revives a session. Loaded lazily by `:PiLoop console` and the Loops panel.

local M = {}

local uv = vim.uv or vim.loop
local ns = vim.api.nvim_create_namespace("pi-loop-console")
local augroup = vim.api.nvim_create_augroup("PiLoopConsole", { clear = true })

--- Narrow layouts drill down; at or above this window width the list and the
--- detail share the buffer side by side.
local WIDE_MIN = 120

local MAX_ROUNDS = 12
local MAX_PROMPT_LINES = 6
local MAX_ROUNDS_LIST = 10
local MAX_EVENTS = 3

---@class pi.LoopConsoleTarget
---@field view? pi.LoopView
---@field round? pi.LoopViewRound

---@class pi.ConsoleLine
---@field text string
---@field chunks [integer, integer, string][]
---@field target? pi.LoopConsoleTarget

---@class pi.LoopConsoleRender
---@field lines string[]
---@field chunks table<integer, [integer, integer, string][]>
---@field targets table<integer, pi.LoopConsoleTarget>
---@field left_targets table<integer, pi.LoopConsoleTarget> Task rows of the left column (wide layouts only)
---@field splits table<integer, integer> Byte offset where the right column starts (wide layouts only)
---@field selection_ends table<integer, integer> End byte offset of the selected task row in the left column
---@field left_tasks table<integer, pi.LoopView>
---@field left_sections table<integer, boolean>
---@field rows { first: integer, last: integer, view: pi.LoopView }[]
---@field wide boolean The last render used the two-column layout (`mode` then stays "list")

---@type integer?
local win = nil
---@type integer?
local buf = nil
---@type pi.Session?
local session = nil
---@type fun()?
local unsubscribe = nil
---@type boolean
local refresh_scheduled = false
---@type integer
local generation = 0
---@type table<integer, pi.LoopConsoleTarget>
local line_targets = {}
---@type table<integer, pi.LoopConsoleTarget> left-column task targets (wide layouts)
local line_left_targets = {}
---@type table<integer, integer> byte offset where the right column starts (wide layouts)
local line_splits = {}
--- Whether the last render used the wide two-column layout. In that layout the
--- detail shares the buffer with the list, so `mode` stays "list" (`q` closes
--- the console instead of returning to a list that is already on screen).
---@type boolean
local render_wide = false
--- Next preserving render puts the cursor on the selected loop's first round row
--- instead of its task row (`<CR>` on a task navigates into the detail).
---@type boolean
local pending_round_focus = false
---@type table<integer, pi.LoopView>
local line_left_tasks = {}
---@type table<integer, boolean>
local line_left_sections = {}
---@type integer?
local last_cursor_lnum = nil
---@type string?
local selected_loop_id = nil
---@type integer?
local selected_round_iteration = nil
---@type "list"|"detail"
local mode = "list"
---@type integer?
local help_win = nil
---@type integer?
local help_buf = nil
---@type boolean
local syncing = false
--- 1s tick timer for running/waiting rows; armed by `ensure_tick_timer`
--- (forward-declared: `render_now` re-evaluates it after every render).
---@type fun()?
local ensure_tick_timer = nil
---@type fun()?
local stop_tick_timer = nil
---@type integer?
local resize_autocmd = nil
---@type uv.uv_timer_t?
local tick_timer = nil
---@type integer
local tick_count = 0
--- Whether the last `build_render` saw a running/waiting view (the only
--- state that needs the 1s tick; reused from the render projection itself).
---@type boolean
local render_needs_tick = false

local SHORT_HINT = "? help · q close"

--- Braille spinner frames for running rounds (same set as the loops/tasks
--- panels); indexed by `tick_count`, advanced only by the 1s tick timer.
local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

local HELP_LINES = {
    "q, <Esc>   close (or return from the detail on narrow layouts)",
    "<CR>       list: select the task and jump to its rounds · round row: open it (read-only)",
    "o          open the selected round (read-only)",
    "R          refresh",
    "p          pause / resume the selected loop",
    "e          run the selected loop once now",
    "x          stop the selected loop (confirms; the current round continues)",
    "n          new loop (Loop Builder form)",
    "?          toggle this help",
}

---@param level "info"|"warn"|"error"
---@param msg string
local function notify(level, msg)
    local ok, Notify = pcall(require, "pi.notify")
    if ok and type(Notify) == "table" and type(Notify[level]) == "function" then
        if pcall(Notify[level], msg) then
            return
        end
    end
    local levels = { info = vim.log.levels.INFO, warn = vim.log.levels.WARN, error = vim.log.levels.ERROR }
    pcall(vim.notify, msg, levels[level] or vim.log.levels.INFO)
end

---@return table?
local function loop_api()
    local ok, Loop = pcall(require, "pi.loop")
    if ok and type(Loop) == "table" then
        return Loop
    end
    return nil
end

---@return table
local function presenter()
    local ok, P = pcall(require, "pi.loop_present")
    if ok and type(P) == "table" then
        return P
    end
    return {}
end

---@param value any
---@return string
local function sanitize_text(value)
    if type(value) ~= "string" then
        value = value == nil and "" or tostring(value)
    end
    value = value:gsub("[\r\n]+", " "):gsub("\t", " ")
    return (value:gsub("[%z\1-\8\11\12\14-\31]", ""))
end

---@param ms any
---@return string
local function format_duration(ms)
    local P = presenter()
    if type(P.format_duration) == "function" then
        local ok, out = pcall(P.format_duration, ms)
        if ok and type(out) == "string" then
            return out
        end
    end
    local n = tonumber(ms) or 0
    if n < 60000 then
        return string.format("%ds", math.floor(math.max(0, n) / 1000))
    end
    return string.format("%dm", math.floor(n / 60000))
end

---@param at any
---@return string
local function clock_of(at)
    local n = tonumber(at)
    if not n then
        return ""
    end
    local ok, out = pcall(os.date, "%H:%M:%S", math.floor(n / 1000))
    if ok and type(out) == "string" then
        return out
    end
    return ""
end

--- Truncate `text` to at most `max_width` display cells, appending an
--- ellipsis when anything is dropped.
---@param text string
---@param max_width integer
---@return string
local function fit_width(text, max_width)
    if max_width <= 0 then
        return ""
    end
    if vim.fn.strdisplaywidth(text) <= max_width then
        return text
    end
    local budget = max_width - 1
    if budget <= 0 then
        return "…"
    end
    local out = {}
    local used = 0
    local len = vim.fn.strchars(text)
    for i = 0, len - 1 do
        local ch = vim.fn.strcharpart(text, i, 1)
        local w = vim.fn.strdisplaywidth(ch)
        if used + w > budget then
            break
        end
        out[#out + 1] = ch
        used = used + w
    end
    return table.concat(out) .. "…"
end

--- Begin a line from `{ text, hl }` pieces (byte-offset chunks).
---@param pieces { text: string, hl?: string }[]
---@return pi.ConsoleLine
local function line_of(pieces)
    local parts = {}
    local chunks = {}
    local pos = 0
    for _, piece in ipairs(pieces) do
        local value = sanitize_text(type(piece) == "table" and piece.text or piece)
        if value ~= "" then
            parts[#parts + 1] = value
            local start = pos
            pos = pos + #value
            if type(piece) == "table" and piece.hl and pos > start then
                chunks[#chunks + 1] = { start, pos, piece.hl }
            end
        end
    end
    return { text = table.concat(parts), chunks = chunks }
end

--- Clamp a line to `width` display cells (chunks clamped to byte offsets).
---@param line pi.ConsoleLine
---@param width integer
---@return pi.ConsoleLine
local function fit_line(line, width)
    local fitted = fit_width(line.text, width)
    if fitted == line.text then
        return { text = line.text, chunks = line.chunks, target = line.target }
    end
    local chunks = {}
    for _, chunk in ipairs(line.chunks) do
        local start_col = math.min(chunk[1], #fitted)
        local end_col = math.min(chunk[2], #fitted)
        if end_col > start_col then
            chunks[#chunks + 1] = { start_col, end_col, chunk[3] }
        end
    end
    return { text = fitted, chunks = chunks, target = line.target }
end

---@param line pi.ConsoleLine
---@param width integer
---@return string
local function pad_text(line, width)
    local cells = vim.fn.strdisplaywidth(line.text)
    if cells >= width then
        return line.text
    end
    return line.text .. string.rep(" ", width - cells)
end

---@param value any
---@param width integer
---@return string[]
local function wrap_text(value, width)
    local out = {}
    local budget = math.max(4, width)
    for _, paragraph in ipairs(vim.split(sanitize_text(value), "\n", { plain = true })) do
        if paragraph == "" then
            out[#out + 1] = ""
        else
            local current = {}
            local used = 0
            local len = vim.fn.strchars(paragraph)
            for i = 0, len - 1 do
                local ch = vim.fn.strcharpart(paragraph, i, 1)
                local w = vim.fn.strdisplaywidth(ch)
                if used + w > budget and #current > 0 then
                    out[#out + 1] = table.concat(current)
                    current = {}
                    used = 0
                end
                current[#current + 1] = ch
                used = used + w
            end
            if #current > 0 then
                out[#out + 1] = table.concat(current)
            end
        end
    end
    return out
end

---@return pi.Session?
local function resolve_session()
    local ok, Sessions = pcall(require, "pi.sessions.manager")
    if not ok or type(Sessions) ~= "table" then
        return nil
    end
    if type(Sessions.get_for_tab) == "function" then
        local tab_ok, s = pcall(Sessions.get_for_tab, vim.api.nvim_get_current_tabpage())
        if tab_ok and s ~= nil then
            return s
        end
    end
    if type(Sessions.get) == "function" then
        local got_ok, s = pcall(Sessions.get)
        if got_ok and s ~= nil then
            return s
        end
    end
    return nil
end

---@return integer
local function now_ms()
    local Loop = loop_api()
    if Loop and type(Loop.now_ms) == "function" then
        local ok, value = pcall(Loop.now_ms)
        if ok and type(value) == "number" then
            return math.floor(value)
        end
    end
    return math.floor(uv.hrtime() / 1e6)
end

--- Every loop this session knows about, projected once (live first, then
--- closed/history-only). Never raises.
---@param target_session pi.Session
---@return pi.LoopView[]
local function fetch_views(target_session)
    local Loop = loop_api()
    if not Loop or type(Loop.views) ~= "function" then
        return {}
    end
    local ok, views = pcall(Loop.views, target_session)
    if ok and type(views) == "table" then
        return views
    end
    return {}
end

-- Display vocabulary ----------------------------------------------------------

---@param view pi.LoopView
---@return string
local function phase_hl(view)
    if (tonumber(view.consecutive_failures) or 0) > 0 and view.phase ~= "running" then
        return "PiLoopRoundFailed"
    end
    if view.phase == "running" then
        return "PiLoopRoundRunning"
    end
    return "PiLoopConsoleMuted"
end

---@param view pi.LoopView
---@return string
local function iter_text(view)
    local iteration = tonumber(view.iteration) or 0
    local max = tonumber(view.max_iterations)
    if max then
        return string.format("R%d/%d", iteration, max)
    end
    return "R" .. tostring(iteration)
end

--- Elapsed (running) or next-due / close-reason (otherwise).
---@param view pi.LoopView
---@param now integer
---@return string
local function when_text(view, now)
    if view.phase == "running" then
        local active_elapsed = tonumber(view.active_elapsed_ms)
        if active_elapsed and active_elapsed >= 0 then
            return format_duration(active_elapsed)
        end
        local started = (view.current_round and view.current_round.started_at) or view.started_at
        if started then
            return format_duration(math.max(0, now - started))
        end
        return ""
    end
    if view.phase == "waiting" then
        local remaining = tonumber(view.next_due_in_ms)
        if remaining ~= nil then
            return remaining <= 0 and "due now" or ("next in " .. format_duration(remaining))
        end
        local due = tonumber(view.next_due_at)
        if due then
            return due <= now and "due now" or ("next in " .. format_duration(due - now))
        end
        return ""
    end
    if view.phase == "paused" then
        if type(view.paused_reason) == "string" and view.paused_reason ~= "" then
            return sanitize_text(view.paused_reason)
        end
        return ""
    end
    if type(view.close_reason_label) == "string" and view.close_reason_label ~= "" then
        return sanitize_text(view.close_reason_label)
    end
    return ""
end

--- The workspace for a selected task: the newest round's workspace (live
--- current round, then the latest ledger round), then the loop's launch
--- workspace. Falls back to the session cwd at the call site.
---@param view pi.LoopView?
---@return string?
local function view_workspace(view)
    if type(view) ~= "table" then
        return nil
    end
    local rounds = {}
    if type(view.current_round) == "table" then
        rounds[#rounds + 1] = view.current_round
    end
    if type(view.latest_round) == "table" then
        rounds[#rounds + 1] = view.latest_round
    end
    if type(view.rounds) == "table" and type(view.rounds[1]) == "table" then
        rounds[#rounds + 1] = view.rounds[1]
    end
    for _, round in ipairs(rounds) do
        if type(round.workspace) == "string" and round.workspace ~= "" then
            return round.workspace
        end
    end
    if type(view.workspace) == "string" and view.workspace ~= "" then
        return view.workspace
    end
    return nil
end

---@param round pi.LoopViewRound
---@param now integer
---@return string glyph, string hl, string label
local function round_glyph(round, now, active_elapsed_ms)
    local status = round.status or "running"
    local duration = round.duration
    if not duration and tonumber(round.duration_ms) then
        duration = format_duration(round.duration_ms)
    end
    if status == "running" then
        local elapsed_ms = tonumber(active_elapsed_ms)
        if elapsed_ms == nil then
            local started = tonumber(round.started_at)
            elapsed_ms = started and math.max(0, now - started) or nil
        end
        local elapsed = elapsed_ms and format_duration(elapsed_ms) or nil
        local frame = SPINNER_FRAMES[(tick_count % #SPINNER_FRAMES) + 1]
        return frame, "PiLoopRoundRunning", elapsed and ("running " .. elapsed) or "running"
    end
    if status == "completed" then
        return "✓", "PiLoopRoundSuccess", duration and ("finished in " .. duration) or "finished"
    end
    if status == "failed" then
        return "✗", "PiLoopRoundFailed", duration and ("failed after " .. duration) or "failed"
    end
    if status == "aborted" then
        return "⚠", "PiLoopRoundAborted", duration and ("aborted after " .. duration) or "aborted"
    end
    if status == "interrupted" then
        return "⊘", "PiLoopRoundInterrupted", duration and ("interrupted after " .. duration) or "interrupted"
    end
    return "·", "PiLoopConsoleMuted", sanitize_text(round.status_label or status)
end

--- Rounds shown for one view: the live round first (when it is not already in
--- the ledger projection), newest first, capped.
---@param view pi.LoopView
---@return pi.LoopViewRound[]
local function rounds_of(view)
    local list = {}
    local seen_running = false
    local current = view.current_round
    if type(current) == "table" then
        list[#list + 1] = current
        seen_running = current.status == "running"
    end
    for _, round in ipairs(type(view.rounds) == "table" and view.rounds or {}) do
        if type(round) == "table" then
            local duplicate = seen_running
                and round.status == "running"
                and tonumber(round.iteration) == tonumber(current and current.iteration)
            if not duplicate then
                list[#list + 1] = round
            end
        end
    end
    return list
end

---@param event any
---@return string text, string hl
local function event_line(event)
    if type(event) ~= "table" then
        return "", ""
    end
    local kind_labels = {
        started = "loop started",
        paused = "paused",
        resumed = "resumed",
        run_now = "run now requested",
        round_started = "round started",
        round_completed = "round finished",
        round_failed = "round failed",
        round_aborted = "round aborted",
        aborted_after_stop = "round aborted (stopped)",
        round_interrupted = "round interrupted",
        error = "error",
        stopped = "stopped",
        expired = "expired",
        finished = "finished",
        max_iterations = "finished (max iterations)",
        until_met = "finished (condition met)",
        self_paced = "finished (self-paced)",
    }
    local kind = type(event.kind) == "string" and event.kind or ""
    local label = kind_labels[kind]
    if not label then
        label = kind ~= "" and kind:gsub("_", " ") or "event"
    end
    local pieces = { label }
    if tonumber(event.iteration) then
        pieces[#pieces + 1] = "R" .. tostring(event.iteration)
    end
    local clock = clock_of(event.at)
    if clock ~= "" then
        pieces[#pieces + 1] = clock
    end
    local hl = "PiLoopConsoleMuted"
    if event.severity == "error" then
        hl = "PiLoopConsoleError"
    elseif event.severity == "warn" then
        hl = "PiLoopCardWarn"
    elseif event.severity == "ok" then
        hl = "PiLoopRoundSuccess"
    end
    return table.concat(pieces, " · "), hl
end

-- List model ------------------------------------------------------------------

---@param views pi.LoopView[]
---@return ({ kind: "section", label: string } | { kind: "task", view: pi.LoopView })[] list items
local function list_items(views)
    local running, waiting, closed = {}, {}, {}
    for _, view in ipairs(views) do
        if type(view) == "table" then
            if view.phase == "running" then
                running[#running + 1] = view
            elseif view.phase == "waiting" or view.phase == "paused" then
                waiting[#waiting + 1] = view
            else
                closed[#closed + 1] = view
            end
        end
    end
    local items = {}
    local function section(label, group)
        if #group == 0 then
            return
        end
        items[#items + 1] = { kind = "section", label = label }
        for _, view in ipairs(group) do
            items[#items + 1] = { kind = "task", view = view }
        end
    end
    section("Running", running)
    section("Waiting · Paused", waiting)
    section("Closed", closed)
    return items
end

--- Status dot for a task row (same glyphs as the loops panel's `loop_dot`):
--- running ●, waiting ○, paused ◌, failed ✗, closed otherwise ◇. Colors
--- reuse this module's existing round groups (no new groups here); failure
--- wins over the phase except while running, mirroring `phase_hl`.
---@param view pi.LoopView
---@return string glyph, string hl
local function task_dot(view)
    if view.phase == "running" then
        return "●", "PiLoopRoundRunning"
    end
    if (tonumber(view.consecutive_failures) or 0) > 0 then
        return "✗", "PiLoopRoundFailed"
    end
    if view.phase == "waiting" then
        return "○", "PiLoopConsoleMuted"
    end
    if view.phase == "paused" then
        return "◌", "PiLoopConsoleMuted"
    end
    return "◇", "PiLoopConsoleMuted"
end

--- One line per task: leading selection marker + status dot + title only.
--- Phase, iteration, timing and result live in the detail pane.
---@param view pi.LoopView
---@param selected boolean
---@return pi.ConsoleLine
local function task_line(view, selected)
    local slot = selected and "▸ " or "  "
    local title = sanitize_text(view.title)
    if title == "" then
        title = "(untitled loop)"
    end
    local dot, dot_hl = task_dot(view)
    return line_of({
        { text = slot, hl = selected and "PiLoopConsoleSelected" or nil },
        { text = dot .. " ", hl = dot_hl },
        { text = title, hl = "PiLoopCardTitle" },
    })
end

--- Detail pane: header facts, schedule, prompt, rounds, selected-round detail.
---@param view pi.LoopView
---@param now integer
---@param width integer
---@param round_iteration integer? selected round's iteration
---@return pi.ConsoleLine[]
local function detail_lines(view, now, width, round_iteration)
    local lines = {}
    local function add(pieces, target)
        local line = line_of(pieces)
        line.target = target
        lines[#lines + 1] = line
    end

    add({ { text = sanitize_text(view.title or "(untitled loop)"), hl = "PiLoopConsoleTitle" } })
    add({
        { text = "phase ", hl = "PiLoopConsoleMuted" },
        { text = sanitize_text(view.phase_label or view.phase or "unknown"), hl = phase_hl(view) },
        { text = " · " .. iter_text(view), hl = "PiLoopCardMeta" },
        { text = " · context=" .. sanitize_text(view.context or "reuse"), hl = "PiLoopCardMeta" },
    })
    local close_label = view.close_reason_label
    if (type(close_label) ~= "string" or close_label == "") and type(view.close_reason) == "string" then
        close_label = view.close_reason
    end
    if (view.closed or view.phase == "closed") and type(close_label) == "string" and close_label ~= "" then
        add({
            { text = "close: ", hl = "PiLoopConsoleMuted" },
            { text = sanitize_text(close_label), hl = "PiLoopConsoleMuted" },
        })
    end
    local when = when_text(view, now)
    local timing
    if view.phase == "closed" then
        timing = "ran " .. format_duration(view.elapsed_ms or 0)
    elseif when ~= "" then
        timing = when
    else
        timing = "elapsed " .. format_duration(view.elapsed_ms or 0)
    end
    add({ { text = timing, hl = "PiLoopCardMeta" } })

    local schedule = {}
    if type(view.cron) == "string" and view.cron ~= "" then
        schedule[#schedule + 1] = "cron " .. sanitize_text(view.cron)
        if type(view.tz) == "string" and view.tz ~= "" then
            schedule[#schedule + 1] = "tz " .. sanitize_text(view.tz)
        end
    elseif tonumber(view.interval_ms) then
        schedule[#schedule + 1] = "every " .. format_duration(view.interval_ms)
    end
    if tonumber(view.max_iterations) then
        schedule[#schedule + 1] = "max " .. tostring(view.max_iterations)
    end
    if type(view.until_marker) == "string" and view.until_marker ~= "" then
        schedule[#schedule + 1] = "until " .. sanitize_text(view.until_marker)
    end
    if view.pace == "auto" then
        schedule[#schedule + 1] = "pace auto"
    end
    if #schedule > 0 then
        add({
            { text = "schedule: ", hl = "PiLoopConsoleMuted" },
            { text = table.concat(schedule, " · "), hl = "PiLoopConsoleMuted" },
        })
    end
    add({ { text = "", hl = nil } })
    add({ { text = "task", hl = "PiLoopConsoleSection" } })
    local prompt = type(view.prompt) == "string" and view.prompt or ""
    local wrapped = wrap_text(prompt, math.max(4, width - 2))
    local shown = math.min(#wrapped, MAX_PROMPT_LINES)
    for i = 1, shown do
        add({ { text = "  " .. wrapped[i], hl = "PiLoopCardTitle" } })
    end
    if #wrapped > shown then
        add({
            {
                text = string.format("  … +%d line(s)", #wrapped - shown),
                hl = "PiLoopConsoleMuted",
            },
        })
    end
    add({ { text = "", hl = nil } })

    local rounds = rounds_of(view)
    add({
        { text = "rounds", hl = "PiLoopConsoleSection" },
        { text = string.format(" (%d)", #rounds), hl = "PiLoopConsoleMuted" },
    })
    local selected_round = nil
    local capped = math.min(#rounds, MAX_ROUNDS)
    for i = 1, capped do
        local round = rounds[i]
        local active_elapsed = nil
        if
            round.status == "running"
            and type(view.current_round) == "table"
            and tonumber(round.iteration) == tonumber(view.current_round.iteration)
        then
            active_elapsed = view.active_elapsed_ms
        end
        local glyph, hl, label = round_glyph(round, now, active_elapsed)
        local is_selected = not round_iteration and (round.status == "running" or i == 1)
            or (round_iteration ~= nil and tonumber(round.iteration) == round_iteration)
        if is_selected and not selected_round then
            selected_round = round
        end
        local slot = is_selected and "▸ " or "  "
        local detail = ""
        if round.status == "failed" then
            detail = sanitize_text(round.error or round.headline or "")
        elseif round.status == "completed" then
            detail = sanitize_text(round.headline or round.excerpt or "")
        elseif round.status == "aborted" or round.status == "interrupted" then
            detail = sanitize_text(round.error or round.headline or "")
        end
        local joiner = round.status == "failed" and ": " or " — "
        add({
            { text = slot, hl = is_selected and "PiLoopConsoleSelected" or nil },
            { text = glyph .. " ", hl = hl },
            { text = "R" .. tostring(round.iteration or "?") .. " ", hl = "PiLoopConsoleMuted" },
            { text = label, hl = hl },
            {
                text = detail ~= "" and (joiner .. detail) or "",
                hl = round.status == "failed" and "PiLoopConsoleError" or "PiLoopConsoleMuted",
            },
        }, { view = view, round = round })
    end
    if #rounds > capped then
        add({
            {
                text = string.format("  … +%d older round(s)", #rounds - capped),
                hl = "PiLoopConsoleMuted",
            },
        })
    end
    local dropped = tonumber(view.counts and view.counts.rounds_dropped) or 0
    if dropped > 0 then
        add({
            {
                text = string.format("  · %d round(s) dropped by the ledger cap", dropped),
                hl = "PiLoopConsoleMuted",
            },
        })
    end
    if selected_round then
        if type(selected_round.headline) == "string" and selected_round.headline ~= "" then
            add({
                { text = "  headline: ", hl = "PiLoopConsoleMuted" },
                { text = sanitize_text(selected_round.headline), hl = "PiLoopCardResult" },
            })
        end
        if type(selected_round.error) == "string" and selected_round.error ~= "" then
            add({
                { text = "  error: ", hl = "PiLoopConsoleMuted" },
                { text = sanitize_text(selected_round.error), hl = "PiLoopConsoleError" },
            })
        end
        local usage = selected_round.usage
        if type(usage) == "table" then
            local keys = {}
            for key in pairs(usage) do
                keys[#keys + 1] = tostring(key)
            end
            table.sort(keys)
            local parts = {}
            for _, key in ipairs(keys) do
                local value = usage[key]
                if type(value) == "number" or type(value) == "string" then
                    parts[#parts + 1] = key .. "=" .. tostring(value)
                end
            end
            if #parts > 0 then
                add({
                    { text = "  usage: ", hl = "PiLoopConsoleMuted" },
                    { text = table.concat(parts, " · "), hl = "PiLoopConsoleMuted" },
                })
            end
        end
    end
    add({ { text = "", hl = nil } })
    local events = type(view.events) == "table" and view.events or {}
    if #events > 0 then
        add({ { text = "activity", hl = "PiLoopConsoleSection" } })
        local first = math.max(1, #events - MAX_EVENTS + 1)
        for i = first, #events do
            local text, hl = event_line(events[i])
            if text ~= "" then
                add({ { text = "  · " .. text, hl = hl } })
            end
        end
    end
    return lines
end

-- Render assembly -------------------------------------------------------------

--- Append a `{ text, chunks }` line to `render` at 1-based line index.
---@param render pi.LoopConsoleRender
---@param line pi.ConsoleLine
---@return integer index
local function push(render, line)
    render.lines[#render.lines + 1] = line.text
    local index = #render.lines
    if #line.chunks > 0 then
        render.chunks[index] = line.chunks
    end
    if line.target then
        render.targets[index] = line.target
    end
    return index
end

---@param render pi.LoopConsoleRender
---@param text string
---@param hl? string
---@param width integer?
---@return integer index
local function push_text(render, text, hl, width)
    local line = line_of({ { text = text, hl = hl } })
    if width then
        line = fit_line(line, width)
    end
    return push(render, line)
end

---@param views pi.LoopView[]
---@param selected_id string?
---@return pi.LoopView?
local function find_view(views, selected_id)
    if selected_id ~= nil then
        for _, view in ipairs(views) do
            if type(view) == "table" and view.loop_id == selected_id then
                return view
            end
        end
    end
    for _, view in ipairs(views) do
        if type(view) == "table" then
            return view
        end
    end
    return nil
end

---@param target_session pi.Session
---@param width integer
---@return pi.LoopConsoleRender
local function build_render(target_session, width)
    local render = {
        lines = {},
        chunks = {},
        targets = {},
        left_targets = {},
        splits = {},
        selection_ends = {},
        left_tasks = {},
        left_sections = {},
        rows = {},
    }
    local now = now_ms()
    local views = fetch_views(target_session)
    render_needs_tick = false
    for _, view in ipairs(views) do
        if type(view) == "table" and (view.phase == "running" or view.phase == "waiting") then
            render_needs_tick = true
            break
        end
    end
    local selected_view = find_view(views, selected_loop_id)
    if selected_view then
        selected_loop_id = selected_view.loop_id
    end
    local session_title = rawget(target_session, "title")
        or rawget(target_session, "name")
        or target_session.id
        or "session"
    local session_cwd = type(target_session.cwd) == "string" and target_session.cwd or ""
    local cwd = view_workspace(selected_view) or session_cwd

    push_text(render, "Loop Console · " .. sanitize_text(session_title), "PiLoopConsoleTitle")
    push_text(render, "cwd: " .. sanitize_text(cwd), "PiLoopConsoleMuted")

    local truncated = false
    local dropped_rounds, dropped_events = 0, 0
    for _, view in ipairs(views) do
        local counts = type(view) == "table" and view.counts or nil
        if type(counts) == "table" and counts.truncated then
            truncated = true
            dropped_rounds = dropped_rounds + (tonumber(counts.rounds_dropped) or 0)
            dropped_events = dropped_events + (tonumber(counts.events_dropped) or 0)
        elseif type(view) == "table" and view.truncated then
            truncated = true
        end
    end
    if truncated then
        push_text(
            render,
            string.format("history truncated · %d round(s), %d event(s) dropped", dropped_rounds, dropped_events),
            "PiLoopConsoleMuted",
            width
        )
    end
    push_text(render, "")

    if #views == 0 then
        push_text(render, "No loops in this session", "PiLoopConsoleTitle")
        push_text(render, "Press n to create a loop, or run :PiLoop form.", "PiLoopConsoleMuted", width)
        push_text(render, "")
        push_text(render, SHORT_HINT, "PiLoopConsoleMuted", width)
        return render
    end

    local wide = width >= WIDE_MIN
    render.wide = wide
    local items = list_items(views)
    local left_width = wide and math.max(34, math.min(46, math.floor(width * 0.4))) or width

    -- Left column (task list) for both layouts.
    local left = {}
    -- Right column (detail) only on wide layouts; the narrow detail mode
    -- renders the same lines at full width.
    for _, item in ipairs(items) do
        if item.kind == "section" then
            left[#left + 1] = line_of({ { text = item.label, hl = "PiLoopConsoleSection" } })
        else
            local selected = selected_view ~= nil and item.view.loop_id == selected_view.loop_id
            local line = task_line(item.view, selected)
            line.target = { view = item.view }
            left[#left + 1] = line
        end
    end

    local detail = {}
    if selected_view and (wide or mode == "detail") then
        detail = detail_lines(selected_view, now, wide and (width - left_width - 3) or width, selected_round_iteration)
    end

    if wide then
        local rows_left = math.max(#left, #detail)
        local bar = line_of({ { text = " │ ", hl = "PiLoopConsoleMuted" } })
        for i = 1, rows_left do
            local raw_left = left[i]
            local l = raw_left and fit_line(raw_left, left_width) or nil
            local r = detail[i] and fit_line(detail[i], width - left_width - 3) or nil
            local lline = l or { text = "", chunks = {} }
            local rline = r or { text = "", chunks = {} }
            local padded_left = pad_text(lline, left_width)
            local text = padded_left .. bar.text .. rline.text
            local chunks = {}
            for _, chunk in ipairs(lline.chunks) do
                chunks[#chunks + 1] = chunk
            end
            local bar_start = #padded_left
            chunks[#chunks + 1] = { bar_start, bar_start + #bar.text, "PiLoopConsoleMuted" }
            local shift = bar_start + #bar.text
            for _, chunk in ipairs(rline.chunks) do
                chunks[#chunks + 1] = { chunk[1] + shift, chunk[2] + shift, chunk[3] }
            end
            local target = nil
            if l and l.target then
                target = { view = l.target.view }
            end
            if r and r.target and r.target.round and target then
                target.round = r.target.round
            end
            if not target and r and r.target then
                target = r.target
            end
            local lnum = push(render, { text = fit_width(text, width), chunks = chunks, target = target })
            -- Column bookkeeping: the left column holds the task list, the right
            -- one the selected task's detail. `<CR>` means different things in
            -- each, so the byte offset where the right column STARTS is kept
            -- per line.
            render.splits[lnum] = bar_start + #bar.text
            if raw_left and raw_left.target then
                render.left_targets[lnum] = raw_left.target
            end
            if raw_left then
                if raw_left.target and raw_left.target.view then
                    local view = raw_left.target.view
                    render.left_tasks[lnum] = view
                    if view.loop_id == selected_loop_id then
                        render.selection_ends[lnum] = bar_start
                    end
                else
                    render.left_sections[lnum] = true
                end
            end
        end
    elseif mode == "detail" and selected_view then
        for _, line in ipairs(detail) do
            push(render, fit_line(line, width))
        end
    else
        for _, line in ipairs(left) do
            local fitted = fit_line(line, width)
            local lnum = push(render, fitted)
            if line.target and line.target.view then
                local view = line.target.view
                render.left_tasks[lnum] = view
                if view.loop_id == selected_loop_id then
                    render.selection_ends[lnum] = #fitted.text
                end
            else
                render.left_sections[lnum] = true
            end
        end
    end

    push_text(render, "", nil, width)
    push_text(render, SHORT_HINT, "PiLoopConsoleMuted", width)
    return render
end

-- Window / rendering ----------------------------------------------------------

---@return boolean
local function valid_console()
    return win ~= nil and vim.api.nvim_win_is_valid(win) and buf ~= nil and vim.api.nvim_buf_is_valid(buf)
end

local function close_help()
    if help_win and vim.api.nvim_win_is_valid(help_win) then
        pcall(vim.api.nvim_win_close, help_win, true)
    end
    help_win = nil
    if help_buf and vim.api.nvim_buf_is_valid(help_buf) then
        pcall(vim.api.nvim_buf_delete, help_buf, { force = true })
    end
    help_buf = nil
end

---@param lnum integer 1-based line
---@return pi.LoopConsoleTarget?
local function target_at(lnum)
    return line_targets[lnum]
end

---@return pi.LoopConsoleTarget?
local function target_under_cursor()
    if not valid_console() then
        return nil
    end
    local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    if not ok or type(cursor) ~= "table" then
        return nil
    end
    return target_at(cursor[1])
end

--- The task row target of the line under the cursor when the cursor sits in the
--- LEFT column, or nil. On a wide layout the same physical line can carry the
--- left task row AND its right-column detail line, so the byte offset of the
--- separator decides which one `<CR>` acts on; a narrow layout records no left
--- targets at all (the list is the whole width).
---@return pi.LoopConsoleTarget?
local function left_target_under_cursor()
    if not valid_console() then
        return nil
    end
    local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    if not ok or type(cursor) ~= "table" then
        return nil
    end
    local left = line_left_targets[cursor[1]]
    if left == nil then
        return nil
    end
    local split = line_splits[cursor[1]]
    if split ~= nil and (cursor[2] or 0) >= split then
        return nil
    end
    return left
end

---@return pi.LoopView?
local function selected_view_now()
    if not session then
        return nil
    end
    local views = fetch_views(session)
    return find_view(views, selected_loop_id)
end

--- First line carrying the selected task (preferring the selected round).
--- With `prefer_round` the first ROUND row of the task wins over its task row,
--- which is what `[list] <CR>` uses to drop the cursor onto the detail's rounds.
---@param total integer number of rendered lines
---@param prefer_round? boolean
---@return integer?
local function restore_line(total, prefer_round)
    if selected_loop_id == nil then
        return nil
    end
    local round_line = nil
    local fallback = nil
    for lnum = 1, total do
        local target = line_targets[lnum]
        local view = target and target.view
        if view and view.loop_id == selected_loop_id then
            if
                target.round
                and selected_round_iteration ~= nil
                and tonumber(target.round.iteration) == selected_round_iteration
            then
                return lnum
            end
            if prefer_round and target.round and round_line == nil then
                round_line = lnum
            end
            fallback = fallback or lnum
        end
    end
    return round_line or fallback
end

---@return boolean
local function render_now(preserve_cursor)
    if not valid_console() or not session then
        return false
    end
    local width = 1
    if win and vim.api.nvim_win_is_valid(win) then
        local ok_w, w = pcall(vim.api.nvim_win_get_width, win)
        width = ok_w and math.max(1, w) or math.max(1, vim.o.columns)
    end
    local ok_build, render = pcall(build_render, session, width)
    if not ok_build or type(render) ~= "table" then
        notify("warn", "Loop Console render failed: " .. tostring(render))
        return false
    end
    local lines = render.lines
    local chunks = render.chunks
    local targets = render.targets
    local selection_ends = render.selection_ends or {}
    local prev = vim.bo[buf].modifiable
    vim.bo[buf].modifiable = true
    local ok, err = pcall(function()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        for lnum, line_chunks in pairs(chunks) do
            for _, chunk in ipairs(line_chunks) do
                pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, chunk[1], {
                    end_col = chunk[2],
                    hl_group = chunk[3],
                    priority = 10,
                })
            end
        end
        for lnum, end_col in pairs(selection_ends) do
            if lines[lnum] and end_col and end_col > 0 then
                -- Selection bar covers only the task row in the left column.
                pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, 0, {
                    end_col = math.min(end_col, #lines[lnum]),
                    hl_group = "PiLoopConsoleSelected",
                    priority = 5,
                })
            end
        end
    end)
    pcall(function()
        vim.bo[buf].modifiable = prev
    end)
    if not ok then
        notify("warn", "Loop Console render failed: " .. tostring(err))
        return false
    end
    line_targets = targets
    line_left_targets = render.left_targets or {}
    line_splits = render.splits or {}
    render_wide = render.wide == true
    line_left_tasks = render.left_tasks or {}
    line_left_sections = render.left_sections or {}
    if win and vim.api.nvim_win_is_valid(win) then
        syncing = true
        local target_line = nil
        local focus_rounds = pending_round_focus
        if preserve_cursor then
            target_line = restore_line(#lines, focus_rounds)
        end
        pending_round_focus = false
        if target_line == nil then
            for i = 1, #lines do
                local target = line_targets[i]
                if target and target.view then
                    target_line = i
                    break
                end
            end
        end
        if target_line == nil then
            local cursor_ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
            target_line = (cursor_ok and type(cursor) == "table" and cursor[1]) or 1
        end
        target_line = math.max(1, math.min(target_line, math.max(1, #lines)))
        -- The wide layout renders the detail in the RIGHT column of the same
        -- line, so landing on a round row also has to move INTO that column:
        -- otherwise the next `<CR>` reads as "task row" again. A re-render that
        -- was not asked to focus rounds (the deferred `CursorMoved` following
        -- the previous placement) keeps the column the cursor already had.
        local landed = line_targets[target_line]
        local split = line_splits[target_line]
        local current_col = 0
        do
            local cursor_ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
            if cursor_ok and type(cursor) == "table" then
                current_col = tonumber(cursor[2]) or 0
            end
        end
        local target_col = 0
        if split ~= nil and landed ~= nil and landed.round then
            if focus_rounds or current_col >= split then
                target_col = split
            end
        end
        pcall(vim.api.nvim_win_set_cursor, win, { target_line, target_col })
        last_cursor_lnum = target_line
        syncing = false
    end
    if ensure_tick_timer then
        ensure_tick_timer()
    end
    return true
end

---@return pi.LoopView?
local function selected_view_for_action()
    if not session then
        return nil
    end
    local target = target_under_cursor()
    if target and target.view then
        return target.view
    end
    return selected_view_now()
end

---@param round table?
---@param view pi.LoopView?
---@return boolean
local function open_round_viewer(round, view)
    if type(round) ~= "table" then
        notify("info", "No round to open")
        return false
    end
    local ok, Viewer = pcall(require, "pi.ui.subsession_viewer")
    if not ok or type(Viewer) ~= "table" or type(Viewer.open_round) ~= "function" then
        notify("warn", "Subsession viewer unavailable")
        return false
    end
    local descriptor = {
        loop_id = round.loop_id or (view and view.loop_id),
        iteration = round.iteration,
        title = round.title ~= nil and round.title or (view and view.title),
        status = round.status,
        started_at = round.started_at,
        settled_at = round.ended_at,
        duration_ms = round.duration_ms,
        headline = round.headline,
        excerpt = round.excerpt,
        error = round.error,
        usage = round.usage,
        workspace = round.workspace or (view and view.workspace),
        model = round.model,
        thinking_level = round.thinking_level,
        session_id = round.session_id,
        session_file = round.session_file,
        -- compatibility shape read by subsession_viewer.open_round
        round_session_id = round.session_id,
        round_session_file = round.session_file,
    }
    if
        (type(descriptor.round_session_id) ~= "string" or descriptor.round_session_id == "")
        and (type(descriptor.round_session_file) ~= "string" or descriptor.round_session_file == "")
    then
        notify("info", "No round to open")
        return false
    end
    local opts = { cwd = session and session.cwd or nil, rounds = view and view.rounds or nil }
    local call_ok, result = pcall(Viewer.open_round, descriptor, opts)
    if not call_ok then
        notify("warn", "Failed to open loop round: " .. tostring(result))
        return false
    end
    return result ~= false
end

---@param view pi.LoopView
---@param round_iteration integer?
---@return pi.LoopViewRound?
local function pick_round(view, round_iteration)
    local rounds = rounds_of(view)
    if round_iteration ~= nil then
        for _, round in ipairs(rounds) do
            if tonumber(round.iteration) == round_iteration then
                return round
            end
        end
    end
    return rounds[1] or view.current_round or view.latest_round
end

local function open_round_action()
    local target = target_under_cursor()
    if target and target.round and target.view then
        open_round_viewer(target.round, target.view)
        return
    end
    local view = selected_view_for_action()
    if not view then
        notify("info", "No loop selected")
        return
    end
    open_round_viewer(pick_round(view, selected_round_iteration), view)
end

--- Select `loop_id` and drop the cursor onto its first round row (the live
--- round while one is running, else the newest ledger round). Never opens a
--- preview: `<CR>` on a task navigates INTO the detail, `o` opens a round.
---@param loop_id string
---@param open_detail boolean narrow layouts: switch from the list to the detail
local function focus_rounds_of(loop_id, open_detail)
    selected_loop_id = loop_id
    selected_round_iteration = nil
    -- The wide layout shows the detail beside the list, so drilling into
    -- `mode = "detail"` there would only make `q` stop closing the console.
    if open_detail and not render_wide then
        mode = "detail"
    end
    pending_round_focus = true
    render_now(true)
    pending_round_focus = false
    -- `restore_line(prefer_round)` already puts the cursor on the first round
    -- row in the detail; when the task has none, say so instead of silently
    -- doing nothing.
    local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    local lnum = ok and type(cursor) == "table" and cursor[1] or nil
    local landed = lnum and line_targets[lnum]
    if landed and landed.round then
        -- The wide layout puts the detail in the RIGHT column of the same line,
        -- so the cursor has to enter that column too — otherwise the next
        -- `<CR>` would read as "task row" again and the cursor would look like
        -- it never left the list.
        local split = lnum and line_splits[lnum]
        if render_wide and split ~= nil then
            pcall(vim.api.nvim_win_set_cursor, win, { lnum, split })
        end
    else
        notify("info", "No rounds recorded for this loop")
    end
end

local function cr_action()
    if not valid_console() then
        return
    end
    -- A wide-layout line carries a task on the left and a detail row on the
    -- right: the column decides what `<CR>` means. The left column walks INTO
    -- the detail (it never opens a preview); a round row opens read-only.
    local left = left_target_under_cursor()
    if left and left.view then
        focus_rounds_of(left.view.loop_id, not render_wide)
        return
    end
    local target = target_under_cursor()
    if target and target.round then
        open_round_viewer(target.round, target.view)
        return
    end
    if target and target.view then
        focus_rounds_of(target.view.loop_id, not render_wide)
        return
    end
    notify("info", "No loop selected")
end

local function back_action()
    if mode == "detail" then
        mode = "list"
        render_now(true)
        return
    end
    M.close()
end

---@return boolean
local function invoke_action(name, loop_id)
    local Loop = loop_api()
    if not Loop or type(Loop[name]) ~= "function" then
        notify("warn", "Loop control is unavailable")
        return false
    end
    local ok, res, err = pcall(Loop[name], session, loop_id)
    if not ok then
        notify("error", tostring(res))
        return false
    end
    if err then
        notify("warn", tostring(err))
        return false
    end
    return res ~= nil and res ~= false
end

local function toggle_pause()
    local view = selected_view_for_action()
    if not view then
        notify("info", "No loop selected")
        return
    end
    if view.phase ~= "running" and view.phase ~= "waiting" and view.phase ~= "paused" then
        notify("info", "Loop is not active")
        return
    end
    local action = view.phase == "paused" and "resume" or "pause"
    if invoke_action(action, view.loop_id) then
        render_now(true)
    end
end

local function run_now()
    local view = selected_view_for_action()
    if not view then
        notify("info", "No loop selected")
        return
    end
    if invoke_action("run_now", view.loop_id) then
        render_now(true)
    end
end

local function stop_loop()
    local view = selected_view_for_action()
    if not view then
        notify("info", "No loop selected")
        return
    end
    local choice = vim.fn.confirm(
        "Stop loop " .. tostring(view.loop_id) .. "?\nThe current running round continues.",
        "&Yes\n&No",
        2
    )
    if choice ~= 1 then
        return
    end
    if invoke_action("stop", view.loop_id) then
        render_now(true)
    end
end

local function new_loop()
    local ok, Form = pcall(require, "pi.ui.loop_form")
    if not ok or type(Form) ~= "table" or type(Form.open) ~= "function" then
        notify("warn", "Loop Builder unavailable")
        return
    end
    local call_ok, result = pcall(Form.open, { session = session })
    if not call_ok then
        notify("error", tostring(result))
    end
end

local function toggle_help()
    if help_win and vim.api.nvim_win_is_valid(help_win) then
        close_help()
        return
    end
    close_help()
    local b = vim.api.nvim_create_buf(false, true)
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = "pi-dialog"
    vim.api.nvim_buf_set_lines(b, 0, -1, false, HELP_LINES)
    vim.bo[b].modifiable = false
    local width = 60
    for _, line in ipairs(HELP_LINES) do
        width = math.max(width, #line + 4)
    end
    width = math.min(width, math.max(1, vim.o.columns - 4))
    local height = #HELP_LINES
    local row = math.max(0, math.floor((vim.o.lines - height) / 2))
    local col = math.max(0, math.floor((vim.o.columns - width) / 2))
    local ok, w = pcall(vim.api.nvim_open_win, b, false, {
        relative = "editor",
        row = row,
        col = col,
        width = width,
        height = height,
        style = "minimal",
        border = "rounded",
        title = " Loop Console help ",
        title_pos = "center",
        focusable = false,
    })
    if not ok or not w then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
        return
    end
    help_win = w
    help_buf = b
end

---@param from integer 1-based line index
---@param step integer +1/-1 search direction
---@param total integer last line index
---@return integer?
local function find_left_task(from, step, total)
    for i = from + step, step > 0 and total or 1, step do
        if line_left_tasks[i] then
            return i
        end
    end
    return nil
end

--- Follow the cursor: the line under it selects its task (and its round on a
--- detail pane). Group headers are skipped so they never become a selection
--- stop. Re-renders only when the selection actually changed.
local function sync_selection()
    if syncing or not valid_console() then
        return
    end
    local cursor_ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    if not cursor_ok or type(cursor) ~= "table" then
        return
    end
    local lnum = cursor[1]
    if line_left_sections[lnum] then
        local total = vim.api.nvim_buf_line_count(buf)
        local direction = (last_cursor_lnum ~= nil and lnum < last_cursor_lnum) and -1 or 1
        local target_lnum = find_left_task(lnum, direction, total) or find_left_task(lnum, -direction, total)
        if target_lnum then
            syncing = true
            pcall(vim.api.nvim_win_set_cursor, win, { target_lnum, 0 })
            syncing = false
            last_cursor_lnum = target_lnum
            lnum = target_lnum
        end
    end
    local target = target_at(lnum)
    if not target then
        last_cursor_lnum = lnum
        return
    end
    local changed = false
    local view = target.view
    if view and view.loop_id ~= selected_loop_id then
        selected_loop_id = view.loop_id
        selected_round_iteration = nil
        changed = true
    end
    if target.round then
        local iteration = tonumber(target.round.iteration)
        if iteration ~= selected_round_iteration then
            selected_round_iteration = iteration
            changed = true
        end
    end
    if changed then
        render_now(true)
    else
        last_cursor_lnum = lnum
    end
end

local function cleanup(close_window)
    generation = generation + 1
    refresh_scheduled = false
    if stop_tick_timer then
        stop_tick_timer()
    end
    tick_count = 0
    render_needs_tick = false
    if resize_autocmd ~= nil then
        local id = resize_autocmd
        resize_autocmd = nil
        pcall(vim.api.nvim_del_autocmd, id)
    end
    if unsubscribe then
        local fn = unsubscribe
        unsubscribe = nil
        pcall(fn)
    end
    close_help()
    local w, b = win, buf
    win = nil
    buf = nil
    session = nil
    line_targets = {}
    line_left_tasks = {}
    line_left_sections = {}
    last_cursor_lnum = nil
    selected_loop_id = nil
    selected_round_iteration = nil
    mode = "list"
    syncing = false
    if close_window and w and vim.api.nvim_win_is_valid(w) then
        pcall(vim.api.nvim_win_close, w, true)
    end
    if b and vim.api.nvim_buf_is_valid(b) then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
end

local function request_refresh()
    if refresh_scheduled then
        return
    end
    refresh_scheduled = true
    local gen = generation
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        refresh_scheduled = false
        if valid_console() then
            render_now(true)
        end
    end)
end

local function subscribe(target_session)
    if unsubscribe then
        return
    end
    local Loop = loop_api()
    if not Loop or type(Loop.on_change) ~= "function" then
        return
    end
    local ok, fn = pcall(Loop.on_change, function(changed_session)
        if changed_session ~= nil and target_session ~= nil and changed_session ~= target_session then
            local a = type(changed_session) == "table" and changed_session.id or nil
            local b = type(target_session) == "table" and target_session.id or nil
            if a ~= nil and b ~= nil and a ~= b then
                return
            end
        end
        request_refresh()
    end)
    if ok and type(fn) == "function" then
        unsubscribe = fn
    end
end

--- Resolve a dimension from a config value; <1 is a fraction of the
--- available space, >=1 is an absolute column/row count.
---@param value any
---@param available integer
---@param fallback number
---@return integer
local function resolve_dimension(value, available, fallback)
    local v = tonumber(value)
    if v == nil then
        v = fallback
    end
    if v < 1 then
        return math.max(1, math.floor(available * v))
    end
    return math.max(1, math.floor(v))
end

--- Clamp into [lo, hi]; on tiny terminals where lo > hi the upper bound
--- wins so the float never exceeds the editor.
---@param value integer
---@param lo integer
---@param hi integer
---@return integer
local function clamp_dimension(value, lo, hi)
    return math.max(1, math.min(hi, math.max(lo, value)))
end

--- Float geometry from `loop.console` config (read at call time, G20).
--- 口径同 subsession viewer: width resolved then clamped to [20, editor_w-4],
--- height to [5, editor_h-2], centered in the available editor area where
--- editor_h excludes cmdheight+1 and editor_w is the full columns.
---@return { width: integer, height: integer, row: integer, col: integer }
local function geometry()
    local cfg = {}
    local ok_cfg, Config = pcall(require, "pi.config")
    if ok_cfg and type(Config) == "table" and type(Config.options) == "table" then
        local loop_cfg = Config.options.loop
        if type(loop_cfg) == "table" and type(loop_cfg.console) == "table" then
            cfg = loop_cfg.console
        end
    end
    local editor_w = math.max(1, tonumber(vim.o.columns) or 80)
    local editor_h = math.max(1, (tonumber(vim.o.lines) or 24) - (tonumber(vim.o.cmdheight) or 1) - 1)
    local width = clamp_dimension(resolve_dimension(cfg.width, editor_w, 0.85), 20, math.max(1, editor_w - 4))
    local height = clamp_dimension(resolve_dimension(cfg.height, editor_h, 0.8), 5, math.max(1, editor_h - 2))
    return {
        width = width,
        height = height,
        row = math.max(0, math.floor((editor_h - height) / 2)),
        col = math.max(0, math.floor((editor_w - width) / 2)),
    }
end

--- Border from `loop.console.border` (read at open time); fallback "rounded".
---@return any
local function console_border()
    local ok_cfg, Config = pcall(require, "pi.config")
    if ok_cfg and type(Config) == "table" and type(Config.options) == "table" then
        local loop_cfg = Config.options.loop
        if type(loop_cfg) == "table" and type(loop_cfg.console) == "table" then
            local border = loop_cfg.console.border
            if border ~= nil then
                return border
            end
        end
    end
    return "rounded"
end

---@param t uv.uv_timer_t
---@return boolean
local function tick_timer_is_closing(t)
    if not t then
        return true
    end
    local ok, closing = pcall(t.is_closing, t)
    return not ok or closing == true
end

--- Stop and close the 1s tick timer (idempotent; safe from cleanup).
local function stop_tick_timer_impl()
    local t = tick_timer
    tick_timer = nil
    if not t then
        return
    end
    pcall(t.stop, t)
    if not tick_timer_is_closing(t) then
        pcall(t.close, t)
    end
end
stop_tick_timer = stop_tick_timer_impl

--- Arm the 1s tick timer only while the console is valid and the last
--- render saw a running/waiting view; otherwise stop it. Each tick bumps
--- `tick_count` (spinner frames / elapsed text) and re-renders through the
--- existing refresh path; `generation` guards stale callbacks after cleanup.
ensure_tick_timer = function()
    if not valid_console() or not render_needs_tick then
        stop_tick_timer_impl()
        return
    end
    if tick_timer and not tick_timer_is_closing(tick_timer) then
        return
    end
    tick_timer = nil
    local ok_new, candidate = pcall(uv.new_timer)
    if not ok_new or not candidate then
        notify("warn", "Loop Console timer unavailable: " .. tostring(candidate))
        return
    end
    local gen = generation
    local ok_start, start_err = pcall(
        candidate.start,
        candidate,
        1000,
        1000,
        vim.schedule_wrap(function()
            if gen ~= generation then
                return
            end
            if not tick_timer or tick_timer_is_closing(tick_timer) then
                return
            end
            if not valid_console() or not render_needs_tick then
                stop_tick_timer_impl()
                return
            end
            tick_count = tick_count + 1
            request_refresh()
        end)
    )
    if not ok_start then
        if not tick_timer_is_closing(candidate) then
            pcall(candidate.close, candidate)
        end
        notify("warn", "Loop Console timer failed to start: " .. tostring(start_err))
        return
    end
    tick_timer = candidate
end

---@param b integer
local function setup_keymaps(b)
    local map_opts = { buffer = b, nowait = true, silent = true }
    ---@param lhs string
    ---@param fn function
    ---@param desc string
    local function map(lhs, fn, desc)
        vim.keymap.set("n", lhs, fn, vim.tbl_extend("force", map_opts, { desc = desc }))
    end
    map("q", function()
        back_action()
    end, "Close the Loop Console (or return to the list)")
    map("<Esc>", function()
        back_action()
    end, "Close the Loop Console (or return to the list)")
    map("<BS>", function()
        if mode == "detail" then
            back_action()
        end
    end, "Return to the task list")
    map("R", function()
        render_now(true)
    end, "Refresh the Loop Console")
    map("o", open_round_action, "Open the selected round (read-only)")
    map("<CR>", cr_action, "Open the task detail or the selected round (read-only)")
    map("p", toggle_pause, "Pause / resume the selected loop")
    map("e", run_now, "Run the selected loop once now")
    map("x", stop_loop, "Stop the selected loop (the current round continues)")
    map("n", new_loop, "New loop (interactive form)")
    map("?", toggle_help, "Toggle this help")
    map("g?", toggle_help, "Toggle this help")
end

---@param target_session? pi.Session
---@param opts? { loop_id?: string, focus?: boolean }
---@return integer?
function M.open(target_session, opts)
    opts = type(opts) == "table" and opts or {}
    local resolved = target_session
    if resolved == nil then
        resolved = resolve_session()
    end
    if resolved == nil then
        notify("warn", "No active session")
        return nil
    end
    if win or buf then
        cleanup(true)
    end
    session = resolved
    mode = "list"
    selected_round_iteration = nil
    last_cursor_lnum = nil
    selected_loop_id = type(opts.loop_id) == "string" and opts.loop_id ~= "" and opts.loop_id or nil
    generation = generation + 1
    local geo = geometry()
    local b = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, b, "pi://loop-console")
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = "pi-loop-console"
    vim.bo[b].undolevels = -1
    vim.bo[b].modifiable = false
    buf = b
    local ok, w = pcall(vim.api.nvim_open_win, b, true, {
        relative = "editor",
        row = geo.row,
        col = geo.col,
        width = geo.width,
        height = geo.height,
        style = "minimal",
        border = console_border(),
        title = " Loop Console ",
        title_pos = "center",
    })
    if not ok or not w then
        buf = nil
        session = nil
        pcall(vim.api.nvim_buf_delete, b, { force = true })
        notify("warn", "Failed to open Loop Console: " .. tostring(w))
        return nil
    end
    win = w
    local wo_ok = pcall(function()
        vim.wo[w].wrap = false
        vim.wo[w].number = false
        vim.wo[w].relativenumber = false
        vim.wo[w].signcolumn = "no"
        vim.wo[w].foldcolumn = "0"
        vim.wo[w].foldenable = false
        vim.wo[w].list = false
        vim.wo[w].spell = false
        vim.wo[w].cursorline = false
        vim.wo[w].winfixbuf = true
        -- Best-effort: the float's window highlights may not exist yet
        -- (highlights land separately); never fail the open on them.
        local ok_hl, Highlights = pcall(require, "pi.ui.highlights")
        if ok_hl and type(Highlights) == "table" and type(Highlights.LOOP_CONSOLE_WINHIGHLIGHT) == "string" then
            vim.wo[w].winhighlight = Highlights.LOOP_CONSOLE_WINHIGHLIGHT
        end
    end)
    if not wo_ok then
        -- window options are best-effort; rendering still works
    end
    setup_keymaps(b)
    vim.api.nvim_create_autocmd("CursorMoved", {
        group = augroup,
        buffer = b,
        desc = "pi: follow the selection in the Loop Console",
        callback = function()
            sync_selection()
        end,
    })
    -- VimResized is editor-global (registered without a buffer scope, same
    -- as the other panels); the valid_console() guard drops it once the
    -- console is gone, and cleanup deletes the autocmd id (WinClosed ->
    -- cleanup covers the window-gone path), so it must never error after
    -- the window is gone.
    resize_autocmd = vim.api.nvim_create_autocmd("VimResized", {
        group = augroup,
        desc = "pi: refit the Loop Console float on resize",
        callback = function()
            if not valid_console() then
                return
            end
            local cur = geometry()
            local cur_w = win
            pcall(vim.api.nvim_win_set_config, cur_w, {
                relative = "editor",
                row = cur.row,
                col = cur.col,
                width = cur.width,
                height = cur.height,
            })
            render_now(true)
        end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(w),
        once = true,
        desc = "pi: clean up Loop Console window state",
        callback = function()
            if win == w then
                cleanup(false)
            end
        end,
    })
    subscribe(resolved)
    render_now(false)
    if opts.focus ~= false then
        pcall(vim.api.nvim_set_current_win, w)
    end
    return w
end

---@return boolean
function M.is_open()
    return valid_console()
end

function M.close()
    cleanup(true)
end

function M.toggle()
    if valid_console() then
        M.close()
    else
        M.open()
    end
end

function M._reset()
    cleanup(true)
end

--- Test hook: the current float geometry (`loop.console` resolved).
---@return { width: integer, height: integer, row: integer, col: integer }
function M._geometry()
    return geometry()
end

--- Test hook: the current selection (`loop_id` and round iteration).
---@return { loop_id: string?, round_iteration: integer? }
function M._selection()
    return { loop_id = selected_loop_id, round_iteration = selected_round_iteration }
end

--- Test hook: the current layout mode ("list" or "detail").
---@return "list"|"detail"
function M._mode()
    return mode
end

--- Test hook: the help lines shown by `?`.
---@return string[]
function M._help_lines()
    return HELP_LINES
end

return M
