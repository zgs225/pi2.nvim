--- Goal panel (:PiGoal) and goal edit form.
---
--- One shared scratch buffer renders the current tab session's goal mirror
--- (`pi.goal.get`) in the shared panel shell (`pi.ui.panel_header`): status,
--- objective/criteria/verify command, turns, evaluator usage, latest verdict and
--- history. Each tab that opens the panel gets its own window via
--- `Workspace.claim_panel`; TabEnter/VimResized re-render the viewed tab. The
--- panel never owns goal state: `pi.goal` mirrors backend entries and calls
--- `on_state_change` after every change. Auto-open mirrors the loops panel,
--- except it never steals focus and remembers the goal id the user closed so
--- the same goal does not pop open again.
---
--- The rows are laid out for a narrow column: a value stays on its label's row
--- while it fits, otherwise the label keeps its own row and the value moves
--- below it as a block indented one level deeper (see `push_units_field`).
--- Wrapping happens here rather than through the window's `'wrap'`, which would
--- break at column 0 and punch through the panel's margin; every buffer row is
--- therefore a real row, keeping the line ↔ row mapping exact.
---
--- The edit form (`open_form`) is a read-only, normal-mode float with the same
--- interaction model as the Loop Builder (lua/pi/ui/loop_form.lua): seven value
--- rows (objective / done when / turns / tokens / cost / time / verify) plus a
--- `Save goal` action row, one form per tab, `j`/`k` move the selection and
--- `<CR>` edits the selected field through the shared input dialog. Submitting
--- sends `/goal __update <base64url(json)>`.

local M = {}

local Ansi = require("pi.ui.chat.ansi")
local Config = require("pi.config")
local Ft = require("pi.filetypes")
local Highlights = require("pi.ui.highlights")
local PanelHeader = require("pi.ui.panel_header")
local Stats = require("pi.stats")
local Text = require("pi.ui.chat.text")
local Workspace = require("pi.ui.workspace")

local ns = vim.api.nvim_create_namespace("pi-goal-panel")

local augroup = vim.api.nvim_create_augroup("PiGoalPanel", { clear = true })

---@type integer? shared panel buffer
local buf = nil

---@type table<pi.TabId, integer> panel window per tab
local wins = {}

---@type table<pi.TabId, pi.PanelRow[]> rows of the last render per tab
local rows_by_tab = {}

---@type table<pi.TabId, string> goal id already auto-opened or closed per tab
local auto_opened_goal_id = {}

---@alias pi.GoalOpenedBy "auto"|"manual"

--- How the panel window was opened per tab ("auto" without focus, else manual).
---@type table<pi.TabId, pi.GoalOpenedBy>
local opened_by = {}

---@type boolean
local refresh_scheduled = false

--- Module generation; bumped by `_reset` so scheduled callbacks from an older
--- test/panel lifetime become no-ops.
local generation = 0

--- Resolver override for specs: returns a session for a tab, or nil.
---@type (fun(tab: pi.TabId): pi.Session?)?
local session_resolver = nil

---@class pi.GoalFormState
---@field tab pi.TabId Owning tabpage (one form per tab)
---@field win integer Form float window
---@field buf integer Read-only form buffer
---@field session pi.Session Session the goal update is sent in
---@field origin_win integer? Window that had focus when the form opened; close returns focus here
---@field was_insert boolean The editor was in insert mode when the form opened
---@field field string Selected row: a field key, or `"save"` for the action row
---@field values table<string, string> Raw field text by key (newlines preserved)
---@field submit_error string? Error of the last submit attempt (not a validation error)
---@field closing boolean Cleanup already ran

---@type table<pi.TabId, pi.GoalFormState>
local active = {}

--- The panel's header shell (pi.ui.panel_header): 2-space indent, icon, name
--- and the goal status — the same container as :PiTodo / :PiTasks /
--- :PiCompactions, so the four panels read as one column. The icon is the
--- glyph the chat history already puts in front of a goal turn
--- (`labels.goal_message`, default `◎`), so the panel and the transcript it
--- describes share one mark.
---@type pi.PanelSpec
local TITLE_SPEC = {
    name = "Goal",
    noun = "goals",
}

local HEADER_LINES = PanelHeader.header_lines(TITLE_SPEC)

--- The empty-state hint: `?` is the shortcut overlay, `q` closes. Like the
--- :PiTasks / :PiLoops panels, the hint is shown only while the panel is
--- empty; a panel with a goal carries no hint line under the title.
local EMPTY_HINT = "? help · q close"

---@type pi.PanelEmpty
local EMPTY_NO_GOAL = {
    headline = "No goal in this session",
    detail = "start one with /goal <objective> ...",
    hint = EMPTY_HINT,
}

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

---@param text string
---@return string
local function one_line(text)
    local cleaned = sanitize_line(text):gsub("\n", " "):gsub("\t", " ")
    return cleaned
end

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

---@return table
local function panel_cfg()
    local options = type(Config.options) == "table" and Config.options or {}
    local goal = type(options.goal) == "table" and options.goal or {}
    local panel = type(goal.panel) == "table" and goal.panel or {}
    return {
        position = panel.position == "left" and "left" or "right",
        width = type(panel.width) == "number" and panel.width > 0 and panel.width or 0.2,
        height = type(panel.height) == "number" and panel.height > 0 and panel.height or 0.4,
        order = type(panel.order) == "number" and panel.order or 2,
        auto_open = panel.auto_open ~= false,
        open_with_chat = panel.open_with_chat == true,
    }
end

---@param spec number
---@return integer
local function resolve_panel_width(spec)
    if spec < 1 then
        return math.max(1, math.floor(vim.o.columns * spec))
    end
    return math.max(1, math.floor(spec))
end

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

---@return string
local function list_winhighlight()
    return Highlights.GOAL_LIST_WINHIGHLIGHT or "NormalFloat:PiFloat,FloatBorder:PiFloatBorder,FloatTitle:PiDialogTitle"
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

---@return table?
local function goal_api()
    local ok, Goal = pcall(require, "pi.goal")
    if ok and type(Goal) == "table" then
        return Goal
    end
    return nil
end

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

---@param session pi.Session?
---@return pi.GoalState?
local function goal_for_session(session)
    if type(session) ~= "table" then
        return nil
    end
    local Goal = goal_api()
    if Goal and type(Goal.get) == "function" then
        local ok, goal = pcall(Goal.get, session)
        if ok and type(goal) == "table" then
            return goal
        end
    end
    return nil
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

---@param session pi.Session?
---@param text string
---@return boolean
local function send_goal(session, text)
    if type(session) ~= "table" then
        notify("warn", "No active session")
        return false
    end
    local Goal = goal_api()
    if not Goal or type(Goal.send_command) ~= "function" then
        notify("warn", "Goal module is unavailable")
        return false
    end
    local ok, sent = pcall(Goal.send_command, session, text)
    if not ok then
        notify("warn", "Failed to send goal command: " .. tostring(sent))
        return false
    end
    return sent ~= false
end

-- Formatting helpers ---------------------------------------------------------

--- Default glyph in front of a goal turn / the Goal panel title.
local DEFAULT_GOAL_GLYPH = "◎"

--- The glyph the chat history puts in front of a goal turn
--- (`labels.goal_message`, default `◎`). The panel title reuses it so the panel
--- and the transcript it describes share one mark; config is read at call time
--- so a live `setup()` reaches an open panel.
---@return string
local function goal_glyph()
    local options = type(Config.options) == "table" and Config.options or {}
    local labels = type(options.labels) == "table" and options.labels or {}
    local value = labels.goal_message
    if type(value) == "string" then
        local cleaned = sanitize_line(value)
        if cleaned ~= "" then
            return cleaned
        end
    end
    return DEFAULT_GOAL_GLYPH
end

---@param status any
---@return string
local function status_hl(status)
    if status == "active" then
        return "PiGoalStatus"
    elseif status == "paused" then
        return "PiGoalStatusPaused"
    elseif status == "achieved" then
        return "PiGoalAchieved"
    elseif status == "blocked" then
        return "PiGoalBlocked"
    end
    return "PiGoalSection"
end

---@param verdict any
---@return string
local function verdict_hl(verdict)
    if verdict == "done" then
        return "PiGoalAchieved"
    elseif verdict == "blocked" then
        return "PiGoalBlocked"
    end
    return "PiGoalStatus"
end

---@param value any
---@return string
local function field_text(value)
    if type(value) ~= "string" then
        return "(not set)"
    end
    local cleaned = sanitize_text(value)
    if vim.trim(cleaned) == "" then
        return "(not set)"
    end
    return cleaned
end

--- USD figure: two decimals, or four for a sub-cent amount so a cheap
--- evaluator run does not read as `$0.00`.
---@param value any
---@return string
local function format_cost(value)
    local amount = tonumber(value) or 0
    if amount > 0 and amount < 0.01 then
        return string.format("$%.4f", amount)
    end
    return string.format("$%.2f", amount)
end

--- Compact duration: `45s`, `12m`, `2h 05m`, `1d`.
---@param value any milliseconds
---@return string
local function format_duration(value)
    local total_seconds = math.floor(math.max(0, tonumber(value) or 0) / 1000)
    if total_seconds < 60 then
        return string.format("%ds", total_seconds)
    end
    local total_minutes = math.floor(total_seconds / 60)
    if total_minutes < 60 then
        return string.format("%dm", total_minutes)
    end
    local hours = math.floor(total_minutes / 60)
    local minutes = total_minutes % 60
    if hours < 24 then
        if minutes == 0 then
            return string.format("%dh", hours)
        end
        return string.format("%dh %02dm", hours, minutes)
    end
    local days = math.floor(hours / 24)
    local rest_hours = hours % 24
    if rest_hours == 0 then
        return string.format("%dd", days)
    end
    return string.format("%dd %02dh", days, rest_hours)
