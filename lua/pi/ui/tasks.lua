--- Background tasks panel (:PiTasks) — a live list of background bash tasks.
---
--- One shared scratch buffer lists the tasks known to pi.tasks (running
--- first, then newest terminal), one row per task: status dot, spinner,
--- command summary and an `id · duration` subtitle. The container is the
--- shared panel shell (lua/pi/ui/panel_header.lua): a blank spacer, the dimmed
--- `  <icon> Tasks · <n> running · <m> finished` title, a blank spacer, then
--- every row with the same 2-space indent; an empty list keeps the bare
--- `Tasks` title and shows a dim `  no tasks` placeholder instead of the rows.
--- By default the
--- list is scoped to the current tab's session; `A` toggles the all-tasks
--- view, where rows owned by another session render dimmed with a `#tab`
--- prefix in the subtitle. The buffer is global: each tab that opens the
--- panel gets its own window on the same buffer, so a single redraw updates
--- every view at once. Window geometry is per-tab.
---
--- The panel is a straight adaptation of the sessions overview
--- (lua/pi/ui/sessions.lua): same shared-buffer model, same blink/spinner
--- timers (running only while a window is visible), same coalesced
--- request_refresh(), same help overlay and current-row marker mechanics.
--- Differences: rows come from pi.tasks instead of the session manager, the
--- row set is filtered to the current tab's session (with `A` as the escape
--- hatch to every task), the current-row marker covers the running tasks of
--- the current session only, and a 1s duration timer keeps running `mm:ss`
--- clocks and the spinner frame ticking.

local M = {}

local Config = require("pi.config")
local Ft = require("pi.filetypes")
local Highlights = require("pi.ui.highlights")
local PanelHeader = require("pi.ui.panel_header")
local Workspace = require("pi.ui.workspace")
local Tasks = require("pi.tasks")
local Ansi = require("pi.ui.chat.ansi")

local ns = vim.api.nvim_create_namespace("pi-tasks-list")

---@param text any
---@return string
local function sanitize_text(text)
    if type(text) ~= "string" then
        text = text == nil and "" or tostring(text)
    end
    return (Ansi.strip(text):gsub("[\r\n]+", " "))
end

local uv = vim.uv or vim.loop

--- Render-time extensions to a pi.TasksRow (the row class is owned by
--- pi.tasks): the byte range of the status dot, for the window-local
--- running-row marker (matchaddpos).
---@class pi.TasksRow
---@field marker_col integer? 1-based byte column of the status dot
---@field marker_len integer? byte length of the status dot glyph

---@type integer? shared list buffer
local buf = nil

---@type table<pi.TabId, integer> list window per tab
local wins = {}

--- The panel's header shell (pi.ui.panel_header): 2-space indent, icon, name
--- and the running/finished metric — the same container as :PiTodo and
--- :PiCompactions. Only the metric changes per render.
---@type pi.PanelSpec
local TITLE_SPEC = {
    name = "Tasks",
    noun = "tasks",
    -- nf-dev-terminal, by codepoint so the PUA glyph never gets lost in edits
    icon = vim.fn.nr2char(0xE795, 1),
}

--- Task row `i` lives at buffer line `i + HEADER_LINES`; the header lines
--- never enter `rows`.
local HEADER_LINES = PanelHeader.header_lines(TITLE_SPEC)

---@type pi.TasksRow[] rows of the last render (index == row order; the
--- buffer line of row i is i + HEADER_LINES)
local rows = {}

---@type boolean
local refresh_scheduled = false

--- When true the panel lists every task regardless of owner; false (the
--- default) limits the list to the tasks of the current tab's session.
---@type boolean
local show_all = false

--- Resolver override for specs (see M._set_session_resolver): returns the
--- current tab's session id, or nil when the tab has no session.
---@type (fun(): string?)?
local session_resolver = nil

---@return pi.TabId
local function current_tab()
    return vim.api.nvim_get_current_tabpage()
end

--- Session id of the current tab's session, or nil when the tab has none —
--- the panel then falls back to showing every task. The session manager is
--- lazy-required (same pattern as resolve_mode below) to keep the module
--- graph acyclic; a failing require degrades to "no session".
---@return string?
local function current_session_id()
    if session_resolver then
        return session_resolver()
    end
    local ok, Sessions = pcall(require, "pi.sessions.manager")
    if not ok then
        return nil
    end
    local session = Sessions.get_for_tab(current_tab())
    return session and session.id or nil
end

-- Panel config ----------------------------------------------------------------

--- Panel configuration with defensive defaults: the config/highlights half of
--- this feature may not have landed yet, so every lookup degrades to the
--- frozen contract values.
---@return { mode: "follow"|"side"|"float", position: string, width: number, height: integer, order?: number, open_with_chat?: boolean }
local function panel_cfg()
    ---@type table
    local defaults = { mode = "follow", position = "right", width = 40, height = 12 }
    return vim.tbl_deep_extend("keep", Config.options.tasks_panel or {}, defaults)
end

--- Resolve a panel width spec into cells: a column count when >= 1, a fraction
--- of the editor width when < 1 (the shipped `tasks_panel.width` is 0.2).
---@param spec number
---@return integer
local function resolve_panel_width(spec)
    if spec < 1 then
        return math.max(1, math.floor(vim.o.columns * spec))
    end
    return math.max(1, math.floor(spec))
end

--- Window-local highlight chain: prefers the tasks-specific chain, falling
--- back to the sessions list chain (same value shape) when undefined.
---@return string
local function list_winhighlight()
    return Highlights.TASKS_LIST_WINHIGHLIGHT or Highlights.SESSIONS_LIST_WINHIGHLIGHT
end

-- Formatting ------------------------------------------------------------------

--- Spinner frames for running tasks (same braille set as the sessions list).
local SPINNER_FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

