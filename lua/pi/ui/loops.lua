--- Loops panel (:PiLoop) — a live list of the current session's timed loops.
---
--- One shared scratch buffer lists `pi.loop` rows for the current tab's
--- session: a status dot (spinner while running), the loop id, the flattened
--- prompt summary, iteration count and state/next-due/elapsed metadata. The
--- container is the shared panel shell (lua/pi/ui/panel_header.lua): a blank
--- spacer, the dimmed `  Loops · N active` title, a blank spacer, then every
--- row with the same 2-space indent. An empty list keeps the bare `Loops`
--- title and shows the composed empty state instead of rows.
--- The buffer is global and shared across tabs; each tab that opens the panel
--- gets its own window via `Workspace.claim_panel`. The shared buffer reflects
--- only the current tab: every tab keeps its own `rows_by_tab`, and
--- TabEnter/VimResized re-render the tab being viewed. Window geometry and
--- placement are per-tab.
---
--- Rows come from `pi.loop.list(session)` for the current tab's session (see
--- `pi.sessions.manager.get_for_tab`). The panel never owns loop state; core
--- `pi.loop` handles scheduling and calls `on_loop_change(session)` after every
--- change. Auto-open/auto-close and the focused-panel deferral mirror the tasks
--- panel. A 1s timer animates running rows and countdowns only while a panel
--- window is visible and at least one row is running or waiting. Rendering and
--- preview read loop snapshot fields only and perform no filesystem I/O.

local M = {}

local Config = require("pi.config")
local Ft = require("pi.filetypes")
local Highlights = require("pi.ui.highlights")
local PanelHeader = require("pi.ui.panel_header")
local Workspace = require("pi.ui.workspace")
local Ansi = require("pi.ui.chat.ansi")

local ns = vim.api.nvim_create_namespace("pi-loops-list")
local preview_ns = vim.api.nvim_create_namespace("pi-loops-preview")
local current_ns = vim.api.nvim_create_namespace("pi-loops-current")

local uv = vim.uv or vim.loop