end

--- Accumulated ACTIVE wall time: what was banked plus the interval running now.
---@param goal table
---@return number
local function active_wall_ms(goal)
    local used = tonumber(goal.wall_ms_used) or 0
    local started = tonumber(goal.last_active_at) or 0
    if started <= 0 then
        return math.max(0, used)
    end
    return math.max(0, used) + math.max(0, os.time() * 1000 - started)
end

--- The goal-turn spend (input + output + cache read + cache write, and cost),
--- with the backend's derived `total_tokens` recomputed here.
---@param goal table
---@return { total_tokens: integer, cost: number }
local function turn_usage_totals(goal)
    local usage = type(goal.turn_usage) == "table" and goal.turn_usage or {}
    local input = tonumber(usage.input_tokens) or 0
    local output = tonumber(usage.output_tokens) or 0
    local read = tonumber(usage.cache_read) or 0
    local write = tonumber(usage.cache_write) or 0
    return {
        total_tokens = math.floor(math.max(0, input + output + read + write)),
        cost = math.max(0, tonumber(usage.cost) or 0),
    }
end

--- The goal's own spend as `1.2M tok · $0.42 · 12m`, plus the evaluator's as a
--- trailing `(evaluator 0.3M tok · $0.08)`.
---
--- Returned as units so the row builder can break between the spend figures
--- and the evaluator note (never inside `1.2M tok`) when the panel is narrow.
---@param goal table
---@param used number
---@return pi.GoalUnit[]
local function usage_units(goal, used)
    local spend = turn_usage_totals(goal)
    local evaluator = type(goal.evaluator_usage) == "table" and goal.evaluator_usage or {}
    local eval_tokens = (tonumber(evaluator.input_tokens) or 0) + (tonumber(evaluator.output_tokens) or 0)
    local eval_cost = tonumber(evaluator.cost) or 0
    ---@type pi.GoalUnit[]
    return {
        { spans = { { text = Stats.format_tokens(spend.total_tokens) .. " tok" } } },
        { spans = { { text = format_cost(spend.cost) } } },
        { spans = { { text = format_duration(used) } } },
        {
            spans = {
                {
                    text = string.format(
                        "(evaluator %s tok · %s)",
                        Stats.format_tokens(math.max(0, eval_tokens)),
                        format_cost(eval_cost)
                    ),
                },
            },
        },
    }
end