--- Spinner frame at an animation tick (pure; drives the test hook too).
---@param tick integer
---@return string
function M.spinner_frame(tick)
    return SPINNER_FRAMES[(tick % #SPINNER_FRAMES) + 1]
end

--- `mm:ss` clock for a running duration; hours grow a `h:mm:ss` prefix.
---@param ms integer
---@return string
local function format_duration(ms)
    local s = math.max(0, math.floor(ms / 1000))
    if s >= 3600 then
        return string.format("%d:%02d:%02d", math.floor(s / 3600), math.floor((s % 3600) / 60), s % 60)
    end
    return string.format("%02d:%02d", math.floor(s / 60), s % 60)
end

--- Relative age of a finished task from its end_time (`3m ago`).
---@param ms integer
---@return string
local function format_ago(ms)
    local s = math.max(0, math.floor(ms / 1000))
    if s < 60 then
        return s .. "s ago"
    end
    local m = math.floor(s / 60)
    if m < 60 then
        return m .. "m ago"
    end
    local h = math.floor(m / 60)
    if h < 24 then
        return h .. "h ago"
    end
    return math.floor(h / 24) .. "d ago"
end

--- Highlight group of a row's status dot at a given animation tick. Running
--- blinks every tick; failure is a steady red, success/stopped/unknown a dim ◌.
---@param row pi.TasksRow
---@param tick integer
---@return string
function M.dot_hl(row, tick)
    local status = row.task.status
    if status == "running" then
        return tick % 2 == 0 and "PiTasksListRunning" or "PiTasksListDotDim"
    end
    if status == "failed" then
        return "PiTasksListFailure"
    end
    if status == "completed" then
        return "PiTasksListSuccess"
    end
    if status == "unknown" then
        return "PiTasksListUnknown"
    end
    return "PiTasksListStopped"
end

--- Format a row: the status dot at the left edge, a spinner while running,
--- the (truncated) command summary, then the `id · duration` subtitle —
--- the dot already carries the status, so the subtitle stays metadata-only.
--- Running rows show a live `mm:ss` duration; terminal rows show
--- the age since end_time (`3m ago`). A row owned by a different known
--- session than `current_session_id` is "foreign": its command summary
--- renders dimmed and the subtitle gains a `#tab` ownership prefix.
--- Chunks are byte ranges: { col_start, col_end, hl_group }, relative to
--- the un-indented line — the renderer prefixes the 2-space indent and
--- shifts every chunk (see _render).
---@param row pi.TasksRow
---@param tick integer
---@param width integer? window display width (defaults to 80); the summary
--- budget is width - 2, leaving room for the row's 2-space indent
---@param now_ms integer? reference time for relative ages (defaults to uv.now())
---@param current_session_id string? owning session of the panel's tab; nil disables foreign-row rendering
---@return string line
---@return [integer, integer, string][] chunks 0-based byte ranges, relative
---   to `line` (the shell indent is applied by pi.ui.panel_header)
function M.format_line(row, tick, width, now_ms, current_session_id)
    width = width or 80
    now_ms = now_ms or uv.now()
    local task = row.task
    local running = task.status == "running"
    local dot = (task.status == "completed" or task.status == "stopped" or task.status == "unknown") and "◌" or "●"
    local spinner = running and M.spinner_frame(tick) or nil
    local foreign = current_session_id ~= nil and task.session_id ~= nil and task.session_id ~= current_session_id

    local subtitle = task.id
    if foreign and task.tab then
        subtitle = "#" .. task.tab .. " · " .. subtitle
    end
    if row.duration_ms then
        local time
        if running then
            time = format_duration(row.duration_ms)
        elseif task.end_time then
            time = format_ago(now_ms - task.end_time)
        else
            time = format_duration(row.duration_ms)
        end
        subtitle = subtitle .. " · " .. time
    end
    -- A finished task whose report is waiting for the next user prompt says so
    -- (`held (cache)`): the wake gate spends no turn on it, so the row is the
    -- only place the user can see that the result is sitting there undelivered.
    if task.held_reason then
        subtitle = subtitle .. " · held (" .. task.held_reason .. ")"
    end
    -- The reaper collects logs by age; this flag says the user already did it,
    -- so `o` / `p` on the row is explained instead of reading as broken output.
    if task.log_removed then
        subtitle = subtitle .. " · log removed"
    end
    subtitle = sanitize_text(subtitle)

    local prefix = dot .. " " .. (spinner and spinner .. " " or "")
    local sep = " · "
    -- Rows render with a 2-space indent, so the available width for the
    -- content is the window width minus the indent.
    local budget = width
        - 2
        - vim.fn.strdisplaywidth(prefix)
        - vim.fn.strdisplaywidth(sep)
        - vim.fn.strdisplaywidth(subtitle)
    if budget < 1 then
        budget = 1
    end
    local summary = sanitize_text(task.command):gsub("%s+", " ")
    if vim.fn.strdisplaywidth(summary) > budget then
        summary = vim.fn.strcharpart(summary, 0, math.max(1, budget - 1)) .. "…"
    end

    local line = prefix .. summary .. sep .. subtitle
    local chunks = {
        { 0, #dot, M.dot_hl(row, tick) },
    }
    local text_start = #prefix
    local summary_end = text_start + #summary
    local subtitle_start = summary_end + #sep
    table.insert(chunks, { text_start, subtitle_start, foreign and "PiTasksListDotDim" or "Normal" })
    table.insert(chunks, { subtitle_start, #line, "PiTasksListDotDim" })
    if spinner then
        table.insert(chunks, 2, { #dot + 1, text_start - 1, "PiTasksListSpinner" })
    end
    return line, chunks
end

-- Animation timers ------------------------------------------------------------

--- Dot blink phase; drives both the running-dot blink and the marker.
local blink_tick = 0
---@type uv.uv_timer_t?
local blink_timer = nil

--- Spinner/duration phase; drives the braille frame of running rows.
local spinner_tick = 0
---@type uv.uv_timer_t?
local spinner_timer = nil

---@return boolean
local function any_win_visible()
    for _, win in pairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            return true
        end
    end
    return false
end

---@return boolean whether any row is still running
local function has_running_row()
    for _, row in ipairs(rows) do
        if row.task.status == "running" then
            return true
        end
    end
    return false
end

local function stop_blink()
    if not blink_timer then
        return
    end
    pcall(blink_timer.stop, blink_timer)
    if not blink_timer:is_closing() then
        blink_timer:close()
    end
    blink_timer = nil
end

--- Run the dot blink timer only while a running row is on screen.
--- Tabs whose auto-close fired while the panel had focus: the close is
--- deferred until focus leaves, so a panel the user is reading is never
--- yanked away.
---@type table<integer, boolean>
local pending_auto_close = {}

--- Flush deferred auto-closes: close every pending panel once the user is
--- no longer looking at any panel window. Module-table lookups only, so
--- this is safe to define before the window helpers.
local function flush_pending_auto_close()
    if not next(pending_auto_close) then
        return
    end
    -- has_focus() is about the current window, so one check covers all
    -- pending tabs.
    if M.has_focus() then
        return
    end
    for tab, _ in pairs(pending_auto_close) do
        pending_auto_close[tab] = nil
        M.close_tab(tab)
    end
end

local function ensure_blink()
    if not any_win_visible() or not has_running_row() then
        stop_blink()
        return
    end
    if blink_timer and not blink_timer:is_closing() then
        return
    end
    blink_timer = assert(uv.new_timer())
    blink_timer:start(
        500,
        500,
        vim.schedule_wrap(function()
            if not any_win_visible() or not has_running_row() then
                vim.schedule(stop_blink)
                return
            end
            blink_tick = blink_tick + 1
            M._render()
        end)
    )
end

local function stop_spinner()
    if not spinner_timer then
        return
    end
    pcall(spinner_timer.stop, spinner_timer)
    if not spinner_timer:is_closing() then
        spinner_timer:close()
    end
    spinner_timer = nil
end

--- Run the 1s duration timer while the panel is visible and any row exists:
--- it keeps the `mm:ss` clocks and spinner frames of running rows advancing,
--- and ticks the relative age (`3m ago`) of finished ones so it never
--- freezes at the moment the task ended.
local function ensure_spinner()
    if not any_win_visible() or #rows == 0 then
        stop_spinner()
        return
    end
    if spinner_timer and not spinner_timer:is_closing() then
        return
    end
    spinner_timer = assert(uv.new_timer())
    spinner_timer:start(
        1000,
        1000,
        vim.schedule_wrap(function()
            if not any_win_visible() or #rows == 0 then
                vim.schedule(stop_spinner)
                return
            end
            spinner_tick = spinner_tick + 1
            M._render()
            flush_pending_auto_close()
        end)
    )
end

-- Rendering -------------------------------------------------------------------

---@type table<integer, integer> matchaddpos id per list window
local current_matches = {}

--- Window-local marker: a background under the status dot of every running
--- row of the current session (or of every running row when the tab has no
--- session — the historical behavior). The buffer is shared across tabs but
--- matches are window-local.
---@param session_id string? owning session of the panel's tab (nil = none)
local function refresh_current_markers(session_id)
    for _, win in pairs(wins) do
        local old_id = current_matches[win]
        if old_id and vim.api.nvim_win_is_valid(win) then
            pcall(vim.fn.matchdelete, old_id, win)
        end
        current_matches[win] = nil
        if vim.api.nvim_win_is_valid(win) then
            for i, row in ipairs(rows) do
                if row.task.status == "running" and (session_id == nil or row.task.session_id == session_id) then
                    local lnum = i + HEADER_LINES
                    local col = row.marker_col or 1
                    local len = row.marker_len or 1
                    local ok, id = pcall(vim.api.nvim_win_call, win, function()
                        return vim.fn.matchaddpos("PiTasksListCurrent", { { lnum, col, len } }, 20)
                    end)
                    if ok then
                        current_matches[win] = id
                    end
                end
            end
        end
    end
end

--- Copy of the composed empty state (pi.PanelEmpty), per reason.
---
--- English only, deliberately: this panel's rows carry no localized strings
--- (`held (cache)`, `log removed`, `3m ago`), so a translated empty state would
--- be the only Chinese line in an English panel. Each reason names the user's
--- next move, which differs every time: the `A` key for the other sessions'
--- tasks, `!&` to start one, or a session to open.
---@type table<string, pi.PanelEmpty>
local EMPTY_TEXT = {
    no_session = { headline = "no session in this tab", detail = "open one from :PiSessions" },
    none = { headline = "no background tasks", detail = "!& npm run dev  starts one" },
}

--- The panel's empty-state hint: `?` is the shortcut overlay, `q` closes.
local EMPTY_HINT = "? help · q close"

--- The empty state of the panel: why nothing is listed, and what to do about it.
---
--- Three reasons with three different next moves, all of them already known
--- here: this session has no tasks but other sessions do (so name the `A` key),
--- the tab hosts no session (so say where sessions come from), or the registry
--- is empty (so teach the `!&` prefix that starts a background task).
---@param session_id string? owning session of the panel's tab (nil = no session)
---@param all_rows pi.TasksRow[] every known row, before the session filter
---@return pi.PanelEmpty
local function empty_state(session_id, all_rows)
    if #all_rows > 0 and not show_all then
        return {
            headline = "no tasks in this session",
            detail = ("A  shows %d in other tabs"):format(#all_rows),
            hint = EMPTY_HINT,
        }
    end
    local copy = session_id == nil and EMPTY_TEXT.no_session or EMPTY_TEXT.none
    return { headline = copy.headline, detail = copy.detail, hint = EMPTY_HINT }
end

--- Rebuild the buffer contents from live task state.
function M._render()
    if not buf or not vim.api.nvim_buf_is_valid(buf) then
        return
    end

    local session_id = current_session_id()
    local all_rows = Tasks.build_rows()
    ---@type pi.TasksRow[]
    rows = {}
    for _, row in ipairs(all_rows) do
        if show_all or session_id == nil or row.task.session_id == session_id then
            rows[#rows + 1] = row
        end
    end

    -- Title counts cover the filtered rows; terminal = completed/failed/stopped/unknown.
    local running, finished = 0, 0
    for _, row in ipairs(rows) do
        local status = row.task.status
        if status == "running" then
            running = running + 1
        elseif status == "completed" or status == "failed" or status == "stopped" or status == "unknown" then
            finished = finished + 1
        end
    end
    -- No rows means nothing to count: the shared shell then renders the bare
    -- name and the empty state instead of a `0 running · 0 finished`.
    local metric = nil
    if #rows > 0 then
        metric = ("%d running · %d finished"):format(running, finished)
    end

    -- Rows are formatted against the widest visible list window (with a floor
    -- of 80, so a narrow column clips rather than making every summary
    -- ellipsis-thin); the empty block is centred against the REAL window width
    -- instead, or it would drift off-centre in a 40-column column.
    local width = 80
    local empty_width = nil
    for _, win in pairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            local win_width = vim.api.nvim_win_get_width(win)
            width = math.max(width, win_width)
            empty_width = math.max(empty_width or 0, win_width)
        end
    end
    empty_width = empty_width or resolve_panel_width(panel_cfg().width)

    local empty = nil
    if #rows == 0 then
        empty = empty_state(session_id, all_rows)
    end

    ---@type pi.PanelRow[]
    local row_specs = {}
    for i, row in ipairs(rows) do
        local line, chunks = M.format_line(row, blink_tick + spinner_tick, width, nil, session_id)
        row_specs[i] = { line = line, chunks = chunks }
    end

    local header = PanelHeader.build(
        vim.tbl_extend("force", TITLE_SPEC, { metric = metric, empty = empty, width = empty_width }),
        row_specs
    )
    local lines = header.lines
    local line_chunks = header.chunks
    -- The current-row marker sits on the status dot: the first chunk of the
    -- row's already-indented line.
    for i, row in ipairs(rows) do
        local chunks = line_chunks[header.header_lines + i]
        if chunks and chunks[1] then
            row.marker_col = chunks[1][1] + 1
            row.marker_len = chunks[1][2] - chunks[1][1]
        end
    end

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    for lnum, chunks in pairs(line_chunks) do
        for _, chunk in ipairs(chunks) do
            pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, chunk[1], {
                end_col = chunk[2],
                hl_group = chunk[3],
                -- below the window-local running-row marker (priority 20)
                priority = 10,
            })
        end
    end
    vim.bo[buf].modifiable = false

    -- Keep cursors inside the (possibly shrunk) buffer.
    for _, win in pairs(wins) do
        if vim.api.nvim_win_is_valid(win) then
            local cursor = vim.api.nvim_win_get_cursor(win)
            if cursor[1] > #lines then
                pcall(vim.api.nvim_win_set_cursor, win, { #lines, 0 })
            end
        end
    end

    ensure_blink()
    ensure_spinner()
    refresh_current_markers(session_id)
end

--- Coalesced live redraw; no-op unless a list window is visible.
function M.request_refresh()
    if refresh_scheduled then
        return
    end
    refresh_scheduled = true
    vim.schedule(function()
        refresh_scheduled = false
        if any_win_visible() then
            M._render()
        end
    end)
end

-- Row lookup ------------------------------------------------------------------

--- Row and task under the cursor. nil, nil when the cursor is off the rows.
---@return pi.TasksRow?, pi.Task?
local function row_task_under_cursor()
    local lnum = vim.api.nvim_win_get_cursor(0)[1]
    local row = rows[lnum - HEADER_LINES]
    if not row then
        return nil, nil
    end
    return row, row.task
end

-- Help overlay (?) ------------------------------------------------------------

--- Shortcuts shown by the help overlay: { key(s), description } pairs.
---@type [string, string][]
local HELP_ENTRIES = {
    { "<CR>, o", "Open this task's output (vsplit)" },
    { "a, i", "Open the output and focus it" },
    { "p", "Preview output live in a float (command + metadata header)" },
    { "x", "Stop the task under the cursor" },
    { "D", "Delete the task's log file (finished tasks only)" },
    { "A", "Toggle between current-session and all tasks" },
    { "R", "Redraw the list" },
    { "q", "Close the list" },
    { "?", "Toggle this help" },
}

--- Help float per list window. The list buffer is shared across tabs but
--- windows are per-tab, so each window toggles its own overlay.
---@type table<integer, integer>
local help_wins = {}

---@param list_win integer
local function close_help(list_win)
    local help = help_wins[list_win]
    if help and vim.api.nvim_win_is_valid(help) then
        vim.api.nvim_win_close(help, true)
    end
    help_wins[list_win] = nil
end

--- Toggle the help overlay listing the panel shortcuts. The float never
--- takes focus and closes automatically with its list window.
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
        row = math.floor((editor_h - #lines) / 2),
        col = math.floor((editor_w - width) / 2),
        width = width,
        height = #lines,
        style = "minimal",
        border = cfg.border,
        title = " tasks ",
        title_pos = "center",
        focusable = false,
    })
    vim.wo[win].winhighlight = Highlights.DIALOG_WINHIGHLIGHT
    help_wins[list_win] = win

    vim.api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(win),
        once = true,
        callback = function()
            help_wins[list_win] = nil
        end,
    })
    vim.api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(list_win),
        once = true,
        callback = function()
            close_help(list_win)
        end,
    })
end

-- Task output -----------------------------------------------------------------

--- Maximum lines read from an output file (large outputs tail only).
local MAX_OUTPUT_LINES = 10000

--- Files larger than this are tail-read instead of slurped whole.
local TAIL_READ_BYTES = 256 * 1024

--- Read an output file as lines, keeping only the tail beyond max_lines.
---@param path string
---@param max_lines integer
---@return string[]?
local function read_output_lines(path, max_lines)
    local stat = uv.fs_stat(path)
    if not stat then
        return nil
    end
    local lines
    if stat.size > TAIL_READ_BYTES then
        -- Tail read: seek back one chunk from the end and drop the first
        -- (partial) line so the buffer starts on a clean boundary.
        local f = io.open(path, "r")
        if not f then
            return nil
        end
        f:seek("end", -math.min(stat.size, TAIL_READ_BYTES))
        local chunk = f:read("*a") or ""
        f:close()
        chunk = chunk:gsub("^[^\n]*\n", "", 1)
        lines = vim.split(chunk, "\n", { plain = true })
    else
        lines = vim.fn.readfile(path)
    end
    if #lines > max_lines then
        lines = vim.list_slice(lines, #lines - max_lines + 1, #lines)
    end
    return lines
end

--- Open the output of the task under the cursor in a vsplit. Focuses the
--- output window when `focus` is true (a/i), otherwise returns focus to the
--- list window (<CR>/o).
---@param focus boolean
local function open_output_under_cursor(focus)
    local row, task = row_task_under_cursor()
    if not row or not task then
        return
    end
    local Notify = require("pi.notify")
    if task.log_removed then
        Notify.info("The log of " .. task.id .. " was deleted")
        return
    end
    if not task.output_file or task.output_file == "" then
        Notify.warn("Task " .. task.id .. " has no output file")
        return
    end
    local lines = read_output_lines(task.output_file, MAX_OUTPUT_LINES)
    if not lines then
        Notify.warn("Cannot read output for task " .. task.id .. ": " .. task.output_file)
        return
    end

    for i, line in ipairs(lines) do
        lines[i] = sanitize_text(line)
    end
    local list_win = vim.api.nvim_get_current_win()
    local b = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    pcall(vim.api.nvim_buf_set_name, b, "pi://task-output/" .. task.id)
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = "pi-task-output"
    vim.bo[b].modifiable = false
    vim.keymap.set("n", "q", function()
        pcall(vim.api.nvim_win_close, vim.api.nvim_get_current_win(), false)
    end, { buffer = b, nowait = true, desc = "Close task output" })

    vim.cmd("vsplit")
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, b)
    vim.wo[win].wrap = false
    pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, #lines), 0 })
    if not focus and vim.api.nvim_win_is_valid(list_win) then
        vim.api.nvim_set_current_win(list_win)
    end
end

--- Preview floats per list window: `p` opens a live, focusable float whose
--- header shows the command, status, duration and output path above the
--- output tail. A running task's tail is re-read every PREVIEW_POLL_MS so
--- it follows the process; the poll stops once the task settles. Pressing
--- `p` again closes it.
---@type table<integer, integer>
local preview_wins = {}

--- Live-tail bookkeeping per list window: the poll timer plus the id/path/
--- last tail needed to re-render. Cleared together with preview_wins.
---@class pi.TasksPreviewState
---@field timer uv.uv_timer_t?
---@field task_id string
---@field path string
---@field tail string[]?

---@type table<integer, pi.TasksPreviewState>
local preview_state = {}

--- Extmark namespace of the preview buffer's dimmed metadata header.
---@type integer
local preview_ns = vim.api.nvim_create_namespace("pi-tasks-preview")

--- Maximum output lines a preview renders (the metadata header sits above).
local PREVIEW_TAIL_LINES = 1000

--- Live-tail poll interval in ms (same cadence as the panel's 500ms blink).
local PREVIEW_POLL_MS = 500

--- Augroup owning the preview's WinClosed watchers, so the per-list-window
--- watcher can be deduplicated (repeated `p` toggles must not stack).
---@type integer
local preview_augroup = vim.api.nvim_create_augroup("PiTasksPreview", { clear = true })

--- Status label of a preview's header line (exit code/signal when terminal).
---@param task pi.Task
---@return string
local function preview_status(task)
    if task.status == "running" then
        return "running"
    end
    if task.status == "completed" then
        return "done (exit " .. (task.exit_code or 0) .. ")"
    end
    if task.status == "failed" then
        return task.exit_code and ("failed (exit " .. task.exit_code .. ")") or "failed"
    end
    -- Before the signal fallback: an unknown task has no signal, so it would
    -- otherwise read as `stopped` — the very contradiction this status exists
    -- to avoid.
    if task.status == "unknown" then
        return "exit status unknown"
    end
    if task.signal then
        return "stopped (signal " .. task.signal .. ")"
    end
    return "stopped"
end

--- Duration header line: `running for mm:ss` while live, `ran for mm:ss ·
--- ended <ago>` once terminal. nil when start_time is unknown.
---@param task pi.Task
---@param now_ms integer
---@return string?
local function preview_duration(task, now_ms)
    if not task.start_time then
        return nil
    end
    if task.status == "running" then
        return "running for " .. format_duration(now_ms - task.start_time)
    end
    local stop = task.end_time or now_ms
    local text = "ran for " .. format_duration(math.max(0, stop - task.start_time))
    if task.end_time then
        text = text .. " · ended " .. format_ago(now_ms - task.end_time)
    end
    return text
end

--- Flatten a possibly multi-line task string into one display line. RPC
--- command strings may contain newlines (multi-line bash), which
--- nvim_buf_set_lines rejects; the row summary flattens the same way.
---@param s string?
---@return string
local function one_line(s)
    return (sanitize_text(s):gsub("%s+", " "))
end

--- Compose the preview buffer: `$ command`, a blank, the id/status/pid line
--- plus the optional duration and output path, then a blank and the tail. A
--- `#<tab> · ` prefix marks only a task owned by another tab, matching the
--- list rows.
---@param task pi.Task
---@param tail string[]?
---@return string[] lines
---@return integer[] meta 1-based line numbers rendered in PiTasksPreviewMeta
local function preview_content(task, tail)
    local lines = { "$ " .. one_line(task.command), "" }
    local foreign = task.tab ~= nil and task.tab ~= current_tab()
    local head = (foreign and ("#" .. task.tab .. " · ") or "") .. task.id
    head = head .. " · " .. preview_status(task)
    if task.pid then
        head = head .. " · pid " .. task.pid
    end
    lines[#lines + 1] = sanitize_text(head)
    local duration = preview_duration(task, uv.now())
    if duration then
        lines[#lines + 1] = duration
    end
    if task.output_file and task.output_file ~= "" then
        lines[#lines + 1] = sanitize_text(task.output_file)
    end
    local meta = {}
    for i = 3, #lines do
        meta[#meta + 1] = i
    end
    if tail and #tail > 0 then
        lines[#lines + 1] = ""
        for _, line in ipairs(tail) do
            lines[#lines + 1] = sanitize_text(line)
        end
    end
    return lines, meta
end

--- Stop and close a preview's poll timer (no-op when none is armed).
---@param list_win integer
local function stop_preview_timer(list_win)
    local state = preview_state[list_win]
    if not state or not state.timer then
        return
    end
    pcall(state.timer.stop, state.timer)
    if not state.timer:is_closing() then
        state.timer:close()
    end
    state.timer = nil
end

--- Rewrite the preview buffer from the latest task state and output tail.
--- Keeps the window pinned to the bottom (tail -f style) while the old
--- cursor sat on the last line or the float is unfocused.
---@param list_win integer
local function preview_render(list_win)
    local state = preview_state[list_win]
    local win = preview_wins[list_win]
    if not state or not (win and vim.api.nvim_win_is_valid(win)) then
        return
    end
    local task = Tasks.get(state.task_id)
    if not task then
        return
    end
    -- A nil read (file gone/unreadable) keeps the previous tail but still
    -- refreshes the header.
    local fresh = read_output_lines(state.path, PREVIEW_TAIL_LINES)
    if fresh then
        state.tail = fresh
    end
    local lines, meta = preview_content(task, state.tail)
    local b = vim.api.nvim_win_get_buf(win)
    local old_last = vim.api.nvim_buf_line_count(b)
    local ok, cursor = pcall(vim.api.nvim_win_get_cursor, win)
    local old_cursor = ok and cursor[1] or old_last
    local had_focus = vim.api.nvim_get_current_win() == win
    vim.bo[b].modifiable = true
    vim.api.nvim_buf_set_lines(b, 0, -1, false, lines)
    vim.bo[b].modifiable = false
    vim.api.nvim_buf_clear_namespace(b, preview_ns, 0, -1)
    for _, lnum in ipairs(meta) do
        if lines[lnum] then
            pcall(vim.api.nvim_buf_set_extmark, b, preview_ns, lnum - 1, 0, {
                end_col = #lines[lnum],
                hl_group = "PiTasksPreviewMeta",
            })
        end
    end
    if not had_focus or old_cursor >= old_last then
        pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, #lines), 0 })
    else
        -- The user scrolled away: keep their position but never past the end
        -- when the rewrite shrank the buffer.
        pcall(vim.api.nvim_win_set_cursor, win, { math.min(old_cursor, #lines), 0 })
    end
end

---@param list_win integer
local function close_preview(list_win)
    stop_preview_timer(list_win)
    preview_state[list_win] = nil
    local preview = preview_wins[list_win]
    if preview and vim.api.nvim_win_is_valid(preview) then
        vim.api.nvim_win_close(preview, true)
    end
    preview_wins[list_win] = nil
end

--- Watch a list window so its preview closes with it, registering the
--- autocmd only once per window: repeated `p` opens used to stack a `once`
--- watcher on the same list window each time.
---@param list_win integer
local function watch_list_win(list_win)
    if
        #vim.api.nvim_get_autocmds({ group = preview_augroup, event = "WinClosed", pattern = tostring(list_win) }) > 0
    then
        return
    end
    vim.api.nvim_create_autocmd("WinClosed", {
        group = preview_augroup,
        pattern = tostring(list_win),
        once = true,
        callback = function()
            close_preview(list_win)
        end,
    })
end

--- One live-tail poll. Stops the timer when the float is gone or the task
--- settles (after a final render); a vanished task keeps the old content.
---@param list_win integer
local function preview_tick(list_win)
    local state = preview_state[list_win]
    if not state then
        return
    end
    local win = preview_wins[list_win]
    if not (win and vim.api.nvim_win_is_valid(win)) then
        close_preview(list_win)
        return
    end
    local task = Tasks.get(state.task_id)
    if not task then
        stop_preview_timer(list_win)
        return
    end
    preview_render(list_win)
    if task.status ~= "running" then
        stop_preview_timer(list_win)
    end
end

--- Arm the 500ms live-tail poll (same shape as ensure_blink/ensure_spinner).
---@param list_win integer
local function start_preview_timer(list_win)
    local state = preview_state[list_win]
    if not state or state.timer then
        return
    end
    state.timer = assert(uv.new_timer())
    state.timer:start(
        PREVIEW_POLL_MS,
        PREVIEW_POLL_MS,
        vim.schedule_wrap(function()
            preview_tick(list_win)
        end)
    )
end

--- Toggle the read-only live preview float for the task under cursor.
---@param list_win integer
local function toggle_preview(list_win)
    if not vim.api.nvim_win_is_valid(list_win) then
        return
    end
    local existing = preview_wins[list_win]
    if existing and vim.api.nvim_win_is_valid(existing) then
        close_preview(list_win)
        return
    end
    local row, task = row_task_under_cursor()
    if not row or not task then
        return
    end
    local Notify = require("pi.notify")
    if task.log_removed then
        Notify.info("The log of " .. task.id .. " was deleted")
        return
    end
    if not task.output_file or task.output_file == "" then
        Notify.warn("Task " .. task.id .. " has no output file")
        return
    end
    local tail = read_output_lines(task.output_file, PREVIEW_TAIL_LINES)
    if not tail then
        Notify.warn("Cannot read output for task " .. task.id .. ": " .. task.output_file)
        return
    end

    local b = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, b, "pi://task-preview/" .. task.id)
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
    vim.bo[b].buflisted = false
    vim.bo[b].filetype = "pi-task-output"
    vim.bo[b].modifiable = false
    vim.keymap.set("n", "q", function()
        pcall(vim.api.nvim_win_close, vim.api.nvim_get_current_win(), false)
    end, { buffer = b, nowait = true, desc = "Close task preview" })

    local editor_w = vim.o.columns
    local editor_h = vim.o.lines - vim.o.cmdheight - 1
    local width = math.floor(editor_w * 0.6)
    local height = math.floor(editor_h * 0.4)
    local win = vim.api.nvim_open_win(b, true, {
        relative = "editor",
        row = math.max(0, math.floor((editor_h - height) / 2)),
        col = math.max(0, math.floor((editor_w - width) / 2)),
        width = width,
        height = height,
        style = "minimal",
        border = "rounded",
        title = " task " .. task.id .. " ",
        title_pos = "center",
    })
    vim.wo[win].winhighlight = list_winhighlight()
    vim.wo[win].wrap = false
    preview_wins[list_win] = win
    preview_state[list_win] = {
        timer = nil,
        task_id = task.id,
        path = task.output_file,
        tail = tail,
    }
    preview_render(list_win)
    if task.status == "running" then
        start_preview_timer(list_win)
    end

    vim.api.nvim_create_autocmd("WinClosed", {
        group = preview_augroup,
        pattern = tostring(win),
        once = true,
        callback = function()
            close_preview(list_win)
        end,
    })
    watch_list_win(list_win)
end

-- Stop (x) --------------------------------------------------------------------

--- Stop the task under the cursor: confirm first, then signal the task's
--- process GROUP (not the bare pid) and optimistically mark it stopped locally.
--- The authoritative stopped state arrives later from the backend's
--- pi2_bg_task event. `Tasks.stop` owns both halves so the escalation rules and
--- the group semantics live in one place.
local function stop_under_cursor()
    local row, task = row_task_under_cursor()
    if not row or not task then
        return
    end
    local Notify = require("pi.notify")
    if task.status ~= "running" then
        Notify.info("Task " .. task.id .. " is not running (" .. row.status_label .. ")")
        return
    end
    local choice = vim.fn.confirm("Stop task " .. task.id .. " (" .. one_line(task.command) .. ")?", "&Yes\n&No", 2)
    if choice ~= 1 then
        return
    end
    Tasks.stop(task.id)
end

-- Delete log (D) --------------------------------------------------------------

--- Delete the log of the task under the cursor.
---
--- Deliberately refuses a running task instead of stopping it: `x` is the door
--- for that, and silently killing a job to reclaim a file would be a surprise.
local function delete_log_under_cursor()
    local row, task = row_task_under_cursor()
    if not row or not task then
        return
    end
    local Notify = require("pi.notify")
    if task.status == "running" then
        Notify.info("Task " .. task.id .. " is still running (" .. row.status_label .. "); stop it first (x)")
        return
    end
    local path = type(task.output_file) == "string" and task.output_file or ""
    local prompt = "Delete the log of task " .. task.id .. (path ~= "" and ("\n" .. path) or "") .. "?"
    if vim.fn.confirm(prompt, "&Yes\n&No", 2) ~= 1 then
        return
    end
    local ok, err = Tasks.delete_log(task.id)
    if ok then
        Notify.info("Deleted the log of " .. task.id)
    else
        Notify.warn("Could not delete the log of " .. task.id .. ": " .. tostring(err))
    end
end

-- Buffer & windows ------------------------------------------------------------

---@return integer
local function ensure_buf()
    if buf and vim.api.nvim_buf_is_valid(buf) then
        return buf
    end
    buf = vim.api.nvim_create_buf(false, true)
    pcall(vim.api.nvim_buf_set_name, buf, "pi://tasks")
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].buflisted = false
    vim.bo[buf].filetype = "pi-tasks"
    vim.bo[buf].modifiable = false

    local map_opts = { buffer = buf, nowait = true }
    vim.keymap.set("n", "<CR>", function()
        open_output_under_cursor(false)
    end, vim.tbl_extend("force", map_opts, { desc = "Open this task's output" }))
    vim.keymap.set("n", "o", function()
        open_output_under_cursor(false)
    end, vim.tbl_extend("force", map_opts, { desc = "Open this task's output" }))
    vim.keymap.set("n", "a", function()
        open_output_under_cursor(true)
    end, vim.tbl_extend("force", map_opts, { desc = "Open the output and focus it" }))
    vim.keymap.set("n", "i", function()
        open_output_under_cursor(true)
    end, vim.tbl_extend("force", map_opts, { desc = "Open the output and focus it" }))
    vim.keymap.set("n", "p", function()
        toggle_preview(vim.api.nvim_get_current_win())
    end, vim.tbl_extend("force", map_opts, { desc = "Preview output live in a float (command + metadata header)" }))
    vim.keymap.set("n", "x", function()
        stop_under_cursor()
    end, vim.tbl_extend("force", map_opts, { desc = "Stop the task under the cursor" }))
    vim.keymap.set("n", "D", function()
        delete_log_under_cursor()
    end, vim.tbl_extend("force", map_opts, { desc = "Delete the task's log file" }))
    vim.keymap.set("n", "A", function()
        show_all = not show_all
        M._render()
    end, vim.tbl_extend("force", map_opts, { desc = "Toggle between current-session and all tasks" }))
    vim.keymap.set("n", "R", function()
        M._render()
    end, vim.tbl_extend("force", map_opts, { desc = "Redraw task list" }))
    vim.keymap.set("n", "q", function()
        M.close()
    end, vim.tbl_extend("force", map_opts, { desc = "Close task list" }))
    vim.keymap.set("n", "?", function()
        toggle_help(vim.api.nvim_get_current_win())
    end, vim.tbl_extend("force", map_opts, { desc = "Toggle help" }))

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

--- Open the side window at the configured edge. When the edge already has
--- a registered panel (e.g. the sessions list), the window is created by
--- splitting that panel's window *in place* so both share the same
--- column/row; otherwise the original topleft/botright split opens a fresh
--- one. Afterwards the window is claimed at the sidebar stacking registry
--- (which also divides the perpendicular dimension among the edge's
--- panels). Focus semantics match the historical behavior: the new panel
--- window keeps focus.
---@param b integer
---@return integer?
local function open_side_win(b)
    local cfg = panel_cfg()
    local position = cfg.position or "left"
    local tab = current_tab()
    local column = Workspace.column_for(tab, position)
    if column then
        -- The workspace owns frame placement (column creation, stacking in
        -- ORDER position, width pinning); the panel only supplies the buffer.
        return Workspace.claim_panel(tab, "tasks", b, {
            edge = column,
            width = cfg.width,
            weight = 1,
            order = cfg.order,
            configure = function(win)
                set_list_win_opts(win)
                vim.wo[win].winfixwidth = true
            end,
        })
    end
    -- Legacy horizontal rows (top/bottom): not part of the three-column
    -- workspace, so they keep the historical split and registry claim.
    local Sidebar = require("pi.ui.sidebar")
    local panels = Sidebar.panels(tab, position)
    local win
    if #panels > 0 then
        vim.api.nvim_set_current_win(panels[#panels].win)
        vim.cmd("vsplit")
        win = vim.api.nvim_get_current_win()
    else
        local cmd = position == "top" and ("topleft " .. cfg.height .. "split")
            or ("botright " .. cfg.height .. "split")
        vim.cmd(cmd)
        win = vim.api.nvim_get_current_win()
    end
    vim.api.nvim_win_set_buf(win, b)
    set_list_win_opts(win)
    vim.wo[win].winfixheight = true
    Sidebar.claim(tab, position, "tasks", win, { weight = 1, order = cfg.order })
    return win
end

---@param b integer
---@return integer
local function open_float_win(b)
    -- Float geometry is fixed by the panel contract: editor-centered at
    -- 0.5 x 0.4 with a rounded border (unlike the side layout, which reads
    -- width/height/position straight from config).
    local width = math.max(1, math.floor(vim.o.columns * 0.5))
    local height = math.max(1, math.floor((vim.o.lines - vim.o.cmdheight - 1) * 0.4))
    local col = math.floor((vim.o.columns - width) / 2)
    local row = math.floor((vim.o.lines - vim.o.cmdheight - 1 - height) / 2)
    local win = vim.api.nvim_open_win(b, true, {
        relative = "editor",
        width = width,
        height = height,
        col = col,
        row = math.max(0, row),
        style = "minimal",
        border = "rounded",
        title = " tasks ",
        title_pos = "center",
    })
    set_list_win_opts(win)
    vim.wo[win].winhighlight = list_winhighlight()
    return win
end

--- Layout mode for the panel window. `tasks_panel.mode` wins when set to
--- "side"/"float"; "follow" (default) matches the current tab's chat layout,
--- degrading to "side" when no chat layout is available (tasks have no tab
--- binding of their own, so this mirrors the sessions-list fallback).
---@return pi.LayoutMode
local function resolve_mode()
    local mode = panel_cfg().mode
    if mode == "side" then
        return "side"
    end
    if mode == "float" then
        return "float"
    end
    local ok, Sessions = pcall(require, "pi.sessions.manager")
    if ok then
        local session = Sessions.get()
        if session and session.chat then
            return session.chat:layout()
        end
    end
    return "side"
end

---@param tab pi.TabId
---@return integer?
local function win_for(tab)
    local win = wins[tab]
    if win and vim.api.nvim_win_is_valid(win) then
        return win
    end
    wins[tab] = nil
    return nil
end

--- Public accessor: the tasks-panel window open in `tab` (nil when none).
--- Used by the session pipeline (tasks_panel.auto_open check) to tell
--- whether the panel is already open in a tab.
---@param tab pi.TabId
---@return integer?
function M.win(tab)
    return win_for(tab)
end

--- Open (or focus) the tasks panel in the current tab.
function M.open()
    local tab = current_tab()
    local existing = win_for(tab)
    if existing then
        vim.api.nvim_set_current_win(existing)
        return
    end

    local b = ensure_buf()
    local win
    if resolve_mode() == "float" then
        win = open_float_win(b)
    else
        win = open_side_win(b)
    end
    wins[tab] = win
    M._render()
    -- The header block owns the top lines: land the cursor on the first task
    -- row so row keys (<CR>, x, p, …) act on it right after open, matching
    -- the behavior before the header existed.
    if #rows > 0 and vim.api.nvim_win_is_valid(win) then
        local cursor = vim.api.nvim_win_get_cursor(win)
        if cursor[1] <= HEADER_LINES then
            pcall(vim.api.nvim_win_set_cursor, win, { HEADER_LINES + 1, 0 })
        end
    end
end

--- Close the task-output splits opened from `tab`'s panel (`o` / `a`). They
--- are ordinary splits, not floats, so hiding the whole π UI would otherwise
--- leave them next to an empty editor. Preview floats close with their list
--- window through `watch_list_win`, which `close_tab` triggers. Safe for a
--- background tab.
---@param tab integer
function M.close_outputs(tab)
    if not vim.api.nvim_tabpage_is_valid(tab) then
        return
    end
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
        local buf = vim.api.nvim_win_get_buf(win)
        local name = vim.api.nvim_buf_get_name(buf)
        if vim.bo[buf].filetype == "pi-task-output" and vim.startswith(name, "pi://task-output/") then
            pcall(vim.api.nvim_win_close, win, false)
        end
    end
end

--- Close the tasks panel window in `tab` (no-op when absent). Safe to call
--- for a tab the user is not looking at: closing a window never touches the
--- current tabpage or focus. Close the window first, then release the
--- sidebar claim so the remaining edge panels expand.
---@param tab integer
function M.close_tab(tab)
    wins[tab] = nil
    -- Window first, then the claim release + geometry pass (both inside the
    -- workspace, so the remaining edge panels and the chat column re-expand).
    Workspace.release_panel(tab, "tasks")
end

--- Close the tasks panel window in the current tab (no-op when absent).
--- Every close path (the `q` keymap, toggle) funnels through here.
function M.close()
    M.close_tab(current_tab())
end

--- Auto-close entry point from the session pipeline: close the panel in
--- `tab`. Defers while the panel (or one of its output views) has focus;
--- the deferred close flushes on WinLeave/WinClosed and on the panel tick.
---
--- `tasks_panel.open_with_chat` opts the panel OUT: a panel that opens with the
--- chat is part of the chat UI (a persistent column, like :PiSessions), so the
--- "no running task left" close would tear it down right after the first task
--- finished instead of leaving it where the user put it.
---@param tab integer
function M.request_auto_close(tab)
    if panel_cfg().open_with_chat then
        return
    end
    if not win_for(tab) then
        return
    end
    if M.has_focus() then
        pending_auto_close[tab] = true
        return
    end
    M.close_tab(tab)
end

vim.api.nvim_create_autocmd({ "WinLeave", "WinClosed" }, {
    group = vim.api.nvim_create_augroup("PiTasksAutoClose", { clear = true }),
    callback = function()
        vim.schedule(flush_pending_auto_close)
    end,
})

--- True when the current window is a `:PiTasks` panel or one of its task
--- output views (reading an output counts as looking at the panel).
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
    local b = vim.api.nvim_win_get_buf(win)
    if buf and vim.api.nvim_buf_is_valid(buf) and b == buf then
        return true
    end
    local ft = vim.bo[b].filetype
    return ft == "pi-tasks" or ft == "pi-task-output"
end

--- Toggle the tasks panel in the current tab.
function M.toggle()
    if win_for(current_tab()) then
        M.close()
    else
        M.open()
    end
end

-- Data flow -------------------------------------------------------------------

---@type fun()? cancel for the tasks refresh subscription
local refresh_cancel = nil

--- (Re)subscribe the panel redraw to pi.tasks refresh notifications.
--- Tasks._reset() drops listeners, so specs re-arm via M._resubscribe().
local function subscribe()
    if refresh_cancel then
        refresh_cancel()
    end
    refresh_cancel = Tasks.on_refresh(function()
        M.request_refresh()
    end)
end

subscribe()

-- Test hooks ------------------------------------------------------------------

--- Test hook: set the blink animation tick (drives dot/marker blink phase).
---@param tick integer
function M._set_blink_tick(tick)
    blink_tick = tick
end

--- Test hook: set the spinner/duration tick (drives running-row frames).
---@param tick integer
function M._set_spinner_tick(tick)
    spinner_tick = tick
end

--- Test hook: row and task under the cursor (nil, nil when off the rows).
---@return pi.TasksRow?, pi.Task?
function M._row_task_under_cursor()
    return row_task_under_cursor()
end

--- Test hook: the rows of the last render (buffer line = index + HEADER_LINES).
---@return pi.TasksRow[]
function M._rows()
    return rows
end

--- Test hook: the help-overlay shortcut table.
---@return [string, string][]
function M._help_entries()
    return HELP_ENTRIES
end

--- Test hook: override how the panel resolves the current tab's session id
--- (nil = the tab has no session). Cleared by M._reset().
---@param fn (fun(): string?)?
function M._set_session_resolver(fn)
    session_resolver = fn
end

--- Test hook: whether the panel currently shows every task (the `A` view).
---@return boolean
function M._show_all()
    return show_all
end

--- Test hook: re-arm the pi.tasks refresh subscription after Tasks._reset().
function M._resubscribe()
    subscribe()
end

--- Test hook: drop all module state.
function M._reset()
    stop_blink()
    stop_spinner()
    blink_tick = 0
    spinner_tick = 0
    show_all = false
    session_resolver = nil
    for tab in pairs(pending_auto_close) do
        pending_auto_close[tab] = nil
    end
    for list_win in pairs(help_wins) do
        close_help(list_win)
    end
    for list_win in pairs(preview_wins) do
        close_preview(list_win)
    end
    for list_win in pairs(preview_state) do
        stop_preview_timer(list_win)
        preview_state[list_win] = nil
    end
    if buf and vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    buf = nil
    wins = {}
    rows = {}
    refresh_scheduled = false
end

return M