---@param text any
---@return string
local function sanitize_line(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (Ansi.strip(text):gsub("\r", ""):gsub("[%z\1-\8\11\12\14-\31]", ""))
end

---@param text any
---@return string
local function sanitize_text(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (Ansi.strip(text):gsub("[\r\n]+", " "))
end

--- Sanitized `prompt_source` of a loop snapshot, or "" when absent.
---@param loop any
---@return string
local function prompt_source_of(loop)
    if type(loop) ~= "table" or type(loop.prompt_source) ~= "string" then
        return ""
    end
    return sanitize_text(loop.prompt_source)
end

--- Sanitized cron expression of a loop snapshot, or "" when absent.
---@param loop any
---@return string
local function cron_of(loop)
    if type(loop) ~= "table" or type(loop.cron) ~= "string" then
        return ""
    end
    return vim.trim(sanitize_text(loop.cron))
end

--- Sanitized IANA time zone of a loop snapshot, or "" when absent.
---@param loop any
---@return string
local function tz_of(loop)
    if type(loop) ~= "table" or type(loop.tz) ~= "string" then
        return ""
    end
    return vim.trim(sanitize_text(loop.tz))
end

--- Deterministic UTC wall-clock text for an epoch-millisecond timestamp.
---@param ms number
---@return string?
local function format_wall_utc(ms)
    local ok, t = pcall(os.date, "!*t", math.floor(ms / 1000))
    if not ok or type(t) ~= "table" then
        return nil
    end
    return string.format("%04d-%02d-%02d %02d:%02d:%02d UTC", t.year, t.month, t.day, t.hour, t.min, t.sec)
end

---@class pi.LoopsRow
---@field loop pi.Loop
---@field marker_col? integer 1-based byte column of the status dot
---@field marker_len? integer byte length of the status dot glyph

---@type integer? shared list buffer
local buf = nil

---@type table<pi.TabId, integer> list window per tab
local wins = {}

---@type table<pi.TabId, pi.LoopsRow[]> rows of the last render per tab
--- (buffer line = index + HEADER_LINES)
local rows_by_tab = {}

---@type boolean
local refresh_scheduled = false

--- Module generation; bumped by `_reset` so scheduled callbacks from an older
--- test/panel lifetime become no-ops.
local generation = 0

--- Resolver override for specs: returns a session for a tab, or nil.
---@type (fun(tab: pi.TabId): pi.Session?)?
local session_resolver = nil

--- Tabs whose open panel was opened automatically by `on_loop_change`.
---@type table<pi.TabId, boolean>
local auto_opened = {}

--- Tabs whose auto-close was deferred because the panel had focus.
---@type table<pi.TabId, boolean>
local pending_auto_close = {}

--- The panel's header shell (pi.ui.panel_header): 2-space indent, name and
--- metric — the same container as :PiTodo, :PiTasks and :PiCompactions.
---@type pi.PanelSpec
local TITLE_SPEC = {
    name = "Loops",
    noun = "loops",
}

--- Rows start after the spacer / title / spacer header block.
local HEADER_LINES = PanelHeader.header_lines(TITLE_SPEC)

local EMPTY_HINT = "? help · q close"

---@type pi.PanelEmpty
local EMPTY_NO_SESSION = {
    headline = "no session in this tab",
    detail = "open one from :PiSessions",
    hint = EMPTY_HINT,
}

---@type pi.PanelEmpty
local EMPTY_NO_LOOPS = {
    headline = "no active loops",
    detail = "start one with /loop or n",
    hint = EMPTY_HINT,
}

--- Panel configuration read live; the authoritative defaults live in
--- pi.config (G19). Only fields the panel actually uses are filled
--- defensively when config has not landed yet.
---@return table
local function panel_cfg()
    local loop = Config.options.loop
    local panel = type(loop) == "table" and type(loop.panel) == "table" and loop.panel or {}
    return vim.tbl_deep_extend("keep", panel, {
        position = "right",
        width = 0.2,
        height = 0.35,
        order = 1,
        auto_open = true,
    })
end

--- Resolve a panel width spec into cells: a column count when >= 1, a fraction
--- of the editor width when < 1.
---@param spec number
---@return integer
local function resolve_panel_width(spec)
    if spec < 1 then
        return math.max(1, math.floor(vim.o.columns * spec))
    end
    return math.max(1, math.floor(spec))
end

--- Fractional heights map to weight f/(1-f); absolute line counts normalize
--- against the column budget (same convention as the todo panel).
---@param height number?
---@return number
local function weight_from_height(height)
    local h = tonumber(height)
    if not h or h <= 0 then
        return 1
    end
    if h < 1 then
        return h / math.max(0.01, 1 - h)
    end
    local budget = math.max(1, vim.o.lines - vim.o.cmdheight - 2)
    return h / math.max(1, budget - h)
end

--- Window-local highlight chain: maps FloatTitle to the frozen loops title
--- group, falling back to the tasks/sessions chain shape.
---@return string
local function list_winhighlight()
    return Highlights.LOOPS_LIST_WINHIGHLIGHT
        or "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiLoopsListFloatTitle"
end

---@return pi.TabId
local function current_tab()
    return vim.api.nvim_get_current_tabpage()
end

---@param a pi.Session?
---@param b pi.Session?
---@return boolean
local function same_session(a, b)
    if a == nil or b == nil then
        return false
    end
    if a == b then
        return true
    end
    return type(a) == "table" and type(b) == "table" and a.id ~= nil and a.id == b.id
end

--- Session of `tab` (resolver override in specs, else the session manager).
---@param tab pi.TabId
---@return pi.Session?
local function session_for_tab(tab)
    if session_resolver then
        local ok, session = pcall(session_resolver, tab)
        return ok and session or nil
    end
    local ok, Sessions = pcall(require, "pi.sessions.manager")
    if not ok or type(Sessions) ~= "table" or type(Sessions.get_for_tab) ~= "function" then
        return nil
    end
    local got, session = pcall(Sessions.get_for_tab, tab)
    return got and session or nil
end

---@return pi.Session?
local function current_session()
    return session_for_tab(current_tab())
end

--- Lazy core module accessor (panel never requires pi.loop at load time).
---@return table?
local function loop_api()
    local ok, Loop = pcall(require, "pi.loop")
    if ok and type(Loop) == "table" then
        return Loop
    end
    return nil
end

--- Panel clock: prefer the core loop clock (which respects an injected test
--- clock), falling back to the monotonic high-resolution timer.
---@return number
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

---@param session pi.Session?
---@return pi.Loop[]
local function list_loops(session)
    if not session then
        return {}
    end
    local Loop = loop_api()
    if not Loop or type(Loop.list) ~= "function" then
        return {}
    end
    local ok, list = pcall(Loop.list, session)
    if ok and type(list) == "table" then
        return list
    end
    return {}
end

---@param session pi.Session?
---@return boolean
local function session_has_loops(session)
    return #list_loops(session) > 0
end

---@param level "info"|"warn"|"error"
---@param msg string
local function notify(level, msg)
    local ok, Notify = pcall(require, "pi.notify")
    if ok and type(Notify) == "table" and type(Notify[level]) == "function" then
        if pcall(Notify[level], msg) then
            return
        end
    end
    local levels = {
        info = vim.log.levels.INFO,
        warn = vim.log.levels.WARN,
        error = vim.log.levels.ERROR,
    }
    pcall(vim.notify, msg, levels[level] or vim.log.levels.INFO)
end

-- Row lookup ------------------------------------------------------------------

--- Row under the cursor (nil when the cursor is off the rows).
---@return pi.LoopsRow?
local function row_under_cursor()
    local ok, cursor = pcall(vim.api.nvim_win_get_cursor, 0)
    if not ok then
        return nil
    end
    local rows = rows_by_tab[current_tab()] or {}
    return rows[cursor[1] - HEADER_LINES]
end

-- Formatting ------------------------------------------------------------------

--- Spinner frames for running loops (same braille set as the other panels).
local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

--- Spinner frame at an animation tick (pure; drives the test hook too).
---@param tick integer
---@return string
function M.spinner_frame(tick)
    return SPINNER_FRAMES[(tick % #SPINNER_FRAMES) + 1]
end

--- Compact human duration (`45s`, `5m`, `1m 30s`, `2h 5m`, `3d`).
---@param ms number
---@return string
local function format_duration(ms)
    local s = math.max(0, math.floor((tonumber(ms) or 0) / 1000))
    if s < 60 then
        return s .. "s"
    end
    local m = math.floor(s / 60)
    if m < 60 then
        local rs = s % 60
        return rs > 0 and (m .. "m " .. rs .. "s") or (m .. "m")
    end
    local h = math.floor(m / 60)
    if h < 24 then
        local rm = m % 60
        return rm > 0 and (h .. "h " .. rm .. "m") or (h .. "h")
    end
    local d = math.floor(h / 24)
    local rh = h % 24
    return rh > 0 and (d .. "d " .. rh .. "h") or (d .. "d")
end

--- Highlight group of a loop row's status dot/meta. Consecutive failures win
--- over the state (except while a round is actively running, where success
--- will reset the counter).
---@param loop pi.Loop
---@return string
local function loop_dot_hl(loop)
    local failures = tonumber(loop.consecutive_failures) or 0
    local state = loop.state or "waiting"
    if failures > 0 and state ~= "running" then
        return "PiLoopsListFailure"
    end
    if state == "running" then
        return "PiLoopsListRunning"
    end
    if state == "waiting" then
        return "PiLoopsListWaiting"
    end
    return "PiLoopsListPaused"
end

---@param loop pi.Loop
---@return string
local function loop_dot(loop)
    local hl = loop_dot_hl(loop)
    if hl == "PiLoopsListFailure" then
        return "✗"
    elseif hl == "PiLoopsListRunning" then
        return "●"
    elseif hl == "PiLoopsListWaiting" then
        return "○"
    end
    return "◌"
end

--- Iteration + state/next-due/elapsed + reason/failures metadata.
---@param loop pi.Loop
---@param now_ms integer
---@return string
local function format_meta(loop, now_ms)
    local parts = {}
    local iterations = tonumber(loop.iterations) or 0
    local max = tonumber(loop.max_iterations)
    local iter_text = max and string.format("%d/%d", iterations, max) or tostring(iterations)
    parts[#parts + 1] = "#" .. iter_text
    local state = loop.state or "waiting"
    if state == "running" then
        parts[#parts + 1] = "running"
        local started = tonumber(loop.last_started_at) or tonumber(loop.created_at) or now_ms
        parts[#parts + 1] = format_duration(math.max(0, now_ms - started))
    elseif state == "paused" then
        parts[#parts + 1] = "paused"
        if type(loop.paused_reason) == "string" and loop.paused_reason ~= "" then
            parts[#parts + 1] = sanitize_text(loop.paused_reason)
        end
    else
        parts[#parts + 1] = "waiting"
        local due = tonumber(loop.next_due_at)
        if due then
            parts[#parts + 1] = due <= now_ms and "due now" or ("next in " .. format_duration(due - now_ms))
        end
    end
    if loop.context == "fresh" then
        parts[#parts + 1] = "context=fresh"
    end
    if type(loop.round_status) == "string" and loop.round_status ~= "" then
        local round_status = sanitize_text(loop.round_status)
        if round_status ~= "" then
            parts[#parts + 1] = "round=" .. round_status
        end
    end
    if type(loop.round_session_id) == "string" and loop.round_session_id ~= "" then
        local round_id = sanitize_text(loop.round_session_id)
        if round_id ~= "" then
            parts[#parts + 1] = "round_id=" .. round_id:sub(1, 8)
        end
    end
    local cron = cron_of(loop)
    if cron ~= "" then
        parts[#parts + 1] = "cron=" .. cron
        local tz = tz_of(loop)
        if tz ~= "" then
            parts[#parts + 1] = "tz=" .. tz
        end
    end
    if loop.self_paced == true then
        parts[#parts + 1] = "pace=auto"
    end
    if type(loop.last_delay_ms) == "number" then
        parts[#parts + 1] = "last_delay=" .. format_duration(loop.last_delay_ms)
    end
    if type(loop.last_delay_source) == "string" and loop.last_delay_source ~= "" then
        local delay_source = sanitize_text(loop.last_delay_source)
        if delay_source ~= "" then
            parts[#parts + 1] = "delay_source=" .. delay_source
        end
    end
    if type(loop.last_delay_reason) == "string" and loop.last_delay_reason ~= "" then
        local delay_reason = sanitize_text(loop.last_delay_reason)
        if delay_reason ~= "" then
            parts[#parts + 1] = "reason=" .. delay_reason
        end
    end
    local source = prompt_source_of(loop)
    if source ~= "" then
        parts[#parts + 1] = "source=" .. source
    end
    local failures = tonumber(loop.consecutive_failures) or 0
    if failures > 0 then
        parts[#parts + 1] = failures == 1 and "1 failure" or (failures .. " failures")
    end
    return table.concat(parts, " · ")
end

--- Truncate `text` to at most `max_width` display cells, appending an
--- ellipsis when anything is dropped.
---@param text string
---@param max_width integer
---@return string
local function truncate_to_width(text, max_width)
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

--- Minimum prompt cells kept when the rich row still carries metadata.
local MIN_FULL_PROMPT_WIDTH = 3

--- Minimum prompt cells treated as a meaningful fragment once metadata and/or
--- the loop id have been dropped; below this the compact fallback is used
--- (width-16 rows leave at most 12 prompt cells, so they stay compact).
local MIN_PROMPT_WIDTH = 13

--- Format one loop row: status dot/spinner, loop id, truncated prompt summary
--- and state metadata. Rows degrade in tiers when narrow: rich (id + prompt +
--- metadata) -> id + prompt -> id dropped, prompt only -> compact status and
--- countdown. Chunks are 0-based byte ranges relative to the un-indented line;
--- the shared shell applies the 2-space indent.
---@param row pi.LoopsRow
---@param tick integer
---@param width integer? window display width (defaults to 80)
---@param now integer? reference time (defaults to the panel clock)
---@return string line
---@return [integer, integer, string][] chunks
function M.format_line(row, tick, width, now)
    tick = tick or 0
    width = width or 80
    now = tonumber(now) or now_ms()
    local loop = row and row.loop or row or {}
    local hl = loop_dot_hl(loop)
    local dot = loop_dot(loop)
    local spinner = loop.state == "running" and M.spinner_frame(tick) or nil
    local prefix = dot .. " " .. (spinner and spinner .. " " or "")
    local id = sanitize_text(loop.id or "?")
    local summary = sanitize_text(loop.prompt or "")
    if summary == "" then
        summary = "(empty prompt)"
    end
    local meta = format_meta(loop, now)
    local sep = " · "
    local max_line_width = width - 2

    if max_line_width <= 0 then
        local empty_chunks = { { 0, 0, hl } }
        if spinner then
            empty_chunks[#empty_chunks + 1] = { 0, 0, "PiLoopsListRunning" }
        end
        empty_chunks[#empty_chunks + 1] = { 0, 0, hl }
        return "", empty_chunks
    end

    ---@param line string
    ---@return fun(start_col: integer, end_col: integer, group: string): [integer, integer, string]
    local function chunk_factory(line)
        local line_len = #line
        return function(start_col, end_col, group)
            start_col = math.max(0, math.min(line_len, math.floor(start_col)))
            end_col = math.max(start_col, math.min(line_len, math.floor(end_col)))
            return { start_col, end_col, group }
        end
    end

    ---@param line string
    ---@return [integer, integer, string][]
    local function prefix_chunks(line)
        local chunk = chunk_factory(line)
        local out = { chunk(0, #dot, hl) }
        if spinner then
            out[#out + 1] = chunk(#dot + 1, #dot + 1 + #spinner, "PiLoopsListRunning")
        end
        return out
    end

    -- Tier 1: keep the rich row (metadata included) when it leaves a minimal
    -- prompt budget.
    local full_budget = max_line_width - vim.fn.strdisplaywidth(prefix .. id .. sep .. sep .. meta)
    if full_budget >= MIN_FULL_PROMPT_WIDTH then
        local shown = truncate_to_width(summary, full_budget)
        local line = prefix .. id .. sep .. shown .. sep .. meta
        if vim.fn.strdisplaywidth(line) <= max_line_width then
            local chunk = chunk_factory(line)
            local chunks = prefix_chunks(line)
            local id_start = #prefix
            local id_end = id_start + #id
            chunks[#chunks + 1] = chunk(id_start, id_end, "PiLoopsListDotDim")
            local summary_start = id_end + #sep
            local summary_end = summary_start + #shown
            chunks[#chunks + 1] = chunk(summary_start, summary_end, "Normal")
            local meta_start = summary_end + #sep
            chunks[#chunks + 1] = chunk(meta_start, #line, hl)
            return line, chunks
        end
    end

    -- Tier 2: drop all metadata before shortening the prompt; keep id + prompt.
    local id_budget = max_line_width - vim.fn.strdisplaywidth(prefix .. id .. sep)
    if id_budget >= MIN_PROMPT_WIDTH then
        local shown = truncate_to_width(summary, id_budget)
        local line = prefix .. id .. sep .. shown
        if vim.fn.strdisplaywidth(line) <= max_line_width then
            local chunk = chunk_factory(line)
            local chunks = prefix_chunks(line)
            local id_start = #prefix
            local id_end = id_start + #id
            chunks[#chunks + 1] = chunk(id_start, id_end, "PiLoopsListDotDim")
            chunks[#chunks + 1] = chunk(id_end + #sep, #line, "Normal")
            return line, chunks
        end
    end

    -- Tier 3: drop the id too; keep prefix + truncated prompt when a meaningful
    -- fragment still fits.
    local prompt_budget = max_line_width - vim.fn.strdisplaywidth(prefix)
    if prompt_budget >= MIN_PROMPT_WIDTH then
        local shown = truncate_to_width(summary, prompt_budget)
        local line = prefix .. shown
        if vim.fn.strdisplaywidth(line) <= max_line_width then
            local chunk = chunk_factory(line)
            local chunks = prefix_chunks(line)
            chunks[#chunks + 1] = chunk(#prefix, #line, "Normal")
            return line, chunks
        end
    end

    -- Tier 4: very narrow panels keep the status dot/spinner and the
    -- state/countdown that matters (waiting due, running elapsed, paused).
    local state = loop.state or "waiting"
    local compact
    if state == "running" then
        local started = tonumber(loop.last_started_at) or tonumber(loop.created_at) or now
        compact = "running " .. format_duration(math.max(0, now - started))
    elseif state == "paused" then
        compact = "paused"
    else
        local due = tonumber(loop.next_due_at)
        if due then
            compact = due <= now and "due now" or ("next in " .. format_duration(due - now))
        else
            compact = "waiting"
        end
    end
    local line = prefix .. compact
    if vim.fn.strdisplaywidth(line) > max_line_width then
        line = truncate_to_width(line, max_line_width)
    end
    local chunk = chunk_factory(line)
    local chunks = prefix_chunks(line)
    chunks[#chunks + 1] = chunk(#prefix, #line, hl)
    return line, chunks
end

--- Dot/meta highlight group for a row (test helper).
---@param row pi.LoopsRow
---@return string
function M.dot_hl(row)
    return loop_dot_hl(row and row.loop or row or {})
end

-- Animation timer -------------------------------------------------------------

local TIMER_MS = 1000
local tick = 0

---@type uv.uv_timer_t?
local timer = nil

---@param tab pi.TabId?
---@return integer?
local function win_for(tab)
    tab = tab or current_tab()
    local win = wins[tab]
    if win and vim.api.nvim_win_is_valid(win) then
        return win
    end
    wins[tab] = nil
    return nil
end

---@return boolean
local function any_win_visible()
    for _, win in pairs(wins) do
        if win and vim.api.nvim_win_is_valid(win) then
            return true
        end
    end
    return false
end

--- Whether any rendered row of `tab` is running or waiting (spinner/countdown
--- ticks).
---@param tab pi.TabId?
---@return boolean
local function rows_need_tick(tab)
    tab = tab or current_tab()
    for _, row in ipairs(rows_by_tab[tab] or {}) do
        local state = row.loop and row.loop.state
        if state == "running" or state == "waiting" then
            return true
        end
    end
    return false
end

---@param t uv.uv_timer_t
---@return boolean
local function timer_is_closing(t)
    if not t then
        return true
    end
    local ok, closing = pcall(t.is_closing, t)
    return not ok or closing == true
end

local function stop_timer()
    local t = timer
    timer = nil
    if not t then
        return
    end
    pcall(t.stop, t)
    if not timer_is_closing(t) then
        pcall(t.close, t)
    end
end

-- Forward declaration: assigned after the close/auto-close helpers exist.
local flush_pending_auto_close

--- Run the 1s animation/countdown timer only while the current tab's panel
--- window is visible and at least one row is running or waiting; stop it
--- otherwise.
local function ensure_timer()
    local tab = current_tab()
    if not win_for(tab) or not rows_need_tick(tab) then
        stop_timer()
        return
    end
    if timer and not timer_is_closing(timer) then
        return
    end
    if timer then
        timer = nil
    end
    local ok_new, candidate = pcall(uv.new_timer)
    if not ok_new or not candidate then
        notify("error", "Loops panel timer unavailable: " .. tostring(candidate))
        return
    end
    local ok_start, start_err = pcall(
        candidate.start,
        candidate,
        TIMER_MS,
        TIMER_MS,
        vim.schedule_wrap(function()
            if not timer or timer_is_closing(timer) then
                return
            end
            local cur = current_tab()
            if not win_for(cur) or not rows_need_tick(cur) then
                stop_timer()
                flush_pending_auto_close()
                return
            end
            tick = tick + 1
            M._render()
            flush_pending_auto_close()
        end)
    )
    if not ok_start then
        if not timer_is_closing(candidate) then
            pcall(candidate.close, candidate)
        end
        notify("error", "Loops panel timer failed to start: " .. tostring(start_err))
        return
    end
    timer = candidate
end

-- Help overlay (?) ------------------------------------------------------------

--- Shortcuts shown by the help overlay: { key(s), description } pairs.
---@type [string, string][]
local HELP_ENTRIES = {
    { "<CR>", "Open the Loop Console" },
    { "o", "Open the loop's current/latest round (read-only)" },
    { "a, i", "Return to chat and type at the prompt's end" },
    { "<Space>", "Pause / resume the loop under the cursor" },
    { "e", "Run the loop under the cursor once now" },
    { "n", "New loop (interactive form)" },
    { "p", "Preview loop details (read-only float)" },
    { "x", "Stop the loop under the cursor (current round continues)" },
    { "R", "Refresh the list" },
    { "q", "Close the list" },
    { "?", "Toggle this help" },
}

--- Help float per list window (shared buffer, per-tab windows).
---@type table<integer, integer>
local help_wins = {}

local augroup = vim.api.nvim_create_augroup("PiLoopsPanel", { clear = true })

---@param list_win integer
local function close_help(list_win)
    local help = help_wins[list_win]
    if help and vim.api.nvim_win_is_valid(help) then
        pcall(vim.api.nvim_win_close, help, true)
    end
    help_wins[list_win] = nil
end

--- Toggle the help overlay listing the panel shortcuts. The float never takes
--- focus and closes automatically with its list window.
---@param list_win integer
local function toggle_help(list_win)
    if not vim.api.nvim_win_is_valid(list_win) then
        return
    end
    local existing = help_wins[list_win]
    if existing and vim.api.nvim_win_is_valid(existing) then
        close_help(list_win)
        return
    end

    local key_width = 0
    for _, entry in ipairs(HELP_ENTRIES) do
        key_width = math.max(key_width, vim.fn.strdisplaywidth(entry[1]))
    end
    local lines = {}
    local width = 0
    for _, entry in ipairs(HELP_ENTRIES) do
        local line = string.format("%-" .. key_width .. "s  %s", entry[1], entry[2])
        lines[#lines + 1] = line
        width = math.max(width, vim.fn.strdisplaywidth(line))
    end
    width = width + 2

    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].filetype = Ft.dialog

    local cfg = Config.options.dialog
    local editor_w = vim.o.columns
    local editor_h = vim.o.lines - vim.o.cmdheight
    local win = vim.api.nvim_open_win(b, false, {
        relative = "editor",
        row = math.max(0, math.floor((editor_h - #lines) / 2)),
        col = math.max(0, math.floor((editor_w - width) / 2)),
        width = width,
        height = #lines,
        style = "minimal",
        border = (cfg and cfg.border) or "rounded",
        title = " loops ",
        title_pos = "center",
        focusable = false,
    })
    vim.wo[win].winhighlight = Highlights.DIALOG_WINHIGHLIGHT
    help_wins[list_win] = win

    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(win),
        once = true,
        desc = "pi: clear loops help float state",
        callback = function()
            help_wins[list_win] = nil
        end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(list_win),
        once = true,
        desc = "pi: close loops help with list window",
        callback = function()
            close_help(list_win)
        end,
    })
end

-- Preview float (p) -----------------------------------------------------------

---@class pi.LoopsPreviewState
---@field win integer
---@field buf integer
---@field loop_id string?

---@type table<integer, pi.LoopsPreviewState>
local previews = {}

---@type table<integer, boolean>
local watched_list_wins = {}

--- Compose the read-only preview: the full prompt, then a metadata block with
--- id/state/interval/iterations/times/failures/reason.
---@param loop pi.Loop
---@param now_ms integer
---@return string[] lines
---@return integer[] meta_lines 1-based line numbers rendered in PiLoopsPreviewMeta
local function preview_content(loop, now_ms)
    local lines = {}
    local prompt = tostring(loop.prompt or "")
    local prompt_lines = vim.split(prompt, "\n", { plain = true })
    if #prompt_lines == 0 then
        prompt_lines = { "" }
    end
    for _, line in ipairs(prompt_lines) do
        lines[#lines + 1] = sanitize_line(line)
    end
    lines[#lines + 1] = ""
    local meta_start = #lines + 1

    ---@param label string
    ---@param value any
    local function add(label, value)
        lines[#lines + 1] = label .. ": " .. tostring(value)
    end

    add("id", loop.id or "?")
    local state = loop.state or "waiting"
    add("state", state)
    add("context", loop.context == "fresh" and "fresh" or "reuse")
    if type(loop.round_status) == "string" and loop.round_status ~= "" then
        local round_status = sanitize_text(loop.round_status)
        if round_status ~= "" then
            add("round status", round_status)
        end
    end
    if type(loop.round_session_id) == "string" and loop.round_session_id ~= "" then
        local round_session = sanitize_text(loop.round_session_id)
        if round_session ~= "" then
            add("round session", round_session)
        end
    end
    if type(loop.round_session_file) == "string" and loop.round_session_file ~= "" then
        local round_file = sanitize_text(loop.round_session_file)
        if round_file ~= "" then
            add("round file", round_file)
        end
    end
    ---@type any
    local raw = loop
    local source = prompt_source_of(loop)
    if source == "" then
        source = "literal"
    end
    add("source", source)
    if type(raw.prompt_path) == "string" and raw.prompt_path ~= "" then
        add("prompt path", sanitize_text(raw.prompt_path))
    end
    if raw.prompt_truncated then
        add("prompt truncated", "yes")
    end
    local cron = cron_of(loop)
    if cron ~= "" then
        add("cron", cron)
        local tz = tz_of(loop)
        if tz ~= "" then
            add("tz", tz)
        end
    else
        local interval_ms = tonumber(loop.interval_ms)
        add("interval", format_duration(interval_ms or 0))
    end
    local until_marker = type(loop.until_marker) == "string" and sanitize_text(loop.until_marker) or ""
    if until_marker ~= "" then
        add("until", until_marker)
    end
    if loop.self_paced == true then
        add("pace", "auto")
    end
    if type(loop.last_delay_ms) == "number" then
        add("last delay", format_duration(loop.last_delay_ms))
    end
    if type(loop.last_delay_source) == "string" and loop.last_delay_source ~= "" then
        local delay_source = sanitize_text(loop.last_delay_source)
        if delay_source ~= "" then
            add("delay source", delay_source)
        end
    end
    if type(loop.last_paced_at) == "number" then
        add("last paced", format_duration(math.max(0, now_ms - loop.last_paced_at)) .. " ago")
    end
    if type(loop.last_delay_reason) == "string" and loop.last_delay_reason ~= "" then
        local delay_reason = sanitize_text(loop.last_delay_reason)
        if delay_reason ~= "" then
            add("delay reason", delay_reason)
        end
    end
    local iterations = tonumber(loop.iterations) or 0
    local max = tonumber(loop.max_iterations)
    add("iterations", max and string.format("%d/%d", iterations, max) or (iterations .. " (unlimited)"))
    local created = tonumber(loop.created_at)
    add("created", created and (format_duration(math.max(0, now_ms - created)) .. " ago") or "—")
    local expires = tonumber(loop.expires_at)
    if expires then
        add("expires", expires <= now_ms and "expired" or ("in " .. format_duration(expires - now_ms)))
    else
        add("expires", "—")
    end
    local due = tonumber(loop.next_due_at)
    if due then
        add("next due", due <= now_ms and "due now" or ("in " .. format_duration(due - now_ms)))
    else
        add("next due", "—")
    end
    if type(loop.next_wall_ms) == "number" then
        local wall = format_wall_utc(loop.next_wall_ms)
        if wall then
            add("next wall", wall)
        end
    end
    local started = tonumber(loop.last_started_at)
    add("last started", started and (format_duration(math.max(0, now_ms - started)) .. " ago") or "—")
    local settled = tonumber(loop.last_settled_at)
    add("last settled", settled and (format_duration(math.max(0, now_ms - settled)) .. " ago") or "—")
    add("consecutive failures", tostring(tonumber(loop.consecutive_failures) or 0))
    local reason = type(loop.paused_reason) == "string" and sanitize_text(loop.paused_reason) or ""
    add("paused reason", reason ~= "" and reason or "—")

    local meta_lines = {}
    for lnum = meta_start, #lines do
        meta_lines[#meta_lines + 1] = lnum
    end
    return lines, meta_lines
end

---@param list_win integer
---@param restore_focus boolean?
local function close_preview(list_win, restore_focus)
    local state = previews[list_win]
    previews[list_win] = nil
    if not state then
        return
    end
    local win = state.win
    local was_current = win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_get_current_win() == win
    if win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
    end
    if restore_focus and was_current and vim.api.nvim_win_is_valid(list_win) then
        pcall(vim.api.nvim_set_current_win, list_win)
    end
end

---@param list_win integer
local function watch_list_win(list_win)
    if watched_list_wins[list_win] then
        return
    end
    watched_list_wins[list_win] = true
    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(list_win),
        once = true,
        desc = "pi: close loops preview with list window",
        callback = function()
            watched_list_wins[list_win] = nil
            close_preview(list_win, false)
        end,
    })
end

--- Toggle the read-only preview float for the loop under the cursor.
---@param list_win integer
local function toggle_preview(list_win)
    if not vim.api.nvim_win_is_valid(list_win) then
        return
    end
    local existing = previews[list_win]
    if existing and vim.api.nvim_win_is_valid(existing.win) then
        close_preview(list_win, true)
        return
    end
    local row = row_under_cursor()
    local loop = row and row.loop
    if not loop then
        notify("info", "No loop on this line")
        return
    end

    local lines, meta_lines = preview_content(loop, now_ms())
    local b = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, b, "pi://loops-preview/" .. tostring(loop.id or "loop"))
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = "pi-loops-preview"
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].modifiable = false
    vim.api.nvim_buf_clear_namespace(b, preview_ns, 0, -1)
    for _, lnum in ipairs(meta_lines) do
        local line = lines[lnum]
        if line and #line > 0 then
            pcall(vim.api.nvim_buf_set_extmark, b, preview_ns, lnum - 1, 0, {
                end_col = #line,
                hl_group = "PiLoopsPreviewMeta",
                priority = 10,
            })
        end
    end

    vim.keymap.set("n", "p", function()
        close_preview(list_win, true)
    end, { buffer = b, nowait = true, desc = "Close loop preview" })
    vim.keymap.set("n", "q", function()
        close_preview(list_win, true)
    end, { buffer = b, nowait = true, desc = "Close loop preview" })

    local width = math.max(1, math.min(math.floor(vim.o.columns * 0.6), math.max(1, vim.o.columns - 2)))
    local height = math.max(
        1,
        math.min(math.floor((vim.o.lines - vim.o.cmdheight - 1) * 0.4), math.max(1, vim.o.lines - vim.o.cmdheight - 2))
    )
    local col = math.max(0, math.floor((vim.o.columns - width) / 2))
    local row_pos = math.max(0, math.floor((vim.o.lines - vim.o.cmdheight - 1 - height) / 2))
    local win = vim.api.nvim_open_win(b, true, {
        relative = "editor",
        width = width,
        height = height,
        row = row_pos,
        col = col,
        style = "minimal",
        border = "rounded",
        title = " loop " .. tostring(loop.id or "") .. " ",
        title_pos = "center",
    })
    vim.wo[win].winhighlight = list_winhighlight()
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].cursorline = false

    previews[list_win] = { win = win, buf = b, loop_id = loop.id }
    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(win),
        once = true,
        desc = "pi: clear loops preview state",
        callback = function()
            local state = previews[list_win]
            if state and state.win == win then
                previews[list_win] = nil
            end
        end,
    })
    watch_list_win(list_win)
end

-- Actions ---------------------------------------------------------------------

--- Open the Loop Console for the current tab's session.
local function open_loop_console()
    local session = current_session()
    local ok, Console = pcall(require, "pi.ui.loop_console")
    if not ok or type(Console) ~= "table" or type(Console.open) ~= "function" then
        notify("warn", "Loop Console unavailable")
        return
    end
    Console.open(session)
end

--- Open the loop's current/latest round read-only in the subsession viewer.
local function open_current_round()
    local row = row_under_cursor()
    local loop = row and row.loop
    local session = current_session()
    if not loop or not session then
        notify("info", "No loop on this line")
        return
    end
    local Loop = loop_api()
    local round = nil
    if Loop and type(Loop.rounds) == "function" then
        local ok, rounds = pcall(Loop.rounds, session, loop.id)
        if ok and type(rounds) == "table" and type(rounds[1]) == "table" then
            round = rounds[1]
        end
    end
    if not round then
        local has_id = type(loop.round_session_id) == "string" and loop.round_session_id ~= ""
        local has_file = type(loop.round_session_file) == "string" and loop.round_session_file ~= ""
        if has_id or has_file then
            round = {
                loop_id = loop.id,
                iteration = loop.iterations,
                round_session_id = loop.round_session_id,
                round_session_file = loop.round_session_file,
                title = loop.title,
                status = loop.round_status or (loop.state == "running" and "running" or "completed"),
            }
        end
    end
    if not round then
        notify("info", "No round to open for loop " .. tostring(loop.id))
        return
    end
    local ok, Viewer = pcall(require, "pi.ui.subsession_viewer")
    if not ok or type(Viewer) ~= "table" or type(Viewer.open_round) ~= "function" then
        notify("warn", "Subsession viewer unavailable")
        return
    end
    local call_ok, result = pcall(Viewer.open_round, round, { cwd = session.cwd })
    if not call_ok then
        notify("warn", "Failed to open loop round: " .. tostring(result))
    end
end

--- Close the panel and return to the session chat (prompt start, or insert at
--- the prompt's end for `a`/`i`).
---@param at_end boolean
local function return_to_chat(at_end)
    local session = current_session()
    M.close()
    local chat = session and session.chat
    local method = at_end and "ensure_shown_and_focus_prompt_at_end" or "ensure_shown_and_focus_prompt"
    if chat and type(chat[method]) == "function" then
        local ok, err = pcall(chat[method], chat)
        if not ok then
            notify("warn", tostring(err))
        end
    else
        notify("info", "No active session")
    end
end

---@return pi.Loop?, pi.Session?
local function loop_under_cursor()
    local tab = current_tab()
    local row = row_under_cursor()
    if not row or not row.loop then
        notify("info", "No loop on this line")
        return nil, nil
    end
    local session = session_for_tab(tab)
    if not session then
        notify("warn", "No active session")
        return nil, nil
    end
    return row.loop, session
end

--- Invoke one core control action (`pause`, `resume`, `run_now`, `stop`).
---@param name string
---@param session pi.Session
---@param loop pi.Loop
---@return any
local function invoke_loop_action(name, session, loop)
    local Loop = loop_api()
    if not Loop or type(Loop[name]) ~= "function" then
        notify("warn", "Loop control is unavailable")
        return nil
    end
    local ok, res, err = pcall(Loop[name], session, loop.id)
    if not ok then
        notify("error", tostring(res))
        return nil
    end
    if err then
        notify("warn", tostring(err))
        return nil
    end
    return res
end

local function pause_or_resume_under_cursor()
    local loop, session = loop_under_cursor()
    if not loop or not session then
        return
    end
    local name = loop.state == "paused" and "resume" or "pause"
    if invoke_loop_action(name, session, loop) then
        M.request_refresh(current_tab())
    end
end

---@param name string
local function run_action_under_cursor(name)
    local loop, session = loop_under_cursor()
    if not loop or not session then
        return
    end
    if invoke_loop_action(name, session, loop) then
        M.request_refresh(current_tab())
    end
end

local function stop_under_cursor()
    local loop, session = loop_under_cursor()
    if not loop or not session then
        return
    end
    local choice =
        vim.fn.confirm("Stop loop " .. tostring(loop.id) .. "?\nThe current running round continues.", "&Yes\n&No", 2)
    if choice ~= 1 then
        return
    end
    if invoke_loop_action("stop", session, loop) then
        M.request_refresh(current_tab())
    end
end

--- Open the interactive Loop Builder form for the current tab's session.
local function new_loop_form()
    local session = current_session()
    if not session then
        notify("warn", "No active session")
        return
    end
    require("pi.ui.loop_form").open({ session = session })
end

-- Buffer & windows ------------------------------------------------------------

--- Toggle `target`'s modifiable flag around `fn`, always restoring the
--- original value; returns pcall-like `ok, err` without raising.
---@param target integer
---@param fn fun()
---@return boolean ok
---@return any err
local function with_modifiable(target, fn)
    local prev = vim.bo[target].modifiable
    vim.bo[target].modifiable = true
    local ok, err = xpcall(fn, function(e)
        return e
    end)
    pcall(function()
        vim.bo[target].modifiable = prev
    end)
    if not ok then
        return false, err
    end
    return true
end

---@return integer
local function ensure_buf()
    if buf and vim.api.nvim_buf_is_valid(buf) then
        return buf
    end
    buf = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, buf, "pi://loops")
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].buflisted = false
    vim.bo[buf].filetype = "pi-loops"
    vim.bo[buf].undolevels = -1
    vim.bo[buf].modifiable = false

    local map_opts = { buffer = buf, nowait = true }
    ---@param lhs string
    ---@param rhs function
    ---@param desc string
    local function map(lhs, rhs, desc)
        vim.keymap.set("n", lhs, rhs, vim.tbl_extend("force", map_opts, { desc = desc }))
    end
    map("<CR>", open_loop_console, "Open the Loop Console")
    map("o", open_current_round, "Open the loop's current/latest round (read-only)")
    map("a", function()
        return_to_chat(true)
    end, "Return to chat and type at the prompt's end")
    map("i", function()
        return_to_chat(true)
    end, "Return to chat and type at the prompt's end")
    map("<Space>", pause_or_resume_under_cursor, "Pause / resume the loop under the cursor")
    map("e", function()
        run_action_under_cursor("run_now")
    end, "Run the loop under the cursor once now")
    map("n", new_loop_form, "New loop (interactive form)")
    map("p", function()
        toggle_preview(vim.api.nvim_get_current_win())
    end, "Preview loop details (read-only float)")
    map("x", stop_under_cursor, "Stop the loop under the cursor (current round continues)")
    map("R", function()
        M._render()
    end, "Refresh the list")
    map("q", function()
        M.close()
    end, "Close the list")
    map("?", function()
        toggle_help(vim.api.nvim_get_current_win())
    end, "Toggle this help")
    return buf
end

---@param win integer
local function set_list_win_opts(win)
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].foldenable = false
    vim.wo[win].list = false
    vim.wo[win].spell = false
    vim.wo[win].cursorline = true
    vim.wo[win].winfixbuf = true
end

--- Open the panel (or focus the existing window) in the current tab.
--- `how` is "auto" when triggered by on_loop_change, else nil/manual.
---@param how? "auto"|"manual"
---@return integer?
local function open_panel(how)
    local tab = current_tab()
    if not vim.api.nvim_tabpage_is_valid(tab) then
        return nil
    end
    local existing = win_for(tab)
    if existing then
        pcall(vim.api.nvim_set_current_win, existing)
        if how ~= "auto" then
            M._render()
        end
        return existing
    end

    local b = ensure_buf()
    local cfg = panel_cfg()
    local column = Workspace.column_for(tab, cfg.position) or "right"
    local win = Workspace.claim_panel(tab, "loops", b, {
        edge = column,
        width = cfg.width,
        weight = weight_from_height(cfg.height),
        order = cfg.order,
        configure = function(w)
            set_list_win_opts(w)
            vim.wo[w].winfixwidth = true
        end,
    })
    if not win or not vim.api.nvim_win_is_valid(win) then
        return nil
    end
    wins[tab] = win
    if how ~= "auto" then
        auto_opened[tab] = false
    end

    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(win),
        once = true,
        desc = "pi: clear loops panel window state",
        callback = function()
            for open_tab, w in pairs(wins) do
                if w == win then
                    wins[open_tab] = nil
                    rows_by_tab[open_tab] = nil
                    auto_opened[open_tab] = nil
                    pending_auto_close[open_tab] = nil
                end
            end
            close_help(win)
            close_preview(win, false)
            if not any_win_visible() then
                stop_timer()
            end
        end,
    })

    M._render(tab)
    if #(rows_by_tab[tab] or {}) > 0 and vim.api.nvim_win_is_valid(win) then
        local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
        if ok and cursor[1] <= HEADER_LINES then
            pcall(vim.api.nvim_win_set_cursor, win, { HEADER_LINES + 1, 0 })
        end
    end
    if how ~= "auto" then
        pcall(vim.api.nvim_set_current_win, win)
    end
    return win
end

--- Open (or focus) the loops panel in the current tab.
function M.open()
    return open_panel("manual")
end

--- Close the loops panel in `tab` (no-op when absent). Safe for a background
--- tab: closing a window never touches the current tabpage or focus.
---@param tab pi.TabId?
function M.close_tab(tab)
    tab = tab or current_tab()
    local win = win_for(tab)
    wins[tab] = nil
    rows_by_tab[tab] = nil
    auto_opened[tab] = nil
    pending_auto_close[tab] = nil
    if win then
        close_help(win)
        close_preview(win, false)
    end
    if vim.api.nvim_tabpage_is_valid(tab) then
        pcall(Workspace.release_panel, tab, "loops")
    end
    if not any_win_visible() then
        stop_timer()
    end
end

--- Close the loops panel in the current tab (no-op when absent).
function M.close()
    M.close_tab(current_tab())
end

--- Toggle the loops panel in the current tab.
function M.toggle()
    if win_for(current_tab()) then
        M.close()
    else
        M.open()
    end
end

--- True when the current window is the loops panel or its preview float.
---@return boolean
function M.has_focus()
    local win = vim.api.nvim_get_current_win()
    if not vim.api.nvim_win_is_valid(win) then
        return false
    end
    for _, list_win in pairs(wins) do
        if list_win == win then
            return true
        end
    end
    for _, state in pairs(previews) do
        if state.win == win then
            return true
        end
    end
    local b = vim.api.nvim_win_get_buf(win)
    if buf and vim.api.nvim_buf_is_valid(buf) and b == buf then
        return true
    end
    local ft = vim.bo[b].filetype
    return ft == "pi-loops" or ft == "pi-loops-preview"
end

--- The loops panel window open in `tab` (nil when none), or the current tab
--- when omitted.
---@param tab pi.TabId?
---@return integer?
function M.win(tab)
    return win_for(tab)
end

--- Flush deferred auto-closes once focus leaves the panel. Closes only panels
--- that were auto-opened and whose session still has no loops.
flush_pending_auto_close = function()
    if not next(pending_auto_close) then
        return
    end
    if M.has_focus() then
        return
    end
    local tabs = {}
    for tab in pairs(pending_auto_close) do
        tabs[#tabs + 1] = tab
    end
    for _, tab in ipairs(tabs) do
        pending_auto_close[tab] = nil
        if auto_opened[tab] and win_for(tab) then
            if not session_has_loops(session_for_tab(tab)) then
                M.close_tab(tab)
            end
        end
    end
end

vim.api.nvim_create_autocmd({ "WinLeave", "WinClosed" }, {
    group = augroup,
    desc = "pi: flush deferred loops panel auto-close",
    callback = function()
        vim.schedule(function()
            flush_pending_auto_close()
        end)
    end,
})

vim.api.nvim_create_autocmd({ "TabEnter", "VimResized" }, {
    group = augroup,
    desc = "pi: refresh the loops panel for the entered or resized tab",
    callback = function()
        vim.schedule(function()
            if not buf or not vim.api.nvim_buf_is_valid(buf) then
                return
            end
            local tab = current_tab()
            if win_for(tab) then
                M._render(tab)
            end
            flush_pending_auto_close()
        end)
    end,
})

vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    desc = "pi: stop the loops panel timer on exit",
    callback = function()
        stop_timer()
    end,
})

-- Rendering -------------------------------------------------------------------

--- Mark the status dot of every running row with PiLoopsListCurrent in the
--- dedicated `pi-loops-current` namespace.
---@param rows pi.LoopsRow[]
local function refresh_current_markers(rows)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    pcall(vim.api.nvim_buf_clear_namespace, buf, current_ns, 0, -1)
    for i, row in ipairs(rows) do
        if row.loop and row.loop.state == "running" then
            local lnum = i + HEADER_LINES
            local start_col = math.max(0, (row.marker_col or 3) - 1)
            local line = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
            local end_col = math.min(#line, start_col + (row.marker_len or 1))
            if end_col > start_col then
                pcall(vim.api.nvim_buf_set_extmark, buf, current_ns, lnum - 1, start_col, {
                    end_col = end_col,
                    hl_group = "PiLoopsListCurrent",
                    priority = 20,
                })
            end
        end
    end
end

--- Rebuild the shared buffer from `tab`'s session live loop list (defaults to
--- the current tab so the shared buffer always reflects the tab being viewed).
---@param tab? pi.TabId
function M._render(tab)
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    tab = tab or current_tab()
    if not vim.api.nvim_tabpage_is_valid(tab) then
        tab = current_tab()
    end

    local session = session_for_tab(tab)
    local list = list_loops(session)
    local rows = {}
    local active, paused = 0, 0
    for _, loop in ipairs(list) do
        if type(loop) == "table" then
            rows[#rows + 1] = { loop = loop }
            if loop.state == "paused" then
                paused = paused + 1
            else
                active = active + 1
            end
        end
    end
    rows_by_tab[tab] = rows

    local metric = nil
    if #rows > 0 then
        if active > 0 and paused > 0 then
            metric = string.format("%d active · %d paused", active, paused)
        elseif active > 0 then
            metric = string.format("%d active", active)
        else
            metric = string.format("%d paused", paused)
        end
    end

    local empty = nil
    if #rows == 0 then
        empty = session == nil and EMPTY_NO_SESSION or EMPTY_NO_LOOPS
    end

    local win = win_for(tab)
    local win_width = win and vim.api.nvim_win_get_width(win) or resolve_panel_width(panel_cfg().width or 0.2)
    local width = math.max(1, win_width)
    local empty_width = width

    local now = now_ms()
    ---@type pi.PanelRow[]
    local row_specs = {}
    for i, row in ipairs(rows) do
        local line, chunks = M.format_line(row, tick, width, now)
        row_specs[i] = { line = line, chunks = chunks }
    end

    local header = PanelHeader.build(
        vim.tbl_extend("force", TITLE_SPEC, { metric = metric, empty = empty, width = empty_width }),
        row_specs
    )
    local lines = header.lines
    local line_chunks = header.chunks
    -- The shared shell does not shrink the title line; a very narrow panel
    -- still guarantees no header or row line exceeds the window width.
    for i, line in ipairs(lines) do
        if vim.fn.strdisplaywidth(line) > width then
            local truncated = truncate_to_width(line, width)
            lines[i] = truncated
            local chunks = line_chunks[i]
            if chunks then
                for _, chunk in ipairs(chunks) do
                    chunk[1] = math.min(chunk[1], #truncated)
                    chunk[2] = math.min(chunk[2], #truncated)
                    if chunk[2] < chunk[1] then
                        chunk[2] = chunk[1]
                    end
                end
            end
        end
    end

    -- Marker column of each row's first chunk (the status dot after the
    -- panel shell's 2-space indent).
    for i, row in ipairs(rows) do
        local chunks = line_chunks[header.header_lines + i]
        if chunks and chunks[1] then
            row.marker_col = chunks[1][1] + 1
            row.marker_len = chunks[1][2] - chunks[1][1]
        end
    end

    local ok, err = with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        for lnum, chunks in pairs(line_chunks) do
            for _, chunk in ipairs(chunks) do
                pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, chunk[1], {
                    end_col = chunk[2],
                    hl_group = chunk[3],
                    priority = 10,
                })
            end
        end
        refresh_current_markers(rows)
    end)
    if not ok then
        notify("warn", "Loops panel render failed: " .. tostring(err))
        return
    end

    -- Keep cursors inside the (possibly shrunk) buffer.
    for _, tab_win in pairs(wins) do
        if tab_win and vim.api.nvim_win_is_valid(tab_win) then
            local cursor_ok, cursor = pcall(vim.api.nvim_win_get_cursor, tab_win)
            if cursor_ok and cursor[1] > #lines then
                pcall(vim.api.nvim_win_set_cursor, tab_win, { math.max(1, #lines), 0 })
            end
        end
    end

    ensure_timer()
end

--- Coalesced live redraw for `tab` (defaults to the current tab); no-op
--- unless that tab is current and its list window is visible.
---@param tab? pi.TabId
function M.request_refresh(tab)
    if refresh_scheduled then
        return
    end
    refresh_scheduled = true
    local gen = generation
    local target = tab or current_tab()
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        refresh_scheduled = false
        if target == current_tab() and win_for(target) then
            M._render(target)
        end
    end)
end

-- Loop change hook ------------------------------------------------------------

---@param session pi.Session
---@param no_auto_open? boolean
local function handle_loop_change(session, no_auto_open)
    local tab = current_tab()
    local current = session_for_tab(tab)
    local is_current = same_session(current, session)
    local has_loops = session_has_loops(session)

    if is_current then
        M.request_refresh(tab)
    end

    local cfg = panel_cfg()
    if has_loops then
        if is_current then
            pending_auto_close[tab] = nil
            if not win_for(tab) and cfg.auto_open and not no_auto_open then
                local prev = vim.api.nvim_get_current_win()
                local win = open_panel("auto")
                if win then
                    auto_opened[tab] = true
                    if vim.api.nvim_win_is_valid(prev) then
                        pcall(vim.api.nvim_set_current_win, prev)
                    end
                end
            end
        end
        return
    end

    local to_close = {}
    for open_tab, win in pairs(wins) do
        if
            win
            and vim.api.nvim_win_is_valid(win)
            and auto_opened[open_tab]
            and same_session(session_for_tab(open_tab), session)
        then
            to_close[#to_close + 1] = open_tab
        end
    end
    for _, open_tab in ipairs(to_close) do
        if open_tab == current_tab() and M.has_focus() then
            pending_auto_close[open_tab] = true
        else
            M.close_tab(open_tab)
        end
    end
end

--- Called by core `pi.loop` after every loop state change. Refreshes the
--- current tab's panel when `session` is its session, auto-opens the current
--- tab's panel when enabled, and auto-closes an auto-opened panel once its
--- last loop is gone (deferring while focused, flushed on WinLeave/WinClosed).
--- `opts.no_auto_open = true` still refreshes rows/state but suppresses
--- auto-opening the panel for a newly appearing loop (used by restore).
---@param session pi.Session
---@param opts? { no_auto_open?: boolean }
function M.on_loop_change(session, opts)
    if type(session) ~= "table" then
        return
    end
    local no_auto_open = type(opts) == "table" and opts.no_auto_open == true
    local gen = generation
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        handle_loop_change(session, no_auto_open)
    end)
end

-- Test hooks ------------------------------------------------------------------

--- Test hook: lines above the rows (row i renders at buffer line i + N).
---@return integer
function M._header_lines()
    return HEADER_LINES
end

--- Test hook: rows of the last render for `tab` (defaults to current tab).
---@param tab? pi.TabId
---@return pi.LoopsRow[]
function M._rows(tab)
    tab = tab or current_tab()
    return rows_by_tab[tab] or {}
end

--- Test hook: the help-overlay shortcut table.
---@return [string, string][]
function M._help_entries()
    return HELP_ENTRIES
end

--- Test hook: override the session resolver used for a tab (nil restores the
--- session manager). Cleared by `M._reset()`.
---@param fn (fun(tab: pi.TabId): pi.Session?)?
function M._set_session_resolver(fn)
    session_resolver = type(fn) == "function" and fn or nil
end

--- Test hook: whether the animation/countdown timer is currently armed.
---@return boolean
function M._timer_active()
    return timer ~= nil and not timer_is_closing(timer)
end

--- Test hook: set the animation tick (drives spinner frame selection).
---@param value integer
function M._set_tick(value)
    tick = tonumber(value) or 0
end

--- Test hook: drop all module state, close help/preview floats and panel
--- windows, stop timers, release sidebar claims and delete the shared buffer.
function M._reset()
    generation = generation + 1
    stop_timer()

    local help_keys = {}
    for list_win in pairs(help_wins) do
        help_keys[#help_keys + 1] = list_win
    end
    for _, list_win in ipairs(help_keys) do
        close_help(list_win)
    end

    local preview_keys = {}
    for list_win in pairs(previews) do
        preview_keys[#preview_keys + 1] = list_win
    end
    for _, list_win in ipairs(preview_keys) do
        close_preview(list_win, false)
    end

    local open = {}
    for tab, win in pairs(wins) do
        open[#open + 1] = { tab, win }
        wins[tab] = nil
        auto_opened[tab] = nil
        pending_auto_close[tab] = nil
    end
    for _, item in ipairs(open) do
        local tab, win = item[1], item[2]
        close_help(win)
        close_preview(win, false)
        if win and vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_close, win, true)
        end
        if vim.api.nvim_tabpage_is_valid(tab) then
            pcall(Workspace.release_panel, tab, "loops")
        end
    end

    wins = {}
    auto_opened = {}
    pending_auto_close = {}
    watched_list_wins = {}
    if buf and vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    buf = nil
    rows_by_tab = {}
    refresh_scheduled = false
    tick = 0
    session_resolver = nil
end

return M