---@param rows pi.PanelRow[]
---@param line string
---@param chunks? [integer, integer, string][]
local function push_row(rows, line, chunks)
    rows[#rows + 1] = { line = line, chunks = chunks }
end

--- A run of a value with its own highlight (a status, a verdict, an exhausted
--- budget dimension). The row builder stitches the runs into one line and
--- shifts their ranges onto whatever row they land on.
---@class pi.GoalSpan
---@field text string
---@field hl? string

--- A value that must not be broken across rows (`turns 3/10`, `1.2M tok`,
--- `(evaluator 1.5k tok · $0.01)`): only a unit wider than the row budget is
--- word-wrapped.
---@class pi.GoalUnit
---@field spans pi.GoalSpan[]

--- Extra indent of a value block that moved below its label (a long
--- Objective / Budget / verdict reason). Added to the shell indent, so a value
--- block reads one level deeper than the field it belongs to instead of
--- falling back to the panel's left margin.
---@type integer
local BLOCK_INDENT = 2

---@param spans pi.GoalSpan[]
---@return string
local function spans_text(spans)
    local parts = {}
    for _, span in ipairs(spans) do
        parts[#parts + 1] = span.text
    end
    return table.concat(parts, "")
end

--- One rendered row before it is indented onto the buffer: the text plus the
--- highlight ranges relative to it.
---@class pi.GoalWrappedRow
---@field text string
---@field chunks [integer, integer, string][]
---@field width? integer display width of `text` (set while a row is being packed)

--- Word-wrap one unit's text into rows, mapping its highlight ranges onto each
--- row. Display-only: `gy` / `:PiCopy` return the authored text.
---@param spans pi.GoalSpan[]
---@param budget integer
---@return pi.GoalWrappedRow[]
local function wrap_spans(spans, budget)
    local text = spans_text(spans)
    if text == "" then
        return { { text = "", chunks = {} } }
    end
    local runs = {}
    local at = 0
    for _, span in ipairs(spans) do
        if span.text ~= "" then
            runs[#runs + 1] = { from = at, to = at + #span.text, hl = span.hl }
            at = at + #span.text
        end
    end

    local out = {}
    local offset = 0
    for _, raw in ipairs(Text.wrap_words(text, budget)) do
        -- `wrap_words` drops the whitespace a break consumed, so re-anchor each
        -- piece in the source before mapping its highlight ranges. Trailing
        -- whitespace is trimmed (a wrapped value often ends a row on a
        -- separator's space).
        local piece = raw:gsub("%s+$", "")
        local found = text:find(piece, offset + 1, true) or (offset + 1)
        local from, to = found - 1, found - 1 + #piece
        local chunks = {}
        for _, run in ipairs(runs) do
            local s = math.max(run.from, from)
            local e = math.min(run.to, to)
            if run.hl ~= nil and e > s then
                chunks[#chunks + 1] = { s - from, e - from, run.hl }
            end
        end
        out[#out + 1] = { text = piece, chunks = chunks }
        offset = to
    end
    return out
end

--- Lay out units into rows separated by ` · `, keeping each unit whole while
--- it fits: a row of `turns 3/10 · tokens 1.2M/2.0M` breaks between dimensions
--- rather than between a dimension's name and its numbers.
---@param units pi.GoalUnit[]
---@param budget integer
---@return pi.GoalWrappedRow[]
local function wrap_units(units, budget)
    local SEP = " · "
    local sep_width = vim.fn.strdisplaywidth(SEP)
    local out = {}
    ---@type pi.GoalWrappedRow
    local cur = { text = "", chunks = {}, width = 0 }

    local function flush()
        if cur.text ~= "" then
            out[#out + 1] = { text = cur.text, chunks = cur.chunks }
            cur = { text = "", chunks = {}, width = 0 }
        end
    end

    ---@param text string
    ---@param chunks [integer, integer, string][]
    ---@param width integer
    local function add(text, chunks, width)
        local base = #cur.text
        for _, chunk in ipairs(chunks) do
            cur.chunks[#cur.chunks + 1] = { base + chunk[1], base + chunk[2], chunk[3] }
        end
        cur.text = cur.text .. text
        cur.width = cur.width + width
    end

    for _, unit in ipairs(units) do
        local text = spans_text(unit.spans)
        if text ~= "" then
            local width = vim.fn.strdisplaywidth(text)
            local extra = cur.text ~= "" and sep_width or 0
            if cur.width + extra + width <= budget then
                if extra > 0 then
                    add(SEP, {}, sep_width)
                end
                for _, row in ipairs(wrap_spans(unit.spans, budget)) do
                    add(row.text, row.chunks, vim.fn.strdisplaywidth(row.text))
                end
            else
                flush()
                for _, row in ipairs(wrap_spans(unit.spans, budget)) do
                    add(row.text, row.chunks, vim.fn.strdisplaywidth(row.text))
                    flush()
                end
            end
        end
    end
    flush()
    return out
end

--- Push a value as an indented block below its label.
---@param rows pi.PanelRow[]
---@param units pi.GoalUnit[]
---@param width integer
---@param base_indent integer leading spaces of the label the block belongs to
local function push_block(rows, units, width, base_indent)
    -- Only the block indent: the shell adds `PanelHeader.INDENT` to every row.
    local indent = string.rep(" ", base_indent + BLOCK_INDENT)
    local budget = math.max(1, width - PanelHeader.INDENT - base_indent - BLOCK_INDENT)
    for _, row in ipairs(wrap_units(units, budget)) do
        local chunks = nil
        if #row.chunks > 0 then
            chunks = {}
            for _, chunk in ipairs(row.chunks) do
                chunks[#chunks + 1] = { #indent + chunk[1], #indent + chunk[2], chunk[3] }
            end
        end
        push_row(rows, indent .. row.text, chunks)
    end
end

--- Push one field: `Label: value` when the value fits on the label's own row,
--- otherwise `Label:` followed by the value as an indented block.
---
--- The panel is narrow by design (`goal.panel.width` defaults to 0.2), so a
--- label-only column wide enough for `Verify command` would eat half the panel
--- and leave ~19 cells for the objective text. Keeping the value on the label's
--- row while it fits, and moving it into an indented block when it does not,
--- gives the text the panel's full width without giving up the label/value
--- rhythm.
---
--- The wrapping is done here rather than left to the window's `'wrap'`: that
--- wraps at column 0, so a long objective punched through the panel's 2-space
--- margin and read as a new field. Buffer rows also keep the panel's line ↔ row
--- mapping (cursor keys, highlight chunks) exact.
---@param rows pi.PanelRow[]
---@param label string label text; indent it for a field that belongs to the one
---   above it (e.g. `  reason` under `Latest verdict`)
---@param units pi.GoalUnit[]
---@param width integer panel width in cells
local function push_units_field(rows, label, units, width)
    local prefix = label .. ": "
    local sep_width = vim.fn.strdisplaywidth(" · ")
    local flat = 0
    local empty = true
    for _, unit in ipairs(units) do
        local text = spans_text(unit.spans)
        if text ~= "" then
            flat = flat + vim.fn.strdisplaywidth(text) + (empty and 0 or sep_width)
            empty = false
        end
    end

    if not empty and PanelHeader.INDENT + vim.fn.strdisplaywidth(prefix) + flat <= width then
        -- Fits: one row, value starting right after the label. Offsets are
        -- tracked in bytes while they are appended, so a span whose text also
        -- appears earlier in the value cannot be matched at the wrong place.
        local head_width = vim.fn.strdisplaywidth(prefix)
        local chunks = { { 0, #label, "PiGoalSection" } }
        local text = ""
        for _, unit in ipairs(units) do
            local unit_text = spans_text(unit.spans)
            if unit_text ~= "" then
                if text ~= "" then
                    text = text .. " · "
                end
                local base = #text
                for _, span in ipairs(unit.spans) do
                    if span.hl ~= nil and span.text ~= "" then
                        chunks[#chunks + 1] = { head_width + base, head_width + base + #span.text, span.hl }
                    end
                    base = base + #span.text
                end
                text = text .. unit_text
            end
        end
        push_row(rows, prefix .. text, chunks)
        return
    end

    -- Too long: the label gets its own row and the value becomes a block below
    -- it, indented one level past the label so it stays visibly inside the
    -- field (a nested label like `  reason` keeps its own extra indent).
    local base_indent = #label - #label:gsub("^ +", "")
    push_row(rows, label .. ":", { { 0, #label, "PiGoalSection" } })
    push_block(rows, units, width, base_indent)
end

---@param rows pi.PanelRow[]
---@param label string
---@param value string
---@param width integer
---@param value_hl? string
local function push_field(rows, label, value, width, value_hl)
    push_units_field(rows, label, { { spans = { { text = value, hl = value_hl } } } }, width)
end

--- One dimension of the `Budget:` row.
---@class pi.GoalBudgetSegment
---@field text string
---@field exhausted boolean

--- Compose `Budget: turns 3/10 · tokens 1.2M/2M · cost $0.42/$5.00 · wall 12m/2h`.
--- An exhausted dimension (`limit > 0` and used >= limit) is highlighted like a
--- pause; `0` limits render as `unlimited` and never fire.
---@param rows pi.PanelRow[]
---@param segments pi.GoalBudgetSegment[]
---@param width integer
local function push_budget_row(rows, segments, width)
    ---@type pi.GoalUnit[]
    local units = {}
    for _, segment in ipairs(segments) do
        units[#units + 1] = {
            spans = { { text = segment.text, hl = segment.exhausted and "PiGoalStatusPaused" or nil } },
        }
    end
    push_units_field(rows, "Budget", units, width)
end

--- `used/limit`, or `used/unlimited` when the limit is 0.
---@param used integer
---@param limit integer
---@param render fun(value: integer): string
---@return string text
---@return boolean exhausted
local function budget_pair(used, limit, render)
    if limit <= 0 then
        return render(used) .. "/unlimited", false
    end
    return render(used) .. "/" .. render(limit), used >= limit
end

--- Compose the panel rows for one goal snapshot.
---@param goal pi.GoalState?
---@param width integer panel width in cells (the rows are pre-wrapped to it)
---@return pi.PanelRow[]
local function build_rows(goal, width)
    local rows = {}
    if type(goal) ~= "table" then
        return rows
    end
    local status = type(goal.status) == "string" and sanitize_text(goal.status) or "unknown"
    local status_text = status
    if type(goal.paused_reason) == "string" and vim.trim(goal.paused_reason) ~= "" then
        status_text = status_text .. " (" .. sanitize_text(goal.paused_reason) .. ")"
    end
    push_field(rows, "Status", status_text, width, status_hl(goal.status))
    push_field(rows, "Objective", field_text(goal.objective), width)
    push_field(rows, "Done when", field_text(goal.done_when), width)
    push_field(rows, "Verify command", field_text(goal.verify), width)
    local used = math.max(0, math.floor(tonumber(goal.turns_used) or 0))
    local max = math.max(0, math.floor(tonumber(goal.max_turns) or 0))
    local wall_used = active_wall_ms(goal)
    local spend = turn_usage_totals(goal)
    local max_tokens = math.max(0, math.floor(tonumber(goal.max_tokens) or 0))
    local max_cost = math.max(0, tonumber(goal.max_cost) or 0)
    local max_wall = math.max(0, math.floor(tonumber(goal.max_wall_ms) or 0))
    ---@type pi.GoalBudgetSegment[]
    local segments = {}
    local turns_text, turns_hit = budget_pair(used, max, function(value)
        return tostring(value)
    end)
    segments[1] = { text = "turns " .. turns_text, exhausted = turns_hit }
    local tokens_text, tokens_hit = budget_pair(spend.total_tokens, max_tokens, Stats.format_tokens)
    segments[2] = { text = "tokens " .. tokens_text, exhausted = tokens_hit }
    local cost_text, cost_hit = budget_pair(spend.cost, max_cost, format_cost)
    segments[3] = { text = "cost " .. cost_text, exhausted = cost_hit }
    local wall_text, wall_hit = budget_pair(wall_used, max_wall, format_duration)
    segments[4] = { text = "wall " .. wall_text, exhausted = wall_hit }
    push_budget_row(rows, segments, width)
    push_units_field(rows, "Usage", usage_units(goal, wall_used), width)

    push_row(rows, "")

    local latest = type(goal.last_verdict) == "table" and goal.last_verdict or nil
    if latest then
        local turn = math.floor(tonumber(latest.turn) or 0)
        local verdict = type(latest.verdict) == "string" and sanitize_text(latest.verdict) or "?"
        push_field(rows, "Latest verdict", string.format("#%d %s", turn, verdict), width, verdict_hl(latest.verdict))
        push_field(rows, "  reason", field_text(latest.reason), width)
        local evidence = latest.evidence
        if type(evidence) == "table" then
            for _, item in ipairs(evidence) do
                push_field(rows, "  evidence", field_text(item), width)
            end
        elseif type(evidence) == "string" and vim.trim(sanitize_text(evidence)) ~= "" then
            push_field(rows, "  evidence", field_text(evidence), width)
        end
        if type(latest.next_step) == "string" and vim.trim(latest.next_step) ~= "" then
            push_field(rows, "  next step", sanitize_text(latest.next_step), width)
        end
        push_field(rows, "  progress", latest.progress == true and "yes" or "no", width)
    else
        push_field(rows, "Latest verdict", "(none)", width)
    end

    push_row(rows, "")

    local history = type(goal.history) == "table" and goal.history or {}
    local total = #history
    if total == 0 then
        push_field(rows, "History", "(none)", width)
    else
        push_field(rows, "History", string.format("%d entries · newest first", total), width)
        local first = math.max(1, total - 49)
        for i = total, first, -1 do
            local record = history[i]
            if type(record) == "table" then
                local turn = math.floor(tonumber(record.turn) or 0)
                local verdict = type(record.verdict) == "string" and sanitize_text(record.verdict) or "?"
                local reason = type(record.reason) == "string" and sanitize_text(record.reason) or ""
                local prefix = string.format("#%d %s", turn, verdict)
                -- An entry belongs to the History value block: same indent as a
                -- moved value, `#<turn> <verdict>` highlighted, reason dim. One
                -- unit, so the prefix never separates from its reason.
                ---@type pi.GoalSpan[]
                local spans = { { text = prefix, hl = "PiGoalMessageLabel" } }
                if reason ~= "" then
                    spans[#spans + 1] = { text = " — " .. reason }
                end
                push_block(rows, { { spans = spans } }, width, 0)
            end
        end
    end
    return rows
end

-- Panel actions ---------------------------------------------------------------

---@return pi.GoalState?, pi.Session?
local function goal_and_session()
    local session = current_session()
    if not session then
        notify("warn", "No active session")
        return nil, nil
    end
    local goal = goal_for_session(session)
    if not goal then
        notify("info", "No goal in this session")
        return nil, session
    end
    return goal, session
end

local function pause_or_resume_current()
    local goal, session = goal_and_session()
    if not goal or not session then
        return
    end
    if goal.status == "active" then
        send_goal(session, "/goal pause")
    elseif goal.status == "paused" or goal.status == "blocked" then
        send_goal(session, "/goal resume")
    end
end

local function edit_current()
    local session = current_session()
    if not session then
        notify("warn", "No active session")
        return
    end
    M.open_form(session)
end

local function clear_current()
    local goal, session = goal_and_session()
    if not goal or not session then
        return
    end
    -- The backend command owns the confirmation dialog (`ctx.ui.confirm`),
    -- so every frontend and `/goal clear` share one confirmation path.
    send_goal(session, "/goal clear")
end

-- Help overlay (?) ------------------------------------------------------------

--- Shortcuts shown by the help overlay: { key(s), description } pairs.
---@type [string, string][]
local HELP_ENTRIES = {
    { "<Space>", "Pause / resume the current goal" },
    { "e", "Open the /goal edit form" },
    { "x", "Clear the goal (confirms first)" },
    { "q, <Esc>", "Close the panel" },
    { "?", "Toggle this help" },
}

--- Help float per panel window.
---@type table<integer, integer>
local help_wins = {}

---@param panel_win integer
local function close_help(panel_win)
    local help = help_wins[panel_win]
    if help and vim.api.nvim_win_is_valid(help) then
        pcall(vim.api.nvim_win_close, help, true)
    end
    help_wins[panel_win] = nil
end

--- Toggle the help overlay listing the panel shortcuts. The float never takes
--- focus and closes automatically with its panel window.
---@param panel_win integer
local function toggle_help(panel_win)
    if not vim.api.nvim_win_is_valid(panel_win) then
        return
    end
    local existing = help_wins[panel_win]
    if existing and vim.api.nvim_win_is_valid(existing) then
        close_help(panel_win)
        return
    end
    help_wins[panel_win] = nil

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

    local options = type(Config.options) == "table" and Config.options or {}
    local dialog_cfg = type(options.dialog) == "table" and options.dialog or nil
    local editor_w = vim.o.columns
    local editor_h = vim.o.lines - vim.o.cmdheight
    local ok_win, win = pcall(vim.api.nvim_open_win, b, false, {
        relative = "editor",
        row = math.max(0, math.floor((editor_h - #lines) / 2)),
        col = math.max(0, math.floor((editor_w - width) / 2)),
        width = width,
        height = #lines,
        style = "minimal",
        border = (dialog_cfg and dialog_cfg.border) or "rounded",
        title = " goal ",
        title_pos = "center",
        focusable = false,
    })
    if not ok_win then
        pcall(vim.api.nvim_buf_delete, b, { force = true })
        return
    end
    ---@cast win integer
    vim.wo[win].winhighlight = Highlights.DIALOG_WINHIGHLIGHT
    help_wins[panel_win] = win

    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(win),
        once = true,
        desc = "pi: clear goal help float state",
        callback = function()
            help_wins[panel_win] = nil
        end,
    })
end

-- Buffer & windows ------------------------------------------------------------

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
    pcall(vim.api.nvim_buf_set_name, buf, "pi://goal")
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].buflisted = false
    vim.bo[buf].filetype = "pi-goal"
    vim.bo[buf].undolevels = -1
    vim.bo[buf].modifiable = false

    local map_opts = { buffer = buf, nowait = true, silent = true }
    local function map(lhs, rhs, desc)
        vim.keymap.set("n", lhs, rhs, vim.tbl_extend("force", map_opts, { desc = desc }))
    end
    map("<Space>", pause_or_resume_current, "Goal: pause / resume")
    map("e", edit_current, "Goal: edit goal")
    map("x", clear_current, "Goal: clear goal")
    map("q", function()
        M.close()
    end, "Goal: close panel")
    map("<Esc>", function()
        M.close()
    end, "Goal: close panel")
    map("?", function()
        toggle_help(vim.api.nvim_get_current_win())
    end, "Goal: toggle this help")
    return buf
end

---@param win integer
local function set_list_win_opts(win)
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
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

---@param tab pi.TabId
---@param win integer
local function watch_panel_win(tab, win)
    vim.api.nvim_create_autocmd("WinClosed", {
        group = augroup,
        pattern = tostring(win),
        once = true,
        desc = "pi: clear goal panel window state",
        callback = function()
            for open_tab, w in pairs(wins) do
                if w == win then
                    local goal = goal_for_session(session_for_tab(open_tab))
                    if goal and type(goal.id) == "string" then
                        auto_opened_goal_id[open_tab] = goal.id
                    end
                    wins[open_tab] = nil
                    rows_by_tab[open_tab] = nil
                    opened_by[open_tab] = nil
                end
            end
            close_help(win)
            if tab == current_tab() and not win_for(tab) then
                pcall(Workspace.release_panel, tab, "goal")
            end
        end,
    })
end

--- Open the panel (or focus the existing window) in the current tab.
--- `how` is "auto" when triggered by on_state_change or the open-with-chat
--- layout hook (never steals focus, leaves the closed-goal suppression
--- intact), else manual.
---@param how? pi.GoalOpenedBy
---@return integer?
local function open_panel(how)
    how = how == "auto" and "auto" or "manual"
    local tab = current_tab()
    if not vim.api.nvim_tabpage_is_valid(tab) then
        return nil
    end
    local existing = win_for(tab)
    if existing then
        if how ~= "auto" then
            pcall(vim.api.nvim_set_current_win, existing)
            M._render(tab)
            opened_by[tab] = "manual"
            auto_opened_goal_id[tab] = nil
        end
        return existing
    end

    local prev_win = how == "auto" and vim.api.nvim_get_current_win() or nil
    local b = ensure_buf()
    local cfg = panel_cfg()
    local column = Workspace.column_for(tab, cfg.position) or "right"
    local win = Workspace.claim_panel(tab, "goal", b, {
        edge = column,
        width = cfg.width,
        weight = weight_from_height(cfg.height),
        order = cfg.order,
        configure = function(w)
            set_list_win_opts(w)
            vim.wo[w].winfixwidth = true
            vim.wo[w].winhighlight = list_winhighlight()
        end,
    })
    if not win or not vim.api.nvim_win_is_valid(win) then
        if prev_win and vim.api.nvim_win_is_valid(prev_win) then
            pcall(vim.api.nvim_set_current_win, prev_win)
        end
        return nil
    end
    wins[tab] = win
    opened_by[tab] = how == "auto" and "auto" or "manual"
    watch_panel_win(tab, win)
    if how ~= "auto" then
        auto_opened_goal_id[tab] = nil
    end
    M._render(tab)
    if how ~= "auto" then
        pcall(vim.api.nvim_set_current_win, win)
    elseif prev_win and vim.api.nvim_win_is_valid(prev_win) then
        -- Auto mode never steals focus, including when claiming the column
        -- created/moved the window layout.
        if vim.api.nvim_get_current_win() ~= prev_win then
            pcall(vim.api.nvim_set_current_win, prev_win)
        end
    end
    return win
end

---@param tab pi.TabId
---@param suppress_same_goal boolean
local function close_panel_tab(tab, suppress_same_goal)
    local win = win_for(tab)
    if suppress_same_goal and win then
        local goal = goal_for_session(session_for_tab(tab))
        if goal and type(goal.id) == "string" then
            auto_opened_goal_id[tab] = goal.id
        end
    end
    wins[tab] = nil
    rows_by_tab[tab] = nil
    opened_by[tab] = nil
    if vim.api.nvim_tabpage_is_valid(tab) then
        pcall(Workspace.release_panel, tab, "goal")
    elseif win and vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
    end
end

--- Open (or focus) the goal panel in the current tab.
--- `how = "auto"` opens without stealing focus and does not clear the
--- closed-goal suppression (used by open-with-chat and active-goal auto-open);
--- default `"manual"` matches :PiGoal.
---@param how? pi.GoalOpenedBy
---@return integer?
function M.open(how)
    return open_panel(how == "auto" and "auto" or "manual")
end

--- Close the goal panel in `tab` (defaults to the current tab).
---@param tab? pi.TabId
function M.close_tab(tab)
    tab = tab or current_tab()
    if not vim.api.nvim_tabpage_is_valid(tab) then
        return
    end
    close_panel_tab(tab, false)
end

--- Close the goal panel in the current tab and remember the goal so auto-open
--- does not pop the same goal open again.
function M.close()
    close_panel_tab(current_tab(), true)
end

--- Toggle the goal panel in the current tab.
function M.toggle()
    if win_for(current_tab()) then
        M.close()
    else
        M.open()
    end
end

--- Close the panel for the tab viewing `session` (session-closed hook).
---@param session pi.Session?
function M.close_for_session(session)
    if type(session) ~= "table" then
        return
    end
    local tabs = {}
    for tab, win in pairs(wins) do
        if win and vim.api.nvim_win_is_valid(win) and same_session(session_for_tab(tab), session) then
            tabs[#tabs + 1] = tab
        end
    end
    for _, tab in ipairs(tabs) do
        auto_opened_goal_id[tab] = nil
        if vim.api.nvim_tabpage_is_valid(tab) then
            close_panel_tab(tab, false)
        end
    end
end

--- The goal panel window open in `tab` (nil when none), or the current tab
--- when omitted.
---@param tab? pi.TabId
---@return integer?
function M.win(tab)
    return win_for(tab)
end

--- Test hook: how the current tab's open panel was opened (nil when closed).
---@return pi.GoalOpenedBy?
function M._opened_by()
    return opened_by[current_tab()]
end

-- Rendering -------------------------------------------------------------------

--- Rebuild the shared buffer from `tab`'s session goal mirror.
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
    local goal = goal_for_session(session)

    local win = win_for(tab)
    local win_width = win and vim.api.nvim_win_get_width(win) or resolve_panel_width(panel_cfg().width or 0.2)
    local width = math.max(1, win_width)

    -- The rows are pre-wrapped to the panel width (see `push_units_field`), so
    -- they carry their own hanging indent instead of leaving it to the window's
    -- `'wrap'`, which would break at column 0.
    local row_specs = build_rows(goal, width)
    rows_by_tab[tab] = row_specs

    -- Title metric: the status alone, like the other panels' counts. The goal
    -- id is an implementation handle, not something the title needs to carry.
    local metric = nil
    if goal then
        metric = type(goal.status) == "string" and sanitize_text(goal.status) or "unknown"
        if type(goal.paused_reason) == "string" and vim.trim(goal.paused_reason) ~= "" then
            metric = metric .. " (" .. sanitize_text(goal.paused_reason) .. ")"
        end
    end

    local spec = vim.tbl_extend("force", TITLE_SPEC, {
        icon = goal_glyph(),
        metric = metric,
        empty = (not goal) and EMPTY_NO_GOAL or nil,
        width = width,
    })
    local header = PanelHeader.build(spec, row_specs)
    local lines = header.lines
    local line_chunks = header.chunks
    -- Rows are already wrapped; only the header chrome still needs clipping
    -- when the panel is narrower than a title/metric pair.
    for i, line in ipairs(lines) do
        if i <= header.header_lines and vim.fn.strdisplaywidth(line) > width then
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

    local ok, err = with_modifiable(buf, function()
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
        for lnum, chunks in pairs(line_chunks) do
            for _, chunk in ipairs(chunks) do
                if chunk[2] > chunk[1] then
                    pcall(vim.api.nvim_buf_set_extmark, buf, ns, lnum - 1, chunk[1], {
                        end_col = chunk[2],
                        hl_group = chunk[3],
                        priority = 10,
                    })
                end
            end
        end
    end)
    if not ok then
        notify("warn", "Goal panel render failed: " .. tostring(err))
        return
    end
    for _, tab_win in pairs(wins) do
        if tab_win and vim.api.nvim_win_is_valid(tab_win) then
            local cursor_ok, cursor = pcall(vim.api.nvim_win_get_cursor, tab_win)
            if cursor_ok and cursor[1] > #lines then
                pcall(vim.api.nvim_win_set_cursor, tab_win, { math.max(1, #lines), 0 })
            end
        end
    end
end

--- Coalesced live redraw for `tab` (defaults to the current tab).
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

-- State change hook -----------------------------------------------------------

---@param session pi.Session
---@param goal pi.GoalState?
local function handle_state_change(session, goal)
    local tab = current_tab()
    local is_current = same_session(session_for_tab(tab), session)
    if is_current and win_for(tab) then
        M._render(tab)
    end
    if type(goal) ~= "table" or goal.status ~= "active" or not is_current then
        return
    end
    local cfg = panel_cfg()
    local goal_id = type(goal.id) == "string" and goal.id or nil
    local suppressed = goal_id ~= nil and auto_opened_goal_id[tab] == goal_id
    if not win_for(tab) and cfg.auto_open and not suppressed then
        local prev = vim.api.nvim_get_current_win()
        local prev_mode = pcall(vim.api.nvim_get_mode) and vim.api.nvim_get_mode().mode or "n"
        local was_insert = prev_mode:match("^[iR]") ~= nil
        local win = open_panel("auto")
        if win then
            if goal_id then
                auto_opened_goal_id[tab] = goal_id
            end
            if vim.api.nvim_win_is_valid(prev) and prev ~= win then
                pcall(vim.api.nvim_set_current_win, prev)
            end
            -- Opening the panel must not kick the user out of insert mode
            -- while they are typing in the prompt (auto-open is passive).
            -- `:startinsert` does not stick from a scheduled callback and the
            -- deferred InsertLeave from the split lands after this callback,
            -- so queue the insert key immediately: it re-enters insert at the
            -- original insertion point without typing anything.
            if was_insert and vim.api.nvim_get_current_win() == prev then
                pcall(vim.api.nvim_feedkeys, prev_mode:upper() == "R" and "R" or "a", "n", false)
            end
        end
    end
end

--- Called by `pi.goal` after the mirrored goal state changed. Refreshes the
--- current tab's panel, auto-opens it for an active goal when configured
--- (without stealing focus) and never re-opens the same goal the user closed.
---@param session pi.Session
---@param goal pi.GoalState?
function M.on_state_change(session, goal)
    if type(session) ~= "table" then
        return
    end
    local gen = generation
    vim.schedule(function()
        if gen ~= generation then
            return
        end
        handle_state_change(session, goal)
    end)
end

-- Edit form -------------------------------------------------------------------
--
-- `/goal edit` is a read-only, normal-mode float with the same interaction model
-- as the Loop Builder (`lua/pi/ui/loop_form.lua`): one buffer line per row,
-- `j`/`k` move a highlighted selection (clamped, no wrap), `<CR>` edits the
-- selected field through the shared input dialog or submits on the `Save goal`
-- row, `s` submits, `q`/`<Esc>` cancel. The buffer is read-only and refuses
-- insert mode on purpose: a delayed `startinsert` aimed at the chat prompt would
-- otherwise land here and turn every key into an E21.
--
-- The form owns presentation and interaction only. Its values are validated in
-- memory on every render, so an invalid value is visible before `s` is pressed,
-- and a submit sends the same `/goal __update <base64url(json)>` command the
-- prompt form sends.

--- One form row descriptor: the seven value fields, in row order.
---@class pi.GoalFormField
---@field key string Field key in the form's values table
---@field label string Column label, rendered as `Label:`
---@field hint string Constraint line shown while this row is selected
---@field multiline? boolean Open the input dialog in multiline mode

---@type pi.GoalFormField[]
local FORM_FIELDS = {
    { key = "objective", label = "Objective", hint = "required; multiline allowed", multiline = true },
    { key = "done_when", label = "Done when", hint = "acceptance criteria (optional)" },
    { key = "turns", label = "Turns", hint = "non-negative integer; empty = default" },
    { key = "tokens", label = "Tokens", hint = "non-negative integer; empty = unlimited" },
    { key = "cost", label = "Cost", hint = "USD amount like 2.50; empty = unlimited" },
    { key = "time", label = "Time", hint = "duration like 90s, 10m, 2h, 1d; empty = unlimited" },
    { key = "verify", label = "Verify", hint = "verification command (optional)" },
}

---@type table<string, pi.GoalFormField>
local FIELDS_BY_KEY = {}
for _, field in ipairs(FORM_FIELDS) do
    FIELDS_BY_KEY[field.key] = field
end

--- Selection key of the action row that submits and closes the form.
local SAVE_KEY = "save"
local SAVE_LABEL = "Save goal"
local SAVE_HINT = "save the goal and close the form"

--- Label column width: wide enough for `Done when:` plus a space.
local LABEL_WIDTH = 14

--- Narrowest form that still shows the key hint on one line.
local MIN_WIDTH = 40

--- The key hint line (byte-exact; also what `_form_hint` reports).
local KEY_HINT = "j/k move · <CR> edit · s save · q cancel"

--- Rows `j`/`k` move between: the seven fields, then the `Save goal` row.
---@return string[]
local function selectable_keys()
    local keys = {}
    for _, field in ipairs(FORM_FIELDS) do
        keys[#keys + 1] = field.key
    end
    keys[#keys + 1] = SAVE_KEY
    return keys
end

--- Right-pad `text` to `width` display columns.
---@param text string
---@param width integer
---@return string
local function pad(text, width)
    local used = vim.fn.strdisplaywidth(text)
    if used >= width then
        return text
    end
    return text .. string.rep(" ", width - used)
end

--- Coerce a goal value to the raw text the form stores (newlines preserved).
---@param value any
---@return string
local function raw_text(value)
    if value == nil or value == vim.NIL then
        return ""
    end
    if type(value) == "string" then
        return value
    end
    return tostring(value)
end

--- Turn budget used when `turns` is blank: a valid `goal.default_turns`, else
--- the backend's 100.
---@param value any
---@return integer
local function fallback_turns(value)
    if type(value) ~= "number" or value ~= value or value < 0 or value == math.huge or value ~= math.floor(value) then
        return 100
    end
    return math.floor(value)
end

--- `goal.default_turns` read at call time (never cached: the form may open long
--- after `pi.setup()`).
---@return integer
local function configured_default_turns()
    local options = type(Config.options) == "table" and Config.options or {}
    local goal = type(options.goal) == "table" and options.goal or {}
    return fallback_turns(goal.default_turns)
end

--- Placeholder shown for an empty value; `turns` names the effective default
--- and the three budgets say that empty means unlimited.
---@param key string
---@param turns_default integer
---@return string
local function placeholder(key, turns_default)
    if key == "turns" then
        return string.format("(default %d)", turns_default)
    end
    if key == "tokens" or key == "cost" or key == "time" then
        return "(unlimited)"
    end
    return ""
end

--- Parse a duration (`90s` / `10m` / `2h` / `1d`, or a bare `0`) into
--- milliseconds, mirroring the backend's `--time` grammar.
---@param value any
---@return integer?
local function parse_duration(value)
    local text = vim.trim(tostring(value or ""))
    if text == "" then
        return nil
    end
    if text == "0" then
        return 0
    end
    local amount, unit = text:match("^(%d+)([smhd])$")
    if not amount then
        return nil
    end
    local n = tonumber(amount)
    local factor = ({ s = 1000, m = 60000, h = 3600000, d = 86400000 })[unit]
    if not n or not factor then
        return nil
    end
    return math.floor(n * factor)
end

--- Render a millisecond budget as the duration text the Time row expects.
---@param value any
---@return string
local function duration_input(value)
    local ms = math.max(0, math.floor(tonumber(value) or 0))
    if ms == 0 then
        return "0"
    end
    if ms % 86400000 == 0 then
        return string.format("%dd", ms / 86400000)
    end
    if ms % 3600000 == 0 then
        return string.format("%dh", ms / 3600000)
    end
    if ms % 60000 == 0 then
        return string.format("%dm", ms / 60000)
    end
    if ms % 1000 == 0 then
        return string.format("%ds", ms / 1000)
    end
    return string.format("%ds", math.ceil(ms / 1000))
end

--- Shared float geometry (`dialog.border` / max width / max height).
---@return { border: any, editor_w: integer, editor_h: integer, cap_w: integer, cap_h: integer }
local function geometry()
    local options = type(Config.options) == "table" and Config.options or {}
    local dialog = type(options.dialog) == "table" and options.dialog or {}
    local border = dialog.border or "rounded"
    local max_width = type(dialog.max_width) == "number" and dialog.max_width or 0.8
    local max_height = type(dialog.max_height) == "number" and dialog.max_height or 0.8
    local editor_w = vim.o.columns
    local editor_h = vim.o.lines - vim.o.cmdheight
    local cap_w = max_width < 1 and math.floor(editor_w * max_width) or math.floor(max_width)
    local cap_h = max_height < 1 and math.floor(editor_h * max_height) or math.floor(max_height)
    return {
        border = border,
        editor_w = editor_w,
        editor_h = editor_h,
        cap_w = math.max(20, cap_w),
        cap_h = math.max(6, cap_h),
    }
end

--- Pure base64url encoder (no padding), LuaJIT compatible (no bitwise ops).
---@param data string
---@return string
function M._base64url_encode(data)
    if type(data) ~= "string" then
        data = tostring(data)
    end
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    local out = {}
    local i = 1
    local n = #data
    while i <= n do
        local b1 = data:byte(i) or 0
        local b2 = data:byte(i + 1)
        local b3 = data:byte(i + 2)
        local c1 = math.floor(b1 / 4)
        out[#out + 1] = alphabet:sub(c1 + 1, c1 + 1)
        if b2 == nil then
            local c2 = (b1 % 4) * 16
            out[#out + 1] = alphabet:sub(c2 + 1, c2 + 1)
        elseif b3 == nil then
            local c2 = (b1 % 4) * 16 + math.floor(b2 / 16)
            local c3 = (b2 % 16) * 4
            out[#out + 1] = alphabet:sub(c2 + 1, c2 + 1)
            out[#out + 1] = alphabet:sub(c3 + 1, c3 + 1)
        else
            local c2 = (b1 % 4) * 16 + math.floor(b2 / 16)
            local c3 = (b2 % 16) * 4 + math.floor(b3 / 64)
            local c4 = b3 % 64
            out[#out + 1] = alphabet:sub(c2 + 1, c2 + 1)
            out[#out + 1] = alphabet:sub(c3 + 1, c3 + 1)
            out[#out + 1] = alphabet:sub(c4 + 1, c4 + 1)
        end
        i = i + 3
    end
    return table.concat(out)
end

--- Validate in-memory form values. Pure: no buffer, no window, so a live render,
--- a submit and a spec all agree on what the values mean.
---@param values table<string, any> Field text by key (missing keys read empty)
---@param default_turns? integer Fallback used when `turns` is blank
---@return { objective: string, done_when: string, turns: integer, tokens: integer, cost: number, wall: integer, verify: string }? params
---@return string? err
---@return string? field Offending field key when the error is attributable
function M._parse_form_values(values, default_turns)
    if type(values) ~= "table" then
        return nil, "invalid form", nil
    end
    local objective = vim.trim(raw_text(values.objective))
    if objective == "" then
        return nil, "objective is required", "objective"
    end
    local turns_raw = vim.trim(raw_text(values.turns))
    local turns
    if turns_raw == "" then
        turns = fallback_turns(default_turns)
    else
        if not turns_raw:match("^%d+$") then
            return nil, "turns must be a non-negative integer", "turns"
        end
        local parsed = tonumber(turns_raw)
        if not parsed or parsed < 0 or parsed == math.huge or parsed ~= math.floor(parsed) then
            return nil, "turns must be a non-negative integer", "turns"
        end
        turns = math.floor(parsed)
    end
    local tokens_raw = vim.trim(raw_text(values.tokens))
    local tokens = 0
    if tokens_raw ~= "" then
        if not tokens_raw:match("^%d+$") then
            return nil, "tokens must be a non-negative integer", "tokens"
        end
        local parsed = tonumber(tokens_raw)
        if not parsed or parsed < 0 or parsed == math.huge or parsed ~= math.floor(parsed) then
            return nil, "tokens must be a non-negative integer", "tokens"
        end
        tokens = math.floor(parsed)
    end
    local cost_raw = vim.trim(raw_text(values.cost))
    local cost = 0
    if cost_raw ~= "" then
        if not (cost_raw:match("^%d+%.?%d*$") or cost_raw:match("^%.%d+$")) then
            return nil, "cost must be a non-negative number", "cost"
        end
        local parsed = tonumber(cost_raw)
        if not parsed or parsed ~= parsed or parsed < 0 or parsed == math.huge then
            return nil, "cost must be a non-negative number", "cost"
        end
        cost = parsed
    end
    local time_raw = vim.trim(raw_text(values.time))
    local wall = 0
    if time_raw ~= "" then
        local parsed = parse_duration(time_raw)
        if parsed == nil then
            return nil, "time must be a duration like 90s, 10m, 2h or 1d", "time"
        end
        wall = parsed
    end
    return {
        objective = objective,
        done_when = vim.trim(raw_text(values.done_when)),
        turns = turns,
        tokens = tokens,
        cost = cost,
        wall = wall,
        verify = vim.trim(raw_text(values.verify)),
    },
        nil,
        nil
end

--- Parse `key: value` lines into form values and delegate to
--- `M._parse_form_values` — the legacy line protocol, kept so callers and specs
--- that hand over rendered lines keep working.
---@param lines string[]
---@param default_turns? integer
---@return { objective: string, done_when: string, turns: integer, tokens: integer, cost: number, wall: integer, verify: string }? params
---@return string? err
---@return string? field
function M._parse_form_lines(lines, default_turns)
    if type(lines) ~= "table" then
        return nil, "invalid form", nil
    end
    local values = {}
    for _, raw in ipairs(lines) do
        if type(raw) == "string" then
            local key, value = raw:match("^%s*([^:]+):(.*)$")
            if key then
                local k = vim.trim(key):lower()
                local v = vim.trim(value)
                if k == "objective" then
                    values.objective = v
                elseif k == "done when" or k == "done_when" then
                    values.done_when = v
                elseif k == "turns" then
                    values.turns = v
                elseif k == "tokens" then
                    values.tokens = v
                elseif k == "cost" then
                    values.cost = v
                elseif k == "time" or k == "wall" then
                    values.time = v
                elseif k == "verify" then
                    values.verify = v
                end
            end
        end
    end
    return M._parse_form_values(values, default_turns)
end

--- Redraw the form: rows, selection, live validation and the chrome below them.
---@param state pi.GoalFormState
---@return nil
local function render(state)
    if state.closing then
        return
    end
    local form_buf, win = state.buf, state.win
    if not vim.api.nvim_buf_is_valid(form_buf) or not vim.api.nvim_win_is_valid(win) then
        return
    end

    local geo = geometry()
    local turns_default = configured_default_turns()
    local _, err = M._parse_form_values(state.values, turns_default)
    if err == nil and state.submit_error ~= nil then
        err = state.submit_error
    end

    local field = state.field ~= SAVE_KEY and FIELDS_BY_KEY[state.field] or nil
    local hint = field and field.hint or SAVE_HINT

    local chrome = {
        { text = "  " .. one_line(hint), group = "PiGoalFormHint" },
    }
    if err ~= nil then
        chrome[#chrome + 1] = { text = "Error: " .. one_line(err), group = "PiGoalFormError" }
    end
    chrome[#chrome + 1] = { text = KEY_HINT, group = "PiGoalFormHint" }

    -- Width: the widest fixed line decides, then values are cut to what is left
    -- of it — a long objective can never widen the float past `dialog.max_width`.
    local width = MIN_WIDTH
    for _, item in ipairs(chrome) do
        width = math.max(width, vim.fn.strdisplaywidth(item.text))
    end
    for _, candidate in ipairs(FORM_FIELDS) do
        local raw = raw_text(state.values[candidate.key])
        local shown = vim.trim(raw) ~= "" and one_line(raw) or placeholder(candidate.key, turns_default)
        width = math.max(width, LABEL_WIDTH + vim.fn.strdisplaywidth(shown))
    end
    width = math.max(20, math.min(width, geo.cap_w))
    local value_width = math.max(4, width - LABEL_WIDTH)

    local lines = {} ---@type string[]
    ---@type { row: integer, group: string, from: integer, to: integer }[]
    local segments = {}
    local selected_row = nil

    for _, candidate in ipairs(FORM_FIELDS) do
        local raw = raw_text(state.values[candidate.key])
        local shown = vim.trim(raw) ~= "" and one_line(raw) or placeholder(candidate.key, turns_default)
        local line = pad(candidate.label .. ":", LABEL_WIDTH) .. truncate_to_width(shown, value_width)
        local row = #lines
        lines[#lines + 1] = line
        segments[#segments + 1] = { row = row, group = "PiGoalFormLabel", from = 0, to = LABEL_WIDTH }
        segments[#segments + 1] = { row = row, group = "PiGoalFormValue", from = LABEL_WIDTH, to = #line }
        if state.field == candidate.key then
            selected_row = row
        end
    end

    local save_row = #lines
    lines[#lines + 1] = SAVE_LABEL
    segments[#segments + 1] = { row = save_row, group = "PiGoalFormValue", from = 0, to = #SAVE_LABEL }
    if state.field == SAVE_KEY then
        selected_row = save_row
    end

    for _, item in ipairs(chrome) do
        local text = truncate_to_width(item.text, width)
        lines[#lines + 1] = text
        segments[#segments + 1] = { row = #lines - 1, group = item.group, from = 0, to = #text }
    end

    local same = true
    local ok_lines, current = pcall(vim.api.nvim_buf_get_lines, form_buf, 0, -1, false)
    if not ok_lines then
        return
    end
    if #current ~= #lines then
        same = false
    else
        for index = 1, #lines do
            if current[index] ~= lines[index] then
                same = false
                break
            end
        end
    end
    if not same then
        pcall(function()
            vim.bo[form_buf].modifiable = true
        end)
        pcall(vim.api.nvim_buf_set_lines, form_buf, 0, -1, false, lines)
        pcall(function()
            vim.bo[form_buf].modifiable = false
        end)
    end

    pcall(vim.api.nvim_buf_clear_namespace, form_buf, ns, 0, -1)
    for _, segment in ipairs(segments) do
        if segment.to > segment.from then
            pcall(vim.api.nvim_buf_add_highlight, form_buf, ns, segment.group, segment.row, segment.from, segment.to)
        end
    end
    if selected_row ~= nil then
        pcall(vim.api.nvim_buf_set_extmark, form_buf, ns, selected_row, 0, {
            line_hl_group = "PiGoalFormSelected",
            priority = 4096,
        })
    end

    local height = math.max(1, math.min(#lines, geo.cap_h - 2))
    local ok_config, config = pcall(vim.api.nvim_win_get_config, win)
    if ok_config then
        config.width = width
        config.height = height
        config.row = math.max(0, math.floor((geo.editor_h - height) / 2))
        config.col = math.max(0, math.floor((geo.editor_w - width) / 2))
        pcall(vim.api.nvim_win_set_config, win, config)
    end

    if selected_row ~= nil then
        pcall(vim.api.nvim_win_set_cursor, win, { selected_row + 1, 0 })
    end
end

--- Hand focus back to the window the form was opened from.
---
--- Neovim restores focus to the *form window's* "previous window", and opening a
--- field dialog rewrites that: the dialog takes focus, `focus_and_render` takes
--- it back for the form, so the remembered window becomes the dialog's
--- neighbour instead of the prompt that triggered `/goal edit`. The origin is
--- therefore recorded at open and restored explicitly.
---@param state pi.GoalFormState
---@return integer? focused_window
local function restore_origin(state)
    local origin = state.origin_win
    if type(origin) ~= "number" or origin == state.win then
        return nil
    end
    if not vim.api.nvim_win_is_valid(origin) then
        return nil
    end
    local ok_tab, origin_tab = pcall(vim.api.nvim_win_get_tabpage, origin)
    if not ok_tab or origin_tab ~= state.tab then
        return nil
    end
    -- Closing a form that lives in a background tab must not switch the tab the
    -- reader is looking at.
    if current_tab() ~= state.tab then
        return nil
    end
    if not pcall(vim.api.nvim_set_current_win, origin) then
        return nil
    end
    return origin
end

---@param state pi.GoalFormState
---@param restore_insert boolean
---@return nil
local function close(state, restore_insert)
    if state.closing then
        return
    end
    state.closing = true
    if active[state.tab] == state then
        active[state.tab] = nil
    end
    local form_buf, win = state.buf, state.win
    pcall(function()
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
        if vim.api.nvim_buf_is_valid(form_buf) then
            vim.api.nvim_buf_delete(form_buf, { force = true })
        end
    end)
    -- Focus first, insert mode second: `startinsert` acts on the current
    -- window's buffer, and nvim's own restore can point at a split.
    local origin = restore_origin(state)
    if restore_insert and state.was_insert then
        vim.schedule(function()
            -- The origin is gone (session ended, window closed): fall back to
            -- whatever the editor restored, and only insert where the buffer can
            -- take typed text — a read-only history buffer would just reject it.
            local focus = origin
            if focus == nil or not vim.api.nvim_win_is_valid(focus) then
                focus = vim.api.nvim_get_current_win()
            end
            if vim.api.nvim_get_current_win() ~= focus then
                if not pcall(vim.api.nvim_set_current_win, focus) then
                    return
                end
            end
            local focus_buf = vim.api.nvim_win_get_buf(focus)
            if vim.api.nvim_get_mode().mode:match("^n") and vim.bo[focus_buf].modifiable then
                pcall(vim.cmd, "startinsert")
            end
        end)
    end
end

--- Focus the form again after a sub-dialog answered (possibly synchronously).
---@param state pi.GoalFormState
---@return nil
local function focus_and_render(state)
    if state.closing then
        return
    end
    local win = state.win
    if not vim.api.nvim_win_is_valid(win) then
        close(state, true)
        return
    end
    if vim.api.nvim_get_current_win() ~= win then
        pcall(vim.api.nvim_set_current_win, win)
    end
    render(state)
end

---@param state pi.GoalFormState
---@param delta integer
---@return nil
local function move(state, delta)
    local keys = selectable_keys()
    local index = 1
    for position, key in ipairs(keys) do
        if key == state.field then
            index = position
            break
        end
    end
    index = math.max(1, math.min(#keys, index + delta))
    if keys[index] ~= state.field then
        state.submit_error = nil
    end
    state.field = keys[index]
    render(state)
end

--- Open the input dialog for one field and apply the answer.
---@param state pi.GoalFormState
---@param field pi.GoalFormField
---@return nil
local function edit_field(state, field)
    local function apply(value)
        -- nil is "cancelled": keep the value, keep the form.
        if value ~= nil then
            state.values[field.key] = value
            state.submit_error = nil
        end
        focus_and_render(state)
    end
    local ok_dialog, Dialog = pcall(require, "pi.ui.dialog")
    if not ok_dialog or type(Dialog) ~= "table" or type(Dialog.input) ~= "function" then
        notify("warn", "Goal form: input dialog unavailable")
        return
    end
    -- The raw value is the dialog's default: a multiline objective keeps its
    -- newlines even though its row collapses them to spaces.
    local ok_input = pcall(Dialog.input, {
        title = "Goal: " .. field.label,
        default = raw_text(state.values[field.key]),
        multiline = field.multiline == true,
    }, apply)
    if not ok_input then
        notify("warn", "Goal form: input dialog failed")
        focus_and_render(state)
    end
end

---@param state pi.GoalFormState
---@return nil
local function submit(state)
    local params, _, field_key = M._parse_form_values(state.values, configured_default_turns())
    state.submit_error = nil
    if params == nil then
        -- The error is already on the Error line (render validates live); what a
        -- submit adds is the jump to the offending field.
        if field_key ~= nil and FIELDS_BY_KEY[field_key] ~= nil then
            state.field = field_key
        end
        render(state)
        return
    end
    local ok, encoded_json = pcall(vim.json.encode, params)
    if not ok or type(encoded_json) ~= "string" then
        state.submit_error = "failed to encode the goal update"
        render(state)
        return
    end
    local encoded = M._base64url_encode(encoded_json)
    if not send_goal(state.session, "/goal __update " .. encoded) then
        -- `send_goal` already notified the reason; the form keeps the values and
        -- says the update did not go out.
        state.submit_error = "the goal update was not sent"
        render(state)
        return
    end
    close(state, true)
end

--- Open the edit form for `session`'s goal, or focus this tab's open form.
--- Returns `false` (after warning) when there is no goal to edit or the float
--- cannot be opened.
---@param session pi.Session?
---@return boolean open True when a form is open for the current tab afterwards
function M.open_form(session)
    local goal = goal_for_session(session)
    if type(goal) ~= "table" then
        notify("warn", "No goal to edit; start one with /goal <objective> ...")
        return false
    end
    local tab = current_tab()
    local target = session --[[@as pi.Session]]
    local existing = active[tab]
    if existing ~= nil then
        if not existing.closing and vim.api.nvim_win_is_valid(existing.win) then
            -- Re-opening for a different session must submit to that session.
            existing.session = target
            pcall(vim.api.nvim_set_current_win, existing.win)
            render(existing)
            return true
        end
        active[tab] = nil
        if existing.buf and vim.api.nvim_buf_is_valid(existing.buf) then
            pcall(vim.api.nvim_buf_delete, existing.buf, { force = true })
        end
    end
    local geo = geometry()

    local form_buf = vim.api.nvim_create_buf(false, true)
    vim.bo[form_buf].buftype = "nofile"
    vim.bo[form_buf].bufhidden = "wipe"
    vim.bo[form_buf].swapfile = false
    vim.bo[form_buf].buflisted = false
    vim.bo[form_buf].filetype = "pi-goal-form"
    vim.bo[form_buf].completefunc = ""
    vim.bo[form_buf].omnifunc = ""
    vim.bo[form_buf].modifiable = false
    vim.bo[form_buf].undolevels = -1

    -- One row per field plus the action row, the hint, the (optional) error and
    -- the key hint; `render` settles the exact height from the lines it builds.
    local width = math.min(MIN_WIDTH, geo.cap_w)
    local height = math.max(1, math.min(#FORM_FIELDS + 3, geo.cap_h - 2))

    -- Insert mode belongs to the editor, not to the float: a deferred
    -- `startinsert` from the prompt would land on this read-only buffer.
    local was_insert = vim.fn.mode():match("^[iR]") ~= nil
    -- The window the reader came from (`/goal edit`, `:PiGoal edit`, the panel's
    -- `e`). Recorded before the float takes focus; `close` returns focus here
    -- because nvim's own restore is poisoned by any nested field dialog.
    ---@type integer?
    local origin_win = vim.api.nvim_get_current_win()
    if not vim.api.nvim_win_is_valid(origin_win) then
        origin_win = nil
    end
    pcall(vim.cmd, "stopinsert")

    local ok_win, win = pcall(vim.api.nvim_open_win, form_buf, true, {
        relative = "editor",
        row = math.max(0, math.floor((geo.editor_h - height) / 2)),
        col = math.max(0, math.floor((geo.editor_w - width) / 2)),
        width = width,
        height = height,
        style = "minimal",
        border = geo.border,
        title = " Edit goal ",
        title_pos = "center",
    })
    if not ok_win or not vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_buf_delete, form_buf, { force = true })
        notify("warn", "Could not open the goal edit form")
        return false
    end
    ---@cast win integer
    vim.wo[win].winhighlight = Highlights.GOAL_FORM_WINHIGHLIGHT
    vim.wo[win].wrap = false
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].foldenable = false
    vim.wo[win].list = false
    vim.wo[win].spell = false
    vim.wo[win].cursorline = false

    local turns = tonumber(goal.max_turns)
    if not turns or turns ~= turns or turns < 0 or turns == math.huge or turns ~= math.floor(turns) then
        turns = 0
    end
    local tokens = tonumber(goal.max_tokens)
    if not tokens or tokens ~= tokens or tokens < 0 or tokens == math.huge or tokens ~= math.floor(tokens) then
        tokens = 0
    end
    local cost = tonumber(goal.max_cost)
    if not cost or cost ~= cost or cost < 0 or cost == math.huge then
        cost = 0
    end
    local wall = tonumber(goal.max_wall_ms)
    if not wall or wall ~= wall or wall < 0 or wall == math.huge or wall ~= math.floor(wall) then
        wall = 0
    end

    local cost_text = tostring(cost)
    if cost == math.floor(cost) then
        cost_text = string.format("%d", cost)
    end

    ---@type pi.GoalFormState
    local state = {
        tab = tab,
        buf = form_buf,
        win = win,
        session = target,
        origin_win = origin_win,
        was_insert = was_insert,
        field = FORM_FIELDS[1].key,
        values = {
            objective = raw_text(goal.objective),
            done_when = raw_text(goal.done_when),
            turns = tostring(math.floor(turns)),
            tokens = tostring(math.floor(tokens)),
            cost = cost_text,
            time = duration_input(wall),
            verify = raw_text(goal.verify),
        },
        submit_error = nil,
        closing = false,
    }
    active[tab] = state

    vim.api.nvim_create_autocmd("InsertEnter", {
        group = augroup,
        buffer = form_buf,
        callback = function()
            pcall(vim.cmd, "stopinsert")
            vim.schedule(function()
                -- Only this form's buffer: a stale re-check must never stop
                -- insert mode somewhere else after the float is gone.
                if not vim.api.nvim_buf_is_valid(form_buf) or vim.api.nvim_get_current_buf() ~= form_buf then
                    return
                end
                if vim.api.nvim_get_mode().mode:match("^[iR]") then
                    pcall(vim.cmd, "stopinsert")
                end
            end)
        end,
    })

    ---@param lhs string
    ---@param fn fun()
    ---@param desc string
    local function map(lhs, fn, desc)
        vim.keymap.set("n", lhs, fn, { buffer = form_buf, nowait = true, silent = true, desc = "Goal form: " .. desc })
    end

    map("j", function()
        move(state, 1)
    end, "next field")
    map("k", function()
        move(state, -1)
    end, "previous field")
    map("<CR>", function()
        if state.field == SAVE_KEY then
            submit(state)
            return
        end
        local field = FIELDS_BY_KEY[state.field]
        if field ~= nil then
            edit_field(state, field)
        end
    end, "edit field / save")
    map("s", function()
        submit(state)
    end, "save goal")
    map("q", function()
        close(state, true)
    end, "cancel")
    map("<Esc>", function()
        close(state, true)
    end, "cancel")

    -- A scheduled focus change elsewhere can win the race against
    -- nvim_open_win; re-assert once the loop settles, and re-assert normal mode
    -- for a `startinsert` that was already in flight.
    vim.schedule(function()
        if state.closing or not vim.api.nvim_win_is_valid(win) then
            return
        end
        if vim.api.nvim_get_current_win() ~= win then
            pcall(vim.api.nvim_set_current_win, win)
        end
        if vim.api.nvim_get_current_win() == win and vim.api.nvim_get_mode().mode:match("^[iR]") then
            pcall(vim.cmd, "stopinsert")
        end
    end)

    -- Closing the float by other means (`:q`, `<C-w>c`, a plugin's cleanup) is a
    -- cancel, same as `q`: nothing is sent.
    vim.api.nvim_create_autocmd("WinClosed", {
        pattern = tostring(win),
        once = true,
        callback = function()
            close(state, true)
        end,
    })

    local ok, err = pcall(render, state)
    if not ok then
        close(state, true)
        error(err, 0)
    end
    return true
end

--- Close the edit form of `tab` (defaults to the current tab); idempotent.
---@param tab? pi.TabId
---@return nil
function M.close_form(tab)
    local state = active[tab or current_tab()]
    if state == nil then
        return
    end
    close(state, true)
end

-- Autocmds and test hooks ----------------------------------------------------

vim.api.nvim_create_autocmd({ "TabEnter", "VimResized" }, {
    group = augroup,
    desc = "pi: refresh the goal panel for the entered or resized tab",
    callback = function()
        vim.schedule(function()
            if not buf or not vim.api.nvim_buf_is_valid(buf) then
                return
            end
            local tab = current_tab()
            if win_for(tab) then
                M._render(tab)
            end
        end)
    end,
})

--- Test hook: lines above the rows (first row renders at HEADER_LINES + 1).
---@return integer
function M._header_lines()
    return HEADER_LINES
end

--- Test hook: rows of the last render for `tab` (defaults to current tab).
---@param tab? pi.TabId
---@return pi.PanelRow[]
function M._rows(tab)
    tab = tab or current_tab()
    return rows_by_tab[tab] or {}
end

--- Test hook: override the session resolver used for a tab (nil restores the
--- session manager). Cleared by `M._reset()`.
---@param fn (fun(tab: pi.TabId): pi.Session?)?
function M._set_session_resolver(fn)
    session_resolver = type(fn) == "function" and fn or nil
end

--- Test hook: whether the edit form is open for `tab` (defaults to the current
--- tab).
---@param tab? pi.TabId
---@return boolean
function M._form_open(tab)
    local state = active[tab or current_tab()]
    if state == nil or state.closing or not vim.api.nvim_win_is_valid(state.win) then
        return false
    end
    return true
end

--- Test hook: the selected row's key of the edit form — a field key, or
--- `"save"` for the action row — or nil when no form is open.
---@param tab? pi.TabId
---@return string?
function M._form_field(tab)
    local state = active[tab or current_tab()]
    if state == nil or state.closing then
        return nil
    end
    return state.field
end

--- Test hook: copy of the edit form's raw values (nil when no form is open).
---@param tab? pi.TabId
---@return table<string, string>?
function M._form_values(tab)
    local state = active[tab or current_tab()]
    if state == nil then
        return nil
    end
    return {
        objective = raw_text(state.values.objective),
        done_when = raw_text(state.values.done_when),
        turns = raw_text(state.values.turns),
        tokens = raw_text(state.values.tokens),
        cost = raw_text(state.values.cost),
        time = raw_text(state.values.time),
        verify = raw_text(state.values.verify),
    }
end

--- Test hook: the rendered buffer lines of the edit form (nil when no form is
--- open).
---@param tab? pi.TabId
---@return string[]?
function M._form_rows(tab)
    local state = active[tab or current_tab()]
    if state == nil or not vim.api.nvim_buf_is_valid(state.buf) then
        return nil
    end
    local ok, lines = pcall(vim.api.nvim_buf_get_lines, state.buf, 0, -1, false)
    return ok and lines or nil
end

--- Test hook: the edit form's key-hint line. The hint is the same for every
--- form, so `tab` is accepted only to match the other form hooks.
---@param tab? pi.TabId
---@return string
function M._form_hint(tab)
    local _ = tab
    return KEY_HINT
end

--- Test hook: help overlay window for `tab` (defaults to current tab), or nil.
---@param tab? pi.TabId
---@return integer?
function M._help_win(tab)
    local win = win_for(tab or current_tab())
    if not win then
        return nil
    end
    local help = help_wins[win]
    if help and vim.api.nvim_win_is_valid(help) then
        return help
    end
    help_wins[win] = nil
    return nil
end

--- Test hook: drop all module state, close form/help and panel windows,
--- release sidebar claims and delete the shared buffer.
function M._reset()
    generation = generation + 1
    local forms = {}
    for _, state in pairs(active) do
        forms[#forms + 1] = state
    end
    active = {}
    for _, state in ipairs(forms) do
        state.closing = true
        pcall(function()
            if vim.api.nvim_win_is_valid(state.win) then
                vim.api.nvim_win_close(state.win, true)
            end
            if vim.api.nvim_buf_is_valid(state.buf) then
                vim.api.nvim_buf_delete(state.buf, { force = true })
            end
        end)
    end
    local help_keys = {}
    for panel_win in pairs(help_wins) do
        help_keys[#help_keys + 1] = panel_win
    end
    for _, panel_win in ipairs(help_keys) do
        close_help(panel_win)
    end
    local open = {}
    for tab, win in pairs(wins) do
        open[#open + 1] = { tab, win }
        wins[tab] = nil
        rows_by_tab[tab] = nil
        opened_by[tab] = nil
        auto_opened_goal_id[tab] = nil
    end
    for _, item in ipairs(open) do
        local tab, win = item[1], item[2]
        if win and vim.api.nvim_win_is_valid(win) then
            pcall(vim.api.nvim_win_close, win, true)
        end
        if vim.api.nvim_tabpage_is_valid(tab) then
            pcall(Workspace.release_panel, tab, "goal")
        end
    end
    wins = {}
    rows_by_tab = {}
    opened_by = {}
    auto_opened_goal_id = {}
    refresh_scheduled = false
    session_resolver = nil
    if buf and vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
    buf = nil
end

return M
